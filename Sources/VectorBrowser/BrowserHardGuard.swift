import Foundation
import VectorCore

/// Owner's rule: unattended runs must not be able to submit, pay, post or message anything real.
/// Unless the environment says VECTOR_HARD_GUARD=off, the bridge is READ-ONLY on every page that is not local
/// (file://, localhost, 127.0.0.1, ::1): click, set value, focus and form submission are refused with a reason that
/// starts "hard guard:". The one exception is open.spotify.com, where only play/pause and playlist links may be clicked.
/// Password and payment-looking fields are never filled anywhere, local pages included.
///
/// The decision is made INSIDE the page script that would act, against `window.location` read in that same call
/// (BrowserScripts.guardFunctions), so a navigation between "list" and "act" cannot slip through. This type is the
/// Swift mirror of the URL classification (used for reporting and tested against the JavaScript for agreement).
public enum BrowserHardGuard {
    public enum PageClass: Equatable, Sendable { case local, spotify, remote }

    /// On in safe mode and ALWAYS during tests; off only in owner mode (`GuardPolicy`, VectorCore). Asked per call, never cached.
    public static var isEnabled: Bool { GuardPolicy.hardGuardOn }

    public static func classify(url: String) -> PageClass {
        guard let u = URL(string: url), let scheme = u.scheme?.lowercased() else { return .remote }
        if scheme == "file" { return .local }
        let h = (u.host ?? "").lowercased()
        if h == "localhost" || h == "127.0.0.1" || h == "::1" || h == "[::1]" { return .local }
        if h == "open.spotify.com" { return .spotify }
        return .remote
    }
}
