import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import VectorCore

// MARK: - Accessibility helpers

/// Hashable wrapper so elements can key dictionaries (CFEqual / CFHash identify the same UI element).
struct ElKey: Hashable {
    let el: AXUIElement
    static func == (a: ElKey, b: ElKey) -> Bool { CFEqual(a.el, b.el) }
    func hash(into h: inout Hasher) { h.combine(CFHash(el)) }
}

enum AX {
    static let attrs = ["AXRole", "AXSubrole", "AXTitle", "AXDescription", "AXValue", "AXEnabled", "AXFocused",
                        "AXPosition", "AXSize", "AXChildren", "AXSelected", "AXPlaceholderValue", "AXHelp"] as CFArray

    static func copy(_ el: AXUIElement, _ attr: String) -> CFTypeRef? {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(el, attr as CFString, &v) == .success ? v : nil
    }
    static func element(_ el: AXUIElement, _ attr: String) -> AXUIElement? {
        guard let v = copy(el, attr), CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return (v as! AXUIElement)
    }
    static func elements(_ el: AXUIElement, _ attr: String) -> [AXUIElement] {
        (copy(el, attr) as? [AXUIElement]) ?? []
    }
    static func string(_ el: AXUIElement, _ attr: String) -> String { str(copy(el, attr)) }
    static func str(_ v: Any?) -> String {
        if let s = v as? String { return s }
        if let n = v as? NSNumber { return n.stringValue }
        if let a = v as? NSAttributedString { return a.string }
        return ""
    }
    static func strip(_ s: String) -> String { s.hasPrefix("AX") ? String(s.dropFirst(2)) : s }

    /// One round trip: every attribute the list needs, plus the children.
    static func fetch(_ el: AXUIElement, depth: Int) -> (node: AXNode, kids: [AXUIElement])? {
        var vals: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(el, attrs, [], &vals) == .success,
              let arr = vals as? [Any], arr.count == 13 else { return nil }
        var n = AXNode(depth: depth, role: strip(str(arr[0])), subrole: strip(str(arr[1])))
        n.title = str(arr[2]); n.desc = str(arr[3])
        n.value = n.isSecure ? "" : str(arr[4])            // never hold a password field's content
        if n.value.count > 400 { n.value = String(n.value.prefix(400)) }
        n.placeholder = str(arr[11]); n.help = str(arr[12])
        if let b = arr[5] as? NSNumber { n.enabled = b.boolValue }
        if let b = arr[6] as? NSNumber { n.focused = b.boolValue }
        if let b = arr[10] as? NSNumber { n.selected = b.boolValue }
        var p = CGPoint.zero, s = CGSize.zero
        let pv = arr[7] as CFTypeRef, sv = arr[8] as CFTypeRef
        if CFGetTypeID(pv) == AXValueGetTypeID(), CFGetTypeID(sv) == AXValueGetTypeID(),
           AXValueGetValue(pv as! AXValue, .cgPoint, &p), AXValueGetValue(sv as! AXValue, .cgSize, &s) {
            n.frame = CGRect(origin: p, size: s)
        }
        var kids = (arr[9] as? [AXUIElement]) ?? []
        // Tables and outlines can hold thousands of rows: ask only for the ones on screen.
        if (n.role == "Table" || n.role == "Outline") && kids.count > 30 {
            let rows = elements(el, "AXVisibleRows")
            if !rows.isEmpty {
                kids = rows
                if let h = element(el, "AXHeader") { kids.insert(h, at: 0) }
            }
        }
        return (n, kids)
    }

    static func frontmostPID() -> pid_t? {
        // Our own app in front: answer without any accessibility call (it would be a request to ourselves).
        if let f = NSWorkspace.shared.frontmostApplication?.processIdentifier, f == getpid() { return f }
        let sys = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(sys, 0.5)
        if let app = element(sys, "AXFocusedApplication") {
            var pid: pid_t = 0
            if AXUIElementGetPid(app, &pid) == .success, pid > 0 { return pid }
        }
        return NSWorkspace.shared.frontmostApplication?.processIdentifier
    }

    static func displayBounds() -> CGRect {
        var count: UInt32 = 0
        var ids = [CGDirectDisplayID](repeating: 0, count: 8)
        guard CGGetActiveDisplayList(8, &ids, &count) == .success, count > 0 else { return CGDisplayBounds(CGMainDisplayID()) }
        return ids.prefix(Int(count)).reduce(CGRect.null) { $0.union(CGDisplayBounds($1)) }
    }
}

struct LiveNode {
    var node: AXNode
    var el: AXUIElement
    var clip: CGRect?        // clip that applied to this node (handed down by its ancestors)
}

/// What the executor needs to act on a ref.
public struct AXElementHandle {
    public let ref: Int
    public let element: AXUIElement
    public let frame: CGRect          // global, top-left origin
    public let role: String
    public let isSecure: Bool
    public var center: CGPoint { CGPoint(x: frame.midX, y: frame.midY) }
}

/// A change notification, reduced to what must be re-read.
struct AXEvent {
    enum Kind: Int { case value = 0, focus, subtree, menuOpened, menuClosed, full }
    var kind: Kind
    var element: AXUIElement?
}

public struct ScreenReadStats: Sendable {
    public var elementsVisited = 0
    public var milliseconds = 0.0
    public var partial = false
    public var truncated = false
}

// MARK: - Live source

/// Reads the frontmost app's focused window (and any open menu, walked as its own window) through the
/// accessibility tree. Walks only what is on screen, under an element cap and a time budget.
/// Keeps the `AXUIElement` behind every ref: `element(for:)`.
public final class AXTargetSource: TargetSource {
    public let origin: TargetOrigin = .accessibility
    public var limits: ScreenLimits
    /// Read this process instead of the frontmost app (tests; or when the assistant's own window is in front).
    public var pinnedPID: pid_t?
    /// Text recognition for windows whose accessibility tree is thin (set by the integrator; this module does not
    /// depend on VectorGrounding). Called on the read queue with the process being read; returns role "text" targets
    /// (refs are replaced, frames are global). Nil = no fallback.
    public var thinFallback: ((pid_t) -> [Target])?
    /// A front window with fewer labelled controls than this counts as thin.
    public var thinThreshold = 3
    /// At most this many recognised lines are added to the list.
    public var fallbackMaxLines = 80

    /// All tree reads and state changes happen here.
    let queue = DispatchQueue(label: "vector.screen.ax", qos: .userInitiated)
    private let lock = NSLock()
    private var handles: [Int: AXElementHandle] = [:]
    private var _lastStats = ScreenReadStats()
    private var _generation = 0

    // State below is touched only on `queue`.
    private var pid: pid_t = 0
    private var appEl: AXUIElement?
    private var appName = ""
    private var bundleID: String?
    private var windowEl: AXUIElement?
    private var win: [LiveNode] = []
    private var menuBar: [LiveNode] = []
    private var menu: [LiveNode] = []
    private var menuTitle: String?
    private var menuHint: AXUIElement?
    private var index: [ElKey: Int] = [:]
    private var indexDirty = true
    private var truncated = false
    private var prepared: [pid_t: Bool] = [:]     // pid -> AXManualAccessibility was accepted (Electron)
    private let allocator = RefAllocator()
    private var renumbered = false
    private var lastSnapshot: ScreenSnapshot?
    private var windowTargetCount = 0
    private var fallbackTargets: [Target] = []
    private var fallbackNote: String?
    private var electronCache: [String: Bool] = [:]

    public init(limits: ScreenLimits = ScreenLimits()) { self.limits = limits }

    public static var isTrusted: Bool { AXIsProcessTrusted() }

    // MARK: Public API

    public func snapshot() async throws -> ScreenSnapshot {
        try await withCheckedThrowingContinuation { c in
            queue.async { c.resume(with: Result { try self.readFull().snapshot }) }
        }
    }

    /// Element, frame and role behind a ref of the latest snapshot. Thread-safe.
    public func element(for ref: Int) -> AXElementHandle? {
        lock.lock(); defer { lock.unlock() }
        return handles[ref]
    }

    /// Timing and size of the latest read.
    public var lastStats: ScreenReadStats { lock.lock(); defer { lock.unlock() }; return _lastStats }
    /// Goes up by one each time the app or window changes (refs restart at 1).
    public var generation: Int { lock.lock(); defer { lock.unlock() }; return _generation }
    /// The process being read.
    public var currentPID: pid_t { queue.sync { pid } }

    /// AXPress on the element behind `ref`. False if the ref is unknown or the element refuses.
    @discardableResult public func press(ref: Int) -> Bool {
        guard let h = element(for: ref) else { return false }
        return AXUIElementPerformAction(h.element, kAXPressAction as CFString) == .success
    }

    /// Sets AXValue. Refuses secure text fields.
    @discardableResult public func setValue(ref: Int, value: String) -> Bool {
        guard let h = element(for: ref), !h.isSecure else { return false }
        return AXUIElementSetAttributeValue(h.element, kAXValueAttribute as CFString, value as CFString) == .success
    }

    /// Gives keyboard focus to the element behind `ref`.
    @discardableResult public func focus(ref: Int) -> Bool {
        guard let h = element(for: ref) else { return false }
        return AXUIElementSetAttributeValue(h.element, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success
    }

    /// Re-read only the element behind `ref` (one round trip) and return the updated snapshot.
    public func reread(ref: Int) async -> ScreenSnapshot? {
        guard let h = element(for: ref) else { return nil }
        return await withCheckedContinuation { c in
            queue.async { c.resume(returning: self.apply([AXEvent(kind: .value, element: h.element)]).snapshot) }
        }
    }

    /// Re-read only the subtree under the element behind `ref`.
    public func rereadSubtree(ref: Int) async -> ScreenSnapshot? {
        guard let h = element(for: ref) else { return nil }
        return await withCheckedContinuation { c in
            queue.async { c.resume(returning: self.apply([AXEvent(kind: .subtree, element: h.element)]).snapshot) }
        }
    }

    // MARK: Full read (on queue)

    struct ReadResult { var snapshot: ScreenSnapshot; var newScreen: Bool; var full: Bool }

    func readFull() throws -> ReadResult {
        guard AXIsProcessTrusted() else { throw ScreenError.accessibilityDenied }
        let t0 = CFAbsoluteTimeGetCurrent()
        var target = pinnedPID ?? AX.frontmostPID()
        // Never read the host process's own UI: AppKit answers accessibility requests on the main thread and
        // aborts when its own windows are walked from this background queue. With our own window in front,
        // read the last other app, else the app that owns the menu bar, else report an empty screen.
        if target == getpid() {
            if pid != 0, pid != getpid(), NSRunningApplication(processIdentifier: pid) != nil { target = pid }
            else if let m = NSWorkspace.shared.menuBarOwningApplication?.processIdentifier, m != getpid() { target = m }
            else { return ReadResult(snapshot: ownWindowSnapshot(), newScreen: true, full: true) }
        }
        guard let newPID = target, newPID > 0 else { throw ScreenError.noFrontmostApp }

        var newScreen = false
        if newPID != pid || appEl == nil {
            pid = newPID
            let a = AXUIElementCreateApplication(newPID)
            AXUIElementSetMessagingTimeout(a, 1.0)
            appEl = a
            let running = NSRunningApplication(processIdentifier: newPID)
            appName = running?.localizedName ?? "pid \(newPID)"
            bundleID = running?.bundleIdentifier
            newScreen = true
            menuHint = nil
        }
        guard let app = appEl else { throw ScreenError.noFrontmostApp }
        let firstVisit = prepared[pid] == nil
        if firstVisit { prepared[pid] = prepare(app) }

        var visited = 0
        func readAll() {
            let deadline = CFAbsoluteTimeGetCurrent() + limits.timeBudget
            truncated = false
            let w = AX.element(app, "AXFocusedWindow") ?? AX.element(app, "AXMainWindow") ?? AX.elements(app, "AXWindows").first
            if (w == nil) != (windowEl == nil) || (w != nil && windowEl != nil && !CFEqual(w!, windowEl!)) { newScreen = true }
            windowEl = w
            win = w.map { walk(root: $0, depth: 0, clip: nil, deadline: deadline, maxNodes: limits.maxElements) } ?? []
            indexDirty = true
            readMenuBar(app, deadline: deadline)
            visited = win.count + menuBar.count + menu.count
        }
        readAll()
        fallbackTargets = []; fallbackNote = nil
        var result = rebuild(newScreen: newScreen)
        // Electron / Chromium build their tree lazily after the switch is set: give it a moment (up to ~3 s,
        // ends as soon as the window shows labelled controls and the count stops growing).
        if firstVisit, windowTargetCount < thinThreshold, !(bundleID ?? "").hasPrefix("com.apple.") {
            if prepared[pid] != true { AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue) }
            var prev = windowTargetCount
            for _ in 0..<20 {
                Thread.sleep(forTimeInterval: 0.15)
                readAll()
                result = rebuild(newScreen: false)
                if windowTargetCount >= thinThreshold && windowTargetCount == prev { break }
                prev = windowTargetCount
            }
        }
        if windowTargetCount < thinThreshold, windowEl != nil, let fb = thinFallback {
            let f0 = CFAbsoluteTimeGetCurrent()
            let lines = Array(fb(pid).filter { !$0.label.isEmpty }.prefix(fallbackMaxLines))
            let fbMs = (CFAbsoluteTimeGetCurrent() - f0) * 1000
            if !lines.isEmpty {
                fallbackTargets = lines
                fallbackNote = "accessibility tree thin (\(windowTargetCount) labelled controls in the window): text read from a screenshot, \(lines.count) lines in \(Int(fbMs)) ms"
                result = rebuild(newScreen: false)
            }
        }
        record(ms: (CFAbsoluteTimeGetCurrent() - t0) * 1000, visited: visited, partial: false)
        return ReadResult(snapshot: result, newScreen: newScreen || renumbered, full: true)
    }

    /// The host app's own window is in front and there is no other app to read: an empty screen, no AX calls.
    private func ownWindowSnapshot() -> ScreenSnapshot {
        pid = 0; appEl = nil; windowEl = nil; win = []; menuBar = []; menu = []; menuTitle = nil; menuHint = nil
        indexDirty = true; truncated = false; fallbackTargets = []; fallbackNote = nil
        allocator.reset()
        let name = NSRunningApplication.current.localizedName ?? ProcessInfo.processInfo.processName
        let snap = ScreenSnapshot(appName: name, bundleID: Bundle.main.bundleIdentifier, pid: getpid(),
                                  windowTitle: "(\(name)'s own window)", targets: [])
        lastSnapshot = snap
        lock.lock(); handles = [:]; _generation += 1; lock.unlock()
        return snap
    }

    /// Switch on the accessibility tree of Electron and Chromium apps. Returns true if the app accepted
    /// AXManualAccessibility (only Electron does).
    private func prepare(_ app: AXUIElement) -> Bool {
        let manual = AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue) == .success
        let chromium = ["com.google.Chrome", "com.microsoft.edgemac", "com.brave.Browser", "org.chromium.Chromium",
                        "com.vivaldi.Vivaldi", "company.thebrowser.Browser", "com.operasoftware.Opera"]
        if let b = bundleID, chromium.contains(where: { b.hasPrefix($0) }) || isElectron() {
            AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
        }
        return manual
    }

    /// An Electron or CEF app (Chromium inside): detected from its bundle.
    private func isElectron() -> Bool {
        guard let b = bundleID else { return false }
        if let c = electronCache[b] { return c }
        var found = false
        if let url = NSRunningApplication(processIdentifier: pid)?.bundleURL {
            let fw = url.appendingPathComponent("Contents/Frameworks")
            let names = (try? FileManager.default.contentsOfDirectory(atPath: fw.path)) ?? []
            found = names.contains { $0.hasPrefix("Electron Framework") || $0.hasPrefix("Chromium Embedded Framework")
                || $0.hasPrefix("Microsoft Edge Framework") || $0.hasPrefix("Google Chrome Framework") }
        }
        electronCache[b] = found
        return found
    }

    /// Depth-first walk that skips everything outside the visible rectangle.
    private func walk(root: AXUIElement, depth: Int, clip: CGRect?, deadline: CFAbsoluteTime, maxNodes: Int) -> [LiveNode] {
        var out: [LiveNode] = []
        // (element, depth, clip, index in `out` of the nearest enclosing scroll area or -1)
        var stack: [(AXUIElement, Int, CGRect?, Int)] = [(root, depth, clip, -1)]
        while let (el, d, clipIn, scroll) = stack.popLast() {
            if out.count >= maxNodes || CFAbsoluteTimeGetCurrent() > deadline { truncated = true; break }
            guard let (n, kids) = AX.fetch(el, depth: d) else { continue }
            if d > depth, let c = clipIn, n.hasSize, let f = n.frame, !(c.isNull || c.isEmpty), !f.intersects(c) {
                if scroll >= 0 {
                    if f.minY >= c.maxY { out[scroll].node.moreBelow = true } else if f.maxY <= c.minY { out[scroll].node.moreAbove = true }
                }
                continue
            }
            out.append(LiveNode(node: n, el: el, clip: clipIn))
            let clipOut = CompactBuilder.childClip(n, incoming: clipIn)
            if let c = clipOut, c.isNull || c.isEmpty { continue }       // closed menu, or scrolled fully away
            if n.role == "MenuBarItem" && d > depth { continue }
            let scrollOut = n.role == "ScrollArea" ? out.count - 1 : scroll
            for k in kids.reversed() { stack.append((k, d + 1, clipOut, scrollOut)) }
        }
        return out
    }

    private func readMenuBar(_ app: AXUIElement, deadline: CFAbsoluteTime) {
        menuBar = []
        var openItem: (AXUIElement, String)?
        if let bar = AX.element(app, "AXMenuBar") {
            for it in AX.elements(bar, "AXChildren") {
                guard var (n, _) = AX.fetch(it, depth: 0) else { continue }
                if n.selected { openItem = (it, n.title) }
                n.selected = false
                if limits.includeMenuBar { menuBar.append(LiveNode(node: n, el: it, clip: nil)) }
            }
        }
        menu = []; menuTitle = nil
        // Menus are separate windows at the pop-up menu level. The window list is the reliable sign that one
        // is open: TextEdit's menu bar item reports AXSelected = 0 while its menu is showing, and a closed
        // menu element keeps its old frame.
        let menuWindows = Self.menuWindowBounds(pid: pid)
        if menuWindows.isEmpty { menuHint = nil }
        if let (item, title) = openItem, let m = AX.elements(item, "AXChildren").first {
            readMenu(m, title: title, deadline: deadline)
        } else if let hint = menuHint {
            readMenu(hint, title: nil, deadline: deadline)
            if menu.isEmpty { menuHint = nil }
        } else if !menuWindows.isEmpty, let bar = AX.element(app, "AXMenuBar"),
                  let found = AX.elements(bar, "AXChildren").lazy.compactMap({ item -> (AXUIElement, String)? in
                      guard let m = AX.elements(item, "AXChildren").first, let f = AX.fetch(m, depth: 0)?.node.frame, f.width > 1,
                            menuWindows.contains(where: { abs($0.minX - f.minX) < 12 && abs($0.minY - f.minY) < 12 }) else { return nil }
                      return (m, AX.string(item, "AXTitle"))
                  }).first {
            readMenu(found.0, title: found.1, deadline: deadline)
        } else if let f = AX.element(app, "AXFocusedUIElement") {
            // A context or pop-up menu takes keyboard focus while it is open.
            var e: AXUIElement? = f, top: AXUIElement?
            for _ in 0..<6 {
                guard let cur = e else { break }
                let r = AX.string(cur, "AXRole")
                if r == "AXMenu" { top = cur } else if r != "AXMenuItem" { break }
                e = AX.element(cur, "AXParent")
            }
            if let top, !win.contains(where: { CFEqual($0.el, top) }) { readMenu(top, title: nil, deadline: deadline) }
        }
    }

    /// Bounds of this process's on-screen pop-up menu windows (window level 101).
    static func menuWindowBounds(pid: pid_t) -> [CGRect] {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else { return [] }
        return list.compactMap { w in
            guard (w[kCGWindowOwnerPID as String] as? Int32) == pid, (w[kCGWindowLayer as String] as? Int) == 101,
                  let b = w[kCGWindowBounds as String] as? NSDictionary, let r = CGRect(dictionaryRepresentation: b) else { return nil }
            return r
        }
    }

    /// Close the open menu (AXCancel). An Escape key event does not always reach a menu opened by AXPress.
    @discardableResult public func cancelOpenMenu() -> Bool {
        queue.sync {
            guard let root = menu.first else { return false }
            return AXUIElementPerformAction(root.el, kAXCancelAction as CFString) == .success
        }
    }

    private func readMenu(_ m: AXUIElement, title: String?, deadline: CFAbsoluteTime) {
        let nodes = walk(root: m, depth: 0, clip: nil, deadline: deadline, maxNodes: 400)
        guard let root = nodes.first, root.node.role == "Menu", root.node.hasSize else { menu = []; menuTitle = nil; return }
        menu = nodes
        var t = title ?? root.node.title
        if t.isEmpty, let p = AX.element(m, "AXParent") {
            t = AX.string(p, "AXTitle")
            if t.isEmpty { t = AX.string(p, "AXDescription") }
        }
        menuTitle = t.isEmpty ? "context menu" : t
    }

    // MARK: Partial re-read (on queue)

    /// Apply change notifications by re-reading only what they name. Falls back to a full read.
    func apply(_ events: [AXEvent]) -> (snapshot: ScreenSnapshot?, newScreen: Bool, full: Bool) {
        func full() -> (ScreenSnapshot?, Bool, Bool) {
            guard let r = try? readFull() else { return (nil, false, true) }
            return (r.snapshot, r.newScreen, true)
        }
        guard let app = appEl, lastSnapshot != nil, !events.contains(where: { $0.kind == .full }) else { return full() }
        let t0 = CFAbsoluteTimeGetCurrent()
        let deadline = t0 + limits.partialBudget
        if events.contains(where: { $0.kind == .focus }) {
            let w = AX.element(app, "AXFocusedWindow")
            if let w, let cur = windowEl { if !CFEqual(w, cur) { return full() } } else if (w == nil) != (windowEl == nil) { return full() }
        }
        // Strongest request per element.
        var order: [ElKey] = []
        var kinds: [ElKey: AXEvent.Kind] = [:]
        for e in events {
            guard let el = e.element else { continue }
            let k = ElKey(el: el)
            if let old = kinds[k] { if e.kind.rawValue > old.rawValue { kinds[k] = e.kind } } else { kinds[k] = e.kind; order.append(k) }
        }
        if order.count > 12 { return full() }
        var visited = 0
        for k in order {
            if CFAbsoluteTimeGetCurrent() > deadline { return full() }
            let el = k.el
            switch kinds[k]! {
            case .menuOpened:
                menuHint = el
                readMenu(el, title: nil, deadline: deadline)
                visited += menu.count
            case .menuClosed:
                // A closed menu element can keep reporting its old frame: drop the hint and let the full
                // read decide from the menu bar's selected item whether any menu is still open.
                menuHint = nil
                return full()
            case .value:
                guard let n = refetch(el) else { return full() }
                visited += n
            case .focus:
                for i in win.indices where win[i].node.focused { win[i].node.focused = false }
                guard let n = refetch(el) ?? rewalk(el, deadline: deadline) else { return full() }
                visited += n
            case .subtree:
                guard let n = rewalk(el, deadline: deadline) else { return full() }
                visited += n
            case .full: return full()
            }
        }
        let snap = rebuild(newScreen: false)
        record(ms: (CFAbsoluteTimeGetCurrent() - t0) * 1000, visited: visited, partial: true)
        return (snap, renumbered, false)
    }

    /// The web content element of the current window, if any. Call on `queue`.
    func webAreaOnQueue() -> AXUIElement? { win.first { $0.node.role == "WebArea" }?.el }

    private func lookup(_ el: AXUIElement) -> Int? {
        if indexDirty {
            index = [:]
            for (i, n) in win.enumerated() { index[ElKey(el: n.el)] = i }
            indexDirty = false
        }
        return index[ElKey(el: el)]
    }

    /// Nearest ancestor (or self) that is in the window tree.
    private func knownAncestor(_ el: AXUIElement) -> Int? {
        var cur: AXUIElement? = el
        for _ in 0..<8 {
            guard let c = cur else { return nil }
            if let i = lookup(c) { return i }
            cur = AX.element(c, "AXParent")
        }
        return nil
    }

    /// Re-read one known element's own attributes. Returns elements read, or nil if it is not a known leaf case.
    private func refetch(_ el: AXUIElement) -> Int? {
        if let i = lookup(el) {
            if win[i].node.role == "ScrollBar" {
                // The container scrolled: other controls are on screen now. Re-read the scroll area.
                var p = i - 1
                while p >= 0, win[p].node.depth >= win[i].node.depth { p -= 1 }
                if p >= 0 { return rewalkIndex(p, deadline: CFAbsoluteTimeGetCurrent() + limits.partialBudget) }
            }
            guard let (n, _) = AX.fetch(el, depth: win[i].node.depth) else { return nil }
            win[i].node = n
            return 1
        }
        if let i = menu.firstIndex(where: { CFEqual($0.el, el) }) {
            guard let (n, _) = AX.fetch(el, depth: menu[i].node.depth) else { return nil }
            menu[i].node = n
            return 1
        }
        if let i = menuBar.firstIndex(where: { CFEqual($0.el, el) }) {
            guard var (n, _) = AX.fetch(el, depth: 0) else { return nil }
            n.selected = false
            menuBar[i].node = n
            return 1
        }
        // Unknown element (a label inside a row, a new control): re-read the nearest known container.
        guard let a = knownAncestor(el) else { return 0 }      // outside the visible tree: nothing to do
        return rewalkIndex(a, deadline: CFAbsoluteTimeGetCurrent() + limits.partialBudget)
    }

    private func rewalk(_ el: AXUIElement, deadline: CFAbsoluteTime) -> Int? {
        if menu.contains(where: { CFEqual($0.el, el) }), let root = menu.first {
            readMenu(root.el, title: menuTitle, deadline: deadline)
            return menu.count
        }
        guard let a = knownAncestor(el) else { return 0 }
        return rewalkIndex(a, deadline: deadline)
    }

    /// Replace the subtree rooted at window node `i` with a fresh walk.
    private func rewalkIndex(_ i: Int, deadline: CFAbsoluteTime) -> Int? {
        let root = win[i]
        var end = i + 1
        while end < win.count, win[end].node.depth > root.node.depth { end += 1 }
        let wasTruncated = truncated
        truncated = false
        let fresh = walk(root: root.el, depth: root.node.depth, clip: root.clip, deadline: deadline,
                         maxNodes: max(200, limits.maxElements - (win.count - (end - i))))
        if truncated || fresh.isEmpty { truncated = wasTruncated; return nil }
        truncated = wasTruncated
        win.replaceSubrange(i..<end, with: fresh)
        indexDirty = true
        return fresh.count
    }

    // MARK: Build

    private func rebuild(newScreen: Bool) -> ScreenSnapshot {
        let all = win + menuBar + menu
        let built = CompactBuilder.build(nodes: all.map(\.node), bounds: AX.displayBounds(), limits: limits)
        if newScreen { allocator.reset() }
        windowTargetCount = built.entries.reduce(0) { $0 + ($1.nodeIndex < win.count && !$1.label.isEmpty ? 1 : 0) }
        let refs = allocator.assign(built.entries, identities: built.entries.map { ElKey(el: all[$0.nodeIndex].el) })
        // Renumbered at the ceiling: old refs are void, so this counts as a new screen (resent in full).
        renumbered = allocator.didRenumber
        let newScreen = newScreen || renumbered
        var table: [Int: AXElementHandle] = [:]
        var targets: [Target] = []
        targets.reserveCapacity(refs.count)
        for (e, r) in zip(built.entries, refs) {
            targets.append(Target(ref: r, role: e.role, label: e.label, value: e.value, frame: e.frame,
                                  origin: .accessibility, isSecure: e.isSecure, isFocused: e.isFocused,
                                  isSelected: e.isSelected))
            table[r] = AXElementHandle(ref: r, element: all[e.nodeIndex].el, frame: e.frame, role: e.role, isSecure: e.isSecure)
        }
        for (i, t) in fallbackTargets.enumerated() {          // text read by screenshot: refs 20000+, clicked by frame
            targets.append(Target(ref: 20000 + i, role: t.role, label: t.label, frame: t.frame, origin: .textRecognition))
        }
        var title = win.first.map { $0.node.title } ?? ""
        if title.isEmpty, windowEl == nil { title = "(no window)" }
        // A pop-up menu opened inside the window is part of the window walk: name it.
        var mTitle = menuTitle
        if mTitle == nil, let mi = win.firstIndex(where: { $0.node.role == "Menu" && $0.node.hasSize }) {
            var p = mi - 1
            while p >= 0, win[p].node.depth >= win[mi].node.depth { p -= 1 }
            let parent = p >= 0 ? win[p].node : nil
            mTitle = [win[mi].node.title, parent?.title ?? "", parent?.desc ?? "", parent?.value ?? ""].first { !$0.isEmpty } ?? "menu"
        }
        let snap = ScreenSnapshot(appName: appName, bundleID: bundleID, pid: pid, windowTitle: title, menuTitle: mTitle,
                                  targets: targets, truncated: truncated || built.truncated, readNote: fallbackNote)
        lastSnapshot = snap
        lock.lock()
        handles = table
        if newScreen { _generation += 1 }
        lock.unlock()
        return snap
    }

    private func record(ms: Double, visited: Int, partial: Bool) {
        lock.lock()
        _lastStats = ScreenReadStats(elementsVisited: visited, milliseconds: ms, partial: partial, truncated: truncated)
        lock.unlock()
    }
}
