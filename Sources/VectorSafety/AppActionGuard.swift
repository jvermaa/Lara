import Foundation
import VectorCore

/// Safe-mode rules for the scripted app actions (open_url, calendar writes) and the Spotify web player.
/// Pure, no I/O. Called from `HardGuard.evaluate` (safe / test mode only; owner mode uses `IntentCheck` instead).
/// Also files, menus, the web-page actions and the Notes / Reminders / Terminal / Preview raw-input rules.
extension HardGuard {
    /// The one calendar safe mode writes to (the calendar executor creates it when missing).
    public static let testCalendarName = "Assistant Test"
    /// Notes folder / Reminders list where raw input is allowed in safe mode.
    public static let testContainerName = "Vector Test"

    /// Safe mode: calendar events are created, edited and deleted only in "Assistant Test".
    public static func calendarWriteAllowed(calendarName: String?) -> Bool { calendarName == testCalendarName }

    /// nil = no objection. Otherwise a "hard guard:" reason. Rules are keyed on the arguments as well as the action, so
    /// they hold for whatever a module names its action: any "path"/"to"/"in" argument is a file location.
    public static func appActionRule(_ action: Action, screen: ScreenSnapshot? = nil, context: GuardContext? = nil) -> String? {
        switch action {
        case .openURL(let url, let browser):
            if let b = browser, !["safari", "google chrome", "chrome"].contains(b.lowercased()) {
                return deny("open_url only drives Safari or Google Chrome, not \"\(b)\"")
            }
            return urlVisitRule(url)
        case .quitApp:
            return deny("quitting apps is not allowed in safe mode")
        case .calendarAddEvent(let f), .calendarEditEvent(_, _, let f):
            if let i = f.invitees, !i.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return deny("I can't invite people (an invitation emails them)")
            }
            if let c = f.calendar, !c.isEmpty, !calendarWriteAllowed(calendarName: c) {
                return deny("calendar events are only written in \"\(testCalendarName)\", not \"\(c)\"")
            }
            return nil
        case .file(let op, let args):
            return fileRule(op: op, arguments: args)
        case .menu(let path):
            return menuRule(path, screen: screen, context: context)
        case .web(let op, let args):
            return webRule(op: op, arguments: args, screen: screen, context: context)
        default:
            // Unknown or future actions carrying a file location: writes only under app/tmp.
            let args = action.arguments
            for key in ["path", "to", "in"] {
                if let p = args[key]?.stringValue, let r = absolutePathWriteRule(p) { return r }
            }
            return nil
        }
    }

    // MARK: Files

    /// File actions that only look (never change anything).
    public static let readOnlyFileOps: Set<String> = ["read_file", "list_folder", "find_files", "reveal_file", "open_file"]
    /// Opening one of these runs code or installs something.
    static let executableExtensions: Set<String> = ["app", "command", "sh", "zsh", "bash", "tool", "pkg", "mpkg", "dmg", "terminal",
                                                    "workflow", "scpt", "applescript", "scptd", "jar", "py", "rb", "pl", "action",
                                                    "prefpane", "mobileconfig", "kext", "plugin", "webloc", "inetloc"]
    static let secretDirs = ["/.ssh", "/.gnupg", "/.aws", "/.config/gcloud", "/.kube", "/.docker", "/.netrc", "/Library/Keychains"]
    static let secretNames = ["password", "passwd", "secret", "credential", "token", "id_rsa", "id_ed25519", ".pem", ".p12",
                              ".key", "keychain", ".env", "wallet"]

    static func standardized(_ raw: String) -> String? {
        var p = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if p.hasPrefix("file://") { p = URL(string: p)?.path ?? p }
        if p.hasPrefix("~") { p = (p as NSString).expandingTildeInPath }
        guard p.hasPrefix("/") else { return nil }
        if p.split(separator: "/").contains("..") { return nil }
        return (p as NSString).standardizingPath
    }

    /// Safe-mode writes: only inside .../vector/app/tmp. Takes an absolute path (a "~" or file:// prefix is expanded).
    public static func fileWriteAllowed(path: String) -> Bool {
        guard let p = standardized(path) else { return false }
        return isUnderScratch(p)
    }

    /// Safe-mode reads: inside the home folder (or app/tmp), never ~/Library, key folders or secret-looking files.
    public static func fileReadAllowed(path: String) -> Bool {
        guard let p = standardized(path) else { return false }
        if isUnderScratch(p) { return true }
        let home = NSHomeDirectory()
        guard p == home || p.hasPrefix(home + "/") else { return false }
        let rel = String(p.dropFirst(home.count))
        if rel.hasPrefix("/Library") || secretDirs.contains(where: { rel.hasPrefix($0) || rel.contains($0 + "/") || rel.hasSuffix($0) }) {
            return false
        }
        let name = (p as NSString).lastPathComponent.lowercased()
        return !secretNames.contains(where: name.contains)
    }

    /// An absolute (or ~) location outside app/tmp. Relative or spoken places ("Desktop/notes") are resolved by the file
    /// executor, which roots them under app/tmp/owner-proof during tests and checks the resolved path itself.
    static func absolutePathWriteRule(_ raw: String) -> String? {
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t.hasPrefix("/") || t.hasPrefix("~") || t.hasPrefix("file:") else { return nil }
        return fileWriteAllowed(path: t) ? nil : deny("in safe mode files may only be changed inside vector/app/tmp, not \(t)")
    }

    static func fileRule(op: String, arguments: [String: JSONValue]) -> String? {
        let locations = ["path", "to", "in"].compactMap { arguments[$0]?.stringValue }.filter { !$0.isEmpty }
        if readOnlyFileOps.contains(op) {
            for raw in locations {
                let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard t.hasPrefix("/") || t.hasPrefix("~") || t.hasPrefix("file:") else { continue }
                if !fileReadAllowed(path: t) { return deny("\(t) is outside the home folder or in a private or key folder") }
            }
            if op == "open_file" {
                for raw in locations {
                    let ext = (raw as NSString).pathExtension.lowercased()
                    if executableExtensions.contains(ext) { return deny("opening .\(ext) files runs or installs something") }
                }
                if let app = arguments["app"]?.stringValue, ["terminal", "script editor", "automator", "iterm"].contains(app.lowercased()) {
                    return deny("files are not opened with \(app)")
                }
            }
            return nil
        }
        for raw in locations { if let r = absolutePathWriteRule(raw) { return r } }
        return nil
    }

    // MARK: Menus

    /// Safe mode: menus that only show or move (View, Window, Go, Help, History, Bookmarks) and Edit > Copy / Select All /
    /// Find. Anything else needs the app's own rules, so it is refused.
    static func menuRule(_ path: String, screen: ScreenSnapshot?, context: GuardContext?) -> String? {
        let parts = path.split(whereSeparator: { $0 == ">" || $0 == "→" || $0 == "/" })
            .map { $0.trimmingCharacters(in: .whitespaces).lowercased().replacingOccurrences(of: "…", with: "").replacingOccurrences(of: "...", with: "") }
            .filter { !$0.isEmpty }
        guard let top = parts.first else { return deny("cannot read the menu path \"\(path)\"") }
        if let hit = riskyMatch([path]) { return deny("menu item \"\(path)\" looks like \"\(hit)\"") }
        let leaf = parts.last ?? top
        let viewOnly: Set<String> = ["view", "window", "go", "help", "history", "bookmarks"]
        let editOK: Set<String> = ["copy", "select all", "find", "find next", "find previous"]
        let leafWords = Set(SafetyPolicy.tokens(leaf))
        let writeWords: Set<String> = ["save", "export", "print", "quit", "close", "new", "duplicate", "rename", "move", "paste",
                                       "cut", "undo", "redo", "import", "open", "clear", "run", "execute", "install"]
        if viewOnly.contains(top), leafWords.isDisjoint(with: writeWords.subtracting(["close", "new", "open"])) { return nil }
        if top == "edit", editOK.contains(leaf) { return nil }
        return deny("in safe mode only the View, Window, Go and Help menus (and Edit > Copy, Select All, Find) are used, not \"\(path)\"")
    }

    // MARK: Web pages (second layer behind VectorBrowser's own Swift-side rules)

    static func webRule(op: String, arguments: [String: JSONValue], screen: ScreenSnapshot?, context: GuardContext?) -> String? {
        let url = pageURL(screen, context)
        let local = isLocalURL(url)
        let text = arguments["text"]?.stringValue ?? ""
        switch op {
        case "web_type", "web_select":
            if !local { return deny("typing into a non-local page is not allowed") }
            return nil
        case "web_click":
            if local { return nil }
            if let hit = riskyMatch([text]) { return deny("\"\(text)\" looks like \"\(hit)\"") }
            let words = Set(SafetyPolicy.tokens(text))
            if let w = words.first(where: urlActionWords.contains) { return deny("\"\(text)\" looks like an action (\"\(w)\")") }
            if isSpotify(url), !words.isDisjoint(with: spotifyPressDeny) { return deny("\"\(text)\" is not a play control") }
            return nil
        case "web_tab":
            if arguments["op"]?.stringValue == "new", let u = arguments["url"]?.stringValue, !u.isEmpty, !isLocalURL(u) {
                return urlVisitRule(u)
            }
            return nil
        default:
            return nil     // read, find, scroll, back, forward, reload
        }
    }

    /// Safe mode, non-local page: a link (role says link) whose label and target URL are a read-only visit.
    static func remoteLinkAllowed(_ t: Target) -> Bool {
        guard t.role.lowercased().contains("link"), !SafetyPolicy.isSecure(t) else { return false }
        let words = Set(SafetyPolicy.tokens(t.label))
        if !words.isDisjoint(with: urlActionWords) || riskyMatch([t.label]) != nil { return false }
        if words.contains("sign") || words.contains("log") { return false }
        if let v = t.value, v.hasPrefix("http") || v.contains("://") { return urlVisitRule(v) == nil }
        return true
    }

    // MARK: Notes, Reminders, Terminal, Preview

    /// `echo` of plain words and punctuation, optionally ending in one Return: the only thing typed into Terminal.
    static func isHarmlessEcho(_ t: String) -> Bool {
        t.range(of: #"^echo [A-Za-z0-9 ,.:!?'-]+\n?$"#, options: .regularExpression) != nil
    }

    static func extraAppRule(_ action: Action, front: String, frontName: String, inTestContainer: Bool, terminalEcho: Bool,
                             screen: ScreenSnapshot?) -> String? {
        switch front {
        case "com.apple.Notes", "com.apple.reminders":
            if !inTestContainer {
                if case .scroll = action { return nil }
                return deny("in \(frontName) only the \"\(testContainerName)\" \(front == "com.apple.Notes" ? "folder" : "list") may be changed")
            }
            return nil
        case "com.apple.Terminal":
            switch action {
            case .typeText: return terminalEcho ? nil : deny("in Terminal only a plain `echo` line may be typed")
            case .press, .setValue: return deny("Terminal controls are not pressed")
            default: return nil
            }
        case "com.apple.Preview":
            switch action {
            case .typeText, .setValue: return deny("Preview is for viewing: no typing or markup")
            case .press(let ref):
                if let t = screen?.target(ref: ref) {
                    let words = Set(SafetyPolicy.tokens(t.label))
                    let editing: Set<String> = ["markup", "annotate", "sign", "signature", "export", "save", "rotate", "crop",
                                                "adjust", "insert", "highlight", "redact", "print", "edit", "draw", "text", "shapes"]
                    if !words.isDisjoint(with: editing) { return deny("Preview is for viewing: not pressing \"\(t.label)\"") }
                }
                return nil
            default: return nil
            }
        default:
            return nil
        }
    }

    /// Words in a URL path that make a GET more than a read-only visit.
    static let urlActionWords: Set<String> = ["logout", "signout", "unsubscribe", "checkout", "purchase", "buy", "pay",
                                              "payment", "payments", "delete", "remove", "cancel", "billing", "subscribe",
                                              "premium", "upgrade", "account", "settings", "password"]

    /// A read-only visit: http(s) only, a real host, no user or password in the URL, no action-looking path.
    public static func urlVisitRule(_ raw: String) -> String? {
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return deny("no URL given") }
        if t.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.contains($0) || CharacterSet.controlCharacters.contains($0) }) {
            return deny("the URL has spaces or control characters")
        }
        guard let c = URLComponents(string: t), let scheme = c.scheme?.lowercased() else {
            return deny("cannot read the URL \"\(t)\"")
        }
        guard scheme == "http" || scheme == "https" else { return deny("only http and https pages may be opened, not \(scheme):") }
        guard let host = c.host, !host.isEmpty else { return deny("the URL has no host") }
        if c.user != nil || c.password != nil || (c.percentEncodedHost ?? "").contains("@") {
            return deny("URLs carrying a user name or password are not opened")
        }
        let isSpotifySearch = host.lowercased() == "open.spotify.com" && c.path.lowercased().hasPrefix("/search/")
        if !isSpotifySearch {
            let words = SafetyPolicy.tokens(c.path + " " + (c.query ?? ""))
            if let w = words.first(where: urlActionWords.contains) { return deny("the URL looks like an action (\"\(w)\"), not a visit") }
            if words.contains("log") || words.contains("sign"),
               words.contains("out") || words.contains("in") || words.contains("up") {
                return deny("the URL is a sign-in or sign-out page")
            }
        }
        return nil
    }

    /// Spotify web player controls that may be pressed in safe mode: play/pause/next/previous/shuffle and a track's or
    /// result's Play button. Never premium/upgrade, follow, like, add/remove, account, login, nor plain navigation.
    static let spotifyPressAllow: Set<String> = ["play", "pause", "next", "previous", "skip", "shuffle"]
    static let spotifyPressDeny: Set<String> = [
        "add", "create", "new", "like", "liked", "follow", "unfollow", "save", "edit", "upload", "download", "queue", "connect",
        "premium", "upgrade", "subscribe", "buy", "purchase", "remove", "delete", "account", "settings", "profile", "login",
        "log", "sign", "signup", "install", "share", "report", "block", "invite", "collaborator", "credit",
        "pay", "payment", "trial", "send",
    ]

    /// True when a press on open.spotify.com may go ahead (and skip the generic word list: "Enable shuffle" is fine).
    public static func spotifyPressAllowed(_ t: Target) -> Bool {
        let role = t.role.lowercased()
        if role.contains("text") || role.contains("search") || role.contains("combo") { return false }
        if SafetyPolicy.isSecure(t) { return false }
        let words = Set(SafetyPolicy.tokens(t.label))
        return !words.isDisjoint(with: spotifyPressAllow) && words.isDisjoint(with: spotifyPressDeny)
    }
}
