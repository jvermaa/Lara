import Foundation
import ApplicationServices
import CoreGraphics
import VectorCore

/// press: which kind of target it is, and the plain press, select or click.
extension UIActionExecutor {
    func press(_ action: Action, ref: Int, given: ScreenSnapshot?) async throws -> String {
        let target = try locate(ref, given)
        try recheck(action, target)
        if await highlight(target.frame) { try recheck(action, target) }
        let el = target.element
        let finderItem = isFinderItem(ref, el, given)
        if finderItem, wantsOpen(el, label: fresh(given)?.target(ref: ref)?.label ?? el.flatMap { ax.label($0) } ?? "") {
            return try await openItem(action, target)
        }
        if let el, isSettingsSidebar(el, ref, given) {
            return try await pressSidebar(action, target, el)
        }
        if let el, isFinderSidebar(el, given) {
            return try await pressFinderSidebar(action, target, el)
        }
        return try await pressElement(action, target, finderItem: finderItem)
    }

    /// Anything that is not opened or verified: AXPress, else accessibility selection, else a gated click.
    private func pressElement(_ action: Action, _ target: PressTarget, finderItem: Bool) async throws -> String {
        let el = target.element
        // A Finder item is selected, not pressed: AXPress on a list-view name field "succeeds" and selects nothing.
        if !finderItem, let el, ax.press(el) { return "pressed \(target.what) (accessibility press)" }
        // Rows, cells and icon-view items have no AXPress: select them the accessible way, then read the
        // selection back (Finder icon view accepts the write and keeps nothing selected).
        var triedSelect = false
        if let el, ax.select(el) {
            triedSelect = true
            if await waitFor({ self.ax.isSelected(el) != false }) { return "selected \(target.what) (accessibility selection)" }
        }
        let p = try await gatedClick(action, target)
        let clicked = "clicked \(target.what) at (\(Int(p.x)), \(Int(p.y)))"
        if let el, triedSelect || finderItem, ax.isSelected(el) != nil {
            guard await waitFor({ self.ax.isSelected(el) == true }) else {
                throw Refusal(message: "\(clicked), but it is not selected")
            }
            return clicked + "; it is selected" + (triedSelect ? " (accessibility selection did not take)" : "")
        }
        return clicked + (el == nil ? "" : " after accessibility press failed")
    }

    /// Click the centre of the target's frame after re-gating what is really under the point.
    func gatedClick(_ action: Action, _ target: PressTarget, double: Bool = false) async throws -> CGPoint {
        var target = target
        target.frame = await intoView(target.element, target.frame)
        let (frame, what) = (target.frame, target.what)
        guard frame.width > 0, frame.height > 0 else {
            throw Refusal(message: "could not press \(what): accessibility press failed and it has no frame to click")
        }
        let p = CGPoint(x: frame.midX, y: frame.midY)
        let pid = try await ensureFront(target.given)
        try recheck(action, target)
        try gateHit(action, target, at: p, expectedPID: pid, exact: double)
        gate?.agentWillPostInput()
        guard double ? input.doubleClick(at: p) : input.click(at: p) else {
            throw Refusal(message: "could not post a click on \(what)")
        }
        return p
    }

    /// Bring an element that is scrolled out of its view (or off every screen) into view, and return its frame now.
    private func intoView(_ el: AXUIElement?, _ frame: CGRect) async -> CGRect {
        guard let el else { return frame }
        let c = CGPoint(x: frame.midX, y: frame.midY)
        var ids = [CGDirectDisplayID](repeating: 0, count: 16), n: UInt32 = 0
        CGGetActiveDisplayList(16, &ids, &n)
        let onScreen = frame.width > 0 && ids.prefix(Int(n)).contains { CGDisplayBounds($0).contains(c) }
        if onScreen, ax.hitTest(c, ancestors: 6, intended: el).contains(where: \.isIntended) { return frame }
        guard ax.scrollToVisible(el) else { return frame }
        try? await Task.sleep(nanoseconds: 200_000_000)
        return ax.frame(el) ?? frame
    }
}
