import Foundation
import VectorCore

/// Owns (or adopts) the one llama-server on 127.0.0.1.
///
/// `start()` first looks for a healthy server on the port and adopts it rather than loading a second
/// copy of the model. Otherwise it spawns the binary, waits for /health, and restarts it if it dies.
/// `stop()` ends only a server this object spawned; an adopted one is left running for its owner.
public final class LlamaServer: ModelServer, @unchecked Sendable {
    public let config: VectorConfig
    public let baseURL: URL
    /// Called after an automatic restart (the server's prompt cache is gone; sessions re-warm on their own).
    public var onRestart: (@Sendable () -> Void)?
    public var startTimeout: TimeInterval = 300
    public var maxRestarts = 5

    private let lock = NSLock()
    private var process: Process?
    private var adopted = false
    private var healthy = false
    private var stopping = false
    private var restarts = 0
    private var monitor: Task<Void, Never>?
    private var starting: Task<Double, Error>?

    public init(config: VectorConfig = .fromEnvironment()) {
        self.config = config
        self.baseURL = config.baseURL
    }

    deinit { monitor?.cancel() }

    // MARK: state

    public var isRunning: Bool { lock.withLock { healthy && (adopted || process?.isRunning == true) } }
    /// True when the server in use was already running and is not this object's child.
    public var isAdopted: Bool { lock.withLock { adopted } }
    public var restartCount: Int { lock.withLock { restarts } }
    public var processID: Int32? { lock.withLock { process?.processIdentifier } }
    public var logURL: URL { config.logsDirectory.appendingPathComponent("llama-server.log") }
    public var pidURL: URL { config.tempDirectory.appendingPathComponent("llama-server.pid") }

    // MARK: launch command

    /// Arguments after the binary. The flags tuned for this model, plus:
    /// thinking off, the chat template for image calls, a small host prompt cache so another caller
    /// on the single slot does not force the session to be re-read, and a cap on context checkpoints
    /// (the default 32 plus an 8 GB cache let the server's own memory grow by gigabytes).
    public static func launchArguments(config: VectorConfig, modelPath: String) -> [String] {
        var a = ["-m", modelPath]
        if config.tier == .full && config.hasMmproj { a += ["--mmproj", config.mmprojPath] }
        a += ["-c", String(config.contextTokens), "-ngl", "999", "-np", "1",
              "--host", "127.0.0.1", "--port", String(config.port),
              "--no-context-shift", "--cache-ram", "1024", "--ctx-checkpoints", "8", "--no-webui", "--reasoning", "off", "--jinja"]
        return a
    }

    // MARK: ModelServer

    public func start() async throws -> Double {
        // Collapse concurrent starts into one.
        let task: Task<Double, Error> = lock.withLock {
            if let t = starting { return t }
            let t = Task { try await self.startOnce() }
            starting = t
            return t
        }
        defer { lock.withLock { starting = nil } }
        return try await task.value
    }

    private func startOnce() async throws -> Double {
        guard ["127.0.0.1", "localhost", "::1"].contains(config.host) else {
            throw VectorError.serverFailed("host must be loopback, got \(config.host)")
        }
        let t0 = Date()
        lock.withLock { stopping = false }
        if isRunning, await Self.isHealthy(baseURL) { return 0 }

        if await Self.isHealthy(baseURL) {
            try await adopt()
            return Date().timeIntervalSince(t0)
        }
        // Someone else's server may still be loading: wait for it instead of loading a second model.
        if let pid = Self.readPID(pidURL), Self.isLlamaServer(pid: pid), lock.withLock({ process == nil }) {
            if try await waitHealthy(timeout: startTimeout, whileAlive: { kill(pid, 0) == 0 }) {
                try await adopt()
                return Date().timeIntervalSince(t0)
            }
        }
        try spawn()
        guard try await waitHealthy(timeout: startTimeout, whileAlive: { [weak self] in
            self?.lock.withLock { self?.process?.isRunning == true } ?? false
        }) else {
            throw VectorError.serverFailed("llama-server exited while loading; see \(logURL.path)")
        }
        lock.withLock { healthy = true; adopted = false }
        return Date().timeIntervalSince(t0)
    }

    public func stop() {
        let p: Process? = lock.withLock {
            stopping = true; healthy = false
            monitor?.cancel(); monitor = nil
            let p = process; process = nil; adopted = false
            return p
        }
        guard let p, p.isRunning else { return }
        p.terminate()
        let deadline = Date().addingTimeInterval(5)
        while p.isRunning && Date() < deadline { usleep(50_000) }
        if p.isRunning { kill(p.processIdentifier, SIGKILL) }
        try? FileManager.default.removeItem(at: pidURL)
    }

    /// Also end a server this object did not spawn (found through the pid file). Needed before
    /// loading the other model tier, because two models must never be loaded at once.
    public func stopIncludingAdopted() {
        stop()
        guard let pid = Self.readPID(pidURL), Self.isLlamaServer(pid: pid) else { return }
        kill(pid, SIGTERM)
        let deadline = Date().addingTimeInterval(10)
        while kill(pid, 0) == 0 && Date() < deadline { usleep(100_000) }
        if kill(pid, 0) == 0 { kill(pid, SIGKILL) }
        try? FileManager.default.removeItem(at: pidURL)
    }

    // MARK: internals

    private func adopt() async throws {
        // Refuse a server that holds a different model: two models must never be loaded at once.
        let wanted = URL(fileURLWithPath: (try? config.resolvedModelPath()) ?? "").lastPathComponent
        if !wanted.isEmpty, let loaded = await Self.loadedModelFile(baseURL), loaded != wanted {
            throw VectorError.serverFailed("port \(config.port) already serves \(loaded), wanted \(wanted); stop that server first")
        }
        lock.withLock { adopted = true; healthy = true }
        watchAdopted()
    }

    private func spawn() throws {
        let model = try config.resolvedModelPath()
        guard FileManager.default.isExecutableFile(atPath: config.serverBinary) else {
            throw VectorError.serverFailed("no llama-server binary at \(config.serverBinary)")
        }
        try FileManager.default.createDirectory(at: config.logsDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: config.tempDirectory, withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: logURL.path) { FileManager.default.createFile(atPath: logURL.path, contents: nil) }
        // Keep one previous log: roll over at 20 MB instead of growing without limit.
        if let size = (try? FileManager.default.attributesOfItem(atPath: logURL.path))?[.size] as? Int, size > 20_000_000 {
            let old = logURL.appendingPathExtension("1")
            try? FileManager.default.removeItem(at: old)
            try? FileManager.default.moveItem(at: logURL, to: old)
            FileManager.default.createFile(atPath: logURL.path, contents: nil)
        }
        let log = try FileHandle(forWritingTo: logURL)
        log.seekToEndOfFile()

        let p = Process()
        p.executableURL = URL(fileURLWithPath: config.serverBinary)
        p.arguments = Self.launchArguments(config: config, modelPath: model)
        p.standardOutput = log
        p.standardError = log
        p.standardInput = FileHandle.nullDevice
        p.terminationHandler = { [weak self] dead in self?.childExited(dead) }
        do { try p.run() } catch { throw VectorError.serverFailed("could not launch llama-server: \(error)") }
        try? String(p.processIdentifier).write(to: pidURL, atomically: true, encoding: .utf8)
        lock.withLock { process = p; adopted = false; healthy = false }
    }

    private func childExited(_ dead: Process) {
        let again: Bool = lock.withLock {
            guard process === dead else { return false }
            process = nil; healthy = false
            guard !stopping, restarts < maxRestarts else { return false }
            restarts += 1
            return true
        }
        guard again else { return }
        Task { [weak self] in
            guard let self else { return }
            try? await Task.sleep(nanoseconds: 500_000_000)
            if (try? await self.start()) != nil { self.onRestart?() }
        }
    }

    /// An adopted server is not our child, so poll it; if it goes away, start our own.
    private func watchAdopted() {
        lock.withLock {
            monitor?.cancel()
            monitor = Task { [weak self] in
                var misses = 0
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                    guard let self, !Task.isCancelled else { return }
                    misses = await Self.isHealthy(self.baseURL) ? 0 : misses + 1
                    guard misses >= 3 else { continue }
                    let again: Bool = self.lock.withLock {
                        self.adopted = false; self.healthy = false
                        guard !self.stopping, self.restarts < self.maxRestarts else { return false }
                        self.restarts += 1
                        return true
                    }
                    if again, (try? await self.start()) != nil { self.onRestart?() }
                    return
                }
            }
        }
    }

    private func waitHealthy(timeout: TimeInterval, whileAlive: @escaping () -> Bool) async throws -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await Self.isHealthy(baseURL) { return true }
            if !whileAlive() { return false }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        throw VectorError.timeout("llama-server not healthy after \(Int(timeout)) s")
    }

    private static let probeSession: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 1.5
        c.waitsForConnectivity = false
        return URLSession(configuration: c)
    }()

    /// GET /health answers 200 only once the model is loaded.
    public static func isHealthy(_ base: URL) async -> Bool {
        guard let (_, resp) = try? await probeSession.data(from: base.appendingPathComponent("health")) else { return false }
        return (resp as? HTTPURLResponse)?.statusCode == 200
    }

    /// File name of the model the server on this port has loaded (from /props).
    public static func loadedModelFile(_ base: URL) async -> String? {
        guard let (data, _) = try? await probeSession.data(from: base.appendingPathComponent("props")),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let path = obj["model_path"] as? String, !path.isEmpty else { return nil }
        return URL(fileURLWithPath: path).lastPathComponent
    }

    static func readPID(_ url: URL) -> Int32? {
        (try? String(contentsOf: url, encoding: .utf8)).flatMap { Int32($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }

    static func isLlamaServer(pid: Int32) -> Bool {
        guard pid > 1, kill(pid, 0) == 0 else { return false }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/ps")
        p.arguments = ["-o", "comm=", "-p", String(pid)]
        let pipe = Pipe()
        p.standardOutput = pipe; p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return false }
        let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        p.waitUntilExit()
        return out.contains("llama-server")
    }
}
