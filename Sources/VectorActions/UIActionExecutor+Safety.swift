import Foundation
import ApplicationServices
import CoreGraphics
import VectorCore

/// What an action acts on: the ref, its live element (nil for text-recognition and vision targets), the frame,
/// how messages name it, and the snapshot the action was given.
struct PressTarget {
    let ref: Int
    let element: AXUIElement?
    var frame: CGRect
    let what: String
    let given: ScreenSnapshot?
}

/// The gate checks, and the steps every action shares (find the target, keep the app in front, wait).
extension UIActionExecutor {
    /// The freshest snapshot; when none is known, a bare one naming the frontmost app.
    func fresh(_ given: ScreenSnapshot?) -> ScreenSnapshot? {
        if let s = screenProvider?() ?? given { return s }
        guard let pid = launcher.frontmostPID, let info = launcher.appInfo(pid: pid) else { return nil }
        return ScreenSnapshot(appName: info.name, bundleID: info.bundleID, pid: pid, windowTitle: "", targets: [])
    }

    /// The gate check for an action on a target, judged on the freshest snapshot and on what the element says now.
    func recheck(_ action: Action, _ target: PressTarget) throws {
        try gateCheck(action, withTarget(target.ref, target.element, fresh(target.given)))
    }

    /// Make sure the snapshot names the target, so label-based rules can fire even on a stale list.
    private func withTarget(_ ref: Int, _ el: AXUIElement?, _ s: ScreenSnapshot?) -> ScreenSnapshot? {
        guard var s, let el else { return s }
        let role = ax.role(el) ?? "", label = ax.label(el) ?? ""
        if let i = s.targets.firstIndex(where: { $0.ref == ref }) {
            // Judge what the element says NOW, not what the snapshot saw (a "Next" button may have become "Submit").
            if !role.isEmpty { s.targets[i].role = role }
            if !label.isEmpty { s.targets[i].label = label }
        } else {
            s.targets.append(Target(ref: ref, role: role, label: label, frame: ax.frame(el) ?? .zero))
        }
        return s
    }

    func gateCheck(_ action: Action, _ screen: ScreenSnapshot?) throws {
        let b = ActionResult.blockedPrefix
        guard let gate else { throw Refusal(message: "\(b) no safety gate is attached") }
        if gate.isStopped { throw Refusal(message: "\(b) the user stopped the assistant") }
        if gate.isPaused { throw Refusal(message: "\(b) the user is using the mouse or keyboard") }
        // Own last line of defence: never type into or set a secure field, whatever the gate says.
        if let t = secureTarget(for: action, screen: screen) {
            throw Refusal(message: "\(b) \"\(t.label.isEmpty ? t.role : t.label)\" is a secure text field")
        }
        switch gate.check(action, screen: screen) {
        case .allow: return
        case .block(let reason): throw Refusal(message: "\(b) \(reason)")
        case .confirm(let prompt):
            if ActionApproval.isApproved(action) { return }
            throw Refusal(message: "needs confirmation: \(prompt)", confirm: true)
        }
    }

    /// The secure text field an action would type into or set, if any (by ref, else the focused field).
    private func secureTarget(for action: Action, screen: ScreenSnapshot?) -> Target? {
        guard let screen else { return nil }
        switch action {
        case .setValue(let ref, _):
            if let t = screen.target(ref: ref), t.isSecure || t.role.contains("SecureTextField") { return t }
        case .typeText:
            if let t = screen.targets.first(where: { $0.isFocused && ($0.isSecure || $0.role.contains("SecureTextField")) }) { return t }
        default: break
        }
        return nil
    }

    /// Before a synthetic click: read what is really under the point and gate the right element, so a layout
    /// shift cannot turn a harmless click into a Send or Delete click.
    /// - Hit is the intended element, or lies inside its frame in the same window: judge the intended target
    ///   (plus any labelled toggle/button nested in it, judged on its own).
    /// - Otherwise: judge the hit element, or its nearest labelled ancestor; nothing readable means no click.
    /// Unlabelled wrappers (Group, Cell) are never judged on their own.
    func gateHit(_ action: Action, _ target: PressTarget, at p: CGPoint, expectedPID: pid_t?,
                 exact: Bool = false) throws {
        let (ref, el, frame, given) = (target.ref, target.element, target.frame, target.given)
        let b = ActionResult.blockedPrefix
        let hits = ax.hitTest(p, ancestors: 6, intended: el)
        guard let top = hits.first else {
            if el != nil { throw Refusal(message: "\(b) cannot read what is under the click point") }
            // Vision / text-recognition target: nothing to read by design, but the click must still land in the app
            // that was in front when the action was gated.
            if let pid = expectedPID, launcher.frontmostPID != pid {
                throw Refusal(message: "\(b) the expected app is no longer frontmost and nothing readable is under the click point")
            }
            return
        }
        if let pid = expectedPID, top.pid != pid { throw Refusal(message: "\(b) the click point is over another app") }
        guard let base = withTarget(ref, el, fresh(given)) else { throw Refusal(message: "\(b) no screen to check the click against") }
        func judge(_ h: HitInfo) throws {
            var s = base
            s.targets = s.targets.filter { $0.ref != ref }
                + [Target(ref: ref, role: h.role, label: h.label, frame: h.frame ?? CGRect(x: p.x, y: p.y, width: 1, height: 1))]
            try gateCheck(action, s)
        }
        let intendedAt = hits.firstIndex { $0.isIntended }
        // A double-click opens whatever is there: only when the point is still on the very element meant.
        if exact, el != nil, intendedAt == nil {
            throw Refusal(message: "\(b) the item is no longer under the point; not double-clicking")
        }
        let insideFrame = top.frame.map { frame.insetBy(dx: -2, dy: -2).contains($0) } ?? false
        if intendedAt != nil || (insideFrame && top.sameWindow != false) {
            try gateCheck(action, base)      // the intended target, as the snapshot (or live AX) names it
            let intendedLabel = base.target(ref: ref)?.label ?? ""
            for h in hits[..<(intendedAt ?? 1)] where h.hasReadableLabel && h.label != intendedLabel
                && Self.isControlRole(h.role) {
                try judge(h)
            }
            return
        }
        guard let labelled = hits.first(where: \.hasReadableLabel) else {
            throw Refusal(message: "\(b) nothing readable under the click point, and it is outside the intended control")
        }
        try judge(labelled)
    }

    static func isControlRole(_ role: String) -> Bool {
        let r = role.lowercased()
        return ["button", "checkbox", "switch", "toggle", "link", "menuitem", "slider", "popup", "disclosure", "stepper",
                "incrementor", "radio", "textfield", "searchfield"].contains(where: r.contains)
    }

    /// The target for a ref: element, frame and a description. The resolver wins; the snapshot frame fills gaps.
    func locate(_ ref: Int, _ given: ScreenSnapshot?) throws -> PressTarget {
        let t = (screenProvider?() ?? given)?.target(ref: ref) ?? given?.target(ref: ref)
        let r = resolver?.resolve(ref: ref)
        guard r != nil || t != nil else { throw Refusal(message: "ref \(ref) is not on screen") }
        var frame = r?.frame ?? .zero
        if frame.isEmpty, let el = r?.element, let f = ax.frame(el) { frame = f }
        if frame.isEmpty, let f = t?.frame { frame = f }
        let what: String
        if let t { what = t.label.isEmpty ? "\(t.role) [\(ref)]" : "\(t.role) \"\(t.label)\" [\(ref)]" }
        else if let el = r?.element { what = "\(ax.role(el) ?? "element") \"\(ax.label(el) ?? "")\" [\(ref)]" }
        else { what = "ref \(ref)" }
        return PressTarget(ref: ref, element: r?.element, frame: frame, what: what, given: given)
    }

    /// Returns true if it waited (so the caller re-checks the gate).
    func highlight(_ frame: CGRect) async -> Bool {
        guard let willAct, !frame.isEmpty else { return false }
        willAct(frame)
        guard highlightLead > 0 else { return false }
        try? await Task.sleep(nanoseconds: UInt64(highlightLead * 1_000_000_000))
        return true
    }

    /// Synthetic input goes to the frontmost app: make sure that is the app the snapshot describes.
    /// Returns the pid input will go to (nil when unknown).
    func ensureFront(_ given: ScreenSnapshot?) async throws -> pid_t? {
        guard let pid = fresh(given)?.pid, pid > 0 else { return launcher.frontmostPID }
        if launcher.frontmostPID == pid { return pid }
        guard await launcher.activate(pid: pid, timeout: 1.5) else {
            throw Refusal(message: "\(ActionResult.blockedPrefix) \(fresh(given)?.appName ?? "the app") is not frontmost")
        }
        return pid
    }

    func frontStill(_ pid: pid_t?) throws {
        guard let pid else { return }
        if let now = launcher.frontmostPID, now != pid {
            throw Refusal(message: "\(ActionResult.blockedPrefix) another app came to the front")
        }
    }

    /// Poll until `cond` holds or `verifyTimeout` passes.
    func waitFor(_ cond: () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(verifyTimeout)
        while true {
            if cond() { return true }
            if Date() >= end { return false }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
    }
}
