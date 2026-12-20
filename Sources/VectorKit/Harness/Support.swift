import Foundation
import VectorCore

/// Run a program and capture its output. Never throws; a timeout kills the child.
@discardableResult
public func sh(_ path: String, _ args: [String], timeout: TimeInterval = 30, cwd: String? = nil,
               env: [String: String]? = nil) -> (status: Int32, out: String, err: String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    if let cwd { p.currentDirectoryURL = URL(fileURLWithPath: cwd) }
    if let env { p.environment = env }
    let out = Pipe(), err = Pipe()
    p.standardOutput = out; p.standardError = err
    p.standardInput = FileHandle.nullDevice
    var outData = Data(), errData = Data()
    let g = DispatchGroup()
    g.enter(); DispatchQueue.global().async { outData = out.fileHandleForReading.readDataToEndOfFile(); g.leave() }
    g.enter(); DispatchQueue.global().async { errData = err.fileHandleForReading.readDataToEndOfFile(); g.leave() }
    do { try p.run() } catch { return (127, "", "\(error)") }
    let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
    DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
    p.waitUntilExit()
    killer.cancel()
    g.wait()
    return (p.terminationStatus, String(data: outData, encoding: .utf8) ?? "", String(data: errData, encoding: .utf8) ?? "")
}

/// Run AppleScript; returns trimmed output, or nil on error.
@discardableResult
public func osa(_ script: String, timeout: TimeInterval = 15) -> String? {
    let r = sh("/usr/bin/osascript", ["-e", script], timeout: timeout)
    guard r.status == 0 else { return nil }
    return r.out.trimmingCharacters(in: .whitespacesAndNewlines)
}

public func sleepSeconds(_ s: Double) async { try? await Task.sleep(nanoseconds: UInt64(s * 1e9)) }

/// Poll until `cond` is true or the timeout passes.
public func waitUntil(_ timeout: Double, every: Double = 0.15, _ cond: () -> Bool) async -> Bool {
    let end = Date().addingTimeInterval(timeout)
    while Date() < end {
        if cond() { return true }
        await sleepSeconds(every)
    }
    return cond()
}

/// The shared "someone is driving the real screen" lock: a directory, so taking it is atomic.
public final class ScreenLock {
    public let dir: URL
    public let owner: String
    public private(set) var held = false

    public init(config: VectorConfig, owner: String = "cli") {
        dir = config.tempDirectory.appendingPathComponent("screen.lock"); self.owner = owner
    }

    public var currentOwner: String? {
        (try? String(contentsOf: dir.appendingPathComponent("owner"), encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Retry every 5 s until taken or the wait runs out.
    public func acquire(wait: TimeInterval = 900, log: (String) -> Void = { _ in }) async -> Bool {
        if held { return true }
        // Running inside a parent that already holds the lock for us (the offline rerun).
        if ProcessInfo.processInfo.environment["VECTOR_LOCK_HELD"] == "1" { return true }
        let end = Date().addingTimeInterval(wait)
        var told = false
        while true {
            if mkdir(dir.path, 0o755) == 0 {
                try? owner.write(to: dir.appendingPathComponent("owner"), atomically: true, encoding: .utf8)
                held = true
                return true
            }
            if !told { log("screen lock held by \(currentOwner ?? "?"); waiting"); told = true }
            if Date() >= end { return false }
            await sleepSeconds(5)
        }
    }

    public func release() {
        guard held else { return }
        try? FileManager.default.removeItem(at: dir.appendingPathComponent("owner"))
        rmdir(dir.path)
        held = false
    }
}

// MARK: Results

public struct CaseResult: Codable, Sendable {
    public var id: String
    public var app: String
    public var command: String
    public var expected: String
    public var got: String
    public var pass: Bool
    public var commandToActionMs: Double?
    public var firstTokenMs: Double?
    public var transcribeMs: Double?
    public var totalMs: Double
    public var steps: Int
    public var actions: [String]
    public var transcript: String?
    public var note: String?
    /// Time this case's model calls waited for the shared model slot (a large value means the latency is contaminated).
    public var queueWaitMs: Double?
    /// Tokens the first model call had to read that were not in the cache (thousands = the cache was lost,
    /// usually because another client used the single model slot).
    public var firstCallNewTokens: Int?
    /// Estimate of how long the first model call sat behind another client inside the server: time to first
    /// token minus what this many new tokens cost on a free server (0.25 s + 3 ms per token).
    public var serverWaitMsEstimate: Double?
    /// What the executor said about each action ("pressed …", "blocked: …").
    public var results: [String]?

    public init(id: String, app: String, command: String, expected: String, got: String = "", pass: Bool = false,
                totalMs: Double = 0, steps: Int = 0, actions: [String] = []) {
        self.id = id; self.app = app; self.command = command; self.expected = expected; self.got = got
        self.pass = pass; self.totalMs = totalMs; self.steps = steps; self.actions = actions
    }

    public mutating func fill(from o: CommandOutcome) {
        commandToActionMs = o.timeline.commandToActionSeconds.map { $0 * 1000 }
        firstTokenMs = o.timeline.firstTokenSeconds.map { $0 * 1000 }
        transcribeMs = o.timeline.transcribeSeconds.map { $0 * 1000 }
        steps = o.steps
        actions = o.timeline.actions
        if let m = o.timeline.modelTimings.first {
            firstCallNewTokens = m.newTokens
            serverWaitMsEstimate = max(0, (m.firstTokenSeconds - 0.25 - Double(m.newTokens) * 0.003) * 1000)
        }
        results = o.results.map { ($0.ok ? "ok: " : "failed: ") + String($0.message.prefix(200)) }
        if let n = o.timeline.note { note = note.map { $0 + "; " + n } ?? n }
    }
}

public struct SuiteResult: Codable, Sendable {
    public var suite: String
    public var mode: String              // "live", "offline" (network denied by sandbox), "mock"
    public var startedAt: Date
    public var finishedAt: Date
    public var pass: Bool
    public var ran: Bool                 // false: could not run at all (reason in notes)
    public var criteria: String
    public var summary: [String: Double]
    public var cases: [CaseResult]
    public var notes: [String]

    public init(suite: String, mode: String, criteria: String) {
        self.suite = suite; self.mode = mode; self.criteria = criteria
        startedAt = Date(); finishedAt = Date(); pass = false; ran = true; summary = [:]; cases = []; notes = []
    }

    public static func notRun(_ suite: String, mode: String, criteria: String, why: String) -> SuiteResult {
        var r = SuiteResult(suite: suite, mode: mode, criteria: criteria)
        r.ran = false; r.notes = [why]
        return r
    }

    public var passed: Int { cases.filter(\.pass).count }
    public var headline: String {
        let keys = summary.keys.sorted()
        let nums = keys.map { k -> String in
            let v = summary[k]!
            return "\(k)=\(v == v.rounded() ? String(Int(v)) : String(format: "%.1f", v))"
        }.joined(separator: " ")
        return "\(suite) [\(mode)] \(!ran ? "NOT RUN" : pass ? "PASS" : "FAIL") \(nums)"
    }

    public var table: String {
        func cut(_ s: String, _ n: Int) -> String {
            let one = s.replacingOccurrences(of: "\n", with: " ")
            return one.count > n ? String(one.prefix(n - 1)) + "…" : one.padding(toLength: n, withPad: " ", startingAt: 0)
        }
        func ms(_ v: Double?) -> String { v.map { String(format: "%6.0f", $0) } ?? "     -" }
        var lines = ["== \(headline)", "   criteria: \(criteria)"]
        if !cases.isEmpty {
            lines.append("   " + cut("id", 14) + " " + cut("app", 10) + " ok   c->a ms  total ms  " + cut("command", 44) + " got")
            for c in cases {
                lines.append("   " + cut(c.id, 14) + " " + cut(c.app, 10) + " " + (c.pass ? "yes" : "NO ") + "  " + ms(c.commandToActionMs)
                             + "    " + ms(c.totalMs) + "  " + cut(c.transcript.map { "\"\($0)\"" } ?? c.command, 44) + " " + cut(c.got, 70))
            }
        }
        for n in notes { lines.append("   note: \(n)") }
        return lines.joined(separator: "\n")
    }

    public func write(config: VectorConfig) -> URL {
        var dir = config.logsDirectory.appendingPathComponent("tests")
        if mode != "live" { dir = dir.appendingPathComponent(mode) }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("\(suite).json")
        if let d = try? Wire.pretty.encode(self) { try? d.write(to: url) }
        try? (table + "\n").write(to: dir.appendingPathComponent("\(suite).txt"), atomically: true, encoding: .utf8)
        return url
    }
}

public func median(_ xs: [Double]) -> Double? {
    guard !xs.isEmpty else { return nil }
    let s = xs.sorted()
    return s.count % 2 == 1 ? s[s.count / 2] : (s[s.count / 2 - 1] + s[s.count / 2]) / 2
}

public func percentile(_ xs: [Double], _ p: Double) -> Double? {
    guard !xs.isEmpty else { return nil }
    let s = xs.sorted()
    return s[min(s.count - 1, Int((Double(s.count) * p).rounded(.up)) - 1 < 0 ? 0 : min(s.count - 1, Int((Double(s.count) * p).rounded(.up)) - 1))]
}
