import Foundation
import VectorCore

/// Carries out press / set_value / scroll on browser refs (>= 10000) with a second small script keyed by the
/// data-vector-id stamp. Scripted clicks are synthetic (`element.click()`), not real mouse events: sites that ignore
/// untrusted clicks need the UI executor to click the frame centre instead (`Target.frame` is in global coordinates).
///
/// Form submission on a non-local page is refused unless `confirmSubmit` returns true (wire it to SafetyGate.confirm).
public final class BrowserActionExecutor: ActionExecutor {
    public let source: BrowserTargetSource
    /// Called with a plain-language prompt when a click would submit a form on a real (non-file, non-loopback) site.
    /// nil means always refuse.
    public var confirmSubmit: ((String) async -> Bool)?
    public var timeout: TimeInterval = 2.5
    /// One scroll "amount" in CSS pixels for `scroll` without a ref.
    public var scrollStep = 300

    public init(source: BrowserTargetSource, confirmSubmit: ((String) async -> Bool)? = nil) {
        self.source = source
        self.confirmSubmit = confirmSubmit
    }

    public convenience init(source: BrowserTargetSource, gate: SafetyGate) {
        self.init(source: source, confirmSubmit: { await gate.confirm($0) })
    }

    public func canExecute(_ action: Action) -> Bool {
        switch action {
        case .press(let r), .setValue(let r, _): return BrowserTargetSource.isBrowserRef(r)
        case .scroll(_, _, let r): return r.map(BrowserTargetSource.isBrowserRef) ?? false
        default: return false
        }
    }

    public func execute(_ action: Action, screen: ScreenSnapshot?) async -> ActionResult {
        let start = Date()
        func result(_ ok: Bool, _ msg: String, confirm: Bool = false) -> ActionResult {
            ActionResult(action: action, ok: ok, message: msg, needsConfirmation: confirm, startedAt: start, finishedAt: Date())
        }
        switch action {
        case .press(let ref):
            let name = describe(ref, screen)
            let r = await click(ref: ref)
            return result(r.ok, r.ok ? "Clicked \(name)" : refusal(r, "Could not click \(name)"), confirm: r.code == "needs_confirm")
        case .setValue(let ref, let value):
            let name = describe(ref, screen)
            let r = await send(op: "setValue", ref: ref, extra: ["value": value])
            return result(r.ok, r.ok ? "Set \(name)" : refusal(r, "Could not set \(name)"))
        case .scroll(let dir, let amount, let ref):
            guard let ref else { return result(false, "scroll needs a browser ref") }
            _ = dir; _ = amount
            let r = await scrollIntoView(ref: ref)
            return result(r.ok, r.ok ? "Scrolled \(describe(ref, screen)) into view" : refusal(r, "Could not scroll"))
        default:
            return result(false, "not a browser action")
        }
    }

    // MARK: - Direct operations (also used by tests)

    public struct Outcome: Sendable { public var ok: Bool; public var code: String; public var msg: String }

    public func click(ref: Int) async -> Outcome {
        var r = await send(op: "click", ref: ref, extra: [:])
        if r.code == "needs_confirm" {
            let prompt = "This would submit a form on a real website (\(r.msg)). Go ahead?"
            guard let confirmSubmit, await confirmSubmit(prompt) else {
                return Outcome(ok: false, code: "needs_confirm", msg: "form submission on a real site refused (not confirmed)")
            }
            r = await send(op: "click", ref: ref, extra: ["allowSubmit": true])
        }
        return r
    }

    public func focus(ref: Int) async -> Outcome { await send(op: "focus", ref: ref, extra: [:]) }
    public func scrollIntoView(ref: Int) async -> Outcome { await send(op: "scrollIntoView", ref: ref, extra: [:]) }

    /// Scroll the page by `pages` viewport-ish steps (negative = up).
    public func scrollPage(dy: Int, dx: Int = 0) async -> Outcome {
        await run(["op": "scrollBy", "dx": dx, "dy": dy])
    }

    // MARK: - Plumbing

    /// Hard-guard refusals keep their reason first so callers can match on the "hard guard:" prefix.
    private func refusal(_ r: Outcome, _ what: String) -> String {
        r.code == "hard_guard" || r.msg.hasPrefix("hard guard:") ? r.msg : "\(what): \(r.msg)"
    }

    private func describe(_ ref: Int, _ screen: ScreenSnapshot?) -> String {
        if let t = screen?.target(ref: ref) ?? nil { return "\(t.role) \"\(t.label)\"" }
        return "element \(ref)"
    }

    private func send(op: String, ref: Int, extra: [String: Any]) async -> Outcome {
        guard let st = source.stamp(forRef: ref) else {
            return Outcome(ok: false, code: "unknown_ref", msg: "no such browser element; re-read the screen")
        }
        if (op == "setValue" || op == "focus"), st.secure {
            return Outcome(ok: false, code: "hard_guard", msg: "hard guard: password and payment fields are never touched")
        }
        var args: [String: Any] = ["op": op, "id": st.id, "page": st.page, "guard": BrowserHardGuard.isEnabled]
        args.merge(extra) { a, _ in a }
        return await run(args)
    }

    private func run(_ args: [String: Any]) async -> Outcome {
        guard let data = try? JSONSerialization.data(withJSONObject: args, options: [.sortedKeys]),
              let json = String(data: data, encoding: .utf8) else { return Outcome(ok: false, code: "bad", msg: "bad arguments") }
        // JSONSerialization may leave U+2028/2029 raw, which are line terminators in older JS: escape them.
        let safe = json.replacingOccurrences(of: "\u{2028}", with: "\\u2028").replacingOccurrences(of: "\u{2029}", with: "\\u2029")
        do {
            let out = try await source.runner.run(js: BrowserScripts.action(safe), timeout: timeout)
            guard let d = out.data(using: .utf8),
                  let o = try JSONSerialization.jsonObject(with: d) as? [String: Any] else {
                return Outcome(ok: false, code: "bad", msg: "unreadable result")
            }
            return Outcome(ok: (o["ok"] as? Bool) ?? false, code: (o["code"] as? String) ?? "",
                           msg: BrowserSanitizer.clean((o["msg"] as? String) ?? "", limit: 160))
        } catch {
            return Outcome(ok: false, code: "error", msg: "\(error)")
        }
    }
}
