import Foundation

/// The five timestamps every command logs, plus what happened.
public struct CommandTimeline: Codable, Equatable, Sendable {
    public var id: String
    public var command: String
    public var source: String            // "typed", "audio", "voice"
    public var app: String?
    public var speechEnd: Date?          // typed commands: when the command was submitted
    public var transcriptReady: Date?
    public var firstToken: Date?
    public var actionSent: Date?
    public var changeSeen: Date?
    public var actions: [String]         // JSON of each action sent
    public var ok: Bool?
    public var note: String?
    public var modelTimings: [StageTimings]

    public init(id: String = UUID().uuidString, command: String, source: String = "typed", app: String? = nil) {
        self.id = id; self.command = command; self.source = source; self.app = app
        self.actions = []; self.modelTimings = []
    }

    private func gap(_ a: Date?, _ b: Date?) -> Double? {
        guard let a, let b else { return nil }
        return b.timeIntervalSince(a)
    }
    /// Speech end (or command submitted) to first action sent: the headline number.
    public var commandToActionSeconds: Double? { gap(speechEnd, actionSent) }
    public var transcribeSeconds: Double? { gap(speechEnd, transcriptReady) }
    public var firstTokenSeconds: Double? { gap(transcriptReady ?? speechEnd, firstToken) }
    public var actionToChangeSeconds: Double? { gap(actionSent, changeSeen) }
}

/// Result of running one command end to end.
public struct CommandOutcome: Codable, Sendable {
    public var timeline: CommandTimeline
    public var results: [ActionResult]
    public var completed: Bool           // reached done / single action verified
    public var steps: Int
    public var spoken: String?
    public init(timeline: CommandTimeline, results: [ActionResult], completed: Bool, steps: Int, spoken: String? = nil) {
        self.timeline = timeline; self.results = results; self.completed = completed
        self.steps = steps; self.spoken = spoken
    }
}

/// Appends one JSON line per command to app/logs/commands.jsonl.
public final class TimelineLogger: @unchecked Sendable {
    public let url: URL
    private let lock = NSLock()
    private let encoder: JSONEncoder = {
        let e = JSONEncoder(); e.dateEncodingStrategy = .custom { d, enc in
            var c = enc.singleValueContainer(); try c.encode(d.timeIntervalSince1970)
        }
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return e
    }()

    public init(url: URL) { self.url = url }
    public convenience init(config: VectorConfig = .fromEnvironment(), name: String = "commands.jsonl") {
        self.init(url: config.logsDirectory.appendingPathComponent(name))
    }

    public func log(_ t: CommandTimeline) {
        guard var data = try? encoder.encode(t) else { return }
        data.append(0x0A)
        lock.lock(); defer { lock.unlock() }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let h = try? FileHandle(forWritingTo: url) {
            defer { try? h.close() }
            _ = try? h.seekToEnd(); try? h.write(contentsOf: data)
        } else {
            try? data.write(to: url)
        }
    }
}
