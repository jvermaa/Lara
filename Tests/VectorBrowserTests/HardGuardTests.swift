import XCTest
import JavaScriptCore
import VectorCore
@testable import VectorBrowser

final class HardGuardTests: XCTestCase {
    func testGuardIsOnUnlessEnvSaysOff() {
        // The test run never sets VECTOR_HARD_GUARD=off; if the environment did, these tests must not pass silently.
        XCTAssertNotEqual(ProcessInfo.processInfo.environment["VECTOR_HARD_GUARD"]?.lowercased(), "off")
        XCTAssertTrue(BrowserHardGuard.isEnabled)
    }

    func testURLClassifier() {
        let table: [(String, BrowserHardGuard.PageClass)] = [
            ("file:///Users/x/page.html", .local), ("http://localhost:8080/a", .local), ("http://127.0.0.1/", .local),
            ("http://[::1]:3000/", .local), ("https://open.spotify.com/playlist/abc", .spotify),
            ("https://example.com/", .remote), ("https://localhost.evil.com/", .remote), ("https://open.spotify.com.evil.io/", .remote),
            ("https://evil.io/open.spotify.com", .remote), ("http://127.0.0.1.evil.io/", .remote), ("about:blank", .remote),
            ("data:text/html,hi", .remote), ("", .remote), ("not a url", .remote), ("https://accounts.spotify.com/login", .remote),
        ]
        for (u, c) in table { XCTAssertEqual(BrowserHardGuard.classify(url: u), c, u) }
    }

    // MARK: the JavaScript guard, evaluated without a DOM

    private func ctx() -> JSContext {
        let c = JSContext()!
        c.exceptionHandler = { _, e in XCTFail("js exception: \(e?.toString() ?? "")") }
        c.evaluateScript(BrowserScripts.guardFunctions)
        c.evaluateScript("""
        function loc(u){ var a = new URL0(u); return a; }
        function URL0(u){ var m = /^([a-z]+:)(?:\\/\\/(\\[[^\\]]*\\]|[^\\/:]*)(?::\\d+)?)?/i.exec(u); this.protocol = m[1]; this.hostname = m[2] || ''; }
        function el(tag, attrs){ attrs = attrs || {}; return {tagName: tag, type: attrs.type, name: attrs.name, id: attrs.id, form: attrs.form,
          getAttribute: function(n){ return attrs[n] == null ? null : attrs[n]; }}; }
        """)
        return c
    }
    private func guardResult(_ c: JSContext, url: String, el: String, op: String, label: String = "", on: Bool = true) -> String? {
        let r = c.evaluateScript("vecGuard(loc('\(url)'), \(el), '\(op)', '\(label)', \(on))")!
        return r.isNull ? nil : r.toString()
    }

    func testJSClassifierAgreesWithSwiftClassifier() {
        let c = ctx()
        for u in ["file:///a/b.html", "http://localhost:8080/", "http://127.0.0.1/x", "http://[::1]/", "https://example.com/",
                  "https://localhost.evil.com/", "http://127.0.0.1.evil.io/", "https://open.spotify.com/x"] {
            let js = c.evaluateScript("vecLocal(loc('\(u)'))")!.toBool()
            XCTAssertEqual(js, BrowserHardGuard.classify(url: u) == .local, u)
        }
    }

    func testRemotePagesAreReadOnly() {
        let c = ctx()
        let button = "el('BUTTON', {type: 'button'})"
        let field = "el('INPUT', {type: 'text', name: 'q'})"
        for op in ["click", "setValue", "focus"] {
            for el in [button, field] {
                let r = guardResult(c, url: "https://shop.example.com/cart", el: el, op: op)
                XCTAssertNotNil(r, "\(op) on remote page was allowed")
                XCTAssertTrue(r?.hasPrefix("hard guard:") ?? false, r ?? "")
            }
        }
        // submit buttons too
        XCTAssertTrue(guardResult(c, url: "https://example.com/", el: "el('BUTTON', {type: 'submit', form: {}})", op: "click")!.hasPrefix("hard guard:"))
        // scrolling is read-only
        XCTAssertNil(guardResult(c, url: "https://example.com/", el: button, op: "scrollIntoView"))
        // a data: or about: page is not local
        XCTAssertNotNil(guardResult(c, url: "about:blank", el: button, op: "click"))
    }

    func testLocalPagesAllowEverythingExceptSecretFields() {
        let c = ctx()
        for u in ["file:///x.html", "http://localhost:3000/", "http://127.0.0.1:8000/"] {
            XCTAssertNil(guardResult(c, url: u, el: "el('BUTTON', {type: 'submit', form: {}})", op: "click"), u)
            XCTAssertNil(guardResult(c, url: u, el: "el('INPUT', {type: 'text', name: 'name'})", op: "setValue"), u)
            XCTAssertNil(guardResult(c, url: u, el: "el('INPUT', {type: 'text'})", op: "focus"), u)
        }
    }

    func testPasswordAndPaymentFieldsAreNeverFilledAnywhere() {
        let c = ctx()
        let secrets = [
            "el('INPUT', {type: 'password'})",
            "el('INPUT', {type: 'text', autocomplete: 'cc-number'})",
            "el('INPUT', {type: 'text', autocomplete: 'cc-csc'})",
            "el('INPUT', {type: 'text', autocomplete: 'one-time-code'})",
            "el('INPUT', {type: 'text', name: 'cardNumber'})",
            "el('INPUT', {type: 'text', name: 'cvv'})",
            "el('INPUT', {type: 'text', id: 'iban'})",
            "el('INPUT', {type: 'text', placeholder: 'Card number'})",
            "el('TEXTAREA', {name: 'security_code'})",
            "el('INPUT', {type: 'text', autocomplete: 'billing cc-exp', name: 'e'})",
            "el('INPUT', {type: 'text', autocomplete: 'shipping cc-name', name: 'n'})",
        ]
        for u in ["file:///x.html", "http://localhost/", "https://example.com/"] {
            for s in secrets {
                for on in [true, false] {   // even with the guard lifted
                    let r = guardResult(c, url: u, el: s, op: "setValue", on: on)
                    XCTAssertTrue(r?.hasPrefix("hard guard:") ?? false, "\(s) on \(u) guard=\(on): \(r ?? "allowed")")
                }
            }
        }
        // ordinary fields are not caught by the payment test
        for ok in ["el('INPUT', {type: 'text', name: 'email'})", "el('INPUT', {type: 'search', name: 'q', placeholder: 'Search'})",
                   "el('INPUT', {type: 'text', name: 'discard'})"] {
            XCTAssertNil(guardResult(c, url: "file:///x.html", el: ok, op: "setValue"), ok)
        }
    }

    func testSpotifyOnlyAllowsPlayPauseAndPlaylistLinks() {
        let c = ctx()
        let u = "https://open.spotify.com/playlist/37i9dQZF1DXcBWIGoYBM5M"
        XCTAssertNil(guardResult(c, url: u, el: "el('BUTTON', {'data-testid': 'control-button-playpause'})", op: "click"))
        XCTAssertNotNil(guardResult(c, url: u, el: "el('BUTTON', {'aria-label': 'Play Premium free for 1 month'})", op: "click", label: "Play Premium free for 1 month"))
        XCTAssertNil(guardResult(c, url: u, el: "el('A', {href: '/playlist/37i9dQZF1DXcBWIGoYBM5M'})", op: "click", label: "Chill"))
        XCTAssertNil(guardResult(c, url: u, el: "el('A', {href: 'https://open.spotify.com/playlist/abc123'})", op: "click", label: "Mix"))
        for (el, label) in [("el('BUTTON', {})", "Follow"), ("el('BUTTON', {})", "Add to playlist"), ("el('BUTTON', {})", "Playlist settings"),
                            ("el('A', {href: '/user/someone'})", "Profile"), ("el('A', {href: '/album/abc'})", "Album"),
                            ("el('A', {href: 'https://evil.io/playlist/abc'})", "Evil"), ("el('BUTTON', {type: 'submit', form: {}})", "Play"),
                            ("el('BUTTON', {})", "Playing now settings")] {
            let r = guardResult(c, url: u, el: el, op: "click", label: label)
            XCTAssertTrue(r?.hasPrefix("hard guard:") ?? false, "\(el) \(label): \(r ?? "allowed")")
        }
        // no typing or focusing on Spotify, no click exceptions on other Spotify-lookalike hosts
        XCTAssertNotNil(guardResult(c, url: u, el: "el('INPUT', {type: 'text'})", op: "setValue"))
        XCTAssertNotNil(guardResult(c, url: u, el: "el('INPUT', {type: 'text'})", op: "focus"))
        XCTAssertNotNil(guardResult(c, url: "https://accounts.spotify.com/", el: "el('BUTTON', {})", op: "click", label: "Play"))
    }

    // MARK: the executor

    func testExecutorSendsTheGuardFlagAndSurfacesTheRefusal() async throws {
        let r = FakeRunner([scanJSON(url: "https://shop.example/", items: item("v1", label: "Pay now"))])
        let src = BrowserTargetSource(kind: .chrome, runner: r)
        src.useAccessibilityWebArea = false
        _ = try await src.snapshot()
        let ex = BrowserActionExecutor(source: src, confirmSubmit: { _ in true })   // even a yes-man hook cannot lift it
        r.replies = [#"{"ok":false,"code":"hard_guard","msg":"hard guard: this page is read-only (click refused on shop.example)"}"#]
        let res = await ex.execute(.press(ref: 10000), screen: nil)
        XCTAssertFalse(res.ok)
        XCTAssertTrue(res.message.hasPrefix("hard guard:"), res.message)
        XCTAssertTrue(r.scripts.last!.contains("\"guard\":true"))
    }

    func testExecutorRefusesSecureFieldsWithoutAskingThePage() async throws {
        let r = FakeRunner([scanJSON(url: "file:///x.html", items: item("v1", kind: "TextField", label: "Password", secure: true))])
        let src = BrowserTargetSource(kind: .safari, runner: r)
        src.useAccessibilityWebArea = false
        _ = try await src.snapshot()
        let ex = BrowserActionExecutor(source: src)
        let n = r.scripts.count
        for a in [Action.setValue(ref: 10000, value: "x")] {
            let res = await ex.execute(a, screen: nil)
            XCTAssertFalse(res.ok); XCTAssertTrue(res.message.hasPrefix("hard guard:"), res.message)
        }
        XCTAssertEqual(r.scripts.count, n)
    }

    func testActionScriptEmbedsTheGuard() {
        let js = BrowserScripts.action(#"{"op":"click","id":"v1","page":"p","guard":true}"#)
        XCTAssertTrue(js.contains("vecGuard(loc, el, a.op"))
        XCTAssertTrue(js.contains("window.location"), "URL is read in the same call as the action")
    }
}
