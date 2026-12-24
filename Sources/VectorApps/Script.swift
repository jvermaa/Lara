import Foundation
import VectorCore

/// Runs AppleScript through `/usr/bin/osascript` in a child process.
/// User-supplied text is passed as `on run argv` arguments, never spliced into the script source,
/// so a playlist name or mail query cannot inject script. A timeout catches first-time consent stalls.
public struct ScriptRunner: Sendable {
    public var timeout: TimeInterval
    public init(timeout: TimeInterval = 20) { self.timeout = timeout }
    /// Answers instead of `osascript` when set (tests stand in for Mail and Music with it).
    package var stub: (@Sendable (_ source: String, _ args: [String]) throws -> String)?

    public struct Output: Sendable {
        public var stdout: String
        public var stderr: String
        public var status: Int32
        public var seconds: Double
    }

    /// Run `source` (which should start with `on run argv` when it takes arguments). Throws on non-zero exit or timeout.
    @discardableResult
    public func run(_ source: String, args: [String] = [], language: String = "AppleScript",
                    timeout: TimeInterval? = nil) throws -> String {
        let o = try runRaw(source, args: args, language: language, timeout: timeout)
        guard o.status == 0 else {
            throw VectorError.other("script failed (\(o.status)): \(o.stderr.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
        return o.stdout.trimmingCharacters(in: .newlines)
    }

    public func runRaw(_ source: String, args: [String] = [], language: String = "AppleScript",
                       timeout: TimeInterval? = nil) throws -> Output {
        if let stub { return Output(stdout: try stub(source, args), stderr: "", status: 0, seconds: 0) }
        return try Self.runProcess("/usr/bin/osascript", ["-l", language, "-"] + args, stdin: source,
                                   timeout: timeout ?? self.timeout)
    }

    /// Run any executable with a timeout; used for osascript and screencapture.
    public static func runProcess(_ path: String, _ args: [String], stdin: String? = nil,
                                  timeout: TimeInterval) throws -> Output {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        let outPipe = Pipe(), errPipe = Pipe(), inPipe = Pipe()
        p.standardOutput = outPipe; p.standardError = errPipe; p.standardInput = inPipe
        let t0 = Date()
        let done = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in done.signal() }
        // Drain pipes concurrently so large outputs cannot block the child.
        var outData = Data(), errData = Data()
        let group = DispatchGroup()
        group.enter(); DispatchQueue.global().async { outData = outPipe.fileHandleForReading.readDataToEndOfFile(); group.leave() }
        group.enter(); DispatchQueue.global().async { errData = errPipe.fileHandleForReading.readDataToEndOfFile(); group.leave() }
        try p.run()
        if let s = stdin { inPipe.fileHandleForWriting.write(Data(s.utf8)) }
        try? inPipe.fileHandleForWriting.close()
        if done.wait(timeout: .now() + timeout) == .timedOut {
            p.terminate()
            _ = done.wait(timeout: .now() + 2)
            if p.isRunning { kill(p.processIdentifier, SIGKILL) }
            _ = group.wait(timeout: .now() + 2)
            throw VectorError.timeout("\(URL(fileURLWithPath: path).lastPathComponent) after \(Int(timeout)) s "
                                      + "(an Automation consent prompt may be waiting: run setupAutomation once)")
        }
        _ = group.wait(timeout: .now() + 5)
        return Output(stdout: String(decoding: outData, as: UTF8.self), stderr: String(decoding: errData, as: UTF8.self),
                      status: p.terminationStatus, seconds: Date().timeIntervalSince(t0))
    }

    /// Record/field separators used by scripts that return tables.
    public static let fieldSep = "\u{1F}", recordSep = "\u{1E}"

    /// Split `a<US>b<RS>c<US>d` into rows of fields.
    public static func table(_ s: String) -> [[String]] {
        s.components(separatedBy: recordSep).filter { !$0.isEmpty }.map { $0.components(separatedBy: fieldSep) }
    }
}

/// Measures one action and builds its result.
struct Clock {
    let start = Date()
    func result(_ a: Action, ok: Bool, _ message: String, spoken: String? = nil, artifact: String? = nil) -> ActionResult {
        ActionResult(action: a, ok: ok, message: message, spoken: spoken ?? (ok ? nil : message), artifactPath: artifact,
                     startedAt: start, finishedAt: Date())
    }
}

/// Text normalisation and name matching shared by calendar, music and mail.
/// Only an exact name (case-, diacritic- and punctuation-insensitive) or a whole-word match counts;
/// a raw substring never does ("workout" does not match "Work"). Several different names at the
/// best level, or none at all, is a failure that names the candidates.
public enum NameMatch {
    public static func normalize(_ s: String) -> String {
        let folded = s.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            .replacingOccurrences(of: "’", with: "").replacingOccurrences(of: "'", with: "")
        let kept = folded.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) ? Character($0) : " " }
        return String(kept).split(separator: " ").joined(separator: " ")
    }

    /// Words that carry no name: dropped before the whole-word comparison.
    static let filler: Set<String> = ["the", "a", "an", "my", "our", "your", "playlist", "event", "meeting", "with", "and",
                                      "of", "for", "to", "on", "in", "at", "called", "named"]

    static func words(_ s: String) -> [String] { normalize(s).split(separator: " ").map(String.init) }
    static func content(_ s: String) -> [String] {
        let w = words(s), c = w.filter { !filler.contains($0) }
        return c.isEmpty ? w : c
    }
    /// Whole words, allowing only a plural "s" ("song" / "songs").
    static func sameWord(_ a: String, _ b: String) -> Bool { a == b || a + "s" == b || b + "s" == a }
    static func allIn(_ xs: [String], _ ys: [String]) -> Bool { !xs.isEmpty && xs.allSatisfy { x in ys.contains { sameWord(x, $0) } } }

    /// 3 = exact name, 2 = every content word of the query is a whole word of the name (or both have the same
    /// content words), 1 = shares a word (only named as "closest", never acted on), 0 = none.
    public static func score(query: String, candidate: String) -> Int {
        let q = normalize(query), c = normalize(candidate)
        if q.isEmpty || c.isEmpty { return 0 }
        if q == c { return 3 }
        let qw = content(query), cw = content(candidate)
        if qw == cw || allIn(qw, words(candidate)) { return 2 }
        return qw.contains { x in cw.contains { sameWord(x, $0) } } ? 1 : 0
    }

    public enum Resolution: Equatable, Sendable {
        case match(String)
        case ambiguous([String])        // several different names match equally well
        case none(closest: [String])    // nothing matches; names that share a word, if any
    }

    public static func resolve(_ query: String, in candidates: [String]) -> Resolution {
        let scored = candidates.map { ($0, score(query: query, candidate: $0)) }
        for level in [3, 2] {
            let hits = scored.filter { $0.1 == level }.map(\.0)
            var seen = Set<String>(), distinct: [String] = []
            for h in hits where seen.insert(normalize(h)).inserted { distinct.append(h) }
            if distinct.count == 1 { return .match(distinct[0]) }
            if distinct.count > 1 { return .ambiguous(Array(distinct.prefix(6))) }
        }
        var seen = Set<String>(), close: [String] = []
        for (c, s) in scored where s == 1 && seen.insert(normalize(c)).inserted { close.append(c) }
        return .none(closest: Array(close.prefix(6)))
    }

    /// The single matching name, or nil (no match, or ambiguous).
    public static func best(_ query: String, in candidates: [String]) -> String? {
        if case .match(let m) = resolve(query, in: candidates) { return m }
        return nil
    }

    /// A short failure sentence for a non-match.
    public static func explain(_ r: Resolution, query: String, kind: String) -> String {
        switch r {
        case .match(let m): return "\(kind) \"\(m)\""
        case .ambiguous(let c):
            return "Several \(kind)s match \"\(query)\": \(c.map { "\"\($0)\"" }.joined(separator: ", ")). Say the full name."
        case .none(let c):
            return "No \(kind) matches \"\(query)\"" + (c.isEmpty ? "." : "; closest: \(c.map { "\"\($0)\"" }.joined(separator: ", ")).")
        }
    }
}
