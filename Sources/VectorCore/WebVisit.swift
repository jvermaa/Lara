import Foundation

/// The read-only-visit rule that VectorSafety (`HardGuard.urlVisitRule`) and VectorBrowser (`WebActions.visitRule`)
/// both apply. It only decides: each caller words the refusal, and the safety module checks more before asking.
public enum WebVisit {
    public enum Refusal: Equatable, Sendable {
        case unreadable
        case scheme(String)
        case noHost
        case userInfo
        case actionWord(String)
        case signInOrOut
    }

    /// Words in a URL path that make a GET more than a read-only visit.
    public static let actionWords: Set<String> = ["logout", "signout", "unsubscribe", "checkout", "purchase", "buy", "pay",
                                                  "payment", "payments", "delete", "remove", "cancel", "billing", "subscribe",
                                                  "premium", "upgrade", "account", "settings", "password"]

    /// Lowercased words, with camelCase, punctuation and spaces as breaks.
    public static func words(_ s: String) -> [String] {
        var spaced = "", prevLower = false
        for ch in s {
            if ch.isUppercase && prevLower { spaced.append(" ") }
            prevLower = ch.isLowercase || ch.isNumber
            spaced.append(ch)
        }
        return spaced.lowercased().split { !($0.isLetter || $0.isNumber) }.map(String.init)
    }

    /// nil = a read-only visit: http(s), a real host, no user/password, no action-looking path or query.
    /// `refusingAtInHost` also counts an "@" in the percent-encoded host as a user name (the safety module asks for it).
    public static func refusal(_ url: String, refusingAtInHost: Bool = false) -> Refusal? {
        guard let c = URLComponents(string: url), let scheme = c.scheme?.lowercased() else { return .unreadable }
        guard scheme == "http" || scheme == "https" else { return .scheme(scheme) }
        guard let host = c.host, !host.isEmpty else { return .noHost }
        if c.user != nil || c.password != nil || (refusingAtInHost && (c.percentEncodedHost ?? "").contains("@")) {
            return .userInfo
        }
        if host.lowercased() == "open.spotify.com" && c.path.lowercased().hasPrefix("/search/") { return nil }
        let w = words(c.path + " " + (c.query ?? ""))
        if let x = w.first(where: actionWords.contains) { return .actionWord(x) }
        if (w.contains("log") || w.contains("sign")) && (w.contains("in") || w.contains("out") || w.contains("up")) {
            return .signInOrOut
        }
        return nil
    }
}
