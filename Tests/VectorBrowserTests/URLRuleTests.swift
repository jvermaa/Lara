import XCTest
@testable import VectorBrowser

/// Pins `WebActions.visitRule` to the exact text it returns for each URL.
final class VisitRuleTests: XCTestCase {
    private let userInfo = "hard guard: URLs carrying a user name or password are not opened"
    private let noHost = "hard guard: the URL has no host"
    private let signInOut = "hard guard: the URL is a sign-in or sign-out page"
    private let unreadable = "hard guard: cannot read the URL"
    private let schemeRefused = "hard guard: only http and https pages may be opened"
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
            ("ftp://example.com/", schemeRefused),
            ("javascript:alert(1)", schemeRefused),
            ("JavaScript:alert(1)", schemeRefused),
            ("data:text/html,x", schemeRefused),
            ("file:///tmp/a.html", schemeRefused),
            ("mailto:a@example.com", schemeRefused),
            ("about:blank", schemeRefused),
            // no scheme, unreadable
            ("example.com", unreadable),
            ("//example.com/a", unreadable),
            ("/a/b", unreadable),
            ("http://[", unreadable),
            ("1http://example.com", unreadable),
            (":", unreadable),
            // empty and whitespace only
            ("", unreadable),
            ("   ", unreadable),
            ("\n", unreadable),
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
            (" https://example.com/ ", unreadable),
            ("\thttps://example.com/\n", unreadable),
            ("\u{a0}https://example.com/", unreadable),
            (" https://example.com/pay ", unreadable),
            // spaces and control characters inside
            ("https://example.com/a b", nil),
            ("https://example.com/a\nb", nil),
            ("https://example.com/a\tb", nil),
            ("https://example.com/a\r\nb", nil),
            ("https://example.com/a\u{1}b", nil),
            ("https://example.com/a\u{7f}b", nil),
            ("https://example.com/a b/pay", action("pay")),
            ("https://exa mple.com/", unreadable),
            ("ht tp://example.com/", unreadable),
        ]
        for (url, expected) in table {
            XCTAssertEqual(WebActions.visitRule(url), expected, url.debugDescription)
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
            XCTAssertEqual(WebActions.words(text), expected, text.debugDescription)
        }
    }

    func testRiskyWord() {
        let single = ["send", "submit", "pay", "buy", "purchase", "order", "checkout", "subscribe", "post", "publish", "share",
                      "delete", "remove", "trash", "unsubscribe", "transfer", "logout", "signout", "login", "signin", "signup",
                      "register", "upgrade", "premium", "download", "install", "accept", "agree", "follow", "like", "donate",
                      "cart", "billing", "account", "password", "settings", "payment", "payments"]
        for w in single { XCTAssertEqual(WebActions.riskyWord("The \(w.capitalized) page"), w, w) }
        let table: [(String, String?)] = [
            ("Sign in", "sign in"), ("Sign Out", "sign out"), ("sign-up", "sign up"), ("Log in", "log in"),
            ("logOut", "log out"), ("Check out", "check out"), ("Add to bag", "add to"),
            // a single word wins over a pair; the first single word wins
            ("Sign in to pay", "pay"), ("Buy or send", "buy"),
            ("Read more", nil), ("Payroll news", nil), ("Sign the guestbook", nil), ("in sign", nil), ("", nil),
        ]
        for (label, expected) in table { XCTAssertEqual(WebActions.riskyWord(label), expected, label) }
    }

    /// Same URL list as VectorSafetyTests. Columns: BrowserHardGuard.classify, BrowserTargetSource.isLocal.
    func testLocalURLTable() {
        let table: [(String, BrowserHardGuard.PageClass, Bool)] = [
            ("file:///tmp/a.html", .local, true),
            ("FILE:///tmp/a.html", .local, false),
            ("file:a.html", .local, true),
            ("http://localhost:3000/", .local, true),
            ("http://LOCALHOST/x", .local, true),
            ("https://127.0.0.1/", .local, true),
            ("http://[::1]:80/", .local, true),
            ("ftp://localhost/", .local, true),
            ("http://u@localhost/", .local, true),
            ("localhost", .remote, false),
            ("localhost:3000", .remote, false),
            ("127.0.0.1:8080/x", .remote, false),
            ("//localhost/a", .remote, true),
            (" http://localhost/ ", .remote, false),
            (" file:///tmp/a.html", .remote, false),
            ("http://localhost/a b", .local, true),
            ("https://open.spotify.com/", .spotify, false),
            ("https://example.com/", .remote, false),
            ("http://localhost.example.com/", .remote, false),
            ("http://127.0.0.2/", .remote, false),
            ("http://localhost@example.com/", .remote, false),
            ("http://example.com/localhost", .remote, false),
            ("about:blank", .remote, false),
            ("", .remote, false),
        ]
        for (url, page, local) in table {
            XCTAssertEqual(BrowserHardGuard.classify(url: url), page, url.debugDescription)
            XCTAssertEqual(BrowserTargetSource.isLocal(url: url), local, url.debugDescription)
        }
    }
}
