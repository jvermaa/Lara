import Foundation
import ApplicationServices
import CoreGraphics
import VectorCore

/// Finder items and sidebar, and the System Settings sidebar: presses that are verified by what the window shows.
extension UIActionExecutor {
    /// A file or folder icon / row in Finder (not a toolbar button or a menu).
    /// A file or folder in Finder's file area, in any view: icon view reports Image or Item, list view a
    /// TextField in a Cell/Row, column view a TextField in a List/Browser. Toolbar and menu controls and the
    /// sidebar are not items.
    func isFinderItem(_ ref: Int, _ el: AXUIElement?, _ given: ScreenSnapshot?) -> Bool {
        let s = fresh(given)
        guard s?.bundleID == "com.apple.finder" || s?.appName == "Finder" else { return false }
        let role = (s?.target(ref: ref)?.role ?? el.flatMap { ax.role($0) } ?? "").lowercased()
        let controls = ["button", "menu", "toolbar", "checkbox", "popup", "radio", "slider", "tab", "splitter",
                        "scrollbar", "window", "sheet", "link", "searchfield", "segment", "disclosure"]
        if controls.contains(where: role.contains) { return false }
        let ancestors = el.map { ax.ancestorRoles($0, depth: 6) } ?? []
        let labels = el.map { ax.ancestorLabels($0, depth: 6).map { $0.lowercased() } } ?? []
        if labels.contains(where: { $0.contains("sidebar") }) || ancestors.contains("Toolbar") { return false }
        let fileArea = ["Browser", "Outline", "Table", "List", "ScrollArea", "Group"]
        if ancestors.contains(where: fileArea.contains) { return true }
        return ["item", "image", "icon", "row", "cell", "statictext", "textfield", "group"].contains(where: role.contains)
    }

    /// Open when the clause of the command naming this item says open / launch / go into (not select, click,
    /// highlight, choose); with no command known, a press on an already selected item opens it (the model's
    /// way of double-clicking).
    func wantsOpen(_ el: AXUIElement?, label: String) -> Bool {
        if let says = ActionContext.wantsOpen(label) { return says }
        guard let el else { return false }
        return ax.isSelected(el) == true
    }

    /// Open a Finder item and check that it opened (window title changed, or another app came forward).
    /// Measured live (icon, list, column view): AXOpen opens in icon and column view although it returns an
    /// error, and does nothing on a list-view name field; AXSelected is read-only on items so select + cmd+O
    /// fails; a double-click at the centre opens in all three views. So: AXOpen, verify, else a gated
    /// double-click on the exact element, verify, else report failure. The gate also judges key_combo cmd+o,
    /// so the guard decides where opening is allowed (e.g. only inside the fixture path).
    func openItem(_ action: Action, _ target: PressTarget) async throws -> String {
        let (el, what, given) = (target.element, target.what, target.given)
        let cmdO = Action.keyCombo(keys: "cmd+o")
        try gateCheck(cmdO, fresh(given))
        let pid = fresh(given)?.pid ?? launcher.frontmostPID
        let before = pid.flatMap { ax.windowTitle(pid: $0) }
        func now() -> String { pid.flatMap { ax.windowTitle(pid: $0) } ?? "?" }
        func opened() -> Bool {
            if let pid, let f = launcher.frontmostPID, f != pid { return true }
            guard let before, let pid, let t = ax.windowTitle(pid: pid) else { return false }
            return t != before
        }
        if let el, ax.open(el) {
            if await waitFor(opened) { return "opened \(what) (accessibility open); the window now shows \"\(now())\"" }
            if before == nil { return "sent open to \(what) (accessibility open); could not read the window to confirm" }
        }
        try frontStill(pid)
        try recheck(action, target)
        try gateCheck(cmdO, fresh(given))
        _ = try await gatedClick(action, target, double: true)
        if await waitFor(opened) { return "opened \(what) (double-click); the window now shows \"\(now())\"" }
        if before == nil { return "double-clicked \(what); could not read the window to confirm it opened" }
        throw Refusal(message: "tried to open \(what) but it did not open: the window still shows \"\(before ?? "?")\"")
    }

    func isFinderSidebar(_ el: AXUIElement, _ given: ScreenSnapshot?) -> Bool {
        let s = fresh(given)
        guard s?.bundleID == "com.apple.finder" || s?.appName == "Finder" else { return false }
        return ax.ancestorLabels(el, depth: 6).contains { $0.lowercased().contains("sidebar") }
    }

    /// Finder sidebar: the press counts only when the window really goes there (its title becomes the item).
    func pressFinderSidebar(_ action: Action, _ target: PressTarget, _ el: AXUIElement) async throws -> String {
        let (ref, given) = (target.ref, target.given)
        let name = fresh(given)?.target(ref: ref)?.label ?? ax.label(el) ?? ""
        let pid = fresh(given)?.pid ?? launcher.frontmostPID
        func there() -> Bool { pid.flatMap { ax.windowTitle(pid: $0) }.map { !name.isEmpty && $0.caseInsensitiveCompare(name) == .orderedSame } ?? false }
        if there() { return "Finder already shows \(target.what)" }
        if ax.press(el), await waitFor(there) { return "pressed \(target.what) in Finder's sidebar; the window now shows it" }
        try recheck(action, target)
        if ax.select(el), await waitFor(there) { return "selected \(target.what) in Finder's sidebar; the window now shows it" }
        let shows = pid.flatMap { ax.windowTitle(pid: $0) } ?? "?"
        throw Refusal(message: "I selected \(target.what) in the sidebar but Finder didn't open it (the window still shows \"\(shows)\"); use open_file with the folder instead")
    }

    /// A row (or its button) in System Settings' sidebar outline.
    func isSettingsSidebar(_ el: AXUIElement, _ ref: Int, _ given: ScreenSnapshot?) -> Bool {
        guard fresh(given)?.bundleID == "com.apple.systempreferences" || fresh(given)?.appName == "System Settings"
        else { return false }
        let role = fresh(given)?.target(ref: ref)?.role ?? ax.role(el) ?? ""
        return role.hasSuffix("Row") || ax.role(el) == "Row" || ax.ancestorRoles(el, depth: 5).contains("Outline")
    }

    /// System Settings sidebar: press the row's labelled inner button, else the element itself, else scroll it
    /// into view and click its centre, else select the row; after each, check the pane really shows it (the
    /// window title or the content pane's heading names it). Live: selecting a row can leave the pane as it
    /// was, and the General pane's window title is empty, so the heading is read too.
    func pressSidebar(_ action: Action, _ target: PressTarget, _ el: AXUIElement) async throws -> String {
        let (ref, what, given) = (target.ref, target.what, target.given)
        let pid = fresh(given)?.pid ?? launcher.frontmostPID
        let name = fresh(given)?.target(ref: ref)?.label ?? ax.label(el) ?? ""
        func title() -> String? { pid.flatMap { ax.windowTitle(pid: $0) } }
        func heading() -> String? { pid.flatMap { ax.paneHeading(pid: $0) } }
        func same(_ a: String?) -> Bool { a.map { !name.isEmpty && $0.caseInsensitiveCompare(name) == .orderedSame } ?? false }
        // The heading is trusted only on untitled panes (General): titled panes can hold other section labels.
        func shows() -> Bool { let t = title(); return same(t) || ((t ?? "").isEmpty && same(heading())) }
        func shown() -> String {
            let t = title() ?? "?", h = heading()
            return t.isEmpty ? (h.map { "the \"\($0)\" pane" } ?? "an untitled pane") : "\"\(t)\""
        }
        if shows() && ax.isSelected(el) != false { return "\(what) is already shown in System Settings" }
        if ax.pressInner(el, label: name), await waitFor(shows) {
            return "pressed \(what) in the sidebar (its button, accessibility press); the pane now shows it"
        }
        try recheck(action, target)
        if ax.press(el), await waitFor(shows) {
            return "pressed \(what) in the sidebar (accessibility press); the pane now shows it"
        }
        _ = ax.scrollToVisible(el)
        let now = ax.frame(el) ?? target.frame
        if now.width > 0, now.height > 0 {
            try recheck(action, target)
            var scrolled = target
            scrolled.frame = now
            let p = try await gatedClick(action, scrolled)
            if await waitFor(shows) { return "clicked \(what) in the sidebar at (\(Int(p.x)), \(Int(p.y))); the pane now shows it" }
        }
        try recheck(action, target)
        if ax.select(el), await waitFor(shows) {
            return "selected \(what) in the sidebar (accessibility selection); the pane now shows it"
        }
        throw Refusal(message: "pressed \(what) but the pane did not change to it: System Settings shows \(shown())")
    }
}
