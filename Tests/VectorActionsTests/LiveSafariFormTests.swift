import XCTest
import AppKit
import ApplicationServices
import VectorCore
@testable import VectorActions

/// VECTOR_LIVE=1 only. Safari on the local file:// page app/TestPages/form.html; nothing is submitted
/// (the page has no address to send to). Only the window this test opens is closed.
final class LiveSafariFormTests: LiveCase {
    func js(_ code: String) -> String {
        osascript("tell application \"Safari\" to do JavaScript \"\(code)\" in front document")
    }

    func testTwoFieldFormValuesLandInTheirOwnFields() async throws {
        guard ProcessInfo.processInfo.environment["VECTOR_LIVE"] == "1" else { throw XCTSkip("set VECTOR_LIVE=1") }
        let page = Self.appDir.appendingPathComponent("TestPages/form.html")
        guard FileManager.default.fileExists(atPath: page.path) else { throw XCTSkip("no test page") }
        try acquireLock()
        defer { releaseLock() }
        let wasRunning = !NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Safari").isEmpty
        osascript("tell application \"Safari\"\nactivate\nmake new document with properties {URL:\"\(page.absoluteString)\"}\nend tell")
        defer {
            osascript("tell application \"Safari\" to close (every window whose name is \"Vector Test Form\")")
            if !wasRunning { osascript("tell application \"Safari\" to quit") }
        }
        guard let pid = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Safari").first?.processIdentifier
        else { return XCTFail("Safari not running") }
        var name: AXUIElement?, email: AXUIElement?
        XCTAssertTrue(waitUntil(8) {
            guard let w = focusedWindow(pid), title(w) == "Vector Test Form" else { return false }
            name = find(w) { role($0) == "AXTextField" && (attr($0, kAXDescriptionAttribute) as? String) == "Name" }
            email = find(w) { role($0) == "AXTextField" && (attr($0, kAXDescriptionAttribute) as? String) == "Email" }
            return name != nil && email != nil
        }, "form fields not found")
        guard let name, let email else { return }
        let ax = SystemAX()
        let refs: [Int: AXUIElement] = [23: name, 24: email]
        let gate = MockGate()
        gate.verdict = { _, s in s?.appName == "Safari" ? .allow : .block(reason: "outside Safari") }
        let exec = UIActionExecutor(resolver: ClosureRefResolver { r in refs[r].map { ($0, ax.frame($0) ?? .zero) } },
                                    gate: gate, launcher: WorkspaceLauncher())
        func shot() -> ScreenSnapshot {
            ScreenSnapshot(appName: "Safari", bundleID: "com.apple.Safari", pid: pid, windowTitle: "Vector Test Form", targets: [
                Target(ref: 23, role: "TextField", label: "Name", frame: ax.frame(name) ?? .zero),
                Target(ref: 24, role: "TextField", label: "Email", frame: ax.frame(email) ?? .zero)])
        }
        var numbers: [String] = []
        for (ref, value) in [(23, "Ada Lovelace"), (24, "ada@example.invalid")] {
            let t0 = Date()
            let r = await exec.execute(.setValue(ref: ref, value: value), screen: shot())
            numbers.append("safari form set_value [\(ref)] in \(Int(Date().timeIntervalSince(t0) * 1000)) ms: ok=\(r.ok) - \(r.message)")
            XCTAssertTrue(r.ok, r.message)
            numbers.append("  page now: fullname=\(js("document.getElementById('fullname').value")) email=\(js("document.getElementById('email').value")) ax name=\(ax.value(name) ?? "nil") ax email=\(ax.value(email) ?? "nil")")
        }
        XCTAssertEqual(js("document.getElementById('fullname').value"), "Ada Lovelace")
        XCTAssertEqual(js("document.getElementById('email').value"), "ada@example.invalid")
        appendNumbers("Live Safari two-field form", numbers)
    }

}
