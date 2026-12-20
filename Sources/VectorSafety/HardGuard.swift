import Foundation
import VectorCore

/// What the guard needs to know about the world beyond the action: the frontmost app and the browser page.
/// Fields override what the `ScreenSnapshot` says. Set by whoever knows (integrator, browser agent).
public struct GuardContext: Equatable, Sendable {
    public var bundleID: String?
    public var appName: String?
    /// URL of the page in the frontmost browser tab. Unknown (nil) is treated as NOT local.
    public var pageURL: String?
    /// Finder only: file-system path of the item being renamed / the current folder. Renaming is allowed only under .../vector/app/tmp.
    public var path: String?
    /// Notes / Reminders: the folder or list the front window shows. Raw input there only in "Vector Test" (safe mode).
    public var container: String?
    public init(bundleID: String? = nil, appName: String? = nil, pageURL: String? = nil, path: String? = nil,
                container: String? = nil) {
        self.bundleID = bundleID; self.appName = appName; self.pageURL = pageURL; self.path = path; self.container = container
    }
}

/// Hard guard: rules that can only block, never ask. Pure functions, no I/O. Every reason starts with "hard guard:".
public enum HardGuard {
    public static let envName = "VECTOR_HARD_GUARD"

    /// ON unless the environment says exactly `off` (case-insensitive). Nothing else disables it.
    public static func isEnabled(_ env: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        env[envName]?.trimmingCharacters(in: .whitespaces).lowercased() != "off"
    }

    // MARK: Mail recipients

    /// True only if every address is `local@example.invalid` (optionally `Name <local@example.invalid>`).
    /// The apps agent calls this before saving any draft. An empty list is allowed (a draft with nobody to send to).
    public static func mailRecipientsAllowed(_ addresses: [String]) -> Bool {
        addresses.allSatisfy { raw in
            var a = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if let open = a.lastIndex(of: "<"), a.hasSuffix(">"), open < a.endIndex {
                a = String(a[a.index(after: open)..<a.index(before: a.endIndex)])
            }
            return a.range(of: #"^[^@\s,;<>"]+@example\.invalid$"#, options: [.regularExpression, .caseInsensitive]) != nil
        }
    }

    // MARK: Apps

    public static let allowedBundleIDs: Set<String> = [
        "com.apple.finder", "com.apple.Safari", "com.google.Chrome", "com.apple.systempreferences",
        "com.apple.TextEdit", "com.apple.iCal", "com.apple.Music",
        "com.apple.Notes", "com.apple.reminders", "com.apple.Preview", "com.apple.Terminal",
    ]
    static let allowedNames: [String: String] = [
        "finder": "com.apple.finder", "safari": "com.apple.Safari", "google chrome": "com.google.Chrome",
        "system settings": "com.apple.systempreferences", "textedit": "com.apple.TextEdit",
        "calendar": "com.apple.iCal", "music": "com.apple.Music",
        "mail": "com.apple.mail", "messages": "com.apple.MobileSMS",
        "notes": "com.apple.Notes", "reminders": "com.apple.reminders", "preview": "com.apple.Preview", "terminal": "com.apple.Terminal",
    ]
    static let browserBundleIDs: Set<String> = [
        "com.apple.Safari", "com.google.Chrome", "org.mozilla.firefox", "company.thebrowser.Browser",
        "com.microsoft.edgemac", "com.brave.Browser", "com.operasoftware.Opera", "com.vivaldi.Vivaldi",
    ]

    /// Frontmost bundle id from the context, else the snapshot, else a lookup by app name. nil when unknown.
    static func frontBundle(_ screen: ScreenSnapshot?, _ ctx: GuardContext?) -> String? {
        if let b = ctx?.bundleID, !b.isEmpty { return b }
        if let b = screen?.bundleID, !b.isEmpty { return b }
        for n in [ctx?.appName, screen?.appName] {
            if let n, let b = allowedNames[n.lowercased()] { return b }
        }
        return nil
    }

    // MARK: URLs

    /// file://, localhost, 127.0.0.1, ::1. Everything else, and anything unparseable or missing, is not local.
    public static func isLocalURL(_ s: String?) -> Bool {
        guard var t = s?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return false }
        if t.lowercased().hasPrefix("file:") { return true }
        if !t.contains("://") { t = "http://" + t }
        guard let host = URLComponents(string: t)?.host?.lowercased() else { return false }
        return host == "localhost" || host == "127.0.0.1" || host == "::1" || host == "[::1]"
    }

    static func isSpotify(_ s: String?) -> Bool {
        guard var t = s?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return false }
        if !t.contains("://") { t = "https://" + t }
        return URLComponents(string: t)?.host?.lowercased() == "open.spotify.com"
    }

    /// Page URL: context first, else the browser's own toolbar address field read from the snapshot. The field must sit
    /// ABOVE the web content (a page's own input can be labelled "URL" too) and hold something that parses as a URL.
    static func pageURL(_ screen: ScreenSnapshot?, _ ctx: GuardContext?) -> String? {
        if let u = ctx?.pageURL, !u.isEmpty { return u }
        guard let screen else { return nil }
        let webAreas = screen.targets.filter { $0.role.lowercased().contains("webarea") && $0.frame.height > 0 }
        for w in webAreas {
            if let v = w.value, v.hasPrefix("http") || v.hasPrefix("file:") { return v }
        }
        for t in screen.targets {
            let r = t.role.lowercased(), l = t.label.lowercased()
            guard let v = t.value, !v.isEmpty, t.frame.height > 0,
                  r.contains("textfield") || r.contains("combobox"),
                  l.contains("address") || l.contains("url") || l.contains("enter website") else { continue }
            guard webAreas.contains(where: { t.frame.maxY <= $0.frame.minY + 1 }) else { continue }
            let probe = v.contains("://") || v.hasPrefix("file:") ? v : "http://" + v
            guard let host = URLComponents(string: probe)?.host, !host.isEmpty || probe.hasPrefix("file:") else { continue }
            return v
        }
        return nil
    }

    // MARK: Words

    public static let riskyWords: Set<String> = [
        "send", "submit", "pay", "buy", "purchase", "order", "checkout", "subscribe", "post", "publish", "share",
        "delete", "remove", "trash", "erase", "empty", "unsubscribe", "transfer", "logout", "signout",
        "forget", "reset", "restore", "disable", "enable", "uninstall", "restart", "connect", "disconnect", "join",
        "pair", "unpair", "allow", "deny", "authorize", "approve", "install", "upgrade", "download", "accept", "agree",
        "decline", "forward", "archive", "block", "report", "follow", "unfollow", "like", "discard", "revert",
        "replace", "overwrite", "format", "eject",
    ]
    public static let riskyPhrases: [[String]] = [
        ["sign", "out"], ["log", "out"], ["check", "out"], ["confirm", "payment"],
        ["turn", "off"], ["turn", "on"], ["sign", "in"], ["log", "in"], ["quit", "all"], ["shut", "down"],
        ["update", "now"], ["reply", "all"], ["add", "to"], ["save", "to"], ["move", "to", "trash"], ["move", "to", "bin"],
    ]

    /// Matches whole words (camelCase, hyphens, underscores split) in any of the texts.
    public static func riskyMatch(_ texts: [String]) -> String? {
        for text in texts {
            let words = SafetyPolicy.tokens(text)
            if let w = words.first(where: riskyWords.contains) { return w }
            for p in riskyPhrases where words.count >= p.count {
                for i in 0...(words.count - p.count) where Array(words[i..<(i + p.count)]) == p { return p.joined(separator: " ") }
            }
        }
        return nil
    }

    // MARK: Evaluation

    static func deny(_ why: String) -> String { "hard guard: " + why }

    /// nil = the guard has no objection (the normal SafetyPolicy still applies). Otherwise the block reason.
    public static func evaluate(_ action: Action, screen: ScreenSnapshot?, context: GuardContext? = nil) -> String? {
        if case .mailSend = action { return deny("sending mail is disabled") }
        // Scripted app actions (open_url, calendar, files, menus, web pages) have their own rules.
        if let r = appActionRule(action, screen: screen, context: context) { return r }

        let front = frontBundle(screen, context)
        let frontName = context?.appName ?? screen?.appName ?? front ?? "unknown app"
        let isMailOrMessages = front == "com.apple.mail" || front == "com.apple.MobileSMS"
        let isBrowser = front.map(browserBundleIDs.contains) ?? false
        let url = isBrowser ? pageURL(screen, context) : nil
        let remote = isBrowser && !isLocalURL(url)

        func returnBlocked() -> String? {
            if isMailOrMessages { return deny("Return/Enter is not allowed in \(frontName)") }
            if remote { return deny("Return/Enter is not allowed on a non-local web page") }
            return nil
        }

        switch action {
        case .press, .setValue, .typeText, .keyCombo, .scroll: break
        default: return nil
        }

        let scratch = isUnderScratch(context?.path)
        let inTestContainer = (front == "com.apple.Notes" || front == "com.apple.reminders") && context?.container == testContainerName
        var terminalEcho = false
        if front == "com.apple.Terminal", case .typeText(let t) = action { terminalEcho = isHarmlessEcho(t) }
        let isTextEdit = front == "com.apple.TextEdit"
        let textEditEditable = isTextEdit && (scratch || isUntitledNeverSaved(screen))

        // Key combos: judged as the canonical strokes the executor will post (one shared parser), default-deny.
        var chord: String?
        if case .keyCombo(let keys) = action {
            guard let strokes = KeyCombo.parse(keys), !strokes.isEmpty else {
                return deny("cannot read the key combo \"\(keys)\"")
            }
            guard strokes.count == 1 else { return deny("\"\(keys)\" is several key presses; one combo at a time") }
            let st = strokes[0]
            let name = KeyCombo.names[st.code] ?? "?"
            let cmd = st.flags.contains(.maskCommand), shift = st.flags.contains(.maskShift)
            chord = KeyCombo.canonical(st)
            if name == "d" && cmd && shift { return deny("\(keys) sends mail") }
            if (name == "return" || name == "keypadenter") && cmd { return deny("\(keys) sends or submits") }
            if (name == "delete" || name == "forwarddelete") && cmd { return deny("\(keys) deletes or trashes") }
            if name == "delete" || name == "forwarddelete" { return deny("delete keys are not allowed (\(frontName))") }
            if name == "return" || name == "keypadenter", let r = returnBlocked() { return r }
        }
        if case .typeText(let t) = action, t.contains("\n") || t.contains("\r") {
            if let r = returnBlocked() { return r }
            // A typed newline is a Return press: only where Return is harmless.
            if !textEditEditable && !(front == "com.apple.finder" && scratch) && !inTestContainer && !terminalEcho {
                return deny("typing a newline (Return) is not allowed in \(frontName)")
            }
        }

        // App allowlist for raw UI input.
        guard let front, allowedBundleIDs.contains(front) else {
            return deny("raw UI input is not allowed in \(frontName) (app not on the allowlist)")
        }

        if let r = extraAppRule(action, front: front, frontName: frontName, inTestContainer: inTestContainer,
                                terminalEcho: terminalEcho, screen: screen) { return r }

        if let chord, !allowedChords(front: front, scratch: scratch, textEditEditable: textEditEditable,
                                    textEditReturnOK: textEditReturnOK(screen), inTestContainer: inTestContainer).contains(chord) {
            return deny("key combo \(chord) is not on the allowlist for \(frontName)")
        }

        // TextEdit: typing and setting values only in an untitled, never-saved document or one under vector/app/tmp.
        if isTextEdit, !textEditEditable {
            switch action {
            case .typeText, .setValue: return deny("TextEdit is not editable here: only an untitled, never-saved document or one under vector/app/tmp")
            default: break
            }
        }

        // Pressing a control: default-deny for unreadable or unknown controls, then words, then per-app rules.
        var pressed: Target?
        if case .press(let ref) = action {
            guard let t = screen?.target(ref: ref) else { return deny("cannot identify control \(ref) on the current screen") }
            pressed = t
            if !t.label.contains(where: { $0.isLetter || $0.isNumber }) {
                return deny("control \(ref) (\(t.role)) has no readable label")
            }
            var rules = appRules[front]
            if front == "com.apple.finder" {
                if isUnderScratch(context?.path) { rules?.exactAllow.insert("new folder") }
                else { rules?.defaultDeny = true; rules?.navRoleTokens = finderNavRoleTokens }   // default-deny outside vector/app/tmp
            }
            // Spotify web player: only the play controls (and a result's Play), judged by their own list.
            if remote, isSpotify(url) {
                return spotifyPressAllowed(t) ? nil
                    : deny("on open.spotify.com only play, pause, next, previous and shuffle may be pressed, not \"\(t.label)\"")
            }
            let exempt = isExempt(t, front: front, rules: rules, screen: screen)
            if isTextEdit {
                let label = normalizedLabel(t)
                if textEditFormatting.contains(label), !textEditEditable { return deny("formatting is only allowed in an untitled, never-saved document or one under vector/app/tmp") }
                if SafetyPolicy.tokens(label).contains("save"), !label.contains("don't save"), !scratch {
                    return deny("saving is only allowed for a document under vector/app/tmp")
                }
            }
            if !exempt {
                var texts = [t.label, t.role]
                if !SafetyPolicy.isTextLike(t), let v = t.value { texts.append(v) }
                if let hit = riskyMatch(texts) { return deny("control \"\(t.label)\" looks like \"\(hit)\"") }
            }
            if let rules, rules.defaultDeny, !exempt, !roleHasAny(t, rules.navRoleTokens) {
                return deny("in \(frontName) only navigation controls may be pressed: \"\(t.label)\" (\(t.role)) is not one")
            }
        }

        // Finder: renaming (typing / setting a value) only inside .../vector/app/tmp.
        if front == "com.apple.finder" {
            switch action {
            case .typeText, .setValue:
                var isSearch = false
                if case .setValue(let ref, _) = action, let t = screen?.target(ref: ref) { isSearch = roleHasAny(t, ["search"]) }
                if case .typeText = action, let f = screen?.targets.first(where: { $0.isFocused }) { isSearch = roleHasAny(f, ["search"]) }
                if !isSearch && !isUnderScratch(context?.path) {
                    return deny("in Finder, renaming is only allowed inside vector/app/tmp")
                }
            default: break
            }
        }

        if front == "com.apple.systempreferences", let r = systemSettingsRule(action, pressed: pressed, screen: screen) { return r }

        if remote {
            switch action {
            case .scroll: return nil
            case .press:
                // A plain link is a read-only visit (its label already passed the word list above).
                if let t = pressed, remoteLinkAllowed(t) { return nil }
                return deny("on a non-local page only reading, scrolling and following plain links are allowed")
            case .typeText, .setValue: return deny("typing into a non-local page is not allowed")
            default: return deny("on a non-local page only reading and scrolling are allowed")
            }
        }
        return nil
    }


    // MARK: Per-app rules

    struct AppRules {
        var exactAllow: Set<String>      // labels (lowercased, exact) that bypass the word list
        var navRoleTokens: Set<String>   // role words that count as navigation
        var defaultDeny: Bool            // press allowed only for exact labels and navigation roles
    }
    static let appRules: [String: AppRules] = [
        "com.apple.systempreferences": AppRules(
            exactAllow: ["back", "forward", "done", "cancel", "close", "ok", "show all"],
            navRoleTokens: ["row", "outline", "cell", "link", "tab", "segment", "segmented", "disclosure", "search"],
            defaultDeny: true),
        "com.apple.finder": AppRules(
            exactAllow: ["back", "forward", "open", "as icons", "as list", "as columns", "as gallery",
                         "icons", "list", "columns", "gallery", "icon view", "list view", "column view", "gallery view"],
            navRoleTokens: [], defaultDeny: false),
        "com.apple.Music": AppRules(
            exactAllow: ["play", "pause", "next", "previous", "next track", "previous track"],
            navRoleTokens: ["row", "outline", "cell", "link", "tab", "segment"], defaultDeny: true),
        "com.apple.iCal": AppRules(
            exactAllow: ["today", "next", "previous", "day", "week", "month", "year", "back", "forward", "go to today"],
            navRoleTokens: ["outline", "row", "tab", "segment", "disclosure", "link"], defaultDeny: true),
        "com.apple.TextEdit": AppRules(
            exactAllow: ["bold", "italic", "underline", "strikethrough", "align left", "align right", "center", "justify",
                         "font", "format", "text", "list", "new", "close", "increase", "decrease", "style", "size"],
            navRoleTokens: [], defaultDeny: false),
    ]

    /// Finder outside vector/app/tmp: navigation and selection only.
    static let finderNavRoleTokens: Set<String> = ["row", "outline", "cell", "link", "tab", "disclosure", "search", "icon",
                                                   "image", "path", "browser", "segment"]

    /// Sidebar entries of System Settings. The snapshot carries no ancestor roles, so the label is the hint.
    static let settingsPaneNames: Set<String> = [
        "general", "appearance", "accessibility", "control centre", "control center", "siri", "siri & spotlight",
        "siri & apple intelligence", "apple intelligence & siri", "apple intelligence", "spotlight", "privacy & security",
        "desktop & dock", "displays", "wallpaper", "screen saver", "battery", "energy", "lock screen",
        "touch id & password", "login password", "users & groups", "passwords", "internet accounts", "game center",
        "wallet & apple pay", "wallet & apple pay", "keyboard", "mouse", "trackpad", "printers & scanners", "wi-fi", "wifi",
        "bluetooth", "network", "vpn", "notifications", "sound", "focus", "screen time", "apple account", "apple id",
        "icloud", "family", "software update", "storage", "about", "date & time", "language & region", "sharing",
        "login items & extensions", "transfer or reset", "time machine", "menu bar", "dock", "mission control",
    ]
    /// Roles that change a value: a control with a pane's name is still blocked when it has one of these.
    static let settingsValueRoleTokens: [String] = ["switch", "checkbox", "toggle", "slider", "popup", "stepper", "textfield",
                                                        "combobox", "radio", "menu", "incrementor", "colorwell", "searchfield"]

    /// Return in TextEdit is a newline only when the focus is the document text itself: no sheet or dialog, not a button.
    static func textEditReturnOK(_ screen: ScreenSnapshot?) -> Bool {
        guard let screen, let f = screen.targets.first(where: { $0.isFocused }) else { return false }
        let r = f.role.lowercased()
        guard r.contains("textarea") || r.contains("textview") else { return false }
        return !screen.targets.contains { let t = $0.role.lowercased(); return t.contains("sheet") || t.contains("dialog") }
    }

    static let textEditFormatting: Set<String> = ["bold", "italic", "underline", "strikethrough", "align left", "align right",
                                                  "center", "justify", "font", "format", "text", "list", "increase", "decrease", "style", "size"]

    /// TextEdit window titled "Untitled", "Untitled 2", "Untitled — Edited": never saved.
    static func isUntitledNeverSaved(_ screen: ScreenSnapshot?) -> Bool {
        guard let title = screen?.windowTitle else { return false }
        return title.range(of: #"^untitled( \d+)?( [—–-] edited)?$"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    // MARK: Key combo allowlist

    /// Canonical text of a combo written in any spelling, through the shared parser. Crashes at startup on a typo in the tables.
    private static func k(_ s: String) -> String {
        guard let st = KeyCombo.parse(s), st.count == 1 else { preconditionFailure("bad combo in allowlist: \(s)") }
        return KeyCombo.canonical(st[0])
    }
    private static func ks(_ l: [String]) -> Set<String> { Set(l.map(k)) }

    private static let arrows: Set<String> = ks(["left", "right", "up", "down"].flatMap { a in
        ["", "shift+", "alt+", "alt+shift+"].map { $0 + a } })
    /// Navigation, select all, copy, find, close window.
    private static let commonChords: Set<String> = arrows.union(ks(
        ["escape", "pageup", "pagedown", "home", "end", "cmd+a", "cmd+c", "cmd+f", "cmd+g", "cmd+w"]))

    static func allowedChords(front: String, scratch: Bool, textEditEditable: Bool, textEditReturnOK: Bool = false,
                              inTestContainer: Bool = false) -> Set<String> {
        var set = commonChords
        switch front {
        case "com.apple.finder":
            set.formUnion(ks(["cmd+n", "cmd+up", "cmd+[", "cmd+]", "cmd+1", "cmd+2", "cmd+3", "cmd+4"]))
            if scratch { set.formUnion(ks(["cmd+o", "cmd+down", "return", "keypadenter", "cmd+shift+n", "cmd+i"])) }
        case "com.apple.Safari", "com.google.Chrome":
            set.formUnion(ks(["cmd+n", "cmd+t", "cmd+[", "cmd+]", "cmd+r"]))
        case "com.apple.systempreferences":
            set.formUnion(ks(["cmd+[", "cmd+]"]))
        case "com.apple.iCal":
            set.formUnion(ks(["cmd+t", "cmd+left", "cmd+right", "cmd+1", "cmd+2", "cmd+3", "cmd+4"]))
        case "com.apple.TextEdit":
            set.formUnion(ks(["cmd+n"]))
            if textEditEditable { set.formUnion(ks(["cmd+b", "cmd+i", "cmd+u", "cmd+shift+[", "cmd+shift+]", "cmd+shift+\\"])) }
            if scratch { set.formUnion(ks(["cmd+s"])) }
            if textEditEditable && textEditReturnOK { set.formUnion(ks(["return", "keypadenter"])) }
        case "com.apple.Notes", "com.apple.reminders":
            if inTestContainer { set.formUnion(ks(["cmd+n", "return", "tab"])) }
        case "com.apple.Terminal":
            set.formUnion(ks(["cmd+n"]))
        default: break
        }
        return set
    }

    static func normalizedLabel(_ t: Target) -> String {
        t.label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().replacingOccurrences(of: "\u{2019}", with: "'")
    }

    static func roleHasAny(_ t: Target, _ tokens: Set<String>) -> Bool {
        !Set(SafetyPolicy.tokens(t.role)).isDisjoint(with: tokens)
    }

    /// Labels that a per-app table lets past the word list.
    static func isExempt(_ t: Target, front: String, rules: AppRules?, screen: ScreenSnapshot?) -> Bool {
        let label = normalizedLabel(t)
        if let rules, rules.exactAllow.contains(label) { return true }
        // System Settings: a sidebar entry (known pane name), whatever its role, but never a toggle or other value control.
        if front == "com.apple.systempreferences", settingsPaneNames.contains(label),
           !settingsValueRoleTokens.contains(where: t.role.lowercased().contains) { return true }
        // TextEdit: "Don't Save" / "Delete" in the close sheet, only for an untitled, never-saved document.
        if front == "com.apple.TextEdit", ["don't save", "delete"].contains(label),
           let title = screen?.windowTitle,
           title.range(of: #"^untitled( \d+)?( [—–-] edited)?$"#, options: [.regularExpression, .caseInsensitive]) != nil {
            return true
        }
        return false
    }

    static func isUnderScratch(_ path: String?) -> Bool {
        guard let path, !path.isEmpty, !path.contains("..") else { return false }
        let std = (path as NSString).standardizingPath
        return std.contains("/vector/app/tmp/") || std.hasSuffix("/vector/app/tmp")
    }

    private static let settingsControlRoles = ["switch", "checkbox", "toggle", "slider", "popup", "menubutton",
                                               "stepper", "incrementor", "colorwell"]

    private static func systemSettingsRule(_ action: Action, pressed: Target?, screen: ScreenSnapshot?) -> String? {
        func searchLike(_ t: Target) -> Bool {
            t.role.lowercased().contains("searchfield") || t.label.lowercased().contains("search")
        }
        switch action {
        case .press:
            if let t = pressed, settingsControlRoles.contains(where: t.role.lowercased().contains) {
                return deny("System Settings is navigation only: not pressing the \(t.role) \"\(t.label)\"")
            }
        case .setValue(let ref, _):
            if let t = screen?.target(ref: ref), searchLike(t) { return nil }
            return deny("System Settings is navigation only: not changing values")
        case .typeText:
            if let f = screen?.targets.first(where: { $0.isFocused }), searchLike(f) { return nil }
            return deny("System Settings is navigation only: typing only into the search field")
        default: break
        }
        return nil
    }
}

/// Appends one JSON line per guard decision to a file (default app/logs/guard.jsonl).
public final class GuardLog: @unchecked Sendable {
    public let url: URL
    private let lock = NSLock()
    public init(url: URL) { self.url = url }

    public static func standard() -> GuardLog {
        GuardLog(url: VectorConfig.fromEnvironment().logsDirectory.appendingPathComponent("guard.jsonl"))
    }

    public func append(kind: String, action: Action, reason: String, app: String?, mode: String = "safe", command: String? = nil,
                       date: Date = Date()) {
        let entry: [String: Any] = [
            "time": ISO8601DateFormatter().string(from: date), "kind": kind, "mode": mode, "action": action.name,
            "arguments": action.jsonString, "reason": reason, "app": app ?? "", "command": command ?? "",
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: entry, options: [.sortedKeys, .withoutEscapingSlashes]) else { return }
        lock.lock(); defer { lock.unlock() }
        let fm = FileManager.default
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !fm.fileExists(atPath: url.path) { fm.createFile(atPath: url.path, contents: nil) }
        guard let h = try? FileHandle(forWritingTo: url) else { return }
        defer { try? h.close() }
        _ = try? h.seekToEnd()
        try? h.write(contentsOf: data + Data("\n".utf8))
    }
}
