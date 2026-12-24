import XCTest
@testable import VectorSafety

/// Pins `HardGuard.urlVisitRule` to the exact text it returns for each URL.
final class URLRuleTests: XCTestCase {
    private let userInfo = "hard guard: URLs carrying a user name or password are not opened"
    private let noHost = "hard guard: the URL has no host"
    private let signInOut = "hard guard: the URL is a sign-in or sign-out page"
    private let noURL = "hard guard: no URL given"
    private let spacesOrControls = "hard guard: the URL has spaces or control characters"
    private func unreadableURL(_ u: String) -> String { "hard guard: cannot read the URL \"\(u)\"" }
    private func schemeNot(_ s: String) -> String { "hard guard: only http and https pages may be opened, not \(s):" }
    private func action(_ w: String) -> String { "hard guard: the URL looks like an action (\"\(w)\"), not a visit" }

    func testVisitRule() {
        let table: [(String, String?)] = [
            // ordinary pages
            ("https://example.com", nil),
            ("https://example.com/", nil),
            ("http://example.com/docs/page?q=swift#top", nil),
            ("HTTPS://EXAMPLE.COM/A", nil),
            ("https://example.com:8443/a", nil),
            ("https://example.invalid/blog/2026/a-post", nil),
            ("http://localhost:3000/", nil),
            // other schemes
            ("ftp://example.com/", schemeNot("ftp")),
            ("javascript:alert(1)", schemeNot("javascript")),
            ("JavaScript:alert(1)", schemeNot("javascript")),
            ("data:text/html,x", schemeNot("data")),
            ("file:///tmp/a.html", schemeNot("file")),
            ("mailto:a@example.com", schemeNot("mailto")),
            ("about:blank", schemeNot("about")),
            // no scheme, unreadable
            ("example.com", unreadableURL("example.com")),
            ("//example.com/a", unreadableURL("//example.com/a")),
            ("/a/b", unreadableURL("/a/b")),
            ("http://[", unreadableURL("http://[")),
            ("1http://example.com", unreadableURL("1http://example.com")),
            (":", unreadableURL(":")),
            // empty and whitespace only
            ("", noURL),
            ("   ", noURL),
            ("\n", noURL),
            // no host
            ("http://", noHost),
            ("https:///path", noHost),
            ("http:example.com", noHost),
            // user name or password
            ("https://u:p@example.com/", userInfo),
            ("https://u@example.com/", userInfo),
            ("https://:p@example.com/", userInfo),
            ("https://u:p@example.com/pay", userInfo),
            ("https://u:p@open.spotify.com/search/x", userInfo),
            ("https://example.com@example.invalid/", userInfo),
            // an encoded @ in the host is not caught by either copy
            ("https://a%40b.example.com/", nil),
            ("https://example.com%40evil.example.invalid/", nil),
            ("https://a%40b.example.com/pay", action("pay")),
            // every action word, in the path
            ("https://example.com/logout", action("logout")),
            ("https://example.com/signout", action("signout")),
            ("https://example.com/unsubscribe", action("unsubscribe")),
            ("https://example.com/checkout", action("checkout")),
            ("https://example.com/purchase", action("purchase")),
            ("https://example.com/buy", action("buy")),
            ("https://example.com/pay", action("pay")),
            ("https://example.com/payment", action("payment")),
            ("https://example.com/payments", action("payments")),
            ("https://example.com/delete", action("delete")),
            ("https://example.com/remove", action("remove")),
            ("https://example.com/cancel", action("cancel")),
            ("https://example.com/billing", action("billing")),
            ("https://example.com/subscribe", action("subscribe")),
            ("https://example.com/premium", action("premium")),
            ("https://example.com/upgrade", action("upgrade")),
            ("https://example.com/account", action("account")),
            ("https://example.com/settings", action("settings")),
            ("https://example.com/password", action("password")),
            // where the word sits
            ("https://example.com/a?do=delete", action("delete")),
            ("https://example.com/a?cancel=1", action("cancel")),
            ("https://example.com/UNSUBSCRIBE", action("unsubscribe")),
            ("https://example.com/myAccount", action("account")),
            ("https://example.com/user-settings_page", action("settings")),
            ("https://example.com/%70ay", action("pay")),
            ("https://example.com/a%20buy", action("buy")),
            ("https://example.com/delete/account", action("delete")),
            ("https://example.com/sign/in/checkout", action("checkout")),
            ("https://example.com/payer", nil),
            ("https://example.com/Checkouts", nil),
            ("https://example.com/a#pay", nil),
            ("https://pay.example.com/", nil),
            ("https://example.com/send", nil),
            ("https://example.com/login", nil),
            ("https://example.com/signup", nil),
            ("https://example.com/sign", nil),
            ("https://example.com/in/out", nil),
            // sign-in and sign-out pairs
            ("https://example.com/sign-in", signInOut),
            ("https://example.com/sign-out", signInOut),
            ("https://example.com/sign-up", signInOut),
            ("https://example.com/log-in", signInOut),
            ("https://example.com/log-out", signInOut),
            ("https://example.com/log-up", signInOut),
            ("https://example.com/signIn", signInOut),
            ("https://example.com/logOut", signInOut),
            ("https://example.com/signUp", signInOut),
            ("https://example.com/in/the/log", signInOut),
            ("https://example.com/a?sign=1&up=2", signInOut),
            // the open.spotify.com/search exception
            ("https://open.spotify.com/search/buy", nil),
            ("https://OPEN.spotify.com/Search/premium", nil),
            ("https://open.spotify.com/search/log%20out", nil),
            ("https://open.spotify.com/search", nil),
            ("https://open.spotify.com/search?q=buy", action("buy")),
            ("https://open.spotify.com/premium", action("premium")),
            ("https://example.com/search/buy", action("buy")),
            ("https://open.spotify.com.example.com/search/buy", action("buy")),
            // leading and trailing whitespace
            (" https://example.com/ ", nil),
            ("\thttps://example.com/\n", nil),
            ("\u{a0}https://example.com/", nil),
            (" https://example.com/pay ", action("pay")),
            // spaces and control characters inside
            ("https://example.com/a b", spacesOrControls),
            ("https://example.com/a\nb", spacesOrControls),
            ("https://example.com/a\tb", spacesOrControls),
            ("https://example.com/a\r\nb", spacesOrControls),
            ("https://example.com/a\u{1}b", spacesOrControls),
            ("https://example.com/a\u{7f}b", spacesOrControls),
            ("https://example.com/a b/pay", spacesOrControls),
            ("https://exa mple.com/", spacesOrControls),
            ("ht tp://example.com/", spacesOrControls),
        ]
        for (url, expected) in table {
            XCTAssertEqual(HardGuard.urlVisitRule(url), expected, url.debugDescription)
        }
    }

    func testWordSplitter() {
        let table: [(String, [String])] = [
            ("", []),
            (" -_/.?=& ", []),
            ("myAccount", ["my", "account"]),
            ("EmptyTrash…", ["empty", "trash"]),
            ("HTMLParser", ["htmlparser"]),
            ("signOUT", ["sign", "out"]),
            ("page2Next", ["page2", "next"]),
            ("A1 b2c", ["a1", "b2c"]),
            ("log-in_now/please?q=1", ["log", "in", "now", "please", "q", "1"]),
            ("Café Über\nÉtéChaud", ["café", "über", "été", "chaud"]),
        ]
        for (text, expected) in table {
            XCTAssertEqual(SafetyPolicy.tokens(text), expected, text.debugDescription)
        }
    }

    /// Same URL list as VectorBrowserTests. The three local-URL checks in the app do not agree; this pins HardGuard's.
    func testLocalURLTable() {
        let table: [(String, Bool)] = [
            ("file:///tmp/a.html", true),
            ("FILE:///tmp/a.html", true),
            ("file:a.html", true),
            ("http://localhost:3000/", true),
            ("http://LOCALHOST/x", true),
            ("https://127.0.0.1/", true),
            ("http://[::1]:80/", true),
            ("ftp://localhost/", true),
            ("http://u@localhost/", true),
            ("localhost", true),
            ("localhost:3000", true),
            ("127.0.0.1:8080/x", true),
            ("//localhost/a", false),
            (" http://localhost/ ", true),
            (" file:///tmp/a.html", true),
            ("http://localhost/a b", true),
            ("https://open.spotify.com/", false),
            ("https://example.com/", false),
            ("http://localhost.example.com/", false),
            ("http://127.0.0.2/", false),
            ("http://localhost@example.com/", false),
            ("http://example.com/localhost", false),
            ("about:blank", false),
            ("", false),
        ]
        for (url, local) in table {
            XCTAssertEqual(HardGuard.isLocalURL(url), local, url.debugDescription)
        }
    }
}
