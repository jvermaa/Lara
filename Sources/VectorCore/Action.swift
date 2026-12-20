import Foundation

/// Loose JSON value for action arguments.
public enum JSONValue: Codable, Equatable, Sendable {
    case string(String), int(Int), double(Double), bool(Bool), null

    public init(from d: Decoder) throws {
        let c = try d.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let b = try? c.decode(Bool.self) { self = .bool(b) }
        else if let i = try? c.decode(Int.self) { self = .int(i) }
        else if let x = try? c.decode(Double.self) { self = .double(x) }
        else { self = .string(try c.decode(String.self)) }
    }
    public func encode(to e: Encoder) throws {
        var c = e.singleValueContainer()
        switch self {
        case .string(let s): try c.encode(s)
        case .int(let i): try c.encode(i)
        case .double(let x): try c.encode(x)
        case .bool(let b): try c.encode(b)
        case .null: try c.encodeNil()
        }
    }
    public var stringValue: String? {
        switch self {
        case .string(let s): return s
        case .int(let i): return String(i)
        case .double(let x): return String(x)
        default: return nil
        }
    }
    public var intValue: Int? {
        switch self {
        case .int(let i): return i
        case .double(let x): return Int(x)
        case .string(let s): return Int(s)
        default: return nil
        }
    }
    public var doubleValue: Double? {
        switch self {
        case .int(let i): return Double(i)
        case .double(let x): return x
        case .string(let s): return Double(s)
        default: return nil
        }
    }
}

public enum ScrollDirection: String, Codable, Sendable, CaseIterable { case up, down, left, right }

/// Everything the model can ask for. On the wire: `{"name": "...", "arguments": {...}}`.
public enum Action: Equatable, Sendable {
    // Generic UI
    case openApp(name: String)
    case quitApp(name: String)                        // ask a running app to quit, checked
    case press(ref: Int)
    case setValue(ref: Int, value: String)
    case typeText(text: String)
    case keyCombo(keys: String)                       // "cmd+s", "escape", "cmd+shift+4"
    case scroll(direction: ScrollDirection, amount: Int, ref: Int?)
    case circle(ref: Int)                             // point at a control without pressing it
    // Control flow
    case noMatch(reason: String)                      // nothing on screen carries out the command
    case done(summary: String)                        // multi-step task finished
    case say(text: String)                            // answer the user aloud, no screen action
    // Calendar
    case calendarShowDay(date: String)                // ISO date or "today"/"tomorrow"/weekday
    case calendarReadEvent(title: String, date: String?)
    case calendarMoveEvent(title: String, date: String?, to: String)   // `to`: ISO date-time or spoken time
    /// New event (wire "calendar_add_event"). See `EventFields`.
    case calendarAddEvent(EventFields)
    /// Change an event found by `title` (and `date`, the day it is on now): every non-nil field of `changes` is set
    /// (`changes.title` renames it). Wire "calendar_edit_event" {title, date?, new_title?, start?, end?, all_day?,
    /// location?, notes?}.
    case calendarEditEvent(title: String, date: String?, changes: EventFields)
    /// Delete an event. Strict mode: only one Vector created this session; no title = the last one it created.
    case calendarDeleteEvent(title: String?, date: String?)
    // Music
    case musicPlayPlaylist(name: String)              // wire "music_play" {"query"}: a song, artist, album or playlist
    // Web
    case openURL(url: String, browser: String?)       // navigate Safari / Google Chrome to an http(s) URL
    // Mail
    case mailOpen(query: String)                      // sender or subject words
    case mailReply(body: String)
    case mailCompose(to: String, subject: String, body: String)   // wire "mail_compose"; to: contact name or address
    case mailAddText(text: String)                                // wire "mail_add_text": append to the draft being written
    case mailAttach(path: String)
    case mailSaveDraft
    case mailSend                                     // always behind confirmation
    // Files and folders (FileManager, not Finder clicks). `op` is one of `fileNames`; arguments as on the wire:
    // path, to, content, mode ("append"|"overwrite"), app, query, kind, modified. Paths may be spoken places
    // ("Desktop/notes", "Documents", "this folder", "the selected file").
    case file(op: String, arguments: [String: JSONValue])
    // Menu bar of the front app, by path: "File > Export…"
    case menu(path: String)
    // Capture
    case screenshot(path: String?)
    case screenRecord(seconds: Int, path: String?)
    // Web pages in Safari / Google Chrome (VectorBrowser). `op` is one of `webNames`; arguments as on the wire:
    // text, field, submit, value, direction, area, query, op (web_tab: new|switch|close|list), title, url.
    case web(op: String, arguments: [String: JSONValue])

    /// Wire names of the web page actions (all carried by `.web(op:arguments:)`).
    public static let webNames = ["web_click", "web_type", "web_select", "web_scroll", "web_find", "web_read",
                                  "web_back", "web_forward", "web_reload", "web_tab"]

    /// Wire names, in the order they appear in the tool schema.
    public static let allNames = ["open_app", "quit_app", "press", "set_value", "type_text", "key_combo", "scroll", "circle",
                                  "no_match", "done", "say", "calendar_show_day", "calendar_read_event",
                                  "calendar_move_event", "calendar_add_event", "calendar_edit_event", "calendar_delete_event",
                                  "music_play", "open_url", "mail_open", "mail_compose", "mail_reply", "mail_add_text",
                                  "mail_attach", "mail_save_draft", "mail_send", "menu"] + fileNames + ["screenshot", "screen_record"] + webNames

    /// Wire names of the file actions (all carried by `.file(op:arguments:)`).
    public static let fileNames = ["create_folder", "create_file", "read_file", "write_file", "rename_file", "move_file",
                                   "copy_file", "trash_file", "reveal_file", "open_file", "list_folder", "find_files", "replace_text"]

    /// Actions whose executor checks the outcome itself (the app is up, the page loaded, the song plays, the file is
    /// there). The model may mark one "final": then the command ends on its Result with no further model call.
    /// web_click / web_type count only when their Result says the page moved on ("now on").
    public static let selfChecking: Set<String> = Set(["open_app", "quit_app", "open_url", "music_play", "calendar_show_day",
        "calendar_read_event", "calendar_move_event", "calendar_add_event", "calendar_edit_event", "calendar_delete_event",
        "mail_compose", "mail_save_draft", "web_click", "web_type"] + fileNames)

    public var name: String {
        switch self {
        case .openApp: return "open_app"
        case .quitApp: return "quit_app"
        case .press: return "press"
        case .setValue: return "set_value"
        case .typeText: return "type_text"
        case .keyCombo: return "key_combo"
        case .scroll: return "scroll"
        case .circle: return "circle"
        case .noMatch: return "no_match"
        case .done: return "done"
        case .say: return "say"
        case .calendarShowDay: return "calendar_show_day"
        case .calendarReadEvent: return "calendar_read_event"
        case .calendarMoveEvent: return "calendar_move_event"
        case .calendarAddEvent: return "calendar_add_event"
        case .calendarEditEvent: return "calendar_edit_event"
        case .calendarDeleteEvent: return "calendar_delete_event"
        case .musicPlayPlaylist: return "music_play"
        case .openURL: return "open_url"
        case .mailOpen: return "mail_open"
        case .mailReply: return "mail_reply"
        case .mailCompose: return "mail_compose"
        case .mailAddText: return "mail_add_text"
        case .mailAttach: return "mail_attach"
        case .mailSaveDraft: return "mail_save_draft"
        case .mailSend: return "mail_send"
        case .file(let op, _): return op
        case .menu: return "menu"
        case .screenshot: return "screenshot"
        case .screenRecord: return "screen_record"
        case .web(let op, _): return op
        }
    }

    public var arguments: [String: JSONValue] {
        func opt(_ k: String, _ v: String?) -> [String: JSONValue] { v.map { [k: .string($0)] } ?? [:] }
        switch self {
        case .openApp(let n), .quitApp(let n): return ["name": .string(n)]
        case .press(let r): return ["ref": .int(r)]
        case .setValue(let r, let v): return ["ref": .int(r), "value": .string(v)]
        case .typeText(let t): return ["text": .string(t)]
        case .keyCombo(let k): return ["keys": .string(k)]
        case .scroll(let d, let a, let r):
            var o: [String: JSONValue] = ["direction": .string(d.rawValue), "amount": .int(a)]
            if let r { o["ref"] = .int(r) }
            return o
        case .circle(let r): return ["ref": .int(r)]
        case .noMatch(let r): return ["reason": .string(r)]
        case .done(let s): return ["summary": .string(s)]
        case .say(let t): return ["text": .string(t)]
        case .calendarShowDay(let d): return ["date": .string(d)]
        case .calendarReadEvent(let t, let d): return ["title": .string(t)].merging(opt("date", d)) { a, _ in a }
        case .calendarMoveEvent(let t, let d, let to):
            return ["title": .string(t), "to": .string(to)].merging(opt("date", d)) { a, _ in a }
        case .calendarAddEvent(let f): return f.wire(titleKey: "title")
        case .calendarEditEvent(let t, let d, let f):
            return f.wire(titleKey: "new_title").merging(["title": .string(t)]) { _, b in b }.merging(opt("date", d)) { a, _ in a }
        case .calendarDeleteEvent(let t, let d): return opt("title", t).merging(opt("date", d)) { a, _ in a }
        case .musicPlayPlaylist(let n): return ["query": .string(n)]
        case .openURL(let u, let b): return ["url": .string(u)].merging(opt("browser", b)) { a, _ in a }
        case .mailOpen(let q): return ["query": .string(q)]
        case .mailReply(let b): return ["body": .string(b)]
        case .mailCompose(let t, let s, let b): return ["to": .string(t), "subject": .string(s), "body": .string(b)]
        case .mailAddText(let t): return ["text": .string(t)]
        case .mailAttach(let p): return ["path": .string(p)]
        case .mailSaveDraft, .mailSend: return [:]
        case .file(_, let a): return a
        case .menu(let p): return ["path": .string(p)]
        case .screenshot(let p): return opt("path", p)
        case .screenRecord(let s, let p): return ["seconds": .int(s)].merging(opt("path", p)) { a, _ in a }
        case .web(_, let a): return a
        }
    }

    public init(name: String, arguments a: [String: JSONValue]) throws {
        func str(_ k: String) throws -> String {
            guard let v = a[k]?.stringValue else { throw VectorError.badAction("\(name): missing \"\(k)\"") }
            return v
        }
        func int(_ k: String) throws -> Int {
            guard let v = a[k]?.intValue else { throw VectorError.badAction("\(name): missing \"\(k)\"") }
            return v
        }
        func optStr(_ k: String) -> String? {
            guard let s = a[k]?.stringValue, !s.isEmpty else { return nil }
            return s
        }
        switch name {
        case "open_app": self = .openApp(name: try str("name"))
        case "quit_app": self = .quitApp(name: try str("name"))
        case "press": self = .press(ref: try int("ref"))
        case "set_value": self = .setValue(ref: try int("ref"), value: try str("value"))
        case "type_text": self = .typeText(text: try str("text"))
        case "key_combo": self = .keyCombo(keys: try str("keys"))
        case "scroll":
            self = .scroll(direction: ScrollDirection(rawValue: optStr("direction") ?? "down") ?? .down,
                           amount: a["amount"]?.intValue ?? 3, ref: a["ref"]?.intValue)
        case "circle": self = .circle(ref: try int("ref"))
        case "no_match": self = .noMatch(reason: optStr("reason") ?? "")
        case "done": self = .done(summary: optStr("summary") ?? "")
        case "say": self = .say(text: try str("text"))
        case "calendar_show_day": self = .calendarShowDay(date: optStr("date") ?? "today")
        case "calendar_read_event": self = .calendarReadEvent(title: a["title"]?.stringValue ?? "", date: optStr("date"))
        case "calendar_move_event":
            self = .calendarMoveEvent(title: try str("title"), date: optStr("date"), to: try str("to"))
        case "calendar_add_event":
            var f = EventFields(wire: a, titleKey: "title")
            f.title = try str("title"); f.start = try str("start")
            self = .calendarAddEvent(f)
        case "calendar_edit_event":
            self = .calendarEditEvent(title: try str("title"), date: optStr("date"), changes: EventFields(wire: a, titleKey: "new_title"))
        case "calendar_delete_event": self = .calendarDeleteEvent(title: optStr("title"), date: optStr("date"))
        case "music_play": self = .musicPlayPlaylist(name: try optStr("query") ?? str("name"))
        case "music_play_playlist": self = .musicPlayPlaylist(name: try optStr("name") ?? str("query"))
        case "open_url": self = .openURL(url: try str("url"), browser: optStr("browser"))
        case "mail_open": self = .mailOpen(query: optStr("query") ?? "")
        case "mail_reply": self = .mailReply(body: try str("body"))
        case "mail_compose": self = .mailCompose(to: try str("to"), subject: optStr("subject") ?? "", body: optStr("body") ?? "")
        case "mail_add_text": self = .mailAddText(text: try str("text"))
        case "mail_attach": self = .mailAttach(path: try str("path"))
        case "mail_save_draft": self = .mailSaveDraft
        case "mail_send": self = .mailSend
        case "menu": self = .menu(path: try str("path"))
        case let n where Action.fileNames.contains(n): self = .file(op: n, arguments: a)
        case "screenshot": self = .screenshot(path: optStr("path"))
        case "screen_record": self = .screenRecord(seconds: a["seconds"]?.intValue ?? 5, path: optStr("path"))
        case let n where Action.webNames.contains(n): self = .web(op: n, arguments: a)
        default: throw VectorError.badAction("unknown action \"\(name)\"")
        }
    }

    /// Needs the user's yes before it runs (send, delete, submit). Label-based checks live in SafetyGate.
    public var alwaysNeedsConfirmation: Bool {
        if case .mailSend = self { return true }
        return false
    }

    /// Ends an act/check/continue loop.
    public var isTerminal: Bool {
        switch self {
        case .done, .noMatch, .say: return true
        default: return false
        }
    }

    /// Parse the model's reply text.
    public static func parse(json text: String) throws -> Action {
        guard let data = text.data(using: .utf8) else { throw VectorError.badAction("not UTF-8") }
        return try JSONDecoder().decode(Action.self, from: data)
    }

    public var jsonString: String {
        let enc = JSONEncoder(); enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? enc.encode(self)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
    }
}

extension Action: Codable {
    private enum Keys: String, CodingKey { case name, arguments }
    public init(from d: Decoder) throws {
        let c = try d.container(keyedBy: Keys.self)
        let name = try c.decode(String.self, forKey: .name)
        let args = try c.decodeIfPresent([String: JSONValue].self, forKey: .arguments) ?? [:]
        try self.init(name: name, arguments: args)
    }
    public func encode(to e: Encoder) throws {
        var c = e.container(keyedBy: Keys.self)
        try c.encode(name, forKey: .name)
        try c.encode(arguments, forKey: .arguments)
    }
}

/// What an action did.
public struct ActionResult: Codable, Equatable, Sendable {
    public var action: Action
    public var ok: Bool
    public var message: String       // plain description of what was done, or why not
    public var spoken: String?       // text to say to the user, if any
    public var artifactPath: String? // file produced (screenshot, recording, draft id)
    public var needsConfirmation: Bool   // blocked until the user confirms
    public var startedAt: Date
    public var finishedAt: Date

    public init(action: Action, ok: Bool, message: String, spoken: String? = nil, artifactPath: String? = nil,
                needsConfirmation: Bool = false, startedAt: Date = Date(), finishedAt: Date = Date()) {
        self.action = action; self.ok = ok; self.message = message; self.spoken = spoken
        self.artifactPath = artifactPath; self.needsConfirmation = needsConfirmation
        self.startedAt = startedAt; self.finishedAt = finishedAt
    }
}

/// Carries out actions. The UI executor and each app-action handler implement this.
public protocol ActionExecutor: AnyObject {
    /// True if this executor handles the action (lets several executors be chained).
    func canExecute(_ action: Action) -> Bool
    /// Do it and say what was done. `screen` resolves refs to targets.
    func execute(_ action: Action, screen: ScreenSnapshot?) async -> ActionResult
}

/// The fields of a calendar event as the model gives them (all strings as said or ISO; nil = not given).
/// Adding: `title` and `start` are required; `start` is an ISO date-time like 2026-12-22T17:00, an ISO date alone
/// (= all day), or spoken ("tuesday 5 pm"); `end` likewise, default 1 hour after `start`; `allDay` forces all day;
/// `calendar` names the calendar (default: the owner's default calendar; safe mode always "Assistant Test");
/// `invitees` comma-separated names or emails (inviting emails them: owner mode only).
public struct EventFields: Equatable, Sendable {
    public var title: String?
    public var start: String?
    public var end: String?
    public var allDay: Bool?
    public var location: String?
    public var notes: String?
    public var calendar: String?
    public var invitees: String?

    public init(title: String? = nil, start: String? = nil, end: String? = nil, allDay: Bool? = nil, location: String? = nil,
                notes: String? = nil, calendar: String? = nil, invitees: String? = nil) {
        self.title = title; self.start = start; self.end = end; self.allDay = allDay
        self.location = location; self.notes = notes; self.calendar = calendar; self.invitees = invitees
    }

    /// True when nothing is set.
    public var isEmpty: Bool { self == EventFields() }

    init(wire a: [String: JSONValue], titleKey: String) {
        func s(_ k: String) -> String? {
            guard let v = a[k]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty else { return nil }
            return v
        }
        var allDay: Bool?
        switch a["all_day"] {
        case .bool(let b)?: allDay = b
        case .string(let t)?: allDay = ["true", "yes", "1"].contains(t.lowercased()) ? true : (["false", "no", "0"].contains(t.lowercased()) ? false : nil)
        case .int(let i)?: allDay = i != 0
        default: allDay = nil
        }
        self.init(title: s(titleKey), start: s("start"), end: s("end") ?? s("duration"), allDay: allDay, location: s("location"),
                  notes: s("notes"), calendar: s("calendar"), invitees: s("invitees"))
    }

    func wire(titleKey: String) -> [String: JSONValue] {
        var o: [String: JSONValue] = [:]
        for (k, v) in [(titleKey, title), ("start", start), ("end", end), ("location", location), ("notes", notes),
                       ("calendar", calendar), ("invitees", invitees)] { if let v { o[k] = .string(v) } }
        if let allDay { o["all_day"] = .bool(allDay) }
        return o
    }
}

/// Lets the loop run an action the user has already confirmed: executors that check the gate
/// skip a `.confirm` verdict for exactly this action.
public enum ActionApproval {
    @TaskLocal public static var approved: Action?

    public static func isApproved(_ a: Action) -> Bool { approved == a }
}
