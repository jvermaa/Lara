import Foundation
import AppKit
import ApplicationServices
import VectorCore
import VectorSafety
import VectorApps
import VectorBrowser

/// Late-arriving pieces: app actions and the safety gate with its hard guard.
package enum LiveExtras {
    static var missing: [String] { ["VectorGrounding (text recognition / vision fallback is not in the action path)"] }

    /// The gate carries the hard guard (on unless VECTOR_HARD_GUARD says otherwise; this code never sets it).
    /// Unattended default: every confirmation is answered no unless a caller plugs in something else.
    package static func makeGate() -> SafetyGate { DefaultSafetyGate(confirmer: Confirmers.alwaysDeny) }

    /// The app actions of the assistant built last (the demo suite seeds and reads back through them).
    nonisolated(unsafe) package internal(set) static var apps: AppActions?

    nonisolated(unsafe) static var browser: BrowserBridge?

    /// open_url and the web_ actions (Safari / Chrome pages and tabs). One per process: it remembers the tabs it opened.
    nonisolated(unsafe) static let web = WebActions()

    static func appExecutors(config: VectorConfig, gate: SafetyGate) -> [ActionExecutor] {
        let a = AppActions.make(config: config)
        apps = a
        let b = BrowserBridge(gate: gate)
        browser = b
        return [web, a, b]
    }

    /// Tell the gate which page the front browser tab shows, so it can tell a local test page from the web.
    static func prepareGate(_ gate: SafetyGate) -> (Action, ScreenSnapshot?) async -> Void {
        { _, screen in
            guard let g = gate as? DefaultSafetyGate else { return }
            let app = screen?.appName ?? ""
            if app == "Safari" || app == "Google Chrome" {
                g.setGuardContext(GuardContext(pageURL: FrontTab.url(app: app)))
            } else if app == "Finder" {
                // The folder the front Finder window shows.
                let path = FrontTab.path(FrontTab.url(app: app))
                g.setGuardContext(GuardContext(path: path))
            } else if app == "TextEdit" {
                // The file of the front document (nil for an untitled one): the guard allows typing only into
                // untitled documents and files under app/tmp.
                g.setGuardContext(GuardContext(path: FrontTab.path(FrontTab.url(app: app))))
            } else { g.setGuardContext(nil) }
        }
    }
}

/// What the front window of a scriptable app shows, asked with one hand-built Apple event (about 2 ms warm; no osascript
/// process, no main-thread hop). Measured alternatives: NSAppleScript on the main actor ~2 s per call; the window's
/// accessibility "document" attribute is empty for Safari and Finder.
public enum FrontTab {
    private static func cc(_ s: String) -> FourCharCode { s.utf8.reduce(0) { ($0 << 8) | FourCharCode($1) } }
    private static func spec(_ cls: String, form: String, data: NSAppleEventDescriptor, of c: NSAppleEventDescriptor) -> NSAppleEventDescriptor? {
        let r = NSAppleEventDescriptor.record()
        r.setDescriptor(NSAppleEventDescriptor(typeCode: cc(cls)), forKeyword: cc("want"))
        r.setDescriptor(c, forKeyword: cc("from"))
        r.setDescriptor(NSAppleEventDescriptor(enumCode: cc(form)), forKeyword: cc("form"))
        r.setDescriptor(data, forKeyword: cc("seld"))
        return r.coerce(toDescriptorType: cc("obj "))
    }
    private static func prop(_ code: String, of c: NSAppleEventDescriptor?) -> NSAppleEventDescriptor? {
        c.flatMap { spec("prop", form: "prop", data: NSAppleEventDescriptor(typeCode: cc(code)), of: $0) }
    }
    private static func first(_ cls: String) -> NSAppleEventDescriptor? {
        spec(cls, form: "indx", data: NSAppleEventDescriptor(int32: 1), of: NSAppleEventDescriptor.null())
    }
    private static func get(_ bundle: String, _ s: NSAppleEventDescriptor?) -> String? {
        guard let s, !NSRunningApplication.runningApplications(withBundleIdentifier: bundle).isEmpty else { return nil }
        let e = NSAppleEventDescriptor(eventClass: cc("core"), eventID: cc("getd"),
                                       targetDescriptor: NSAppleEventDescriptor(bundleIdentifier: bundle),
                                       returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
        e.setParam(s, forKeyword: cc("----"))
        guard let reply = try? e.sendEvent(options: [.waitForReply, .neverInteract], timeout: 1.0) else { return nil }
        return reply.paramDescriptor(forKeyword: cc("----"))?.stringValue
    }

    /// Safari / Google Chrome: URL of the front tab. Finder: file URL of the folder in the front window.
    /// TextEdit: path of the front document. nil when unknown.
    public static func url(app: String) -> String? {
        switch app {
        case "Safari": return get("com.apple.Safari", prop("pURL", of: first("docu")))
        case "Google Chrome": return get("com.google.Chrome", prop("URL ", of: prop("acTa", of: first("cwin"))))
        case "Finder": return get("com.apple.finder", prop("pURL", of: prop("fvtg", of: first("brow"))))
        case "TextEdit": return get("com.apple.TextEdit", prop("ppth", of: first("docu")))
        default: return nil
        }
    }

    /// File-system path for a file URL or a plain path.
    public static func path(_ s: String?) -> String? {
        guard let s, !s.isEmpty else { return nil }
        return s.hasPrefix("file:") ? URL(string: s)?.path : s
    }
}

/// The browser script bridge as a fallback: when the accessibility tree gives too little for a page
/// (truncated, or almost empty), the page's own controls are read through the browser and added with refs >= 10000;
/// actions on those refs go back through the browser.
final class BrowserBridge: ActionExecutor, @unchecked Sendable {
    private let gate: SafetyGate
    private var sources: [BrowserKind: BrowserTargetSource] = [:]
    private var executors: [BrowserKind: BrowserActionExecutor] = [:]
    private var lastKind: BrowserKind?
    private let lock = NSLock()
    /// Below this many accessibility targets a browser window counts as "too little".
    var thinScreen = Int(ProcessInfo.processInfo.environment["VECTOR_BROWSER_THIN"] ?? "") ?? 8
    private(set) var scans = 0

    init(gate: SafetyGate) { self.gate = gate }

    private func pair(_ kind: BrowserKind) -> (BrowserTargetSource, BrowserActionExecutor) {
        lock.lock(); defer { lock.unlock() }
        if let s = sources[kind], let e = executors[kind] { return (s, e) }
        let s = BrowserTargetSource(kind: kind)
        let e = BrowserActionExecutor(source: s, gate: gate)
        sources[kind] = s; executors[kind] = e
        return (s, e)
    }

    func augment(_ snap: ScreenSnapshot) async -> [Target] {
        let kind: BrowserKind
        switch snap.appName {
        case "Safari": kind = .safari
        case "Google Chrome": kind = .chrome
        default: return []
        }
        guard snap.truncated || snap.targets.count < thinScreen else { return [] }
        let (source, _) = pair(kind)
        guard let page = try? await source.snapshot() else { return [] }
        lock.lock(); lastKind = kind; scans += 1; lock.unlock()
        return page.targets
    }

    func snapshotFront() async throws -> ScreenSnapshot {
        let kind = BrowserKind.frontmost() ?? .safari
        lock.lock(); lastKind = kind; lock.unlock()
        return try await pair(kind).0.snapshot()
    }

    func canExecute(_ action: Action) -> Bool {
        lock.lock(); let k = lastKind; lock.unlock()
        guard let k else { return false }
        return pair(k).1.canExecute(action)
    }

    func execute(_ action: Action, screen: ScreenSnapshot?) async -> ActionResult {
        lock.lock(); let k = lastKind; lock.unlock()
        guard let k else { return ActionResult(action: action, ok: false, message: "no browser page has been read") }
        return await pair(k).1.execute(action, screen: screen)
    }
}
