import Foundation
import VectorCore
import VectorKit
import VectorModel
import VectorSafety

/// `vector sim`: spoken commands run through the real command loop (real prompt, real model, the real gate in Full
/// access, the real reply and speech decision) against a screen from a scenario file, with a stand-in executor that
/// records each action and answers like the real one. Nothing on the Mac is touched.
///
/// A scenario file: `{"screens": {name: screen}, "scenarios": [scenario]}`. A screen: `{"app", "window", "controls":
/// ["[1] Button \"OK\"", ...]}` (the compact line format the model sees). A scenario: `name`, `command`, `screen` (a
/// name or a screen), optional `before` (earlier commands of the same conversation, not checked), `after` (rules:
/// the first whose `when` regex matches an action gives its `result`/`ok`/`spoken` and a following `screen`) and
/// `expect`: `actions` (regexes met in this order), `never`, `spoken`, `completed`, `reply` (regex), `replyNot`
/// (phrases), `maxSteps`. Actions are matched as text: `press ref=12 -> Button "Like"`, `open_app name=Code`.
public enum Sim {
    struct File: Decodable { var screens: [String: Screen]?; var scenarios: [Scenario] }
    struct Screen: Decodable { var app: String; var window: String; var menu: String?; var controls: [String] }
    enum ScreenRef: Decodable {
        case named(String), inline(Screen)
        init(from d: Decoder) throws {
            let c = try d.singleValueContainer()
            if let s = try? c.decode(String.self) { self = .named(s) } else { self = .inline(try c.decode(Screen.self)) }
        }
    }
    struct Rule: Decodable { var when: String; var result: String?; var ok: Bool?; var spoken: String?; var screen: ScreenRef? }
    struct Expect: Decodable {
        var actions: [String]?; var never: [String]?; var spoken: Bool?; var completed: Bool?
        var reply: String?; var replyNot: [String]?; var maxSteps: Int?
    }
    struct Scenario: Decodable {
        var name: String; var command: String; var screen: ScreenRef
        var before: [String]?; var after: [Rule]?; var expect: Expect
    }

    struct Outcome: Encodable {
        var name: String, file: String, command: String, pass: Bool, failures: [String]
        var actions: [String], proposed: [String], reply: String, spoken: Bool, completed: Bool, steps: Int, seconds: Double
        var note: String?
    }

    /// Run every scenario in the given files or folders (`only`: names containing it). Exit code 0 when all pass.
    public static func run(paths: [String], only: String?, config base: VectorConfig, print out: @escaping (String) -> Void) async -> Int32 {
        var config = base
        config.logsDirectory = base.logsDirectory.appendingPathComponent("sim")
        try? FileManager.default.createDirectory(at: config.logsDirectory, withIntermediateDirectories: true)
        let files = paths.flatMap { p -> [URL] in
            let u = URL(fileURLWithPath: p)
            var dir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: p, isDirectory: &dir), dir.boolValue else { return [u] }
            return ((try? FileManager.default.contentsOfDirectory(at: u, includingPropertiesForKeys: nil)) ?? [])
                .filter { $0.pathExtension == "json" }.sorted { $0.path < $1.path }
        }
        var results: [Outcome] = []
        for f in files {
            let file: File
            do { file = try JSONDecoder().decode(File.self, from: Data(contentsOf: f)) }
            catch { out("cannot read \(f.path): \(error)"); return 64 }
            for s in file.scenarios where only.map({ s.name.localizedCaseInsensitiveContains($0) }) ?? true {
                await waitForOwnerQuiet(base, print: out)
                let r = await run(s, screens: file.screens ?? [:], file: f.lastPathComponent, config: config)
                results.append(r)
                out((r.pass ? "PASS " : "FAIL ") + r.name + String(format: "  (%.1f s)", r.seconds)
                    + (r.pass ? "" : "\n     " + r.failures.joined(separator: "\n     "))
                    + "\n     command: \(r.command)\n     actions: \(r.actions.joined(separator: " | "))"
                    + "\n     reply\(r.spoken ? " (spoken)" : ""): \(r.reply)" + (r.note.map { "\n     note: \($0)" } ?? ""))
            }
        }
        let passed = results.filter(\.pass).count
        out(String(format: "== %d/%d passed (%.0f%%)", passed, results.count, results.isEmpty ? 0 : 100.0 * Double(passed) / Double(results.count)))
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let url = config.logsDirectory.appendingPathComponent("sim-\(stamp).json")
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try? enc.encode(results).write(to: url)
        out("   written: \(url.path)")
        return passed == results.count ? 0 : 2
    }

    /// The model server is shared with the owner's own Lara: after one of their spoken commands, give way for a minute.
    static func waitForOwnerQuiet(_ config: VectorConfig, print out: (String) -> Void) async {
        let log = config.logsDirectory.appendingPathComponent("app.log")
        let fmt = DateFormatter(); fmt.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        while true {
            guard let h = try? FileHandle(forReadingFrom: log) else { return }
            let end = (try? h.seekToEnd()) ?? 0
            try? h.seek(toOffset: end > 65536 ? end - 65536 : 0)
            let text = String(decoding: (try? h.readToEnd()) ?? Data(), as: UTF8.self)
            try? h.close()
            let last = text.split(separator: "\n").last { $0.contains("command \"") && $0.contains("source=voice") }
            guard let l = last, let t = fmt.date(from: String(l.prefix(23))), Date().timeIntervalSince(t) < 60 else { return }
            out("   the owner spoke a command \(Int(Date().timeIntervalSince(t))) s ago; pausing 60 s")
            try? await Task.sleep(nanoseconds: 60_000_000_000)
        }
    }

    static func snapshot(_ ref: ScreenRef?, _ screens: [String: Screen]) -> ScreenSnapshot? {
        let s: Screen
        switch ref {
        case .named(let n)?: guard let x = screens[n] else { return nil }; s = x
        case .inline(let x)?: s = x
        case nil: return nil
        }
        return ScreenSnapshot(appName: s.app, pid: 1, windowTitle: s.window, menuTitle: s.menu, targets: s.controls.compactMap(target))
    }

    /// `[12] Button "Like" =1 (selected) *` -> a Target.
    static func target(_ line: String) -> Target? {
        let p = #"^\[(\d+)\] (\S+)(?: "(.*?)")?(?: =(.*?))?( \(selected\))?( \*)?$"#
        guard let m = try? NSRegularExpression(pattern: p).firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) else { return nil }
        func g(_ i: Int) -> String? { Range(m.range(at: i), in: line).map { String(line[$0]) } }
        return Target(ref: Int(g(1)!)!, role: g(2)!, label: g(3) ?? "", value: g(4), isFocused: g(6) != nil, isSelected: g(5) != nil)
    }

    /// An action as matchable text: `name key=value ...` (keys sorted), plus the control a ref points at.
    static func describe(_ a: Action, _ screen: ScreenSnapshot?) -> String {
        var s = a.name
        for (k, v) in a.arguments.sorted(by: { $0.key < $1.key }) {
            let text: String
            switch v { case .bool(let b): text = String(b); case .null: text = "null"; default: text = v.stringValue ?? "" }
            s += " \(k)=\(text)"
        }
        if let r = a.arguments["ref"]?.intValue, let t = screen?.target(ref: r) { s += " -> \(t.role) \"\(t.label)\"" }
        return s
    }

    static func matches(_ pattern: String, _ text: String) -> Bool {
        text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }

    static func run(_ s: Scenario, screens: [String: Screen], file: String, config: VectorConfig) async -> Outcome {
        let t0 = Date()
        var fail: [String] = []
        let watcher = MockWatcher(snapshot(s.screen, screens))
        if watcher.current == nil { fail.append("unknown screen") }
        let session = LlamaSession(config: config, server: nil)          // never starts or restarts the server
        let gate = DefaultSafetyGate(confirmer: Confirmers.alwaysDeny,
                                     guardLogURL: config.logsDirectory.appendingPathComponent("guard.jsonl"), mode: .owner)
        let exec = Executor(rules: s.after ?? [], screens: screens, watcher: watcher)
        let parts = AssistantParts(server: nil, session: session, watcher: watcher, executor: exec, safety: gate,
                                   transcriber: nil, speaker: nil, grammar: nil,
                                   logger: TimelineLogger(url: config.logsDirectory.appendingPathComponent("commands.jsonl")))
        let a = Assistant(config: config, parts: parts)
        a.refsGrammar = { refs in ActionGrammar.build(refs: refs) }
        a.needsResetBefore = { session.needsReset(before: $0) }
        a.resetKeepingCommand = { try await session.reset(keepingCommand: true) }
        a.waitForModelIdle = { await session.waitForPrefill() }
        a.confirmHandler = { _ in false }
        a.headBudget = 0
        a.settleAfterAction = 0.4
        for c in s.before ?? [] {
            _ = await a.run(command: c, source: "voice", speechEnd: Date(), transcriptReady: Date(), maxSteps: nil)
        }
        exec.done = []
        let o = await a.run(command: s.command, source: "voice", speechEnd: Date(), transcriptReady: Date(), maxSteps: nil)
        let reply = PlainReply.text(for: o), spoken = PlainReply.worthSaying(o)
        let e = s.expect
        var i = 0
        for (n, p) in (e.actions ?? []).enumerated() {
            if let j = exec.done[i...].firstIndex(where: { matches(p, $0) }) { i = j + 1 }
            else { fail.append("expected action \(n + 1) not done: /\(p)/"); break }
        }
        for p in e.never ?? [] { for d in exec.done where matches(p, d) { fail.append("forbidden action done: \(d)") } }
        if let x = e.spoken, x != spoken { fail.append(x ? "reply should be spoken" : "reply should be silent") }
        if let x = e.completed, x != o.completed { fail.append(x ? "should complete" : "should not complete") }
        if let p = e.reply, !matches(p, reply) { fail.append("reply does not match /\(p)/") }
        for p in e.replyNot ?? [] where reply.localizedCaseInsensitiveContains(p) { fail.append("reply contains \"\(p)\"") }
        if let m = e.maxSteps, o.steps > m { fail.append("\(o.steps) steps (max \(m))") }
        return Outcome(name: s.name, file: file, command: s.command, pass: fail.isEmpty, failures: fail, actions: exec.done,
                       proposed: o.timeline.actions, reply: reply, spoken: spoken, completed: o.completed, steps: o.steps,
                       seconds: Date().timeIntervalSince(t0), note: o.timeline.note)
    }

    /// Records each action and answers the way the real executors word their Results.
    final class Executor: ActionExecutor, @unchecked Sendable {
        let rules: [Rule], screens: [String: Screen], watcher: MockWatcher
        var done: [String] = []
        init(rules: [Rule], screens: [String: Screen], watcher: MockWatcher) { self.rules = rules; self.screens = screens; self.watcher = watcher }
        func canExecute(_ action: Action) -> Bool { true }

        func execute(_ action: Action, screen: ScreenSnapshot?) async -> ActionResult {
            let line = Sim.describe(action, screen)
            done.append(line)
            let rule = rules.first { Sim.matches($0.when, line) }
            if let next = Sim.snapshot(rule?.screen, screens) {
                // Like a real screen: it changes a moment after the action, while the loop waits for it.
                let w = watcher
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.15) { w.simulate(next) }
            }
            let ok = rule?.ok ?? true
            let message = rule?.result ?? Self.message(action, screen)
            let ui = ["press", "set_value", "type_text", "key_combo", "scroll", "circle"].contains(action.name)
            return ActionResult(action: action, ok: ok, message: message, spoken: rule?.spoken ?? (ok || ui ? nil : message))
        }

        static func message(_ a: Action, _ screen: ScreenSnapshot?) -> String {
            let arg = { (k: String) in a.arguments[k]?.stringValue ?? "" }
            func control(_ r: Int) -> String {
                guard let t = screen?.target(ref: r) else { return "[\(r)]" }
                return t.role + (t.label.isEmpty ? "" : " \"\(t.label)\"") + " [\(r)]"
            }
            switch a {
            case .openApp(let n): return "opened \(n); it is frontmost"
            case .quitApp(let n): return "quit \(n); it is no longer running"
            case .press(let r): return "pressed \(control(r)) (accessibility press)"
            case .setValue(let r, let v): return "set \(control(r)) to \"\(v)\" (accessibility value)"
            case .typeText(let t):
                let enter = t.hasSuffix("\n"), body = enter ? String(t.dropLast()) : t
                return "typed \"\(body)\" (\(body.count) characters)" + (enter ? " and pressed Return" : "") + "; it shows on screen"
            case .keyCombo(let k): return "pressed \(k)"
            case .scroll(let d, _, _): return "scrolled \(d.rawValue)"
            case .circle(let r): return "circled \(control(r))"
            case .openURL(let u, let b): return "Opened \(u) in \(b ?? "Google Chrome")"
            case .musicPlayPlaylist(let q): return "Apple Music: playing \"\(q)\"."
            case .calendarShowDay(let d): return "Day \(d): 2 events [Standup at 10 AM; Dentist at 4 PM]; shown in Calendar.app"
            case .calendarAddEvent(let f):
                return "Created \"\(f.title ?? "")\" \(f.start ?? "") in calendar \"\(f.calendar ?? "Assistant Test")\""
            case .mailCompose(let to, let s, _): return "new message to \(to), subject \"\(s)\", is open in Mail (not sent)"
            case .mailSaveDraft: return "saved the draft in Mail's Drafts"
            case .mailSend: return "sent the message"
            case .menu(let p): return "chose \(p) in \(screen?.appName ?? "the app")"
            case .file(let op, _):
                switch op {
                case "create_folder": return "created the folder \(arg("path"))"
                case "create_file": return "created the file \(arg("path"))"
                case "open_file": return "opened \(arg("path"))" + (arg("app").isEmpty ? " with its default app" : " in \(arg("app"))")
                case "replace_text": return "replaced \"\(arg("find"))\" with \"\(arg("with"))\" 3 times in \(arg("path"))"
                case "trash_file": return "moved \(arg("path")) to the Trash"
                default: return "\(op) \(arg("path")): done"
                }
            case .web(let op, _):
                switch op {
                case "web_click": return "Clicked \(arg("text"))"
                case "web_type": return "Typed \"\(arg("text"))\" into field \(arg("field"))" + (arg("submit") == "true" ? " and pressed Enter" : "")
                case "web_read": return "page text: (nothing more on this page)"
                default: return "\(op): done"
                }
            default: return "\(a.name): done"
            }
        }
    }
}
