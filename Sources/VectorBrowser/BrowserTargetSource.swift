import Foundation
import CoreGraphics
import VectorCore

/// What the last scan learned about the page.
public struct BrowserPageInfo: Equatable, Sendable {
    public var url: String
    public var title: String          // sanitised
    public var pageID: String         // random per page load; refs are only valid for this id
    public var scrollY: Int
    public var pageHeight: Int
    public var viewport: BrowserViewport
    public var metrics: BrowserViewMetrics
    public var isLocal: Bool          // file:// or loopback
}

public struct BrowserTiming: Equatable, Sendable {
    public var scriptMs: Double       // the scan script round trip through Apple Events
    public var geometryMs: Double     // window bounds + accessibility web area lookup
    public var totalMs: Double
}

/// Decoded scan result (what the injected script returns).
struct BrowserScan: Decodable {
    struct Item: Decodable {
        var id: String, kind: String, type: String?, label: String
        var value: String?
        var secure: Bool, focused: Bool, selected: Bool, submit: Bool
        var x: Double, y: Double, w: Double, h: Double
    }
    var error: String?
    var page: String?
    var url: String?, title: String?
    var iw: Double?, ih: Double?, ow: Double?, oh: Double?, sx: Double?, sy: Double?, dpr: Double?
    var scrollY: Double?, pageH: Double?
    var truncated: Bool?
    var items: [Item]?

    static func decode(_ text: String) throws -> BrowserScan {
        guard let d = text.data(using: .utf8), !text.isEmpty, text != "missing value" else {
            throw VectorError.other("the page returned nothing (no document, or a PDF/blank tab)")
        }
        let s = try JSONDecoder().decode(BrowserScan.self, from: d)
        if let e = s.error { throw VectorError.other("page script failed: \(e)") }
        guard s.page != nil, s.items != nil, s.iw != nil else { throw VectorError.other("unexpected page script result") }
        return s
    }
}

/// Reads the visible, enabled, actionable elements of the active tab in Safari or Chrome.
/// Page text is untrusted: labels and values are sanitised (see BrowserSanitizer) before they leave this class.
public final class BrowserTargetSource: TargetSource {
    public static let refBase = 10_000
    public static func isBrowserRef(_ ref: Int) -> Bool { ref >= refBase }

    public let kind: BrowserKind
    public let origin: TargetOrigin = .browser
    public var maxItems = 120
    public var maxLabel = BrowserSanitizer.maxLabel
    public var timeout: TimeInterval = 2
    /// Look up the AX web area for exact frames (adds roughly the "geometryMs" in `lastTiming`). Falls back to window maths.
    public var useAccessibilityWebArea = true

    public private(set) var lastPage: BrowserPageInfo?
    public private(set) var lastTiming: BrowserTiming?

    let runner: BrowserScriptRunner
    private let lock = NSLock()
    private var refByStamp: [String: Int] = [:]
    private var stampByRef: [Int: Stamp] = [:]
    private var nextRef = BrowserTargetSource.refBase
    private var currentPage: String?

    struct Stamp: Equatable { var page: String; var id: String; var submit: Bool; var secure: Bool; var kind: String }

    public init(kind: BrowserKind, runner: BrowserScriptRunner? = nil) {
        self.kind = kind
        self.runner = runner ?? AppleEventScriptRunner(kind: kind)
    }

    /// Picks Safari or Chrome, whichever is frontmost (Safari if neither).
    public static func forFrontmostBrowser() -> BrowserTargetSource { BrowserTargetSource(kind: BrowserKind.frontmost() ?? .safari) }

    public func snapshot() async throws -> ScreenSnapshot {
        let t0 = Date()
        let raw: String
        do { raw = try await runner.run(js: BrowserScripts.scan(maxItems: maxItems, maxLabel: maxLabel), timeout: timeout) }
        catch { throw VectorError.timeout("browser targets unavailable: \(error)") }
        let t1 = Date()
        let scan = try BrowserScan.decode(raw)
        let metrics = BrowserViewMetrics(sx: scan.sx ?? 0, sy: scan.sy ?? 0, ow: scan.ow ?? 0, oh: scan.oh ?? 0,
                                         iw: scan.iw ?? 0, ih: scan.ih ?? 0, dpr: scan.dpr ?? 2)
        let bounds = try? await runner.windowBounds()
        let webArea = useAccessibilityWebArea ? WebAreaProbe.frame(bundleID: kind.bundleID, matchingWindow: bounds) : nil
        let vp = BrowserGeometry.viewport(metrics: metrics, webArea: webArea, windowBounds: bounds)
        let t2 = Date()
        lastTiming = BrowserTiming(scriptMs: t1.timeIntervalSince(t0) * 1000, geometryMs: t2.timeIntervalSince(t1) * 1000,
                                   totalMs: t2.timeIntervalSince(t0) * 1000)
        return build(scan: scan, viewport: vp, metrics: metrics)
    }

    /// Pure conversion from a decoded scan to a snapshot (also used by offline tests).
    func build(scan: BrowserScan, viewport vp: BrowserViewport, metrics: BrowserViewMetrics) -> ScreenSnapshot {
        let page = scan.page ?? ""
        let url = scan.url ?? ""
        lock.lock()
        if currentPage != page {   // new page load: old refs are dead, start again from the base
            refByStamp = [:]; stampByRef = [:]; nextRef = Self.refBase; currentPage = page
        }
        var targets: [Target] = []
        for it in scan.items ?? [] {
            let ref: Int
            if let r = refByStamp[it.id] { ref = r } else { ref = nextRef; nextRef += 1; refByStamp[it.id] = ref }
            stampByRef[ref] = Stamp(page: page, id: it.id, submit: it.submit, secure: it.secure, kind: it.kind)
            let frame = vp.globalFrame(forViewportRect: CGRect(x: it.x, y: it.y, width: it.w, height: it.h))
            targets.append(Target(ref: ref, role: it.kind, label: BrowserSanitizer.label(it.label, limit: maxLabel),
                                  value: it.secure ? nil : BrowserSanitizer.value(it.value), frame: frame, origin: .browser,
                                  isSecure: it.secure, isFocused: it.focused, isSelected: it.selected))
        }
        lock.unlock()
        let info = BrowserPageInfo(url: url, title: BrowserSanitizer.label(scan.title ?? "", limit: BrowserSanitizer.maxTitle),
                                   pageID: page, scrollY: Int(scan.scrollY ?? 0), pageHeight: Int(scan.pageH ?? 0),
                                   viewport: vp, metrics: metrics, isLocal: Self.isLocal(url: url))
        lastPage = info
        return ScreenSnapshot(appName: kind.appName, bundleID: kind.bundleID, pid: nil, windowTitle: info.title,
                              menuTitle: nil, targets: targets, truncated: scan.truncated ?? false)
    }

    func stamp(forRef ref: Int) -> Stamp? {
        lock.lock(); defer { lock.unlock() }
        return stampByRef[ref]
    }

    /// file:// and loopback pages are "local": form submission there is allowed without confirmation.
    public static func isLocal(url: String) -> Bool {
        guard let u = URL(string: url) else { return false }
        if u.scheme == "file" { return true }
        let h = (u.host ?? "").lowercased()
        return h == "localhost" || h == "127.0.0.1" || h == "::1" || h == "[::1]"
    }
}
