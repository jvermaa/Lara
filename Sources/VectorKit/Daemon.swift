import Foundation
import VectorCore

// A long-lived process keeps the model session and the screen in sync; `vector run` sends it one
// JSON line over a unix socket and gets one JSON line back. No process start-up in the command path.

public struct DaemonRequest: Codable, Sendable {
    public var op: String                // run | listen | screen | status | reset | stop
    public var command: String?
    public var file: String?
    public var confirm: Bool?            // answer to any confirmation prompt (default no)
    public var submittedAt: Double?      // when the client was started (epoch seconds)
    public var maxSteps: Int?
    public init(op: String, command: String? = nil, file: String? = nil, confirm: Bool? = nil,
                submittedAt: Double? = nil, maxSteps: Int? = nil) {
        self.op = op; self.command = command; self.file = file; self.confirm = confirm
        self.submittedAt = submittedAt; self.maxSteps = maxSteps
    }
}

public struct DaemonResponse: Codable, Sendable {
    public var ok: Bool
    public var outcome: CommandOutcome?
    public var transcript: Transcript?
    public var text: String?
    public var error: String?
    public init(ok: Bool, outcome: CommandOutcome? = nil, transcript: Transcript? = nil, text: String? = nil, error: String? = nil) {
        self.ok = ok; self.outcome = outcome; self.transcript = transcript; self.text = text; self.error = error
    }
}

public enum Wire {
    public static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .custom { d, enc in var c = enc.singleValueContainer(); try c.encode(d.timeIntervalSince1970) }
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return e
    }()
    public static let pretty: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .custom { d, enc in var c = enc.singleValueContainer(); try c.encode(d.timeIntervalSince1970) }
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes, .prettyPrinted]
        return e
    }()
    public static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .custom { dec in Date(timeIntervalSince1970: try dec.singleValueContainer().decode(Double.self)) }
        return d
    }()
}

public enum DaemonPaths {
    public static func socket(_ config: VectorConfig) -> String {
        ProcessInfo.processInfo.environment["VECTOR_SOCKET"] ?? config.tempDirectory.appendingPathComponent("vector.sock").path
    }
    public static func pidFile(_ config: VectorConfig) -> String {
        config.tempDirectory.appendingPathComponent("vector-daemon.pid").path
    }
}

private func makeAddress(_ path: String) -> sockaddr_un? {
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let bytes = Array(path.utf8)
    let cap = MemoryLayout.size(ofValue: addr.sun_path)
    guard bytes.count < cap else { return nil }
    withUnsafeMutableBytes(of: &addr.sun_path) { raw in
        for (i, b) in bytes.enumerated() { raw[i] = b }
        raw[bytes.count] = 0
    }
    return addr
}

private func readLine(_ fd: Int32) -> Data? {
    var data = Data()
    var buf = [UInt8](repeating: 0, count: 65536)
    while true {
        let n = read(fd, &buf, buf.count)
        if n <= 0 { return data.isEmpty ? nil : data }
        if let nl = buf[..<n].firstIndex(of: 0x0A) { data.append(contentsOf: buf[..<nl]); return data }
        data.append(contentsOf: buf[..<n])
    }
}

private func writeAll(_ fd: Int32, _ data: Data) {
    var sent = 0
    data.withUnsafeBytes { raw in
        while sent < data.count {
            let n = write(fd, raw.baseAddress! + sent, data.count - sent)
            if n <= 0 { break }
            sent += n
        }
    }
}

public final class DaemonServer: @unchecked Sendable {
    public let assistant: Assistant
    public let socketPath: String
    private var listenFD: Int32 = -1
    public var onStop: (() -> Void)?

    public init(assistant: Assistant, socketPath: String) {
        self.assistant = assistant; self.socketPath = socketPath
    }

    public func start() throws {
        signal(SIGPIPE, SIG_IGN)
        guard var addr = makeAddress(socketPath) else { throw VectorError.other("socket path too long: \(socketPath)") }
        try? FileManager.default.createDirectory(atPath: (socketPath as NSString).deletingLastPathComponent,
                                                 withIntermediateDirectories: true)
        unlink(socketPath)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw VectorError.other("socket() failed") }
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard rc == 0, listen(fd, 16) == 0 else { close(fd); throw VectorError.other("cannot listen on \(socketPath): errno \(errno)") }
        chmod(socketPath, 0o600)
        listenFD = fd
        let t = Thread { [weak self] in self?.acceptLoop() }
        t.name = "vector-daemon-accept"
        t.start()
    }

    public func shutdown() {
        if listenFD >= 0 { close(listenFD); listenFD = -1 }
        unlink(socketPath)
    }

    private func acceptLoop() {
        while listenFD >= 0 {
            let c = accept(listenFD, nil, nil)
            if c < 0 { if listenFD < 0 { return }; continue }
            Thread { [weak self] in self?.serve(c) }.start()
        }
    }

    private func serve(_ fd: Int32) {
        defer { close(fd) }
        guard let line = readLine(fd) else { return }
        let resp: DaemonResponse
        var stopAfter = false
        if let req = try? Wire.decoder.decode(DaemonRequest.self, from: line) {
            stopAfter = req.op == "stop"
            let sem = DispatchSemaphore(value: 0)
            let box = ResponseBox()
            Task.detached { [self] in
                box.value = await handle(req)
                sem.signal()
            }
            sem.wait()
            resp = box.value ?? DaemonResponse(ok: false, error: "no response")
        } else {
            resp = DaemonResponse(ok: false, error: "bad request")
        }
        var out = (try? Wire.encoder.encode(resp)) ?? Data("{\"ok\":false}".utf8)
        out.append(0x0A)
        writeAll(fd, out)
        if stopAfter { shutdown(); onStop?() }
    }

    private final class ResponseBox: @unchecked Sendable { var value: DaemonResponse? }

    public func handle(_ req: DaemonRequest) async -> DaemonResponse {
        let answer = req.confirm ?? false
        switch req.op {
        case "run":
            guard let cmd = req.command, !cmd.isEmpty else { return DaemonResponse(ok: false, error: "missing command") }
            assistant.confirmHandler = { _ in answer }
            let at = req.submittedAt.map { Date(timeIntervalSince1970: $0) } ?? Date()
            let o = await assistant.run(command: cmd, source: "typed", speechEnd: at, transcriptReady: nil, maxSteps: req.maxSteps)
            return DaemonResponse(ok: true, outcome: o)
        case "listen":
            guard let f = req.file else { return DaemonResponse(ok: false, error: "missing file") }
            assistant.confirmHandler = { _ in answer }
            let o = await assistant.runAudio(file: URL(fileURLWithPath: f))
            return DaemonResponse(ok: true, outcome: o, transcript: assistant.lastTranscript)
        case "screen":
            guard let s = await assistant.screen() else { return DaemonResponse(ok: false, error: "no screen") }
            return DaemonResponse(ok: true, text: s.compactText)
        case "reset":
            await assistant.resetConversation()
            return DaemonResponse(ok: true, text: "conversation reset")
        case "status":
            let s = assistant.parts.session
            let sync = assistant.syncStats
            let app = assistant.parts.watcher.current?.appName ?? "-"
            return DaemonResponse(ok: true, text: "pid \(getpid()) | tokens \(s.tokensUsed)/\(s.contextLimit) | app \(app) | screen pushes \(sync.count) (\(String(format: "%.2f", sync.seconds)) s)")
        case "stop":
            assistant.shutdown()          // ends a running command first, then the daemon exits
            return DaemonResponse(ok: true, text: "stopping")
        case "cancel":
            assistant.stop()
            return DaemonResponse(ok: true, text: "running command stopped; `vector resume` to accept commands again")
        case "pause":
            assistant.pause()
            return DaemonResponse(ok: true, text: "paused")
        case "resume":
            assistant.resume()
            return DaemonResponse(ok: true, text: "resumed")
        default:
            return DaemonResponse(ok: false, error: "unknown op \(req.op)")
        }
    }
}

public enum DaemonClient {
    /// Nil when no daemon is listening.
    public static func send(_ req: DaemonRequest, socketPath: String) -> DaemonResponse? {
        guard var addr = makeAddress(socketPath), FileManager.default.fileExists(atPath: socketPath) else { return nil }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard rc == 0, var data = try? Wire.encoder.encode(req) else { return nil }
        data.append(0x0A)
        writeAll(fd, data)
        guard let line = readLine(fd) else { return nil }
        return try? Wire.decoder.decode(DaemonResponse.self, from: line)
    }

    public static func isUp(socketPath: String) -> Bool { send(DaemonRequest(op: "status"), socketPath: socketPath)?.ok ?? false }
}
