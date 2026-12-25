import ApplicationServices
import CoreGraphics
import EventKit
import Foundation
import XCTest
import VectorCore
import VectorModel
import VectorSafety
import VectorActions
import VectorApps
import VectorBrowser
import VectorKit

// The one test kit: the real Assistant, safety gate, executors, model session, grammar and parser. Only the outside
// edges are fake: the model server (on loopback), the Mac (screen, input, accessibility, apps), the home folder,
// Calendar's store, and the script runners of Mail, Music and the browser.

/// The JSON the model would return. `args` is written in the order the grammar asks for.
func act(_ name: String, _ args: String = "", final: Bool = false) -> String {
    #"{"name":"\#(name)","arguments":{\#(args)}\#(final ? #","final":true"# : "")}"#
}
func press(_ ref: Int) -> String { act("press", #""ref":\#(ref)"#) }
func typeText(_ text: String) -> String { act("type_text", #""text":"\#(text)""#) }
func done(_ summary: String = "") -> String { act("done", #""summary":"\#(summary)""#) }
func say(_ text: String) -> String { act("say", #""text":"\#(text)""#) }

/// The ref of the control with this label in what the model was shown (the latest mention), nil if never shown.
func ref(_ label: String, in prompt: String) -> Int? {
    let pattern = #"\[(\d+)\] \w+ ""# + NSRegularExpression.escapedPattern(for: label) + "\""
    guard let re = try? NSRegularExpression(pattern: pattern),
          let m = re.matches(in: prompt, range: NSRange(prompt.startIndex..., in: prompt)).last,
          let r = Range(m.range(at: 1), in: prompt) else { return nil }
    return Int(prompt[r])
}

// MARK: - Model server

/// A llama-server stand-in on loopback. Replies are queued by the test, or chosen from the prompt by `brain`.
/// A reply the grammar would not let a real model write is recorded as a violation.
final class FakeModel: @unchecked Sendable {
    private let lock = NSLock()
    private var queued: [String] = []
    var brain: ((String) -> String)?
    /// Runs while the model is "thinking", before it answers.
    var whileThinking: (() -> Void)?
    /// Replies are sent as they are, without the grammar check (a broken model).
    var unchecked = false
    var thinkingSeconds = 0.0
    private(set) var violations: [String] = []
    private(set) var prompts: [String] = []
    private let listener: Int32
    let port: Int

    init() {
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &addr) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, size) }
        }
        listen(listener, 16)
        _ = withUnsafeMutablePointer(to: &addr) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(listener, $0, &size) }
        }
        port = Int(UInt16(bigEndian: addr.sin_port))
        self.listener = listener
        let fd = listener
        Thread.detachNewThread { [weak self] in
            while true {
                let client = accept(fd, nil, nil)
                if client < 0 { return }
                var one: Int32 = 1
                setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
                Thread.detachNewThread { self?.serve(client) }
            }
        }
    }

    func stop() { close(listener) }
    func queue(_ replies: [String]) { lock.withLock { queued = replies } }
    var unused: [String] { lock.withLock { queued } }

    private func serve(_ fd: Int32) {
        defer { close(fd) }
        var data = Data()
        var buf = [UInt8](repeating: 0, count: 65536)
        var body: Data?
        while body == nil {
            let n = read(fd, &buf, buf.count)
            if n <= 0 { return }
            data.append(contentsOf: buf[..<n])
            guard let end = data.range(of: Data("\r\n\r\n".utf8)) else { continue }
            let head = String(decoding: data[..<end.lowerBound], as: UTF8.self).lowercased()
            let length = head.components(separatedBy: "\r\n").first { $0.hasPrefix("content-length:") }
                .flatMap { Int($0.dropFirst(15).trimmingCharacters(in: .whitespaces)) } ?? 0
            if data.count - end.upperBound >= length { body = data.subdata(in: end.upperBound..<data.count) }
        }
        let json = (body.flatMap { try? JSONSerialization.jsonObject(with: $0) }) as? [String: Any] ?? [:]
        let prompt = json["prompt"] as? String ?? ""
        let wantsReply = (json["n_predict"] as? Int ?? 0) > 0
        var content = ""
        if wantsReply {
            whileThinking?()
            if thinkingSeconds > 0 { Thread.sleep(forTimeInterval: thinkingSeconds) }
            content = choose(prompt, grammar: json["grammar"] as? String)
        }
        let tokens = prompt.utf8.count / 3
        let first: [String: Any] = ["content": content, "stop": false]
        let last: [String: Any] = ["content": "", "stop": true, "stop_type": "eos",
                                   "timings": ["cache_n": 0, "prompt_n": tokens, "predicted_n": 8]]
        var out = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n"
        for event in [first, last] {
            out += "data: " + String(decoding: (try? JSONSerialization.data(withJSONObject: event)) ?? Data(), as: UTF8.self) + "\n\n"
        }
        _ = out.withCString { write(fd, $0, strlen($0)) }
    }

    private func choose(_ prompt: String, grammar: String?) -> String {
        lock.withLock { prompts.append(prompt) }
        let reply: String
        if let next = lock.withLock({ queued.isEmpty ? nil : queued.removeFirst() }) { reply = next }
        else if let brain { reply = brain(prompt) }
        else { reply = done() }
        if !unchecked, let grammar, (try? GBNFMatcher(grammar))?.matches(reply) != true {
            lock.withLock { violations.append(reply) }
        }
        return reply
    }
}

// MARK: - The Mac

struct El {
    var role: String
    var label: String
    var value: String?
    var secure = false
    var focused = false
    /// The ref the model sees. 0 = its place in the list.
    var ref = 0
    init(_ role: String, _ label: String, value: String? = nil, secure: Bool = false, focused: Bool = false, ref: Int = 0) {
        self.role = role; self.label = label; self.value = value; self.secure = secure; self.focused = focused; self.ref = ref
    }
}

/// Screen, mouse, keyboard, accessibility and app launcher in one object that changes when acted on.
final class FakeMac: InputPoster, AXDriver, AppLauncher, RefResolver, @unchecked Sendable {
    private let lock = NSRecursiveLock()
    let watcher = MockWatcher()
    private(set) var app = ""
    private(set) var window = ""
    private(set) var elements: [El] = []
    private var pids: [String: pid_t] = [:]
    var frontmostPID: pid_t? = 100
    /// Everything that reached the Mac, in order.
    private(set) var events: [String] = []
    /// What happens when a control with this label is pressed or clicked.
    var onPress: [String: () -> Void] = [:]
    var onKey: ((String) -> Void)?
    var installed: Set<String> = ["Safari", "Google Chrome", "TextEdit", "Notes", "Finder", "Terminal", "Music", "Slack"]
    var running: Set<String> = []
    var keepsOpen: Set<String> = []          // apps that ask about unsaved changes instead of quitting
    var typingShows = true
    var accessibilityPressWorks = true
    /// What is really under the pointer, when it is not the control that was aimed at (the layout moved).
    var underPointer: HitInfo?
    var documentPath: String?
    /// Safari's habit: a value written through accessibility goes into whichever field has focus.
    var writesFollowFocus = false
    var focusStuck = false
    var clipboard = ""
    /// Runs once, just as Lara looks at the focused field before typing into it.
    var onReadFocused: (() -> Void)?
    private var selectAll = false

    private static let bundles = ["Safari": "com.apple.Safari", "Google Chrome": "com.google.Chrome", "TextEdit": "com.apple.TextEdit",
                                  "Mail": "com.apple.mail", "Messages": "com.apple.MobileSMS", "Finder": "com.apple.finder",
                                  "Notes": "com.apple.Notes", "Terminal": "com.apple.Terminal",
                                  "System Settings": "com.apple.systempreferences", "Slack": "com.tinyspeck.slackmacgap"]

    private func pid(for app: String) -> pid_t {
        if let p = pids[app] { return p }
        let p = pid_t(100 + pids.count); pids[app] = p; return p
    }

    var snapshot: ScreenSnapshot {
        lock.withLock {
            ScreenSnapshot(appName: app, bundleID: Self.bundles[app], pid: pid(for: app), windowTitle: window,
                           targets: elements.map { e in
                Target(ref: e.ref, role: e.role, label: e.label, value: e.value, frame: frame(of: e), isSecure: e.secure,
                       isFocused: e.focused)
            })
        }
    }

    /// Put a window in front.
    func show(_ app: String, _ elements: [El]) { show(app, "Window", elements) }
    func show(_ app: String, _ window: String, _ elements: [El]) {
        lock.withLock {
            self.app = app; self.window = window
            self.elements = elements.enumerated().map { i, e in var e = e; if e.ref == 0 { e.ref = i + 1 }; return e }
            frontmostPID = pid(for: app)
            running.insert(app)
        }
        watcher.simulate(snapshot)
    }

    private func changed() { watcher.simulate(snapshot) }

    func value(of label: String) -> String? { lock.withLock { elements.first { $0.label == label }?.value } }

    private func record(_ s: String) { lock.withLock { events.append(s) } }

    private func frame(of e: El) -> CGRect { CGRect(x: 100, y: 40 * e.ref, width: 200, height: 30) }

    private func element(_ ax: AXUIElement) -> Int? {
        var p: pid_t = 0
        AXUIElementGetPid(ax, &p)
        return elements.firstIndex { $0.ref == Int(p) - 500_000 }
    }
    private func axElement(_ e: El) -> AXUIElement { AXUIElementCreateApplication(pid_t(500_000 + e.ref)) }

    private func activated(_ i: Int, how: String) {
        let e = elements[i]
        record("\(how) \(e.label)")
        if e.role == "CheckBox" { elements[i].value = e.value == "1" ? "0" : "1" }
        if Self.isText(e.role) { setFocus(i) }
        onPress[e.label]?()
        changed()
    }
    private static func isText(_ role: String) -> Bool { role.contains("Text") || role.contains("Field") }
    private func setFocus(_ i: Int) { if focusStuck { return }; for j in elements.indices { elements[j].focused = j == i } }
    private var focusedIndex: Int? { elements.firstIndex { $0.focused } }

    // RefResolver
    func resolve(ref: Int) -> (element: AXUIElement?, frame: CGRect)? {
        lock.withLock { elements.first { $0.ref == ref }.map { (axElement($0), frame(of: $0)) } }
    }

    // InputPoster
    func click(at p: CGPoint) -> Bool {
        lock.withLock {
            if let under = underPointer { record("click \(under.label)") }
            else if let i = elements.firstIndex(where: { frame(of: $0).contains(p) }) { activated(i, how: "click") }
            else { record("click \(Int(p.x)),\(Int(p.y))") }
        }
        return true
    }
    func doubleClick(at p: CGPoint) -> Bool { click(at: p) }
    func key(code: CGKeyCode, flags: CGEventFlags) -> Bool {
        lock.withLock {
            if code == 0, flags.contains(.maskCommand) { selectAll = true }
            let name = KeyCombo.canonical(KeyStroke(code: code, flags: flags))
            record("key " + name)
            onKey?(name)
        }
        return true
    }
    func type(_ text: String) -> Bool {
        lock.withLock {
            record("type \(text)")
            if typingShows, let i = focusedIndex {
                elements[i].value = (selectAll ? "" : elements[i].value ?? "") + text
                selectAll = false
                changed()
            }
        }
        return true
    }
    func scroll(vertical: Int32, horizontal: Int32, at point: CGPoint?) -> Bool {
        record("scroll \(vertical > 0 ? "up" : "down")"); return true
    }

    // AXDriver
    func press(_ e: AXUIElement) -> Bool {
        lock.withLock {
            guard accessibilityPressWorks, let i = element(e) else { return false }
            activated(i, how: "press"); return true
        }
    }
    func select(_ e: AXUIElement) -> Bool { false }
    func isSelected(_ e: AXUIElement) -> Bool? { nil }
    func open(_ e: AXUIElement) -> Bool { false }
    func setValue(_ e: AXUIElement, _ value: String) -> Bool {
        lock.withLock {
            guard var i = element(e) else { return false }
            if writesFollowFocus, let f = focusedIndex { i = f }
            elements[i].value = value; record("set \(elements[i].label) to \(value)"); changed(); return true
        }
    }
    func value(_ e: AXUIElement) -> String? { lock.withLock { element(e).map { elements[$0].value ?? "" } } }
    func focus(_ e: AXUIElement) -> Bool {
        lock.withLock { guard let i = element(e) else { return false }; setFocus(i); return true }
    }
    func isFocused(_ e: AXUIElement) -> Bool? { lock.withLock { element(e).map { elements[$0].focused } } }
    func frame(_ e: AXUIElement) -> CGRect? { lock.withLock { element(e).map { frame(of: elements[$0]) } } }
    func role(_ e: AXUIElement) -> String? { lock.withLock { element(e).map { elements[$0].role } } }
    func label(_ e: AXUIElement) -> String? { lock.withLock { element(e).map { elements[$0].label } } }
    func hitTest(_ point: CGPoint, ancestors: Int, intended: AXUIElement?) -> [HitInfo] {
        lock.withLock {
            if let under = underPointer { return [under] }
            guard let e = elements.first(where: { frame(of: $0).contains(point) }) else { return [] }
            let meant = intended.map { CFEqual($0, axElement(e)) } ?? false
            return [HitInfo(role: e.role, label: e.label, pid: frontmostPID ?? 0, frame: frame(of: e), isIntended: meant)]
        }
    }
    func windowTitle(pid: pid_t) -> String? { window }
    func ancestorRoles(_ e: AXUIElement, depth: Int) -> [String] { [] }
    func ancestorLabels(_ e: AXUIElement, depth: Int) -> [String] { [] }
    func pressInner(_ e: AXUIElement, label: String) -> Bool { false }
    func scrollToVisible(_ e: AXUIElement) -> Bool { true }
    func paneHeading(pid: pid_t) -> String? { nil }
    func focusedRole(pid: pid_t) -> String? { lock.withLock { focusedIndex.map { elements[$0].role } } }
    func paste(_ text: String) -> (() -> Void)? {
        let before = clipboard
        clipboard = text
        _ = type(text)
        return { [self] in clipboard = before }
    }
    func focusedValue(pid: pid_t) -> String? {
        let hook = lock.withLock { let h = onReadFocused; onReadFocused = nil; return h }
        hook?()
        return lock.withLock { focusedIndex.flatMap { Self.isText(elements[$0].role) ? elements[$0].value ?? "" : nil } }
    }

    // AppLauncher
    func open(name: String, timeout: TimeInterval) async -> (ok: Bool, message: String, pid: pid_t?) {
        guard let real = installed.first(where: { $0.lowercased() == name.lowercased() }) else {
            return (false, "no app called \"\(name)\" is installed", nil)
        }
        record("open \(real)")
        show(real, real, [])
        return (true, "opened \(real); it is frontmost", frontmostPID)
    }
    func activate(pid: pid_t, timeout: TimeInterval) async -> Bool { frontmostPID = pid; return true }
    func appInfo(pid: pid_t) -> (name: String, bundleID: String?)? {
        lock.withLock { pids.first { $0.value == pid }.map { ($0.key, Self.bundles[$0.key]) } }
    }
    func quit(name: String, timeout: TimeInterval) async -> (ok: Bool, message: String) {
        if keepsOpen.contains(name) { return (false, "asked \(name) to quit, but it is still open") }
        record("quit \(name)"); running.remove(name)
        return (true, "quit \(name)")
    }
}

// MARK: - Calendar

private var eventIDs: [ObjectIdentifier: String] = [:]
private final class SavedEvent: EKEvent {
    override var eventIdentifier: String! { eventIDs[ObjectIdentifier(self)] }
}

/// EventKit's store held in memory: no permission, nothing on disk.
final class FakeStore: EKEventStore {
    private(set) var saved: [EKEvent] = []
    private var made: [String: EKCalendar] = [:]
    private var count = 0

    func calendar(_ title: String) -> EKCalendar {
        if let c = made[title] { return c }
        let c = EKCalendar(for: .event, eventStore: self); c.title = title; made[title] = c
        return c
    }
    @discardableResult
    func add(_ title: String, in cal: String, at start: Date, minutes: Double = 60) -> EKEvent {
        let e = EKEvent(eventStore: self)
        e.calendar = calendar(cal); e.title = title; e.startDate = start; e.endDate = start.addingTimeInterval(minutes * 60)
        try? save(e, span: .thisEvent, commit: true)
        return e
    }
    var titles: [String] { saved.map(\.title) }

    override func requestFullAccessToEvents(completion: @escaping EKEventStoreRequestAccessCompletionHandler) { completion(true, nil) }
    override func calendars(for entityType: EKEntityType) -> [EKCalendar] { made.values.sorted { $0.title < $1.title } }
    override var defaultCalendarForNewEvents: EKCalendar? { calendar("Home") }
    override func predicateForEvents(withStart start: Date, end: Date, calendars: [EKCalendar]?) -> NSPredicate {
        NSPredicate(format: "startDate < %@ AND endDate > %@", end as NSDate, start as NSDate)
    }
    override func events(matching predicate: NSPredicate) -> [EKEvent] { saved.filter { predicate.evaluate(with: $0) } }
    override func save(_ event: EKEvent, span: EKSpan, commit: Bool) throws {
        if saved.contains(where: { $0 === event }) { return }
        object_setClass(event, SavedEvent.self)
        count += 1
        eventIDs[ObjectIdentifier(event)] = "event-\(count)-\(UUID().uuidString)"
        saved.append(event)
    }
    override func remove(_ event: EKEvent, span: EKSpan, commit: Bool) throws { saved.removeAll { $0 === event } }
    override func event(withIdentifier identifier: String) -> EKEvent? { saved.first { $0.eventIdentifier == identifier } }
}

// MARK: - Mail and Music scripts

/// Mail.app as its scripts see it.
final class FakeMail: @unchecked Sendable {
    struct Draft { var to: [String]; var subject: String; var body: String; var attachments: [String] = [] }
    var inbox: [(id: Int, subject: String, sender: String)] = []
    private(set) var open: [Int: Draft] = [:]
    private(set) var savedDrafts: [Draft] = []
    private(set) var sent: [Draft] = []
    private var next = 10

    func run(_ source: String, _ args: [String]) throws -> String {
        let fs = ScriptRunner.fieldSep, rs = ScriptRunner.recordSep
        func id() -> Int { Int(args[0]) ?? 0 }
        func recipients(_ d: Draft) -> String { d.to.map { $0 + rs }.joined() }
        if source.contains("messages of mb whose") {
            let words = args[0].lowercased().components(separatedBy: fs)
            return inbox.filter { m in words.contains { (m.subject + " " + m.sender).lowercased().contains($0) } }
                .map { ["1", "\($0.id)", $0.subject, $0.sender, "60"].joined(separator: fs) + rs }.joined()
        }
        if source.contains("set c to content of m") { return "See you there." }
        if source.contains("make new outgoing message") {
            next += 1; open[next] = Draft(to: [args[2]], subject: args[0], body: args[1])
            return "\(next)" + fs + args[2] + rs
        }
        if source.contains("reply m with opening window") {
            guard args.count >= 4, let m = inbox.first(where: { $0.id == Int(args[3]) }) else { return "NONE" }
            let address = String(m.sender.drop { $0 != "<" }.dropFirst().prefix { $0 != ">" })
            next += 1; open[next] = Draft(to: [address], subject: "Re: " + m.subject, body: "")
            return ["\(next)", "Re: " + m.subject, address + rs].joined(separator: fs)
        }
        if source.contains("set subject of r to") { open[id()]?.subject = args[1]; open[id()]?.body = args[2]; return "" }
        if source.contains("set content of r to c") { open[id()]?.body += "\n\n" + args[1]; return open[id()]?.body ?? "" }
        if source.contains("make new attachment") { open[id()]?.attachments.append(args[1]); return "1" }
        if source.contains("to save (outgoing message") { if let d = open[id()] { savedDrafts.append(d) }; return "" }
        if source.contains("to send (outgoing message") { if let d = open.removeValue(forKey: id()) { sent.append(d) }; return "" }
        if source.contains("saving no") { open[id()] = nil; return "" }
        if source.contains("drafts mailbox whose subject") { return "\(savedDrafts.filter { $0.subject == args[0] }.count)" }
        if source.contains("repeat with x in (bcc recipients of r)") { return open[id()].map(recipients) ?? "" }
        throw VectorError.other("unexpected Mail script")
    }
}

/// Music.app as its scripts see it.
final class FakeMusic: @unchecked Sendable {
    var songs: [String] = []
    var playlists: [String] = []
    private(set) var playing: String?

    func run(_ source: String, _ args: [String]) throws -> String {
        let fs = ScriptRunner.fieldSep
        if source.contains("search library playlist 1") {
            let words = args[0].lowercased().split(separator: " ")
            guard let hit = songs.first(where: { s in words.allSatisfy { s.lowercased().contains($0) } }) else { return "" }
            playing = hit
            return "playing" + fs + hit
        }
        if source.contains("name of every user playlist") { return playlists.joined(separator: ScriptRunner.recordSep) }
        if source.contains("play user playlist") { playing = args[0]; return "playing" + fs + "Track 1" }
        // Anything else is the Spotify web player in Chrome: here, nobody is logged in there.
        if source.contains("make new tab at end of tabs") { return "1" + fs + "1" }
        if source.contains("javascript (item 1 of argv)") {
            if args[0].contains("return 'loading'") { return "login" }
            return #"{"ready":"complete","loggedOut":true,"user":false,"lib":[],"cards":[]}"#
        }
        throw VectorError.other("unexpected Music script")
    }
}

// MARK: - Browser

/// Safari as its Apple events see it: tabs, and pages that answer the assistant's page script.
final class FakeBrowser: @unchecked Sendable {
    struct Link { var label: String; var href: String = ""; var isButton = false }
    var tabs: [(title: String, url: String)] = [("Start", "about:blank")]
    var front = 0
    var pages: [String: (title: String, lines: [String], links: [Link])] = [:]
    private(set) var clicked: [String] = []
    private var moved = false

    var url: String { tabs[front].url }
    private func go(_ url: String) { tabs[front] = (pages[url]?.title ?? url, url); moved = true }

    func run(_ handler: String, _ args: [String]) throws -> String {
        switch handler {
        case "tabinfo_": return tabs.isEmpty ? "" : tabs[front].url + "\n" + tabs[front].title
        case "tabs_": return "\(front + 1)\n" + tabs.enumerated().map { "\($0 + 1)\t\($1.title)\t\($1.url)\n" }.joined()
        case "settab_": front = (Int(args[0]) ?? 1) - 1; return "ok"
        case "closetab_": tabs.remove(at: (Int(args[0]) ?? 1) - 1); front = 0; return "ok"
        case "newtab_": tabs.append(("", "")); front = tabs.count - 1; go(args[0]); return "ok"
        case "seturl_": go(args[0]); return "ok"
        case "runjs":
            let js = args[0]
            guard let start = js.range(of: "})(", options: .backwards), let end = js.range(of: ")", options: .backwards),
                  let a = try JSONSerialization.jsonObject(with: Data(js[start.upperBound..<end.lowerBound].utf8)) as? [String: Any]
            else { return "" }
            return String(decoding: try JSONSerialization.data(withJSONObject: page(a)), as: UTF8.self)
        default: throw VectorError.other("unexpected browser handler \(handler)")
        }
    }

    private func page(_ a: [String: Any]) -> [String: Any] {
        let here = pages[url] ?? (tabs[front].title, [], [])
        switch a["op"] as? String {
        case "navstate": return ["same": !moved, "rs": "complete", "url": url, "title": tabs[front].title]
        case "mark": moved = false; return ["ok": true]
        case "resolve":
            let want = (a["text"] as? String ?? "").lowercased()
            guard let l = here.links.first(where: { $0.label.lowercased().contains(want) }) else {
                return ["ok": false, "visible": here.links.map(\.label)]
            }
            moved = false
            return ["ok": true, "id": l.label, "page": "p1", "label": l.label, "href": l.href, "tag": l.isButton ? "BUTTON" : "A",
                    "submit": l.isButton]
        case "activate":
            clicked.append(a["id"] as? String ?? "")
            if let l = here.links.first(where: { $0.label == a["id"] as? String }), !l.href.isEmpty { go(l.href) }
            return ["ok": true]
        case "read": return ["lines": here.lines, "title": here.title, "url": url, "total": here.lines.joined().count]
        default: return ["ok": false, "msg": "unsupported"]
        }
    }
}

// MARK: - The world

/// The real gate with the live event tap left off, so the owner's own typing cannot reach a test.
private final class NoTap: SafetyGate {
    let real: DefaultSafetyGate
    init(_ real: DefaultSafetyGate) { self.real = real }
    var isStopped: Bool { real.isStopped }
    var isPaused: Bool { real.isPaused }
    func check(_ action: Action, screen: ScreenSnapshot?) -> SafetyVerdict { real.check(action, screen: screen) }
    func confirm(_ prompt: String) async -> Bool { await real.confirm(prompt) }
    func startMonitoring(onStop: @escaping () -> Void) {}
    func stopMonitoring() {}
    func agentWillPostInput() { real.agentWillPostInput() }
    func resume() { real.resume() }
    func beginCommand(_ text: String) { real.beginCommand(text) }
}

/// The time the safety gate reads.
final class FakeClock: @unchecked Sendable {
    var now: TimeInterval = 1000
}

struct Heard {
    let outcome: CommandOutcome
    var completed: Bool { outcome.completed }
    /// What Lara shows and says.
    var reply: String { PlainReply.text(for: outcome) }
}

final class World {
    let root: URL
    let home: URL
    let scratch: URL
    let mac = FakeMac()
    let model = FakeModel()
    let store = FakeStore()
    let mail = FakeMail()
    let music = FakeMusic()
    let browser = FakeBrowser()
    let clock = FakeClock()
    let gate: DefaultSafetyGate
    let assistant: Assistant
    let config: VectorConfig
    let finder = FinderState()
    var contacts: [String: MailActions.ContactLookup] = [:]
    /// Every question Lara asked, and what the person answers to them.
    private(set) var asked: [String] = []
    var saysYes = false

    final class FinderState: @unchecked Sendable { var folder: String?; var selection: [String] = [] }

    /// The fixed "now" of the calendar: Tuesday 10 March 2026, 10:00.
    static let today = Calendar.current.date(from: DateComponents(year: 2026, month: 3, day: 10, hour: 10))!
    static func day(_ offset: Int, _ hour: Int, _ minute: Int = 0) -> Date {
        let d = Calendar.current.date(byAdding: .day, value: offset, to: Calendar.current.startOfDay(for: today))!
        return Calendar.current.date(bySettingHour: hour, minute: minute, second: 0, of: d)!
    }

    init(_ mode: GuardMode, context: Int = 16384, maxSteps: Int = 8) async throws {
        let fm = FileManager.default
        root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("vt-\(UUID().uuidString.prefix(8))")
        home = root.appendingPathComponent("home")
        scratch = root.appendingPathComponent("vector/app/tmp")
        for d in ["Desktop", "Documents", "Downloads", ".ssh", "Library"] {
            try fm.createDirectory(at: home.appendingPathComponent(d), withIntermediateDirectories: true)
        }
        try fm.createDirectory(at: scratch, withIntermediateDirectories: true)
        try fm.createDirectory(at: root.appendingPathComponent("trash"), withIntermediateDirectories: true)
        // "~" and the home folder are this temporary one for the whole process.
        setenv("CFFIXED_USER_HOME", home.path, 1)

        var c = VectorConfig(repoRoot: root, port: model.port, contextTokens: context, resetAtTokens: context - 1000,
                             maxSteps: maxSteps, logsDirectory: root.appendingPathComponent("logs"), tempDirectory: scratch)
        c.modelPath = nil
        config = c
        try fm.createDirectory(at: c.logsDirectory, withIntermediateDirectories: true)

        let asker = Asker()
        let clock = self.clock
        gate = DefaultSafetyGate(confirmer: { await asker.ask($0) }, environment: [:],
                                 guardLogURL: root.appendingPathComponent("logs/guard.log"), mode: mode,
                                 clock: { clock.now })
        let safety = NoTap(gate)

        let ui = UIActionExecutor(resolver: mac, gate: safety, input: mac, ax: mac, launcher: mac)
        ui.verifyTimeout = 0.1

        let finder = self.finder
        let places = PlaceResolver(root: home, finderFolder: { finder.folder }, finderSelection: { finder.selection })
        let files = FileActionExecutor(config: c, gate: safety, places: places)
        // The same rules the app's wiring sets for each mode.
        let scratchPath = scratch.standardizedFileURL.path
        files.writeRule = mode == .safe
            ? { p in HardGuard.fileWriteAllowed(path: p) ? FileRules.write(p, scratch: scratchPath) : "hard guard: files may only be changed inside vector/app/tmp" }
            : { FileRules.ownerWrite($0) }
        files.readRule = mode == .safe
            ? { p in HardGuard.fileReadAllowed(path: p) ? nil : "hard guard: \(p) is outside the home folder or in a private or key folder" }
            : { _ in nil }
        let trash = root.appendingPathComponent("trash")
        files.trash = { u in
            let to = trash.appendingPathComponent(u.lastPathComponent)
            try FileManager.default.moveItem(at: u, to: to)
            return to
        }

        let owner = mode == .owner
        let calendar = CalendarActions(store: store, revealInCalendarApp: false, ownerMode: { owner },
                                       createdLog: c.logsDirectory.appendingPathComponent("created_events.jsonl"))
        calendar.now = { World.today }
        _ = store.calendar("Home"); _ = store.calendar(CalendarActions.writableCalendarName)

        let mailActions = MailActions(openWindow: false)
        mailActions.ownerMode = { owner }
        let fakeMail = mail
        mailActions.script.stub = { try fakeMail.run($0, $1) }
        let musicActions = MusicActions()
        let fakeMusic = music
        musicActions.script.stub = { try fakeMusic.run($0, $1) }

        let web = WebActions()
        web.loadTimeout = 2
        let fakeBrowser = browser
        web.makeRunner = { kind in
            let r = AppleEventScriptRunner(kind: kind)
            r.stub = { try fakeBrowser.run($0, $1) }
            return r
        }
        web.frontBrowser = { .safari }
        web.isRunning = { _ in true }
        web.activate = { _ in }

        let apps = AppActions(calendar: calendar, music: musicActions, mail: mailActions,
                              capture: CaptureActions(directory: scratch.appendingPathComponent("captures"), config: c))
        let session = LlamaSession(config: c)
        let parts = AssistantParts(session: session, watcher: mac.watcher,
                                   executor: CompositeExecutor([web, apps, files, ui]), safety: safety,
                                   logger: TimelineLogger(config: c))
        assistant = Assistant(config: c, parts: parts)
        assistant.changeTimeout = 0.02
        assistant.settleAfterAction = 0.02
        assistant.refsGrammar = { ActionGrammar.build(refs: $0) }
        assistant.frontPID = { [mac] in mac.frontmostPID }
        assistant.executeWithCommand = { command, body in await ActionContext.$command.withValue(command) { await body() } }
        // As the app's wiring does: tell the gate which page or document is in front.
        let (gate, mac, browser) = (self.gate, self.mac, self.browser)
        assistant.prepareGate = { _, screen in
            switch screen?.appName {
            case "Safari", "Google Chrome": gate.setGuardContext(GuardContext(pageURL: browser.url))
            case "Finder", "TextEdit": gate.setGuardContext(GuardContext(path: mac.documentPath))
            default: gate.setGuardContext(nil)
            }
        }
        contacts = ["Sam": .found(name: "Sam Lee", address: "sam@example.invalid", others: 0)]
        mailActions.contactLookup = { [weak self] in self?.contacts[$0] ?? .none }
        asker.answer = { [weak self] prompt in
            self?.asked.append(prompt)
            return self?.saysYes ?? false
        }
        mac.show("Finder", "Desktop", [])
    }

    private final class Asker: @unchecked Sendable {
        var answer: ((String) -> Bool)?
        func ask(_ prompt: String) async -> Bool { answer?(prompt) ?? false }
    }

    /// One typed command; `replies` are what the model returns, in order.
    @discardableResult
    func run(_ command: String, _ replies: String...) async -> Heard {
        model.queue(replies)
        return Heard(outcome: await assistant.run(command: command))
    }

    // Files in the temporary home.
    func url(_ path: String) -> URL { home.appendingPathComponent(path) }
    func write(_ path: String, _ text: String = "x") throws {
        let u = url(path)
        try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: u, atomically: true, encoding: .utf8)
    }
    func read(_ path: String) -> String? { try? String(contentsOf: url(path), encoding: .utf8) }
    func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: url(path).path) }
    var trashed: [String] { (try? FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("trash").path)) ?? [] }

    func close() async {
        assistant.shutdown()
        await assistant.waitForSync()
        model.stop()
        try? FileManager.default.removeItem(at: root)
    }
}

/// Base class: makes worlds, and at the end checks that no scripted reply was one the grammar forbids.
class EndToEndCase: XCTestCase {
    private var worlds: [World] = []

    /// A started assistant. Full access unless `.safe` is asked for.
    func makeWorld(_ mode: GuardMode = .owner, context: Int = 16384, maxSteps: Int = 8) async throws -> World {
        let w = try await World(mode, context: context, maxSteps: maxSteps)
        worlds.append(w)
        try await w.assistant.start()
        return w
    }

    override func tearDown() async throws {
        for w in worlds {
            XCTAssertEqual(w.model.violations, [], "replies the grammar would not let the model write")
            await w.close()
        }
        worlds = []
    }
}
