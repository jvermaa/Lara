import Foundation
import AppKit
import ApplicationServices
import CoreGraphics
import VectorCore

// MARK: - Ref resolution

/// Turns a numeric ref from the compact screen list into the live accessibility element and its frame
/// (global screen coordinates, top-left origin). The screen module's accessibility source conforms to this;
/// targets from text recognition or vision return a nil element and only a frame.
public protocol RefResolver: AnyObject {
    func resolve(ref: Int) -> (element: AXUIElement?, frame: CGRect)?
}

/// Resolver backed by a closure (lets the integrator bridge any source without a new type).
public final class ClosureRefResolver: RefResolver {
    private let body: (Int) -> (element: AXUIElement?, frame: CGRect)?
    public init(_ body: @escaping (Int) -> (element: AXUIElement?, frame: CGRect)?) { self.body = body }
    public func resolve(ref: Int) -> (element: AXUIElement?, frame: CGRect)? { body(ref) }
}

// MARK: - Seams (system implementations below; tests swap in mocks)

/// Synthetic mouse and keyboard input.
public protocol InputPoster: AnyObject {
    func click(at point: CGPoint) -> Bool
    func doubleClick(at point: CGPoint) -> Bool
    func key(code: CGKeyCode, flags: CGEventFlags) -> Bool
    /// Unicode text, no key codes involved (layout independent).
    func type(_ text: String) -> Bool
    /// Positive `lines` scrolls content up (wheel away from the user), as CGEvent does.
    func scroll(vertical: Int32, horizontal: Int32, at point: CGPoint?) -> Bool
    /// Put `text` on the clipboard and press cmd+V. Returns what puts the earlier clipboard back (call it once the
    /// paste has landed), nil when nothing was pasted.
    func paste(_ text: String) -> (() -> Void)?
}

public extension InputPoster {
    func paste(_ text: String) -> (() -> Void)? { type(text) ? {} : nil }
}

/// What sits under a screen point: the hit element first, then its ancestors.
public struct HitInfo: Equatable, Sendable {
    public var role: String
    public var label: String
    public var pid: pid_t
    /// Live frame of this element (nil when unreadable).
    public var frame: CGRect?
    /// This element is the one the action meant (same accessibility element as the resolved ref).
    public var isIntended: Bool
    /// Same window as the intended element (nil when unknown or no intended element).
    public var sameWindow: Bool?
    public init(role: String, label: String, pid: pid_t, frame: CGRect? = nil, isIntended: Bool = false,
                sameWindow: Bool? = nil) {
        self.role = role; self.label = label; self.pid = pid; self.frame = frame
        self.isIntended = isIntended; self.sameWindow = sameWindow
    }
    /// Has letters or digits a rule can judge.
    public var hasReadableLabel: Bool { label.contains { $0.isLetter || $0.isNumber } }
}

/// Accessibility calls on one element.
public protocol AXDriver: AnyObject {
    /// AXPress (or AXPick / AXConfirm); for a row or cell without one, AXPress on a same-named, non-toggle child.
    func press(_ element: AXUIElement) -> Bool
    /// Select a list row, outline row or icon-view item: AXSelected on it or its row/item ancestor,
    /// else AXSelectedRows / AXSelectedChildren on the containing table, outline or list.
    func select(_ element: AXUIElement) -> Bool
    /// AXSelected of the element (or its row/item ancestor); nil when it has none.
    func isSelected(_ element: AXUIElement) -> Bool?
    /// Send AXOpen to the element, else to its nearest ancestor offering it (a list-view cell); true when sent.
    /// Finder reports an error for AXOpen even when it opens the item, so callers verify the effect instead.
    func open(_ element: AXUIElement) -> Bool
    func setValue(_ element: AXUIElement, _ value: String) -> Bool
    func value(_ element: AXUIElement) -> String?
    func focus(_ element: AXUIElement) -> Bool
    func frame(_ element: AXUIElement) -> CGRect?
    /// Role without the AX prefix, e.g. "Button".
    func role(_ element: AXUIElement) -> String?
    /// Title, else description, else a short string value.
    func label(_ element: AXUIElement) -> String?
    /// The element under a global point (top-left origin) and up to `ancestors` of its parents, read live,
    /// each compared with `intended` (the element the action resolved to).
    func hitTest(_ point: CGPoint, ancestors: Int, intended: AXUIElement?) -> [HitInfo]
    /// Title of the app's focused (else main) window, read live.
    func windowTitle(pid: pid_t) -> String?
    /// Roles (no AX prefix) of up to `depth` ancestors, nearest first.
    func ancestorRoles(_ element: AXUIElement, depth: Int) -> [String]
    /// Labels (title/description) of up to `depth` ancestors, nearest first; "" where there is none.
    func ancestorLabels(_ element: AXUIElement, depth: Int) -> [String]
    /// Whether the element has keyboard focus (its app's focused element is it); nil when unreadable.
    func isFocused(_ element: AXUIElement) -> Bool?
    /// AXPress the nearest descendant (up to 4 down) labelled `label` that is not a toggle; true when it took.
    func pressInner(_ element: AXUIElement, label: String) -> Bool
    /// Ask the enclosing scroll view to bring the element into view (AXScrollToVisible); true when offered.
    func scrollToVisible(_ element: AXUIElement) -> Bool
    /// The heading of the window's content pane: the first label in the last split-group child (System Settings).
    func paneHeading(pid: pid_t) -> String?
    /// Role (no AX prefix) of the app's focused element; nil when nothing is focused or it cannot be read.
    func focusedRole(pid: pid_t) -> String?
    /// Value of the app's focused element (a text field's text, Terminal's whole buffer); nil when unreadable.
    func focusedValue(pid: pid_t) -> String?
}

// Requirements, not extension-only methods: an extension-only one is dispatched statically on `any AXDriver`, so the
// system driver's own version was never called (focusedRole always read nil).
public extension AXDriver {
    func focusedRole(pid: pid_t) -> String? { nil }
    func focusedValue(pid: pid_t) -> String? { nil }
}

/// Launching and activating applications.
public protocol AppLauncher: AnyObject {
    /// Launch or bring forward the app called `name`; returns once it is frontmost or the timeout passes.
    func open(name: String, timeout: TimeInterval) async -> (ok: Bool, message: String, pid: pid_t?)
    /// The app that has keyboard focus right now (read live, not from a cached notification).
    var frontmostPID: pid_t? { get }
    /// Bring an already running app forward; true once it is frontmost.
    func activate(pid: pid_t, timeout: TimeInterval) async -> Bool
    /// Name and bundle id of a running app.
    func appInfo(pid: pid_t) -> (name: String, bundleID: String?)?
    /// Ask the running app called `name` to quit and report whether it is gone within `timeout`.
    func quit(name: String, timeout: TimeInterval) async -> (ok: Bool, message: String)
}

public extension AppLauncher {
    func quit(name: String, timeout: TimeInterval) async -> (ok: Bool, message: String) { (false, "quitting apps is not available here") }
}

// MARK: - CGEvent input

public final class SystemInput: InputPoster {
    /// Pause between typed characters so slow text views keep up.
    public var chunkDelay: TimeInterval = 0.008
    public init() {}

    private let source = CGEventSource(stateID: .hidSystemState)

    private func post(_ e: CGEvent) {
        SyntheticInput.mark(e)
        e.post(tap: .cghidEventTap)
    }

    public func click(at p: CGPoint) -> Bool {
        guard let move = CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: p, mouseButton: .left),
              let down = CGEvent(mouseEventSource: source, mouseType: .leftMouseDown, mouseCursorPosition: p, mouseButton: .left),
              let up = CGEvent(mouseEventSource: source, mouseType: .leftMouseUp, mouseCursorPosition: p, mouseButton: .left)
        else { return false }
        post(move); usleep(15_000)
        down.setIntegerValueField(.mouseEventClickState, value: 1)
        up.setIntegerValueField(.mouseEventClickState, value: 1)
        post(down); usleep(8_000); post(up)
        return true
    }

    public func doubleClick(at p: CGPoint) -> Bool {
        guard let move = CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: p, mouseButton: .left)
        else { return false }
        post(move); usleep(15_000)
        for n in 1...2 {
            guard let down = CGEvent(mouseEventSource: source, mouseType: .leftMouseDown, mouseCursorPosition: p, mouseButton: .left),
                  let up = CGEvent(mouseEventSource: source, mouseType: .leftMouseUp, mouseCursorPosition: p, mouseButton: .left)
            else { return false }
            down.setIntegerValueField(.mouseEventClickState, value: Int64(n))
            up.setIntegerValueField(.mouseEventClickState, value: Int64(n))
            post(down); usleep(8_000); post(up); usleep(40_000)
        }
        return true
    }

    public func key(code: CGKeyCode, flags: CGEventFlags) -> Bool {
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: false) else { return false }
        down.flags = flags; up.flags = flags
        post(down); usleep(4_000); post(up)
        return true
    }

    public func type(_ text: String) -> Bool {
        // One character per key event: Chromium and Electron (VS Code's terminal, xterm.js) keep only a one-character
        // event and drop one carrying several, so "swift Helix.swift" arrived as "t". Newlines and tabs go as real keys.
        for ch in text {
            if ch == "\n" || ch == "\r\n" || ch == "\r" {
                guard key(code: 36, flags: []) else { return false }
            } else if ch == "\t" {
                guard key(code: 48, flags: []) else { return false }
            } else {
                let units = Array(String(ch).utf16)
                guard let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
                      let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false) else { return false }
                down.flags = []; up.flags = []
                down.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
                up.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
                post(down); post(up)
            }
            if chunkDelay > 0 { usleep(useconds_t(chunkDelay * 1_000_000)) }
        }
        return true
    }

    public func paste(_ text: String) -> (() -> Void)? {
        let pb = NSPasteboard.general
        let saved = (pb.pasteboardItems ?? []).map { item in item.types.compactMap { t in item.data(forType: t).map { (t, $0) } } }
        func restore() {
            pb.clearContents()
            pb.writeObjects(saved.map { pairs in
                let item = NSPasteboardItem()
                for (t, d) in pairs { item.setData(d, forType: t) }
                return item
            })
        }
        pb.clearContents()
        let item = NSPasteboardItem()
        item.setString(text, forType: .string)
        // Clipboard managers skip transient, concealed content (nspasteboard.org), so the typed text is not kept there.
        for marker in ["org.nspasteboard.TransientType", "org.nspasteboard.ConcealedType"] {
            item.setString("", forType: NSPasteboard.PasteboardType(marker))
        }
        guard pb.writeObjects([item]) else { restore(); return nil }
        let ours = pb.changeCount
        guard key(code: 9, flags: .maskCommand) else { restore(); return nil }  // cmd+V
        return {
            // Something copied since (the owner) is kept.
            if pb.changeCount == ours { restore() }
        }
    }

    public func scroll(vertical: Int32, horizontal: Int32, at point: CGPoint?) -> Bool {
        if let p = point, let move = CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: p,
                                             mouseButton: .left) {
            post(move); usleep(15_000)
        }
        guard let e = CGEvent(scrollWheelEvent2Source: source, units: .line, wheelCount: 2,
                              wheel1: vertical, wheel2: horizontal, wheel3: 0) else { return false }
        if let p = point { e.location = p }
        post(e)
        return true
    }
}

// MARK: - Accessibility

public final class SystemAX: AXDriver {
    /// Per-call messaging timeout, so a hung app cannot stall the loop.
    public var timeout: Float = 1.0
    public init() {}

    private func prep(_ e: AXUIElement) { AXUIElementSetMessagingTimeout(e, timeout) }

    private func actionNames(_ e: AXUIElement) -> [String] {
        var names: CFArray?
        return (AXUIElementCopyActionNames(e, &names) == .success ? names as? [String] : nil) ?? []
    }

    private func element(_ e: AXUIElement, _ attr: String) -> AXUIElement? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(e, attr as CFString, &v) == .success, let v,
              CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return (v as! AXUIElement)
    }

    private func elements(_ e: AXUIElement, _ attr: String) -> [AXUIElement] {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(e, attr as CFString, &v) == .success, let arr = v as? [AnyObject] else { return [] }
        return arr.compactMap { CFGetTypeID($0) == AXUIElementGetTypeID() ? ($0 as! AXUIElement) : nil }
    }

    private func settable(_ e: AXUIElement, _ attr: String) -> Bool {
        var ok: DarwinBoolean = false
        return AXUIElementIsAttributeSettable(e, attr as CFString, &ok) == .success && ok.boolValue
    }

    /// Roles that toggle or change something: never pressed as a stand-in for their row.
    static let toggleRoles = ["checkbox", "switch", "toggle", "slider", "popup", "menubutton", "stepper", "incrementor",
                              "radio", "colorwell", "disclosure"]
    /// Rows, cells and icon-view items: selected, not pressed.
    static let itemRoles = ["row", "cell", "image", "icon", "statictext", "group", "outline", "listitem"]

    public func press(_ e: AXUIElement) -> Bool {
        prep(e)
        let actions = actionNames(e)
        // Prefer AXPress; menu-ish elements sometimes only offer AXPick / AXConfirm. AXOpen is `open`, on purpose not here.
        for a in [kAXPressAction as String, "AXPick", kAXConfirmAction as String] where actions.contains(a) {
            if AXUIElementPerformAction(e, a as CFString) == .success { return true }
        }
        // Rows and cells (System Settings sidebar) usually offer no AXPress; their same-named child button may.
        let r = (role(e) ?? "").lowercased()
        if Self.itemRoles.contains(where: r.contains), let name = label(e) {
            var queue = children(e).map { ($0, 1) }
            while !queue.isEmpty {
                let (c, depth) = queue.removeFirst()
                let cr = (role(c) ?? "").lowercased()
                if !Self.toggleRoles.contains(where: cr.contains), label(c) == name,
                   actionNames(c).contains(kAXPressAction as String),
                   AXUIElementPerformAction(c, kAXPressAction as CFString) == .success { return true }
                if depth < 3 { queue += children(c).map { ($0, depth + 1) } }
            }
        }
        if actions.isEmpty && !Self.itemRoles.contains(where: r.contains) {
            return AXUIElementPerformAction(e, kAXPressAction as CFString) == .success
        }
        return false
    }

    private func children(_ e: AXUIElement) -> [AXUIElement] { elements(e, kAXChildrenAttribute as String) }

    /// The element itself or its nearest ancestor (up to 3 up) carrying AXSelected (settable ones first).
    private func selectable(_ e: AXUIElement, settableOnly: Bool = false) -> AXUIElement? {
        var cur: AXUIElement? = e
        for _ in 0..<4 {
            guard let c = cur else { return nil }
            var v: CFTypeRef?
            if AXUIElementCopyAttributeValue(c, kAXSelectedAttribute as CFString, &v) == .success, v is NSNumber,
               !settableOnly || settable(c, kAXSelectedAttribute as String) { return c }
            let r = role(c) ?? ""
            if ["Window", "Application", "Outline", "Table", "List", "ScrollArea", "Browser"].contains(r) { return nil }
            cur = element(c, kAXParentAttribute as String)
        }
        return nil
    }

    /// Read back: the element's (or its row's) AXSelected, else whether a container's AXSelectedChildren /
    /// AXSelectedRows lists it (Finder icon view keeps the selection on the container).
    public func isSelected(_ e: AXUIElement) -> Bool? {
        prep(e)
        if let s = selectable(e) {
            var v: CFTypeRef?
            if AXUIElementCopyAttributeValue(s, kAXSelectedAttribute as CFString, &v) == .success, let n = v as? NSNumber,
               n.boolValue { return true }
        }
        var child = e, readable = false
        for _ in 0..<4 {
            guard let parent = element(child, kAXParentAttribute as String) else { break }
            for attr in [kAXSelectedChildrenAttribute as String, kAXSelectedRowsAttribute as String] {
                var v: CFTypeRef?
                guard AXUIElementCopyAttributeValue(parent, attr as CFString, &v) == .success, let list = v as? [AXUIElement]
                else { continue }
                readable = true
                if list.contains(where: { CFEqual($0, child) || CFEqual($0, e) }) { return true }
            }
            if ["Window", "Application"].contains(role(parent) ?? "") { break }
            child = parent
        }
        if let s = selectable(e) {
            var v: CFTypeRef?
            if AXUIElementCopyAttributeValue(s, kAXSelectedAttribute as CFString, &v) == .success, v is NSNumber { return false }
        }
        return readable ? false : nil
    }

    public func select(_ e: AXUIElement) -> Bool {
        prep(e)
        // Measured in Finder: icon items and list-view text fields carry AXSelected but it is read-only; the
        // list-view row has a settable one; the column-view list has settable AXSelectedChildren.
        if let item = selectable(e, settableOnly: true),
           AXUIElementSetAttributeValue(item, kAXSelectedAttribute as CFString, kCFBooleanTrue) == .success {
            return true
        }
        var child = e
        for _ in 0..<3 {
            guard let parent = element(child, kAXParentAttribute as String) else { return false }
            for attr in [kAXSelectedRowsAttribute as String, kAXSelectedChildrenAttribute as String] where settable(parent, attr) {
                if AXUIElementSetAttributeValue(parent, attr as CFString, [child] as CFArray) == .success { return true }
            }
            if ["Window", "Application"].contains(role(parent) ?? "") { return false }
            child = parent
        }
        return false
    }

    public func open(_ e: AXUIElement) -> Bool {
        prep(e)
        var cur: AXUIElement? = e
        for _ in 0..<3 {
            guard let c = cur else { return false }
            if actionNames(c).contains("AXOpen") {
                _ = AXUIElementPerformAction(c, "AXOpen" as CFString)   // result code is unreliable (see above)
                return true
            }
            cur = element(c, kAXParentAttribute as String)
        }
        return false
    }

    public func setValue(_ e: AXUIElement, _ value: String) -> Bool {
        prep(e)
        var settable: DarwinBoolean = false
        guard AXUIElementIsAttributeSettable(e, kAXValueAttribute as CFString, &settable) == .success, settable.boolValue
        else { return false }
        return AXUIElementSetAttributeValue(e, kAXValueAttribute as CFString, value as CFString) == .success
    }

    public func value(_ e: AXUIElement) -> String? {
        prep(e)
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(e, kAXValueAttribute as CFString, &v) == .success, let v else { return nil }
        if let s = v as? String { return s }
        if let n = v as? NSNumber { return n.stringValue }
        return nil
    }

    public func focus(_ e: AXUIElement) -> Bool {
        prep(e)
        return AXUIElementSetAttributeValue(e, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success
    }

    public func frame(_ e: AXUIElement) -> CGRect? {
        prep(e)
        var pv: CFTypeRef?, sv: CFTypeRef?
        guard AXUIElementCopyAttributeValue(e, kAXPositionAttribute as CFString, &pv) == .success,
              AXUIElementCopyAttributeValue(e, kAXSizeAttribute as CFString, &sv) == .success,
              let pv, let sv, CFGetTypeID(pv) == AXValueGetTypeID(), CFGetTypeID(sv) == AXValueGetTypeID() else { return nil }
        var p = CGPoint.zero, s = CGSize.zero
        AXValueGetValue(pv as! AXValue, .cgPoint, &p)
        AXValueGetValue(sv as! AXValue, .cgSize, &s)
        return CGRect(origin: p, size: s)
    }

    public func role(_ e: AXUIElement) -> String? {
        prep(e)
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(e, kAXRoleAttribute as CFString, &v) == .success, let r = v as? String else { return nil }
        return r.hasPrefix("AX") ? String(r.dropFirst(2)) : r
    }

    private func string(_ e: AXUIElement, _ attr: String) -> String? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(e, attr as CFString, &v) == .success, let s = v as? String, !s.isEmpty else { return nil }
        return s
    }

    public func label(_ e: AXUIElement) -> String? {
        prep(e)
        if let t = string(e, kAXTitleAttribute as String) { return t }
        if let d = string(e, kAXDescriptionAttribute as String) { return d }
        if let v = string(e, kAXValueAttribute as String), v.count <= 80 { return v }
        return nil
    }

    public func windowTitle(pid: pid_t) -> String? {
        let app = AXUIElementCreateApplication(pid)
        prep(app)
        guard let w = element(app, kAXFocusedWindowAttribute as String) ?? element(app, kAXMainWindowAttribute as String)
        else { return nil }
        return string(w, kAXTitleAttribute as String) ?? ""
    }

    public func ancestorLabels(_ e: AXUIElement, depth: Int) -> [String] {
        var out: [String] = [], cur = e
        for _ in 0..<depth {
            guard let p = element(cur, kAXParentAttribute as String) else { break }
            out.append(string(p, kAXTitleAttribute as String).flatMap { $0.isEmpty ? nil : $0 }
                       ?? string(p, kAXDescriptionAttribute as String) ?? "")
            cur = p
        }
        return out
    }

    public func isFocused(_ e: AXUIElement) -> Bool? {
        prep(e)
        var pid: pid_t = 0
        if AXUIElementGetPid(e, &pid) == .success,
           let f = element(AXUIElementCreateApplication(pid), kAXFocusedUIElementAttribute as String) {
            if CFEqual(f, e) { return true }
            // A web field may report its inner text element as focused.
            var cur: AXUIElement? = element(f, kAXParentAttribute as String)
            for _ in 0..<2 { guard let c = cur else { break }; if CFEqual(c, e) { return true }; cur = element(c, kAXParentAttribute as String) }
            return false
        }
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(e, kAXFocusedAttribute as CFString, &v) == .success, let n = v as? NSNumber
        else { return nil }
        return n.boolValue
    }

    public func pressInner(_ e: AXUIElement, label name: String) -> Bool {
        prep(e)
        guard !name.isEmpty else { return false }
        var queue = children(e).map { ($0, 1) }
        while !queue.isEmpty {
            let (c, depth) = queue.removeFirst()
            let cr = (role(c) ?? "").lowercased()
            if !Self.toggleRoles.contains(where: cr.contains), label(c) == name,
               actionNames(c).contains(kAXPressAction as String) {
                return AXUIElementPerformAction(c, kAXPressAction as CFString) == .success
            }
            if depth < 4 { queue += children(c).map { ($0, depth + 1) } }
        }
        return false
    }

    public func focusedRole(pid: pid_t) -> String? {
        let app = AXUIElementCreateApplication(pid)
        prep(app)
        return element(app, kAXFocusedUIElementAttribute as String).flatMap { role($0) }
    }

    public func focusedValue(pid: pid_t) -> String? {
        let app = AXUIElementCreateApplication(pid)
        prep(app)
        return element(app, kAXFocusedUIElementAttribute as String).flatMap { value($0) }
    }

    public func scrollToVisible(_ e: AXUIElement) -> Bool {
        prep(e)
        guard actionNames(e).contains("AXScrollToVisible") else { return false }
        return AXUIElementPerformAction(e, "AXScrollToVisible" as CFString) == .success
    }

    public func paneHeading(pid: pid_t) -> String? {
        let app = AXUIElementCreateApplication(pid)
        prep(app)
        guard let w = element(app, kAXFocusedWindowAttribute as String) ?? element(app, kAXMainWindowAttribute as String)
        else { return nil }
        // Find the split group holding sidebar + content; the content is its last child.
        var queue = children(w).map { ($0, 1) }
        var split: AXUIElement?
        while !queue.isEmpty, split == nil {
            let (c, d) = queue.removeFirst()
            if role(c) == "SplitGroup" { split = c; break }
            if d < 4 { queue += children(c).map { ($0, d + 1) } }
        }
        guard let pane = split.flatMap({ children($0).last }) else { return nil }
        var q2 = [(pane, 0)]
        while !q2.isEmpty {
            let (c, d) = q2.removeFirst()
            let r = role(c) ?? ""
            if ["StaticText", "Heading"].contains(r), let l = label(c), !l.isEmpty { return l }
            if d < 10 { q2 += children(c).map { ($0, d + 1) } }
        }
        return nil
    }

    public func ancestorRoles(_ e: AXUIElement, depth: Int) -> [String] {
        var out: [String] = [], cur = e
        for _ in 0..<depth {
            guard let p = element(cur, kAXParentAttribute as String) else { break }
            out.append(role(p) ?? ""); cur = p
        }
        return out
    }

    public func hitTest(_ point: CGPoint, ancestors: Int, intended: AXUIElement?) -> [HitInfo] {
        let sys = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(sys, timeout)
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(sys, Float(point.x), Float(point.y), &hit) == .success, var el = hit else { return [] }
        var sameWindow: Bool?
        if let intended, let w1 = element(el, kAXWindowAttribute as String), let w2 = element(intended, kAXWindowAttribute as String) {
            sameWindow = CFEqual(w1, w2)
        }
        var out: [HitInfo] = []
        for i in 0...max(0, ancestors) {
            var pid: pid_t = 0
            AXUIElementGetPid(el, &pid)
            out.append(HitInfo(role: role(el) ?? "", label: label(el) ?? "", pid: pid, frame: frame(el),
                               isIntended: intended.map { CFEqual(el, $0) } ?? false, sameWindow: i == 0 ? sameWindow : nil))
            guard let parent = element(el, kAXParentAttribute as String) else { break }
            el = parent
            if role(el) == "Window" || role(el) == "Application" { break }
        }
        return out
    }
}

// MARK: - App launching

public final class WorkspaceLauncher: AppLauncher {
    public init() {}

    /// Spoken names that differ from the bundle name.
    public static let aliases: [String: String] = [
        "settings": "System Settings", "system preferences": "System Settings", "preferences": "System Settings",
        "chrome": "Google Chrome", "google": "Google Chrome", "vs code": "Visual Studio Code", "vscode": "Visual Studio Code",
        "code": "Visual Studio Code", "terminal app": "Terminal", "app store": "App Store", "facetime": "FaceTime",
        "music app": "Music", "apple music": "Music", "itunes": "Music", "mail app": "Mail", "calendar app": "Calendar",
        "text edit": "TextEdit", "textedit": "TextEdit", "word": "Microsoft Word", "excel": "Microsoft Excel",
    ]

    static let searchDirs: [String] = [
        "/Applications", "/System/Applications", "/System/Applications/Utilities", "/Applications/Utilities",
        NSHomeDirectory() + "/Applications", "/System/Library/CoreServices", "/System/Cryptexes/App/System/Applications",
    ]

    /// Find the app bundle for a spoken or typed name.
    public static func findApp(named raw: String) -> URL? {
        var name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.lowercased().hasSuffix(".app") { name = String(name.dropLast(4)) }
        if let a = aliases[name.lowercased()] { name = a }
        if name.contains("."), !name.contains(" "), let u = NSWorkspace.shared.urlForApplication(withBundleIdentifier: name) {
            return u
        }
        let lower = name.lowercased()
        if let r = NSWorkspace.shared.runningApplications.first(where: { $0.localizedName?.lowercased() == lower }),
           let u = r.bundleURL { return u }
        var partial: URL?
        for dir in searchDirs {
            guard let items = try? FileManager.default.contentsOfDirectory(atPath: dir) else { continue }
            for item in items where item.hasSuffix(".app") {
                let base = String(item.dropLast(4)).lowercased()
                if base == lower { return URL(fileURLWithPath: dir).appendingPathComponent(item) }
                if partial == nil, base.contains(lower) { partial = URL(fileURLWithPath: dir).appendingPathComponent(item) }
            }
        }
        return partial
    }

    public var frontmostPID: pid_t? {
        let sys = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(sys, 0.5)
        var v: CFTypeRef?
        if AXUIElementCopyAttributeValue(sys, kAXFocusedApplicationAttribute as CFString, &v) == .success, let v,
           CFGetTypeID(v) == AXUIElementGetTypeID() {
            var pid: pid_t = 0
            if AXUIElementGetPid(v as! AXUIElement, &pid) == .success, pid > 0 { return pid }
        }
        return NSWorkspace.shared.frontmostApplication?.processIdentifier
    }

    private func waitFrontmost(_ pid: pid_t, timeout: TimeInterval) async -> Bool {
        let end = Date().addingTimeInterval(timeout)
        repeat {
            if frontmostPID == pid { return true }
            try? await Task.sleep(nanoseconds: 50_000_000)
        } while Date() < end
        return frontmostPID == pid
    }

    public func appInfo(pid: pid_t) -> (name: String, bundleID: String?)? {
        guard let a = NSRunningApplication(processIdentifier: pid) else { return nil }
        return (a.localizedName ?? a.bundleURL?.deletingPathExtension().lastPathComponent ?? "pid \(pid)", a.bundleIdentifier)
    }

    public func activate(pid: pid_t, timeout: TimeInterval) async -> Bool {
        if frontmostPID == pid { return true }
        guard let app = NSRunningApplication(processIdentifier: pid) else { return false }
        app.activate()
        if await waitFrontmost(pid, timeout: min(0.6, timeout)) { return true }
        if let u = app.bundleURL {
            let cfg = NSWorkspace.OpenConfiguration(); cfg.activates = true
            _ = try? await NSWorkspace.shared.openApplication(at: u, configuration: cfg)
        }
        let end = Date().addingTimeInterval(max(0, timeout - 0.6))
        while Date() < end {
            if await waitFrontmost(pid, timeout: 0.6) { return true }
            app.activate()
        }
        return frontmostPID == pid
    }

    public func open(name: String, timeout: TimeInterval) async -> (ok: Bool, message: String, pid: pid_t?) {
        guard let url = Self.findApp(named: name) else { return (false, "no app called \"\(name)\" is installed", nil) }
        let appName = url.deletingPathExtension().lastPathComponent
        let cfg = NSWorkspace.OpenConfiguration(); cfg.activates = true
        let app: NSRunningApplication
        do { app = try await NSWorkspace.shared.openApplication(at: url, configuration: cfg) }
        catch { return (false, "could not open \(appName): \(error.localizedDescription)", nil) }
        let pid = app.processIdentifier
        // Cooperative activation (macOS 14+) often ignores `activates` when the caller is not active
        // (measured: 8 s and never from xctest), so ask the app directly every 0.6 s until the timeout.
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if await waitFrontmost(pid, timeout: 0.6) { return (true, "opened \(appName); it is frontmost", pid) }
            app.activate()
        }
        return (false, "opened \(appName) but it did not come to the front within \(Int(timeout)) s", pid)
    }

    public func quit(name: String, timeout: TimeInterval) async -> (ok: Bool, message: String) {
        var want = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if want.lowercased().hasSuffix(".app") { want = String(want.dropLast(4)) }
        want = Self.aliases[want.lowercased()] ?? want
        let l = want.lowercased()
        func base(_ a: NSRunningApplication) -> String { a.bundleURL?.deletingPathExtension().lastPathComponent ?? "" }
        let running = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
        let partial = running.filter { ($0.localizedName ?? base($0)).lowercased().contains(l) }
        guard let app = running.first(where: { $0.localizedName?.lowercased() == l || base($0).lowercased() == l || $0.bundleIdentifier?.lowercased() == l })
                ?? (partial.count == 1 ? partial[0] : nil)
        else { return (false, "\(want) is not running") }
        let shown = app.localizedName ?? base(app), pid = app.processIdentifier
        if pid == getpid() { return (false, "Lara does not quit itself") }
        // The app's own Quit, as from its menu: Chrome's hold-⌘Q warning does not apply, and an unsaved-changes
        // question still comes up (left for the owner; nothing is force-quit).
        _ = app.terminate()
        func gone() -> Bool { app.isTerminated || (kill(pid, 0) != 0 && errno == ESRCH) }
        func wait(_ secs: TimeInterval) async {
            let end = Date().addingTimeInterval(secs)
            while Date() < end, !gone() { try? await Task.sleep(nanoseconds: 100_000_000) }
        }
        await wait(timeout)
        if gone() { return (true, "quit \(shown); it is no longer running") }
        // terminate() is sometimes ignored (seen with Chrome and several windows): ask once more by Apple event,
        // the app's own quit command. The bundle id goes in as an argument, never into the script source.
        if Self.confirmDialog(pid: pid) == nil, let bid = app.bundleIdentifier {
            _ = FinderQuery.run("/usr/bin/osascript", ["-e", "on run argv", "-e", "ignoring application responses",
                                                       "-e", "tell application id (item 1 of argv) to quit",
                                                       "-e", "end ignoring", "-e", "end run", bid], timeout: 3)
            await wait(3)
            if gone() { return (true, "quit \(shown); it is no longer running") }
        }
        if let d = Self.confirmDialog(pid: pid) {
            return (false, "asked \(shown) to quit, but it is still open: it is asking you to confirm\(d.isEmpty ? "" : " (\"\(d)\")"); that is left for you")
        }
        return (false, "asked \(shown) to quit, but it is still open (it may be asking about unsaved changes; that is left for you)")
    }

    /// The text of a sheet or dialog the app is showing ("" when it has none readable), nil when there is none.
    static func confirmDialog(pid: pid_t) -> String? {
        let ax = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(ax, 0.5)
        func attr(_ e: AXUIElement, _ name: String) -> CFTypeRef? {
            var v: CFTypeRef?
            return AXUIElementCopyAttributeValue(e, name as CFString, &v) == .success ? v : nil
        }
        func text(_ e: AXUIElement) -> String {
            for c in (attr(e, kAXChildrenAttribute) as? [AXUIElement]) ?? [] where (attr(c, kAXRoleAttribute) as? String) == kAXStaticTextRole {
                if let s = attr(c, kAXValueAttribute) as? String, !s.isEmpty { return String(s.prefix(80)) }
            }
            return ""
        }
        for w in (attr(ax, kAXWindowsAttribute) as? [AXUIElement]) ?? [] {
            let sub = attr(w, kAXSubroleAttribute) as? String
            if sub == kAXDialogSubrole || sub == kAXSystemDialogSubrole { return text(w) }
            for c in (attr(w, kAXChildrenAttribute) as? [AXUIElement]) ?? [] where (attr(c, kAXRoleAttribute) as? String) == kAXSheetRole {
                return text(c)
            }
        }
        return nil
    }
}

// Key combo parsing (KeyStroke, KeyCombo) lives in VectorCore/KeyCombo.swift so the safety guard judges
// exactly what this executor posts.
