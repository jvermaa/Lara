import Foundation
import ApplicationServices
import CoreGraphics
import VectorCore

/// Open and quit apps, key combos, scroll and circle.
extension UIActionExecutor {
    func openApp(_ action: Action, name: String, given: ScreenSnapshot?) async throws -> String {
        try gateCheck(action, fresh(given))
        let r = await launcher.open(name: name, timeout: openAppTimeout)
        guard r.ok else { throw Refusal(message: r.message) }
        return r.message
    }

    func quitApp(_ action: Action, name: String, given: ScreenSnapshot?) async throws -> String {
        try gateCheck(action, fresh(given))
        let r = await launcher.quit(name: name, timeout: quitTimeout)
        guard r.ok else { throw Refusal(message: r.message) }
        return r.message
    }

    func keyCombo(_ keys: String, given: ScreenSnapshot?) async throws -> String {
        guard let strokes = KeyCombo.parse(keys) else { throw Refusal(message: "cannot read the key combo \"\(keys)\"") }
        let pid = try await ensureFront(given)
        let front = pid.flatMap { launcher.appInfo(pid: $0) }
        var posted: [String] = []
        for var s in strokes {
            // VS Code's terminal is ctrl+` (cmd+` only cycles windows).
            if s == KeyStroke(code: 50, flags: .maskCommand), let b = front?.bundleID?.lowercased(),
               ["com.microsoft.vscode", "com.vscodium", "com.todesktop.230313mzl4w4u92"].contains(where: b.hasPrefix) {
                s = KeyStroke(code: 50, flags: .maskControl)
            }
            // Each stroke is judged as the canonical combo that is really posted (same parser as the guard).
            try gateCheck(.keyCombo(keys: KeyCombo.canonical(s)), fresh(given))
            try frontStill(pid)
            // cmd+q is the app's own checked Quit: Chrome ignores a tapped cmd+q ("hold to quit").
            if strokes.count == 1, s == KeyStroke(code: 12, flags: .maskCommand), let name = front?.name {
                let r = await launcher.quit(name: name, timeout: quitTimeout)
                guard r.ok else { throw Refusal(message: r.message) }
                return r.message
            }
            gate?.agentWillPostInput()
            guard input.key(code: s.code, flags: s.flags) else { throw Refusal(message: "could not post \(keys)") }
            posted.append(KeyCombo.canonical(s))
        }
        return "pressed \(posted.joined(separator: ", "))"
    }

    func scroll(_ action: Action, direction dir: ScrollDirection, amount: Int, ref: Int?,
                given: ScreenSnapshot?) async throws -> String {
        var point: CGPoint?
        var what = "the window"
        if let ref {
            let target = try locate(ref, given)
            what = target.what
            let frame = target.frame
            if frame.width > 0 { point = CGPoint(x: frame.midX, y: frame.midY); _ = await highlight(frame) }
        } else if let b = fresh(given)?.targets.map(\.frame).filter({ $0.width > 0 })
                    .reduce(nil as CGRect?, { $0?.union($1) ?? $1 }) {
            point = CGPoint(x: b.midX, y: b.midY)
        }
        let pid = try await ensureFront(given)
        try gateCheck(action, fresh(given))
        if let point, let pid, let top = ax.hitTest(point, ancestors: 0, intended: nil).first, top.pid != pid {
            throw Refusal(message: "\(ActionResult.blockedPrefix) the point to scroll is over another app")
        }
        let lines = Int32(max(1, amount) * linesPerScrollUnit)
        let (v, h): (Int32, Int32)
        switch dir {
        case .down: (v, h) = (-lines, 0)
        case .up: (v, h) = (lines, 0)
        case .left: (v, h) = (0, lines)
        case .right: (v, h) = (0, -lines)
        }
        gate?.agentWillPostInput()
        guard input.scroll(vertical: v, horizontal: h, at: point) else { throw Refusal(message: "could not post the scroll") }
        return "scrolled \(what) \(dir.rawValue) by \(lines) lines"
    }

    func circle(_ action: Action, ref: Int, given: ScreenSnapshot?) throws -> String {
        let target = try locate(ref, given)
        let (frame, what) = (target.frame, target.what)
        try gateCheck(action, fresh(given))
        guard frame.width > 0 || frame.height > 0 else { throw Refusal(message: "\(what) has no frame to point at") }
        willAct?(frame)
        return "pointed at \(what)"
    }
}
