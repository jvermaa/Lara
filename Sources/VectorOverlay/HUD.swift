import Foundation
import VectorCore

/// Pipeline stage shown in the HUD. Open set: any string works, the common ones are predefined.
public struct HUDStage: RawRepresentable, Hashable, Sendable, ExpressibleByStringLiteral {
    public var rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public init(stringLiteral v: String) { self.rawValue = v }

    public static let idle: HUDStage = "idle"
    public static let listening: HUDStage = "listening"
    public static let transcribing: HUDStage = "transcribing"
    public static let thinking: HUDStage = "thinking"
    public static let acting: HUDStage = "acting"
    public static let checking: HUDStage = "checking"
    public static let confirming: HUDStage = "waiting for yes"
    public static let speaking: HUDStage = "speaking"
    public static let done: HUDStage = "done"
    public static let failed: HUDStage = "failed"
    public static let paused: HUDStage = "paused"

    /// Stages after which the timer stops counting.
    public var isFinal: Bool { self == .done || self == .failed || self == .idle }
}

/// Everything the HUD shows. Value type; `HUDFormat` turns it into text.
public struct HUDState: Equatable, Sendable {
    public var stage: HUDStage
    /// The timer counts from here (speech end, or command submitted for typed commands).
    public var speechEnd: Date?
    /// When set, the timer is frozen at this moment (command finished).
    public var stoppedAt: Date?
    public var transcript: String?
    public var lastAction: String?
    public var note: String?
    /// The answer, in plain words, shown large under the lines once the command is over (the calendar's events,
    /// or why something could not be done).
    public var reply: String?

    public init(stage: HUDStage = .idle, speechEnd: Date? = nil, stoppedAt: Date? = nil,
                transcript: String? = nil, lastAction: String? = nil, note: String? = nil, reply: String? = nil) {
        self.stage = stage; self.speechEnd = speechEnd; self.stoppedAt = stoppedAt
        self.transcript = transcript; self.lastAction = lastAction; self.note = note; self.reply = reply
    }

    /// Still working on a command (heard, not finished): the HUD says so in the reply area.
    public var isWorking: Bool {
        reply == nil && [HUDStage.transcribing, .thinking, .acting, .checking].contains(stage)
    }

    /// Seconds since speech end, frozen once stopped; nil when no command is timed.
    public func elapsed(now: Date = Date()) -> Double? {
        guard let s = speechEnd else { return nil }
        return max(0, (stoppedAt ?? now).timeIntervalSince(s))
    }

    public var isTiming: Bool { speechEnd != nil && stoppedAt == nil }

    /// Fill in what a command timeline already knows: timer start, transcript, last action, final stage.
    public mutating func apply(_ t: CommandTimeline) {
        if let s = t.speechEnd { speechEnd = s }
        if !t.command.isEmpty { transcript = t.command }
        if let a = t.actions.last { lastAction = HUDFormat.actionSummary(json: a) }
        if let ok = t.ok {
            stage = ok ? .done : .failed
            stoppedAt = stoppedAt ?? t.changeSeen ?? t.actionSent ?? Date()
        } else if t.actionSent != nil { stage = .checking }
        else if t.firstToken != nil { stage = .acting }
        else if t.transcriptReady != nil { stage = .thinking }
        else if t.speechEnd != nil { stage = .transcribing }
        if let n = t.note, !n.isEmpty { note = n }
    }
}

/// Text for the HUD. Pure, so it is unit-tested.
public enum HUDFormat {
    /// "0.42 s", "4.8 s", "12 s", "1:05".
    public static func elapsed(_ seconds: Double) -> String {
        let s = max(0, seconds)
        if s < 10 { return String(format: "%.2f s", floor(s * 100) / 100) }
        if s < 60 { return String(format: "%.1f s", floor(s * 10) / 10) }
        let whole = Int(s)
        return String(format: "%d:%02d", whole / 60, whole % 60)
    }

    /// Single line, collapsed whitespace, cut with an ellipsis at `max` characters.
    public static func truncate(_ text: String, max: Int) -> String {
        let one = text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        guard one.count > max, max > 1 else { return one }
        return String(one.prefix(max - 1)) + "…"
    }

    /// `{"name":"press","arguments":{"ref":7}}` -> `press ref=7`. Falls back to the raw text.
    public static func actionSummary(json: String) -> String {
        guard let a = try? Action.parse(json: json) else { return truncate(json, max: 60) }
        return actionSummary(a)
    }

    public static func actionSummary(_ a: Action) -> String {
        let args = a.arguments.sorted { $0.key < $1.key }.map { k, v -> String in
            switch v {
            case .string(let s): return "\(k)=\"\(truncate(s, max: 28))\""
            case .int(let i): return "\(k)=\(i)"
            case .double(let x): return "\(k)=\(x)"
            case .bool(let b): return "\(k)=\(b)"
            case .null: return "\(k)=null"
            }
        }
        return ([a.name] + args).joined(separator: " ")
    }

    /// Text for the reply area: the reply, or "working…" while a command runs; nil when there is nothing to show.
    public static func replyText(_ s: HUDState, maxChars: Int = 600) -> String? {
        if let r = s.reply?.trimmingCharacters(in: .whitespacesAndNewlines), !r.isEmpty {
            return r.count > maxChars ? String(r.prefix(maxChars - 1)) + "…" : r
        }
        return s.isWorking ? "working…" : nil
    }

    /// How long a finished HUD stays up: at least `minimum`, plus reading time (about 2.5 words a second).
    public static func linger(reply: String?, minimum: TimeInterval) -> TimeInterval {
        guard let r = reply, !r.isEmpty else { return minimum }
        let words = Double(r.split(whereSeparator: { $0.isWhitespace }).count)
        return min(45, max(minimum, 3 + words / 2.5))
    }

    /// The HUD's lines, top to bottom: stage + timer, transcript, last action, note.
    public static func lines(_ s: HUDState, now: Date = Date(), width: Int = 44) -> [String] {
        var head = "Lara · \(s.stage.rawValue)"
        if let e = s.elapsed(now: now) { head += " · \(elapsed(e))" }
        var out = [head]
        if let t = s.transcript, !t.isEmpty { out.append(truncate("“\(t)”", max: width)) }
        if let a = s.lastAction, !a.isEmpty { out.append(truncate("→ \(a)", max: width)) }
        if let n = s.note, !n.isEmpty { out.append(truncate(n, max: width)) }
        return out
    }
}
