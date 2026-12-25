import Foundation
import ApplicationServices
import CoreGraphics
import VectorCore

/// set_value: the accessibility write, the typed fallback, and the check that no other field changed.
extension UIActionExecutor {
    private typealias Bystander = (label: String, el: AXUIElement, value: String)

    func setValue(_ action: Action, ref: Int, value: String, given: ScreenSnapshot?) async throws -> String {
        let target = try locate(ref, given)
        try recheck(action, target)
        if await highlight(target.frame) { try recheck(action, target) }
        // Other text fields on screen, whose values must not change: Safari writes AXValue into whichever
        // field has focus, not the element it is sent to.
        let others = bystanders(ref, given)
        if let set = try await setByAccessibility(action, target, value: value, others: others) { return set }
        return try await setByTyping(action, target, value: value, others: others)
    }

    /// Writes the value through accessibility. nil when that did not take, so it has to be typed.
    private func setByAccessibility(_ action: Action, _ target: PressTarget, value: String,
                                    others: [Bystander]) async throws -> String? {
        guard let el = target.element else { return nil }
        // Focus first (best effort), so a write that follows focus lands here too.
        if ax.isFocused(el) == false, ax.focus(el) { _ = await waitFor({ self.ax.isFocused(el) == true }) }
        try recheck(action, target)     // the wait above may have seen a stop
        if ax.setValue(el, value) {
            let hurt = await repair(others)
            let field = try intended(el, target)
            let now = ax.value(field)
            if hurt.isEmpty, now == nil || now == value { return "set \(target.what) to \"\(value)\" (accessibility value)" }
        }
        return nil
    }

    /// Fallback: focus the field, select all and type, checking the keys go to that field and the value lands there.
    private func setByTyping(_ action: Action, _ target: PressTarget, value: String,
                             others: [Bystander]) async throws -> String {
        let el = target.element, frame = target.frame
        // Focus it (and check focus really moved there), select all, type, check it landed there.
        var focused = false
        let pid = try await ensureFront(target.given)
        if let el, ax.focus(el) {
            focused = await waitFor({ self.ax.isFocused(el) != false })
        }
        if !focused, frame.width > 0, frame.height > 0 {
            let p = CGPoint(x: frame.midX, y: frame.midY)
            try recheck(action, target)
            try gateHit(action, target, at: p, expectedPID: pid)
            gate?.agentWillPostInput()
            focused = input.click(at: p)
            if focused, let el { focused = await waitFor({ self.ax.isFocused(el) != false }) }
        }
        guard focused else {
            throw Refusal(message: "could not set \(target.what): focus did not move to it, so nothing was typed")
        }
        try frontStill(pid)
        try recheck(action, target)
        // Focus is checked again right before the keys go out: it must still be this field, not the last one.
        if let el, ax.isFocused(el) == false {
            throw Refusal(message: "could not set \(target.what): focus moved away from it before typing")
        }
        gate?.agentWillPostInput()
        guard input.key(code: 0, flags: .maskCommand) else { throw Refusal(message: "could not select the text in \(target.what)") }
        try typeChunks(value, action: action, given: target.given, pid: pid)
        let hurt = await repair(others)
        guard let el else {
            guard hurt.isEmpty else {
                throw Refusal(message: "typed \"\(value)\" for \(target.what), but it also went into \(hurt.joined(separator: ", ")) (put back)")
            }
            return "focused \(target.what), selected all and typed \"\(value)\""
        }
        // Read the value back from the intended field itself, found again by ref, never from the focused one.
        let field = try intended(el, target)
        let readable = ax.value(field) != nil
        if readable {
            guard await waitFor({ self.ax.value(field) == value }) else {
                throw Refusal(message: "typed \"\(value)\" for \(target.what), but it shows \"\(ax.value(field) ?? "")\"")
            }
        }
        guard hurt.isEmpty else {
            throw Refusal(message: "typed \"\(value)\" for \(target.what), but it also went into \(hurt.joined(separator: ", ")) (put back)")
        }
        return "focused \(target.what), selected all and typed \"\(value)\"" + (readable ? "; it now shows it" : "")
    }

    /// Text fields other than `ref` in the snapshot, with their current values (secure ones are never read).
    private func bystanders(_ ref: Int, _ given: ScreenSnapshot?) -> [Bystander] {
        let kinds = ["textfield", "textarea", "combobox", "searchfield", "textview"]
        let targets = (screenProvider?() ?? given)?.targets ?? []
        return targets.prefix(40).compactMap { t in
            guard t.ref != ref, !t.isSecure, kinds.contains(where: t.role.lowercased().contains),
                  let el = resolver?.resolve(ref: t.ref)?.element, let v = ax.value(el) else { return nil }
            return (t.label.isEmpty ? "\(t.role) [\(t.ref)]" : "\(t.role) \"\(t.label)\" [\(t.ref)]", el, v)
        }
    }

    /// Put back any bystander whose value changed; returns the ones that had changed.
    private func repair(_ others: [Bystander]) async -> [String] {
        guard !others.isEmpty else { return [] }
        try? await Task.sleep(nanoseconds: 50_000_000)
        var hurt: [String] = []
        for o in others where ax.value(o.el) != o.value {
            hurt.append(o.label)
            if ax.isFocused(o.el) == false, ax.focus(o.el) { _ = await waitFor({ self.ax.isFocused(o.el) == true }) }
            _ = ax.setValue(o.el, o.value)
        }
        return hurt
    }

    /// The intended element found again by ref, checked against the snapshot target's frame, so a value is read
    /// from that field itself.
    private func intended(_ el: AXUIElement, _ target: PressTarget) throws -> AXUIElement {
        let (ref, given, what) = (target.ref, target.given, target.what)
        let again = resolver?.resolve(ref: ref)?.element ?? el
        let want = (screenProvider?() ?? given)?.target(ref: ref)?.frame ?? given?.target(ref: ref)?.frame ?? .zero
        // Same element as at the start: identity holds. A different one must sit where the target is.
        if !CFEqual(again, el), !want.isEmpty, let got = ax.frame(again), !got.isEmpty,
           abs(got.midX - want.midX) > 12 || abs(got.midY - want.midY) > 12 {
            throw Refusal(message: "could not check \(what): ref \(ref) is now at a different place on screen")
        }
        return again
    }
}
