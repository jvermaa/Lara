import Foundation
import AppKit
import ApplicationServices
import VectorCore

/// Choose a menu-bar item by path ("File > Export…", "Format > Font > Bold") in whatever app is in front.
/// Titles match ignoring case and trailing "…"; then a unique prefix, then a unique contains match.
/// The leaf is gated like a press on a MenuItem with that label, so menu items get the same word rules as buttons.
public final class MenuActionExecutor: ActionExecutor {
    public var gate: SafetyGate?
    public init(gate: SafetyGate? = nil) { self.gate = gate }

    public func canExecute(_ action: Action) -> Bool {
        if case .menu = action { return true }
        return false
    }

    static func split(_ path: String) -> [String] {
        var s = path
        for sep in ["->", "→", "›", "»", "|"] { s = s.replacingOccurrences(of: sep, with: ">") }
        return s.split(separator: ">").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    static func norm(_ s: String) -> String {
        s.lowercased().replacingOccurrences(of: "…", with: "").replacingOccurrences(of: "...", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func attr(_ e: AXUIElement, _ a: String) -> CFTypeRef? {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(e, a as CFString, &v) == .success ? v : nil
    }
    private func title(_ e: AXUIElement) -> String { attr(e, kAXTitleAttribute as String) as? String ?? "" }
    private func children(_ e: AXUIElement) -> [AXUIElement] { attr(e, kAXChildrenAttribute as String) as? [AXUIElement] ?? [] }
    private func enabled(_ e: AXUIElement) -> Bool { (attr(e, kAXEnabledAttribute as String) as? Bool) ?? true }

    /// Items one level down: a menu-bar item or menu item holds one AXMenu, whose children are the items.
    private func items(_ e: AXUIElement) -> [AXUIElement] {
        let kids = children(e)
        if kids.count == 1, (attr(kids[0], kAXRoleAttribute as String) as? String) == kAXMenuRole as String { return children(kids[0]) }
        return kids
    }

    private func pick(_ want: String, from: [AXUIElement]) -> AXUIElement? {
        let w = Self.norm(want)
        let named = from.map { ($0, Self.norm(title($0))) }.filter { !$0.1.isEmpty }
        if let e = named.first(where: { $0.1 == w }) { return e.0 }
        let pre = named.filter { $0.1.hasPrefix(w) }
        if pre.count == 1 { return pre[0].0 }
        let con = named.filter { $0.1.contains(w) }
        if con.count == 1 { return con[0].0 }
        return pre.first?.0
    }

    public func execute(_ action: Action, screen: ScreenSnapshot?) async -> ActionResult {
        let start = Date()
        guard case .menu(let path) = action else { return ActionResult(action: action, ok: false, message: "not a menu action") }
        func fail(_ m: String) -> ActionResult { ActionResult(action: action, ok: false, message: m, startedAt: start, finishedAt: Date()) }
        let parts = Self.split(path)
        guard parts.count >= 2 else { return fail("menu path needs at least two parts, like \"File > New\"") }
        guard let front = NSWorkspace.shared.frontmostApplication else { return fail("no app is in front") }
        if let r = gateRefusal(gate, action, screen) { return r }
        let app = AXUIElementCreateApplication(front.processIdentifier)
        guard let bar = attr(app, kAXMenuBarAttribute as String) else { return fail("\(front.localizedName ?? "the app") has no menu bar I can read") }
        var node = bar as! AXUIElement
        var trail: [String] = []
        for (i, want) in parts.enumerated() {
            let level = i == 0 ? children(node) : items(node)
            guard let hit = pick(want, from: level) else {
                let names = level.map(title).filter { !$0.isEmpty }.prefix(30).joined(separator: ", ")
                return fail("no menu item \"\(want)\" under \(trail.isEmpty ? "the menu bar" : trail.joined(separator: " > ")); there: \(names)")
            }
            trail.append(title(hit))
            node = hit
        }
        guard enabled(node) else { return fail("\(trail.joined(separator: " > ")) is greyed out right now") }
        // Gate the leaf as a press on a menu item with that label (word rules, per-app rules).
        if let g = gate {
            var snap = screen ?? ScreenSnapshot(appName: front.localizedName ?? "", bundleID: front.bundleIdentifier,
                                                pid: front.processIdentifier, windowTitle: "", targets: [])
            snap.targets.append(Target(ref: -1, role: "MenuItem", label: trail.last ?? ""))
            if let r = gateRefusal(g, action, snap, as: .press(ref: -1)) { return r }
        }
        var err = AXUIElementPerformAction(node, kAXPressAction as CFString)
        if err != .success {
            // Some apps only build submenus once the top menu is open.
            if let top = pick(parts[0], from: children(bar as! AXUIElement)) {
                _ = AXUIElementPerformAction(top, kAXPressAction as CFString)
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
            err = AXUIElementPerformAction(node, kAXPressAction as CFString)
        }
        guard err == .success else { return fail("could not choose \(trail.joined(separator: " > ")) (accessibility error \(err.rawValue))") }
        return ActionResult(action: action, ok: true, message: "chose \(trail.joined(separator: " > ")) in \(front.localizedName ?? "the front app")",
                            startedAt: start, finishedAt: Date())
    }
}
