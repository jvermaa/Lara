import Foundation
import AppKit
import VectorCore

/// Carries out open_url and the web_ actions in Safari and Google Chrome: follow links and press buttons by their
/// text, type into fields (React-safe input events) and submit with Enter, dropdowns/checkboxes/radios, scroll the
/// page or an inner area, find text, read the page, back/forward/reload, tabs. Each step waits for the page to load
/// before it reports, so the next step sees the new page.
///
/// Safe mode (`BrowserHardGuard.isEnabled`): decided HERE, in Swift, from the tab URL the browser reports over
/// Apple Events, before any script reaches the page (the page's own JavaScript could tamper with an in-page check).
/// On a non-local page web_type and web_select are refused, and web_click only follows a plain http(s) link whose
/// URL is a read-only visit and whose text is not a submit/buy/sign-in-like word: the link is followed by setting
/// the tab URL over Apple Events, never by a click in the page. The page scripts check again as a second layer.
/// Password and payment fields are never touched in either mode.
public final class WebActions: ActionExecutor {
    /// Longest wait for a page to finish loading after an action (seconds).
    public var loadTimeout: TimeInterval = 8
    /// Most page text one web_read returns to the model (characters).
    public var readLimit = 2400

    private var last: BrowserKind?
    /// Tab URLs this process opened (safe mode closes only these and local tabs).
    private var opened: Set<String> = []

    public init() {}

    public func canExecute(_ action: Action) -> Bool {
        switch action {
        case .openURL, .web: return true
        default: return false
        }
    }

    public func execute(_ action: Action, screen: ScreenSnapshot?) async -> ActionResult {
        let start = Date()
        let (ok, msg): (Bool, String)
        switch action {
        case .openURL(let url, let browser): (ok, msg) = await openURL(url, browser: browser)
        case .web(let op, let a): (ok, msg) = await web(op, a)
        default: (ok, msg) = (false, "not a web action")
        }
        return ActionResult(action: action, ok: ok, message: msg, startedAt: start, finishedAt: Date())
    }

    // MARK: - open_url

    private func openURL(_ raw: String, browser: String?) async -> (Bool, String) {
        let url = Self.normalize(raw)
        if BrowserHardGuard.isEnabled, BrowserHardGuard.classify(url: url) != .local, let why = Self.visitRule(url) { return (false, why) }
        let kind = Self.kind(named: browser) ?? BrowserKind.frontmost() ?? last ?? Self.defaultBrowser()
        last = kind
        let runner = AppleEventScriptRunner(kind: kind)
        do {
            if NSRunningApplication.runningApplications(withBundleIdentifier: kind.bundleID).isEmpty {
                guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: kind.bundleID), let u = URL(string: url) else {
                    return (false, "\(kind.appName) is not installed")
                }
                let cfg = NSWorkspace.OpenConfiguration(); cfg.activates = true
                _ = try await NSWorkspace.shared.open([u], withApplicationAt: app, configuration: cfg)
            } else {
                let front = await tabInfo(runner)
                // Reuse a blank tab or one this assistant opened; otherwise keep the owner's page and open a new tab.
                if let f = front, f.url.isEmpty || Self.blank(f.url) || opened.contains(f.url) {
                    _ = try await runner.handler("seturl_", [url])
                } else {
                    _ = try await runner.handler("newtab_", [url])
                }
                activate(kind)
            }
        } catch { return (false, "could not open \(url) in \(kind.appName): \(error)") }
        let page = await waitForURL(runner, like: url)
        guard let page else { return (false, "\(kind.appName) did not show \(url) within \(Int(loadTimeout)) s") }
        opened.insert(page.url)
        return (true, "Opened \(Self.describe(page)) in \(kind.appName)")
    }

    // MARK: - web_

    private func web(_ op: String, _ a: [String: JSONValue]) async -> (Bool, String) {
        guard let kind = BrowserKind.frontmost() ?? last ?? Self.runningBrowser() else {
            return (false, "no Safari or Chrome window is open")
        }
        last = kind
        let runner = AppleEventScriptRunner(kind: kind)
        // A busy page can hold the first Apple event past the short limit: ask once more, longer, before saying no window.
        var info = await tabInfo(runner)
        if info == nil { info = await tabInfo(runner, timeout: 4) }
        guard let tab = info else { return (false, "\(kind.appName) has no window open") }
        let guarded = BrowserHardGuard.isEnabled && BrowserHardGuard.classify(url: tab.url) != .local
        func str(_ k: String) -> String? {
            guard let s = a[k]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
            return s
        }

        switch op {
        case "web_back", "web_forward", "web_reload":
            let how = op == "web_back" ? "back" : op == "web_forward" ? "forward" : "reload"
            let token = Self.token()
            if case .failure(let e) = await page(runner, ["op": "nav", "how": how, "token": token]) { return (false, e) }
            let p = await waitForLoad(runner, token: token, from: tab.url, expectNav: true)
            if how != "reload", p.url == tab.url, !p.navigated { return (false, "there is no page to go \(how) to") }
            return (true, (how == "reload" ? "Reloaded " : "Went \(how) to ") + Self.describe(p))

        case "web_click":
            guard let text = str("text") else { return (false, "web_click needs the text of a link or button") }
            let r: [String: Any]
            switch await page(runner, ["op": "resolve", "text": text]) {
            case .failure(let e): return (false, e)
            case .success(let o): r = o
            }
            guard (r["ok"] as? Bool) == true, let id = r["id"] as? String, let nonce = r["page"] as? String else {
                let seen = ((r["visible"] as? [String]) ?? []).map { BrowserSanitizer.label($0, limit: 40) }
                return (false, "no link or button like \"\(BrowserSanitizer.clean(text, limit: 60))\" on the page"
                        + (seen.isEmpty ? "" : "; visible: " + seen.joined(separator: ", ")))
            }
            let label = BrowserSanitizer.label((r["label"] as? String) ?? text, limit: 60)
            let href = (r["href"] as? String) ?? ""
            let isLink = (r["tag"] as? String) == "A" && (href.hasPrefix("http://") || href.hasPrefix("https://") || href.hasPrefix("file:"))
            if (r["pay"] as? Bool) == true { return (false, "hard guard: password and payment fields are never touched") }
            let token = Self.token()
            if guarded || (isLink && (r["target"] as? String) == "_blank") {
                // Follow the link by its URL over Apple Events (no click in the page).
                guard isLink, (r["submit"] as? Bool) != true else {
                    return (false, "hard guard: on a non-local page only links can be followed (\(label) is a button)")
                }
                if guarded {
                    if let w = Self.riskyWord(label) { return (false, "hard guard: \"\(label)\" looks like an action (\(w)), not a link to read") }
                    if BrowserHardGuard.classify(url: href) != .local, let why = Self.visitRule(href) { return (false, why) }
                }
                let newTab = (r["target"] as? String) == "_blank"
                if !newTab { _ = await page(runner, ["op": "mark", "token": token]) }
                do { _ = try await runner.handler(newTab ? "newtab_" : "seturl_", [href]) }
                catch { return (false, "could not open the link: \(error)") }
                let p = newTab ? (await waitForURL(runner, like: href) ?? tab) : await waitForLoad(runner, token: token, from: tab.url, expectNav: true)
                if newTab { opened.insert(p.url) }
                return (true, "Followed link \(label) " + (newTab ? "in a new tab: " : "to ") + Self.describe(p))
            }
            switch await page(runner, ["op": "activate", "id": id, "page": nonce, "token": token, "guard": BrowserHardGuard.isEnabled]) {
            case .failure(let e): return (false, e)
            case .success(let o) where (o["ok"] as? Bool) != true: return (false, BrowserSanitizer.clean((o["msg"] as? String) ?? "click failed", limit: 160))
            default: break
            }
            let expect = (isLink && (r["sameDoc"] as? Bool) != true) || (r["submit"] as? Bool) == true
            let p = await waitForLoad(runner, token: token, from: tab.url, expectNav: expect)
            return (true, "Clicked \(label)" + (p.navigated || p.url != tab.url ? "; now on " + Self.describe(p) : ""))

        case "web_type":
            guard let text = a["text"]?.stringValue else { return (false, "web_type needs text") }
            if guarded { return (false, "hard guard: typing into a non-local web page is not allowed in test mode") }
            let submit = a["submit"].map { $0 == .bool(true) || $0.stringValue == "true" } ?? false
            let token = Self.token()
            var args: [String: Any] = ["op": "type", "text": text, "submit": submit, "token": token, "guard": BrowserHardGuard.isEnabled]
            if let f = str("field") { args["field"] = f }
            let o: [String: Any]
            switch await page(runner, args) {
            case .failure(let e): return (false, e)
            case .success(let x): o = x
            }
            guard (o["ok"] as? Bool) == true else { return (false, BrowserSanitizer.clean((o["msg"] as? String) ?? "could not type", limit: 160)) }
            let field = BrowserSanitizer.label((o["label"] as? String) ?? "", limit: 50)
            var msg = "Typed \"\(BrowserSanitizer.clean(text, limit: 80))\" into " + (field.isEmpty ? "the field" : "field \(field)")
            if (o["matches"] as? Bool) == false { msg += " (the field shows something else now)" }
            if submit {
                let p = await waitForLoad(runner, token: token, from: tab.url, expectNav: (o["nav"] as? Bool) == true)
                msg += " and pressed Enter" + (p.navigated || p.url != tab.url ? "; now on " + Self.describe(p) : "")
            }
            return (true, msg)

        case "web_select":
            guard let value = str("value") else { return (false, "web_select needs a value") }
            if guarded { return (false, "hard guard: changing a form on a non-local web page is not allowed in test mode") }
            var args: [String: Any] = ["op": "select", "value": value, "guard": BrowserHardGuard.isEnabled]
            if let f = str("field") { args["field"] = f }
            return await simple(runner, args)

        case "web_scroll":
            var args: [String: Any] = ["op": "scroll", "direction": str("direction") ?? "down"]
            if let ar = str("area") { args["area"] = ar }
            return await simple(runner, args)

        case "web_find":
            guard let text = str("text") else { return (false, "web_find needs text") }
            switch await page(runner, ["op": "find", "text": text]) {
            case .failure(let e): return (false, e)
            case .success(let o):
                let n = (o["count"] as? Int) ?? 0
                let q = BrowserSanitizer.clean(text, limit: 60)
                if n == 0 { return (true, "\"\(q)\" is not on this page") }
                let snip = BrowserSanitizer.label((o["snippet"] as? String) ?? "", limit: 160)
                return (true, "Found \"\(q)\": match \((o["index"] as? Int) ?? 1) of \(n), shown and selected. Context: \(snip)")
            }

        case "web_read":
            switch await page(runner, ["op": "read"], timeout: 4) {
            case .failure(let e): return (false, e)
            case .success(let o): return (true, readMessage(o, query: str("query")))
            }

        case "web_tab":
            return await tabOp(runner, kind, op: str("op") ?? "list", title: str("title"), url: str("url"), current: tab)

        default:
            return (false, "unknown web action \(op)")
        }
    }

    private func simple(_ runner: AppleEventScriptRunner, _ args: [String: Any]) async -> (Bool, String) {
        switch await page(runner, args) {
        case .failure(let e): return (false, e)
        case .success(let o): return ((o["ok"] as? Bool) == true, BrowserSanitizer.clean((o["msg"] as? String) ?? "", limit: 160))
        }
    }

    /// Page text for the model: each line cleaned, instruction-looking lines quoted, capped, fenced as untrusted data.
    private func readMessage(_ o: [String: Any], query: String?) -> String {
        var lines = (o["lines"] as? [String]) ?? []
        if let q = query {
            // Lines with the asked-about words first, then the page from the top.
            let words = q.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init).filter { $0.count >= 3 }
            let hits = lines.filter { l in let ll = l.lowercased(); return words.contains { ll.contains($0) } }.prefix(12)
            lines = Array(hits) + lines
        }
        if let d = o["description"] as? String, !d.isEmpty { lines.insert(d, at: 0) }
        var out: [String] = [], used = 0
        for l in lines {
            let c = BrowserSanitizer.label(l, limit: 400)
            if c.isEmpty || out.contains(c) { continue }
            if used + c.count > readLimit { break }
            out.append(c); used += c.count + 1
        }
        let total = (o["total"] as? Int) ?? used
        let title = BrowserSanitizer.label((o["title"] as? String) ?? "", limit: BrowserSanitizer.maxTitle)
        let host = URL(string: (o["url"] as? String) ?? "")?.host ?? "this page"
        return "Text of \(title) (\(host)), \(used) of \(total) characters. Answer from it with say.\n"
            + BrowserSanitizer.wrap(out.joined(separator: "\n"), source: host)
    }

    // MARK: - Tabs

    private func tabOp(_ runner: AppleEventScriptRunner, _ kind: BrowserKind, op: String, title: String?, url: String?,
                       current: Page) async -> (Bool, String) {
        let tabs: [(index: Int, title: String, url: String)]
        var front = 0
        do {
            let lines = try await runner.handler("tabs_").split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            front = Int(lines.first ?? "") ?? 0
            tabs = lines.dropFirst().compactMap { l in
                let f = l.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
                guard f.count == 3, let i = Int(f[0]) else { return nil }
                return (i, f[1], f[2])
            }
        } catch { return (false, "could not read the tabs of \(kind.appName): \(error)") }
        func show(_ t: (index: Int, title: String, url: String)) -> String { Self.describe(Page(url: t.url, title: t.title)) }
        func find(_ want: String) -> (index: Int, title: String, url: String)? {
            let w = want.lowercased()
            return tabs.first { $0.title.lowercased() == w } ?? tabs.first { $0.title.lowercased().contains(w) }
                ?? tabs.first { (URL(string: $0.url)?.host ?? "").lowercased().contains(w.replacingOccurrences(of: " ", with: "")) }
        }
        switch op {
        case "list":
            let list = tabs.map { "\($0.index). " + show($0) + ($0.index == front ? " (front)" : "") }
            return (true, "Tabs in \(kind.appName):\n" + BrowserSanitizer.wrap(list.joined(separator: "\n"), source: kind.appName))
        case "switch":
            guard let w = title, let t = find(w) else { return (false, "no tab like \"\(BrowserSanitizer.clean(title ?? "", limit: 60))\"") }
            do { _ = try await runner.handler("settab_", [t.index]) } catch { return (false, "could not switch tabs: \(error)") }
            activate(kind)
            return (true, "Switched to tab " + show(t))
        case "close":
            let t: (index: Int, title: String, url: String)?
            if let w = title { t = find(w) } else { t = tabs.first { $0.index == front } }
            guard let t else { return (false, "no tab like \"\(BrowserSanitizer.clean(title ?? "", limit: 60))\"") }
            if BrowserHardGuard.isEnabled, BrowserHardGuard.classify(url: t.url) != .local, !opened.contains(t.url) {
                return (false, "hard guard: in test mode only local tabs or tabs the assistant opened are closed")
            }
            do { _ = try await runner.handler("closetab_", [t.index]) } catch { return (false, "could not close the tab: \(error)") }
            return (true, "Closed tab " + show(t))
        case "new":
            let u = url.map(Self.normalize) ?? ""
            if !u.isEmpty, BrowserHardGuard.isEnabled, BrowserHardGuard.classify(url: u) != .local, let why = Self.visitRule(u) { return (false, why) }
            do { _ = try await runner.handler("newtab_", [u]) } catch { return (false, "could not open a tab: \(error)") }
            activate(kind)
            guard !u.isEmpty else { return (true, "Opened a new tab in \(kind.appName)") }
            let p = await waitForURL(runner, like: u) ?? Page(url: u, title: "")
            opened.insert(p.url)
            return (true, "Opened a new tab with " + Self.describe(p))
        default:
            return (false, "web_tab op is new, switch, close or list")
        }
    }

    // MARK: - Page plumbing

    struct Page { var url: String; var title: String; var navigated = false }

    /// A page script's JSON answer, or why there was none.
    enum Reply { case success([String: Any]), failure(String) }

    private func tabInfo(_ runner: AppleEventScriptRunner, timeout: TimeInterval = 1.5) async -> Page? {
        guard let s = try? await runner.handler("tabinfo_", timeout: timeout), !s.isEmpty else { return nil }
        let parts = s.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        return Page(url: parts.first ?? "", title: parts.count > 1 ? parts[1] : "")
    }

    private func page(_ runner: AppleEventScriptRunner, _ args: [String: Any], timeout: TimeInterval = 2.5) async -> Reply {
        guard let data = try? JSONSerialization.data(withJSONObject: args, options: [.sortedKeys]),
              let json = String(data: data, encoding: .utf8) else { return .failure("bad arguments") }
        let safe = json.replacingOccurrences(of: "\u{2028}", with: "\\u2028").replacingOccurrences(of: "\u{2029}", with: "\\u2029")
        do {
            let out = try await runner.run(js: WebScripts.op(safe), timeout: timeout)
            guard let d = out.data(using: .utf8), let o = try JSONSerialization.jsonObject(with: d) as? [String: Any] else {
                return .failure("the page gave no answer (is JavaScript from Apple Events allowed in \(runner.kind.appName)?)")
            }
            return .success(o)
        } catch { return .failure("\(error)") }
    }

    /// After an action: wait until the page that set `token` is replaced and the new one has loaded. When no
    /// navigation is expected, a short settle is enough (in-page changes, single-page apps).
    private func waitForLoad(_ runner: AppleEventScriptRunner, token: String, from: String, expectNav: Bool) async -> Page {
        let t0 = Date()
        let limit = expectNav ? loadTimeout : 1.0
        var lastSeen = Page(url: from, title: "")
        try? await Task.sleep(nanoseconds: 150_000_000)
        while Date().timeIntervalSince(t0) < limit {
            if case .success(let o) = await page(runner, ["op": "navstate", "token": token], timeout: 1.5) {
                let url = (o["url"] as? String) ?? from, rs = (o["rs"] as? String) ?? ""
                let same = (o["same"] as? Bool) ?? true
                lastSeen = Page(url: url, title: (o["title"] as? String) ?? "", navigated: !same)
                let elapsed = Date().timeIntervalSince(t0)
                if !same && (rs == "complete" || (rs == "interactive" && elapsed > 3)) { return lastSeen }
                if same && url != from && elapsed > 0.5 { return lastSeen }        // pushState navigation
                if same && !expectNav && elapsed > 0.6 { return lastSeen }
                if same && expectNav && elapsed > 2.5 { return lastSeen }          // nothing happened
            }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        return lastSeen
    }

    /// After setting a tab URL: wait until the tab shows that site and has loaded.
    private func waitForURL(_ runner: AppleEventScriptRunner, like url: String) async -> Page? {
        let t0 = Date()
        let wantHost = Self.host(url)
        var seen: Page?
        while Date().timeIntervalSince(t0) < loadTimeout {
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard let p = await tabInfo(runner), !p.url.isEmpty, !Self.blank(p.url) else { continue }
            guard Self.host(p.url) == wantHost || url.hasPrefix("file:") && p.url.hasPrefix("file:") else { continue }
            seen = p
            if runner.kind == .chrome, let l = try? await runner.handler("loading_", timeout: 1), l == "true" { continue }
            if case .success(let o) = await page(runner, ["op": "navstate", "token": ""], timeout: 1.5) {
                let rs = (o["rs"] as? String) ?? ""
                if rs == "complete" || (rs == "interactive" && Date().timeIntervalSince(t0) > 3) {
                    return Page(url: (o["url"] as? String) ?? p.url, title: (o["title"] as? String) ?? p.title, navigated: true)
                }
            } else if Date().timeIntervalSince(t0) > 2 { return p }   // no page JavaScript: the URL is enough
        }
        return seen
    }

    private func activate(_ kind: BrowserKind) {
        NSRunningApplication.runningApplications(withBundleIdentifier: kind.bundleID).first?.activate()
    }

    // MARK: - Helpers

    static func describe(_ p: Page) -> String {
        let t = BrowserSanitizer.label(p.title, limit: BrowserSanitizer.maxTitle)
        let u = BrowserSanitizer.clean(p.url, limit: 160)
        return t.isEmpty ? u : "\(t) (\(u))"
    }

    static func token() -> String { String(UInt64.random(in: 1...UInt64.max), radix: 36) }

    static func host(_ s: String) -> String {
        var h = (URL(string: s)?.host ?? "").lowercased()
        if h.hasPrefix("www.") { h.removeFirst(4) }
        return h
    }

    static func blank(_ url: String) -> Bool {
        ["about:blank", "favorites://", "topsites://", "chrome://newtab/", "about:newtab"].contains(url.lowercased())
            || url.hasPrefix("chrome://new-tab-page")
    }

    /// "wikipedia.org" -> "https://wikipedia.org"; anything with a scheme is left alone.
    static func normalize(_ raw: String) -> String {
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.contains("://") || t.hasPrefix("file:") || t.hasPrefix("about:") { return t }
        return "https://" + t
    }

    static func kind(named name: String?) -> BrowserKind? {
        guard let n = name?.lowercased() else { return nil }
        if n.contains("chrome") { return .chrome }
        if n.contains("safari") { return .safari }
        return nil
    }

    static func runningBrowser() -> BrowserKind? {
        BrowserKind.allCases.first { !NSRunningApplication.runningApplications(withBundleIdentifier: $0.bundleID).isEmpty }
    }

    /// The system default browser if it is Safari or Chrome, else Safari.
    static func defaultBrowser() -> BrowserKind {
        guard let u = URL(string: "https://example.com"), let app = NSWorkspace.shared.urlForApplication(toOpen: u),
              let id = Bundle(url: app)?.bundleIdentifier else { return .safari }
        return BrowserKind.allCases.first { $0.bundleID == id } ?? .safari
    }

    // Mirror of the safety module's rules (VectorBrowser depends only on VectorCore).

    static func words(_ s: String) -> [String] {
        var spaced = "", prevLower = false
        for ch in s {
            if ch.isUppercase && prevLower { spaced.append(" ") }
            prevLower = ch.isLowercase || ch.isNumber
            spaced.append(ch)
        }
        return spaced.lowercased().split { !($0.isLetter || $0.isNumber) }.map(String.init)
    }

    static let actionWords: Set<String> = [
        "send", "submit", "pay", "buy", "purchase", "order", "checkout", "subscribe", "post", "publish", "share", "delete",
        "remove", "trash", "unsubscribe", "transfer", "logout", "signout", "login", "signin", "signup", "register",
        "upgrade", "premium", "download", "install", "accept", "agree", "follow", "like", "donate", "cart", "billing",
        "account", "password", "settings", "payment", "payments",
    ]

    static let urlWords: Set<String> = ["logout", "signout", "unsubscribe", "checkout", "purchase", "buy", "pay", "payment",
                                        "payments", "delete", "remove", "cancel", "billing", "subscribe", "premium", "upgrade",
                                        "account", "settings", "password"]

    /// The submit/buy/sign-in-like word in a link's text, if any.
    static func riskyWord(_ label: String) -> String? {
        let w = words(label)
        if let x = w.first(where: actionWords.contains) { return x }
        for (a, b) in [("sign", "in"), ("sign", "out"), ("sign", "up"), ("log", "in"), ("log", "out"), ("check", "out"), ("add", "to")]
        where zip(w, w.dropFirst()).contains(where: { $0 == a && $1 == b }) { return "\(a) \(b)" }
        return nil
    }

    /// A read-only visit: http(s), a real host, no user/password, no action-looking path (as HardGuard.urlVisitRule).
    static func visitRule(_ raw: String) -> String? {
        func deny(_ s: String) -> String { "hard guard: " + s }
        guard let c = URLComponents(string: raw), let scheme = c.scheme?.lowercased() else { return deny("cannot read the URL") }
        guard scheme == "http" || scheme == "https" else { return deny("only http and https pages may be opened") }
        guard let host = c.host, !host.isEmpty else { return deny("the URL has no host") }
        if c.user != nil || c.password != nil { return deny("URLs carrying a user name or password are not opened") }
        if host.lowercased() == "open.spotify.com" && c.path.lowercased().hasPrefix("/search/") { return nil }
        let w = words(c.path + " " + (c.query ?? ""))
        if let x = w.first(where: urlWords.contains) {
            return deny("the URL looks like an action (\"\(x)\"), not a visit")
        }
        if (w.contains("log") || w.contains("sign")) && (w.contains("in") || w.contains("out") || w.contains("up")) {
            return deny("the URL is a sign-in or sign-out page")
        }
        return nil
    }
}
