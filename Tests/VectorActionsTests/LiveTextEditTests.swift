import XCTest
import AppKit
import ApplicationServices
import VectorCore
@testable import VectorActions

/// Drives the real TextEdit. Runs only with VECTOR_LIVE=1, holding app/tmp/screen.lock.
/// Never saves: the test document is closed through AppleScript with "saving no".
final class LiveTextEditTests: LiveCase {
    func testTextEditPrimitives() async throws {
        guard ProcessInfo.processInfo.environment["VECTOR_LIVE"] == "1" else { throw XCTSkip("set VECTOR_LIVE=1") }
        try acquireLock()
        defer { releaseLock() }
        let wasRunning = !NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.TextEdit").isEmpty
        var docName: String?
        defer {
            if let docName { osascript("tell application \"TextEdit\" to close (every document whose name is \"\(docName)\") saving no") }
            if !wasRunning { osascript("tell application \"TextEdit\" to quit saving no") }
        }

        // Permissive gate for TextEdit, but it still refuses Send / Delete labels.
        let gate = MockGate()
        gate.verdict = { _, s in
            s?.targets.contains { ["send", "delete", "don't save"].contains($0.label.lowercased()) } == true
                ? .block(reason: "destructive label") : .allow
        }
        var refs: [Int: AXUIElement] = [:]
        let ax = SystemAX()
        let resolver = ClosureRefResolver { r in refs[r].map { ($0, ax.frame($0) ?? .zero) } }
        let launcher = WorkspaceLauncher()
        let exec = UIActionExecutor(resolver: resolver, gate: gate, launcher: launcher)
        var numbers: [String] = []
        func timed(_ label: String, _ t0: Date) { numbers.append("\(label): \(Int(Date().timeIntervalSince(t0) * 1000)) ms") }

        // 1. open app
        var t0 = Date()
        let open = await exec.execute(.openApp(name: "TextEdit"), screen: nil)
        timed("open_app TextEdit (\(wasRunning ? "running" : "cold"))", t0)
        XCTAssertTrue(open.ok, open.message)
        guard let pid = launcher.frontmostPID,
              NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == "com.apple.TextEdit" else {
            return XCTFail("TextEdit not frontmost")
        }
        func snap(_ targets: [Target] = []) -> ScreenSnapshot {
            ScreenSnapshot(appName: "TextEdit", bundleID: "com.apple.TextEdit", pid: pid,
                           windowTitle: focusedWindow(pid).map(title) ?? "", targets: targets)
        }

        // 2. key combo: new document
        let before = focusedWindow(pid).map(title)
        t0 = Date()
        let n = await exec.execute(.keyCombo(keys: "cmd+n"), screen: snap())
        XCTAssertTrue(n.ok, n.message)
        XCTAssertTrue(waitUntil(5) {
            guard let w = focusedWindow(pid) else { return false }
            return title(w).hasPrefix("Untitled") && title(w) != before && find(w) { role($0) == "AXTextArea" } != nil
        }, "no new untitled window")
        timed("key_combo cmd+n -> new window", t0)
        guard let win = focusedWindow(pid), let area = find(win, { role($0) == "AXTextArea" }) else { return XCTFail("no text area") }
        docName = title(win)

        // 3. type text
        let text = "Vector live test 42 é ✓"
        refs[1] = area
        let focusedArea = Target(ref: 1, role: "TextArea", label: "", frame: ax.frame(area) ?? .zero, isFocused: true)
        t0 = Date()
        let typed = await exec.execute(.typeText(text: text), screen: snap([focusedArea]))
        XCTAssertTrue(typed.ok, typed.message)
        XCTAssertTrue(waitUntil(3) { ax.value(area) == text }, "value is \(ax.value(area) ?? "nil")")
        timed("type_text \(text.count) chars -> value seen", t0)

        // 4. set value through accessibility
        t0 = Date()
        let set = await exec.execute(.setValue(ref: 1, value: "Replaced by AX"), screen: snap([focusedArea]))
        XCTAssertTrue(set.ok, set.message)
        XCTAssertTrue(waitUntil(2) { ax.value(area) == "Replaced by AX" })
        timed("set_value (\(set.message.contains("accessibility") ? "AX" : "typed"))", t0)

        // 5. press a button by AX: cmd+w opens the "keep this document?" sheet; press its Cancel.
        _ = await exec.execute(.keyCombo(keys: "cmd+w"), screen: snap())
        var cancel: AXUIElement?
        XCTAssertTrue(waitUntil(3) {
            cancel = find(win) { role($0) == "AXButton" && title($0) == "Cancel" }
            return cancel != nil
        }, "no close sheet")
        guard let cancel else { return }
        refs[2] = cancel
        let cancelTarget = Target(ref: 2, role: "Button", label: "Cancel", frame: ax.frame(cancel) ?? .zero)
        t0 = Date()
        let pressed = await exec.execute(.press(ref: 2), screen: snap([cancelTarget]))
        XCTAssertTrue(pressed.ok, pressed.message)
        XCTAssertTrue(pressed.message.contains("accessibility press"), pressed.message)
        XCTAssertTrue(waitUntil(3) { find(win) { role($0) == "AXSheet" } == nil }, "sheet still open")
        timed("press Cancel by AX -> sheet gone", t0)

        // 6. the gate stops a destructive label even here: the Delete button is never pressed.
        _ = await exec.execute(.keyCombo(keys: "cmd+w"), screen: snap())
        var del: AXUIElement?
        if waitUntil(3, { del = find(win) { role($0) == "AXButton" && ["Delete", "Don't Save"].contains(title($0)) }; return del != nil }),
           let del {
            refs[3] = del
            let r = await exec.execute(.press(ref: 3), screen: snap([Target(ref: 3, role: "Button", label: title(del))]))
            XCTAssertTrue(r.isBlocked, r.message)
            if let c = find(win, { role($0) == "AXButton" && title($0) == "Cancel" }) { _ = ax.press(c) }
        }

        // Numbers for the orchestrator.
        let file = Self.appDir.appendingPathComponent("tmp/numbers/actions.md")
        let block = "\n## Live TextEdit primitives (\(ISO8601DateFormatter().string(from: Date())))\n"
            + numbers.map { "- \($0)" }.joined(separator: "\n") + "\n"
        if let h = try? FileHandle(forWritingTo: file) { h.seekToEndOfFile(); h.write(block.data(using: .utf8)!); try? h.close() }
        else { try? ("# actions\n" + block).write(to: file, atomically: true, encoding: .utf8) }
        print(numbers.joined(separator: "\n"))
    }
}
