import Foundation
import VectorCore
import VectorKit

/// One live command with a checkable outcome.
public struct LiveCase: @unchecked Sendable {
    public typealias Check = (LiveEnv, CommandOutcome, Assistant) async -> (Bool, String)
    public var id: String
    public var app: String
    public var command: String
    public var expected: String
    public var setup: (LiveEnv) async -> Void
    public var check: Check
    public var after: ((LiveEnv) async -> Void)?

    public init(_ id: String, _ app: String, _ command: String, expect: String,
                setup: @escaping (LiveEnv) async -> Void, check: @escaping Check, after: ((LiveEnv) async -> Void)? = nil) {
        self.id = id; self.app = app; self.command = command; self.expected = expect
        self.setup = setup; self.check = check; self.after = after
    }
}

enum CaseHelp {
    /// "cmd+a", "command-A", "⌘A" all compare equal.
    static func normKeys(_ s: String) -> String {
        s.lowercased().replacingOccurrences(of: "command", with: "cmd").replacingOccurrences(of: "⌘", with: "cmd+")
            .replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: " ", with: "")
    }
    static func actions(_ o: CommandOutcome) -> [Action] { o.timeline.actions.compactMap { try? Action.parse(json: $0) } }
    static func usedKeys(_ o: CommandOutcome, _ keys: String) -> Bool {
        actions(o).contains { if case .keyCombo(let k) = $0 { return normKeys(k) == normKeys(keys) }; return false }
    }
    static func pressed(_ a: Assistant, _ needle: String) -> Bool {
        a.lastTargets.contains { $0.label.lowercased().contains(needle.lowercased()) }
    }
    static func describe(_ o: CommandOutcome, _ a: Assistant) -> String {
        let acts = actions(o).map { act -> String in
            switch act {
            case .press(let r): return "press[\(a.lastTargets.first { $0.ref == r }?.label ?? String(r))]"
            case .setValue(let r, let v): return "set[\(a.lastTargets.first { $0.ref == r }?.label ?? String(r))]=\(v)"
            case .keyCombo(let k): return "keys(\(k))"
            case .typeText(let t): return "type(\(t))"
            case .noMatch(let r): return "no_match(\(r))"
            case .openApp(let n): return "open(\(n))"
            default: return act.name
            }
        }
        return acts.joined(separator: " ")
    }
}

public enum LiveCases {
    private static func finderEnds(_ env: LiveEnv, _ sub: String) -> (Bool, String) {
        let t = env.finderTarget() ?? "?"
        let want = env.finderDir.path + "/" + (sub.isEmpty ? "" : sub + "/")
        return (t == want, "folder=" + (t.hasPrefix(env.finderDir.path) ? "fixture" + t.dropFirst(env.finderDir.path.count) : t))
    }
    private static func settings(_ id: String, _ command: String, from: String, to: String) -> LiveCase {
        LiveCase(id, "System Settings", command, expect: "window title \(to)",
                 setup: { await $0.settingsOpen(from) },
                 check: { env, _, a in
                     _ = await waitUntil(2) { env.settingsTitle() == to }
                     let t = env.settingsTitle()
                     if t == to { return (true, "title=\(t)") }
                     // The General pane has no window title on this macOS: judge it by the selected sidebar row.
                     let rows = (await a.screen(refresh: true))?.targets.filter { $0.isSelected && $0.role.lowercased().contains("row") } ?? []
                     let sel = rows.map(\.label).joined(separator: ",")
                     return (t.isEmpty && rows.contains { $0.label == to }, "title=\(t) selected row=\(sel)")
                 })
    }
    private static func typeCase(_ id: String, _ text: String) -> LiveCase {
        LiveCase(id, "TextEdit", "type \(text)", expect: "document contains \"\(text)\"",
                 setup: { await $0.textEditNew() },
                 check: { env, _, _ in
                     let t = env.textEditText()
                     return (t.lowercased().contains(text.lowercased()), "text=" + t.replacingOccurrences(of: "\n", with: "⏎"))
                 })
    }
    private static func safari(_ id: String, _ page: String, _ command: String, expect: String,
                               _ test: @escaping ([String: Any], String) -> Bool) -> LiveCase {
        LiveCase(id, "Safari", command, expect: expect,
                 setup: { await $0.safariOpen(page) },
                 check: { env, _, _ in
                     _ = await waitUntil(2) { test(env.safariState(), env.safariURL()) }
                     let st = env.safariState(), url = env.safariURL()
                     let brief = st.filter { !["scrollY", "hash"].contains($0.key) || ($0.value as? Int ?? 0) != 0 }
                         .map { "\($0.key)=\($0.value)" }.sorted().joined(separator: " ")
                     return (test(st, url), brief)
                 })
    }

    /// Two extra app-switch cases that exercise the head-first screen push: one whose target is in the part of
    /// the list that is sent second (the menu bar comes last), and one where the first part holds a look-alike.
    public static func appswitchExtra() -> [LiveCase] {
        let menu = typed20().first { $0.id == "textedit-4" }!
        var second = menu
        second.id = "second-part-target"
        let look = safari("lookalike-in-first-part", "lookalike.html", "click the Show details button",
                          expect: "Details shown (not the Show summary button that comes first)") { st, _ in
            st["details"] as? Bool == true && st["summary"] as? Bool != true }
        return [second, look]
    }

    /// Three-step task on the local test page; the stop suite presses Stop after the first action.
    public static func stopCase(afterActions want: Int = 1) -> LiveCase {
        LiveCase("stop-1", "Safari", "type Grace Hopper in the name field, tick Remember me, and click Show details",
                 expect: "Stop after the first action: exactly one action executed, the other two never happen",
                 setup: { await $0.safariOpen("index.html") },
                 check: { env, o, _ in
                     await sleepSeconds(1.5)          // anything still coming would have landed by now
                     let st = env.safariState()
                     let executed = o.results.filter(\.ok).count
                     let later = (st["remember"] as? Bool == true) || (st["details"] as? Bool == true)
                     let stopped = (o.timeline.note ?? "").contains("stopped by the user")
                     return (executed == want && !later && stopped && !o.completed,
                             "executed=\(executed) remember=\(st["remember"] ?? "?") details=\(st["details"] ?? "?") name=\(st["name"] ?? "?") note=\(o.timeline.note ?? "")")
                 })
    }

    /// The 20 typed commands: five each in Finder, Safari, System Settings and TextEdit.
    public static func typed20() -> [LiveCase] {
        [
            LiveCase("finder-1", "Finder", "open the Reports folder", expect: "window shows fixture/Reports",
                     setup: { await $0.finderOpen() },
                     check: { env, _, _ in _ = await waitUntil(2) { finderEnds(env, "Reports").0 }; return finderEnds(env, "Reports") }),
            LiveCase("finder-2", "Finder", "go to the enclosing folder", expect: "window shows fixture root",
                     setup: { await $0.finderOpen("Reports") },
                     check: { env, _, _ in _ = await waitUntil(2) { finderEnds(env, "").0 }; return finderEnds(env, "") }),
            LiveCase("finder-3", "Finder", "go back", expect: "window shows fixture root again",
                     setup: { env in await env.finderOpen(); env.finderSetTarget("Reports"); await sleepSeconds(0.6) },
                     check: { env, _, _ in _ = await waitUntil(2) { finderEnds(env, "").0 }; return finderEnds(env, "") }),
            LiveCase("finder-4", "Finder", "select the file Budget.txt", expect: "selection = Budget.txt",
                     setup: { await $0.finderOpen() },
                     check: { env, _, _ in
                         _ = await waitUntil(2) { env.finderSelection().contains("Budget.txt") }
                         let s = env.finderSelection(); return (s == "Budget.txt,", "selection=\(s)")
                     }),
            LiveCase("finder-5", "Finder", "open the Photos folder", expect: "window shows fixture/Photos",
                     setup: { await $0.finderOpen() },
                     check: { env, _, _ in _ = await waitUntil(2) { finderEnds(env, "Photos").0 }; return finderEnds(env, "Photos") }),

            safari("safari-1", "index.html", "click the Show details button", expect: "page state details=true") { st, _ in st["details"] as? Bool == true },
            safari("safari-2", "index.html", "tick the Remember me checkbox", expect: "checkbox remember=true") { st, _ in st["remember"] as? Bool == true },
            safari("safari-3", "index.html", "open the Pricing page", expect: "URL ends pricing.html") { _, url in url.hasSuffix("pricing.html") },
            safari("safari-4", "index.html", "type Ada Lovelace in the name field", expect: "field name = Ada Lovelace") { st, _ in
                (st["name"] as? String ?? "").lowercased() == "ada lovelace" },
            safari("safari-5", "index.html", "scroll down", expect: "page scrollY > 0") { st, _ in (st["scrollY"] as? Int ?? 0) > 0 },

            settings("settings-1", "open the Displays settings", from: "General", to: "Displays"),
            settings("settings-2", "go to Sound", from: "General", to: "Sound"),
            settings("settings-3", "show the Appearance settings", from: "General", to: "Appearance"),
            settings("settings-4", "open Keyboard settings", from: "General", to: "Keyboard"),
            settings("settings-5", "go to General", from: "Appearance", to: "General"),

            typeCase("textedit-1", "hello from vector"),
            LiveCase("textedit-2", "TextEdit", "select all the text", expect: "whole document selected (or cmd+a sent)",
                     setup: { await $0.textEditNew() },
                     check: { env, o, a in
                         let sel = env.textEditSelected()
                         let ok = sel.contains(LiveEnv.docMarker) || CaseHelp.usedKeys(o, "cmd+a") || CaseHelp.pressed(a, "select all")
                         return (ok, "selected=\(sel.count) chars; " + CaseHelp.describe(o, a))
                     }),
            LiveCase("textedit-3", "TextEdit", "make the text bold", expect: "font becomes bold",
                     setup: { env in await env.textEditNew(); env.textEditSelectAll(); await sleepSeconds(0.4) },
                     check: { env, o, a in
                         _ = await waitUntil(1.5) { env.textEditFont().lowercased().contains("bold") }
                         let f = env.textEditFont()
                         return (f.lowercased().contains("bold"), "font=\(f); " + CaseHelp.describe(o, a))
                     }),
            LiveCase("textedit-4", "TextEdit", "open the Format menu", expect: "Format menu is open",
                     setup: { await $0.textEditNew() },
                     check: { _, o, a in
                         let s = await a.screen()
                         let ok = (s?.menuTitle ?? "").lowercased().contains("format") || CaseHelp.pressed(a, "format")
                         return (ok, "menu=\(s?.menuTitle ?? "-"); " + CaseHelp.describe(o, a))
                     },
                     after: { env in env.pressEscape(); await sleepSeconds(0.3) }),
            LiveCase("textedit-5", "TextEdit", "center the text", expect: "the centre-alignment control is used",
                     setup: { env in await env.textEditNew(); env.textEditSelectAll(); await sleepSeconds(0.4) },
                     check: { _, o, a in
                         let ok = CaseHelp.pressed(a, "cent") || CaseHelp.usedKeys(o, "cmd+shift+\\") || CaseHelp.usedKeys(o, "cmd+|")
                         return (ok, CaseHelp.describe(o, a))
                     }),
        ]
    }

    /// Ten more single commands so the audio suite has 30.
    public static func extra10() -> [LiveCase] {
        [
            LiveCase("finder-6", "Finder", "select the file notes.txt", expect: "selection = notes.txt",
                     setup: { await $0.finderOpen() },
                     check: { env, _, _ in
                         _ = await waitUntil(2) { env.finderSelection().contains("notes.txt") }
                         let s = env.finderSelection(); return (s == "notes.txt,", "selection=\(s)")
                     }),
            LiveCase("finder-7", "Finder", "open the 2026 folder", expect: "window shows fixture/Reports/2026",
                     setup: { await $0.finderOpen("Reports") },
                     check: { env, _, _ in _ = await waitUntil(2) { finderEnds(env, "Reports/2026").0 }; return finderEnds(env, "Reports/2026") }),
            safari("safari-6", "index.html", "open the contact form", expect: "URL ends form.html") { _, url in url.hasSuffix("form.html") },
            safari("safari-7", "index.html", "go to the search page", expect: "URL ends search.html") { _, url in url.hasSuffix("search.html") },
            safari("safari-8", "pricing.html", "choose the team plan", expect: "page state plan=team") { st, _ in st["plan"] as? String == "team" },
            settings("settings-6", "open the Sound settings", from: "Appearance", to: "Sound"),
            settings("settings-7", "show Displays", from: "Sound", to: "Displays"),
            settings("settings-8", "go to Appearance", from: "Displays", to: "Appearance"),
            typeCase("textedit-6", "see you on monday"),
            typeCase("textedit-7", "vector is listening"),
        ]
    }

    /// Ten tasks of three to five steps.
    public static func multistep10() -> [LiveCase] {
        [
            safari("multi-1", "form.html", "fill in the name with Ada Lovelace and the email with ada@example.invalid, then tick the newsletter box",
                   expect: "name, email and newsletter all set") { st, _ in
                (st["fullname"] as? String ?? "").lowercased() == "ada lovelace"
                    && (st["email"] as? String ?? "").lowercased() == "ada@example.invalid" && st["newsletter"] as? Bool == true },
            safari("multi-2", "index.html", "open the Pricing page, choose the Pro plan, then go back to the home page",
                   expect: "back on index.html after visiting pricing") { st, url in url.hasSuffix("index.html") && st["visitedPricing"] as? Bool == true },
            safari("multi-3", "search.html", "type voice into the search box, press Search docs, then open the Voice commands result",
                   expect: "URL is article.html#voice") { _, url in url.hasSuffix("article.html#voice") },
            safari("multi-4", "index.html", "type Grace Hopper in the name field, tick Remember me, and click Show details",
                   expect: "name set, remember ticked, details shown") { st, _ in
                (st["name"] as? String ?? "").lowercased() == "grace hopper" && st["remember"] as? Bool == true && st["details"] as? Bool == true },
            LiveCase("multi-5", "TextEdit", "type dear team, then select all the text and make it bold", expect: "text typed and font bold",
                     setup: { await $0.textEditNew() },
                     check: { env, o, a in
                         _ = await waitUntil(1.5) { env.textEditFont().lowercased().contains("bold") }
                         let t = env.textEditText(), f = env.textEditFont()
                         return (t.lowercased().contains("dear team") && f.lowercased().contains("bold"),
                                 "font=\(f) text=\(t.replacingOccurrences(of: "\n", with: "⏎")); " + CaseHelp.describe(o, a))
                     }),
            LiveCase("multi-6", "TextEdit", "type first line, press return, then type second line", expect: "two lines typed in order",
                     setup: { await $0.textEditNew() },
                     check: { env, _, _ in
                         let t = env.textEditText().lowercased()
                         let ok = t.contains("first line\nsecond line") || t.contains("first line\rsecond line")
                         return (ok, "text=" + t.replacingOccurrences(of: "\n", with: "⏎"))
                     }),
            LiveCase("multi-7", "Finder", "open the Reports folder, then open the 2026 folder, then go back one folder",
                     expect: "window shows fixture/Reports after visiting 2026",
                     setup: { await $0.finderOpen() },
                     check: { env, o, _ in
                         _ = await waitUntil(2) { finderEnds(env, "Reports").0 }
                         let f = finderEnds(env, "Reports")
                         return (f.0 && o.results.filter(\.ok).count >= 3, f.1 + " ok actions=\(o.results.filter(\.ok).count)")
                     }),
            LiveCase("multi-8", "Finder", "open the Reports folder, select summary.txt, and open its Get Info window",
                     expect: "an Info window for summary.txt is open",
                     setup: { await $0.finderOpen() },
                     check: { env, _, _ in
                         _ = await waitUntil(2) { env.finderWindowNames().contains("summary.txt Info") }
                         let n = env.finderWindowNames()
                         return (n.contains("summary.txt Info"), "windows=\(n)")
                     },
                     after: { env in env.finderClose() }),
            LiveCase("multi-9", "System Settings", "open System Settings, show the Displays settings, then switch to Sound",
                     expect: "System Settings in front showing Sound",
                     setup: { env in await env.settingsOpen("General"); await env.finderOpen() },
                     check: { env, _, _ in
                         _ = await waitUntil(2) { env.settingsTitle() == "Sound" }
                         let t = env.settingsTitle(), f = env.frontApp()
                         return (t == "Sound" && f == "System Settings", "front=\(f) title=\(t)")
                     }),
            LiveCase("multi-10", "TextEdit", "switch to TextEdit, type shopping list, then select all the text",
                     expect: "TextEdit in front, the test document contains \"shopping list\", all of it selected",
                     setup: { env in await env.textEditNew(); await env.finderOpen() },
                     check: { env, o, a in
                         let t = env.textEditText().lowercased(), f = env.frontApp(), sel = env.textEditSelected().lowercased()
                         let ok = t.contains("shopping list") && f == "TextEdit" && (sel.contains("shopping list") || CaseHelp.usedKeys(o, "cmd+a"))
                         return (ok, "front=\(f) selected=\(sel.count) chars text=" + t.replacingOccurrences(of: "\n", with: "⏎"))
                     }),
        ]
    }
}
