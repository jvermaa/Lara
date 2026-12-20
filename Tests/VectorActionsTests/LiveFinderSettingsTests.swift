import XCTest
import AppKit
import ApplicationServices
import VectorCore
@testable import VectorActions

/// VECTOR_LIVE=1 only, under app/tmp/screen.lock and the human-idle rule.
/// Finder: only a window this test opens on app/tmp/actions-fixture. System Settings: sidebar navigation only.
final class LiveFinderSettingsTests: LiveCase {
    var fixture: String { Self.appDir.appendingPathComponent("tmp/actions-fixture").path }

    /// Permissive for the two apps under test; anything else is refused.
    func gate() -> MockGate {
        let g = MockGate()
        g.verdict = { _, s in ["Finder", "System Settings"].contains(s?.appName ?? "") ? .allow : .block(reason: "outside the test apps") }
        return g
    }

    func testFinderOpenOnPressInEveryView() async throws {
        guard ProcessInfo.processInfo.environment["VECTOR_LIVE"] == "1" else { throw XCTSkip("set VECTOR_LIVE=1") }
        let reports = fixture + "/Reports"
        guard FileManager.default.fileExists(atPath: reports) else { throw XCTSkip("no fixture at \(fixture)") }
        try acquireLock()
        defer { releaseLock() }
        let id = osascript("""
            tell application "Finder"
            activate
            set w to make new Finder window to (POSIX file "\(fixture)" as alias)
            return id of w
            end tell
            """)
        guard Int(id) != nil else { return XCTFail("could not open the fixture window: \(id)") }
        defer { osascript("tell application \"Finder\" to close window id \(id)") }
        guard let finder = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first else { return }
        let pid = finder.processIdentifier
        let ax = SystemAX()
        var item: AXUIElement?
        let exec = UIActionExecutor(resolver: ClosureRefResolver { _ in item.map { ($0, ax.frame($0) ?? .zero) } },
                                    gate: gate(), launcher: WorkspaceLauncher())
        func path() -> String { osascript("tell application \"Finder\" to get POSIX path of (target of window id \(id) as alias)") }
        var numbers: [String] = []

        for view in ["icon view", "list view", "column view"] {
            osascript("""
                tell application "Finder"
                activate
                set target of window id \(id) to (POSIX file "\(fixture)" as alias)
                set current view of window id \(id) to \(view)
                set index of window id \(id) to 1
                end tell
                """)
            try await Task.sleep(nanoseconds: 800_000_000)
            guard let win = focusedWindow(pid), title(win) == "actions-fixture" else { XCTFail("\(view): fixture window not front"); continue }
            item = find(win) { label($0) == "Reports" && !["AXStaticText", "AXTextField"].contains(role($0)) }
                ?? find(win) { label($0) == "Reports" }
            guard let el = item else { XCTFail("\(view): no Reports item"); continue }
            let shot = ScreenSnapshot(appName: "Finder", bundleID: "com.apple.finder", pid: pid, windowTitle: title(win),
                                      targets: [Target(ref: 1, role: ax.role(el) ?? "", label: "Reports", frame: ax.frame(el) ?? .zero)])
            let t0 = Date()
            let r = await ActionContext.$command.withValue("open the Reports folder") {
                await exec.execute(.press(ref: 1), screen: shot)
            }
            let ms = Int(Date().timeIntervalSince(t0) * 1000)
            let now = path()
            XCTAssertTrue(r.ok, "\(view): \(r.message)")
            XCTAssertTrue(r.message.hasPrefix("opened"), "\(view): \(r.message)")
            XCTAssertTrue(now.hasSuffix("/Reports/"), "\(view): window is at \(now)")
            numbers.append("finder open-on-press \(view) (\(ax.role(el) ?? "?")): \(r.ok && now.hasSuffix("/Reports/") ? "opened" : "FAILED") in \(ms) ms - \(r.message)")
        }
        osascript("tell application \"Finder\" to set current view of window id \(id) to icon view")
        appendNumbers("Live Finder open-on-press", numbers)
    }

    func testFinderSelectIsReadBack() async throws {
        guard ProcessInfo.processInfo.environment["VECTOR_LIVE"] == "1" else { throw XCTSkip("set VECTOR_LIVE=1") }
        guard FileManager.default.fileExists(atPath: fixture + "/Budget.txt") else { throw XCTSkip("no fixture") }
        try acquireLock()
        defer { releaseLock() }
        let id = osascript("""
            tell application "Finder"
            activate
            set w to make new Finder window to (POSIX file "\(fixture)" as alias)
            return id of w
            end tell
            """)
        guard Int(id) != nil else { return XCTFail("could not open the fixture window: \(id)") }
        defer { osascript("tell application \"Finder\" to close window id \(id)") }
        guard let pid = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first?.processIdentifier
        else { return }
        let ax = SystemAX()
        var item: AXUIElement?
        let exec = UIActionExecutor(resolver: ClosureRefResolver { _ in item.map { ($0, ax.frame($0) ?? .zero) } },
                                    gate: gate(), launcher: WorkspaceLauncher())
        func selection() -> String { osascript("""
            tell application "Finder"
            set out to ""
            repeat with i in (get selection)
            set out to out & (name of i)
            end repeat
            return out
            end tell
            """) }
        var numbers: [String] = []
        for (view, file) in [("icon view", "Budget.txt"), ("list view", "Budget.txt"), ("icon view", "Photos")] {
            osascript("""
                tell application "Finder"
                activate
                set target of window id \(id) to (POSIX file "\(fixture)" as alias)
                set current view of window id \(id) to \(view)
                set index of window id \(id) to 1
                select {}
                end tell
                """)
            try await Task.sleep(nanoseconds: 800_000_000)
            guard let win = focusedWindow(pid), title(win) == "actions-fixture" else { XCTFail("\(view): fixture window not front"); continue }
            item = find(win) { label($0) == file && !["AXStaticText", "AXTextField"].contains(role($0)) } ?? find(win) { label($0) == file }
            guard let el = item else { XCTFail("no \(file)"); continue }
            let shot = ScreenSnapshot(appName: "Finder", bundleID: "com.apple.finder", pid: pid, windowTitle: title(win),
                                      targets: [Target(ref: 3, role: ax.role(el) ?? "", label: file, frame: ax.frame(el) ?? .zero)])
            let r = await ActionContext.$command.withValue("select the file \(file)") { await exec.execute(.press(ref: 3), screen: shot) }
            let sel = selection()
            XCTAssertTrue(r.ok, "\(view): \(r.message)")
            XCTAssertEqual(sel, file, "\(view): \(r.message)")
            XCTAssertEqual(path(id), fixture + "/", "\(view): selecting must not open")
            numbers.append("finder select \(file) \(view): Finder selection=[\(sel)] - \(r.message)")
        }
        appendNumbers("Live Finder select read-back", numbers)
    }

    func path(_ id: String) -> String { osascript("tell application \"Finder\" to get POSIX path of (target of window id \(id) as alias)") }

    func testSettingsSidebarGeneralIsVerified() async throws {
        guard ProcessInfo.processInfo.environment["VECTOR_LIVE"] == "1" else { throw XCTSkip("set VECTOR_LIVE=1") }
        try acquireLock()
        defer { releaseLock() }
        let wasRunning = !NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.systempreferences").isEmpty
        defer { if !wasRunning { osascript("tell application \"System Settings\" to quit") } }
        let launcher = WorkspaceLauncher()
        let ax = SystemAX()
        var target: AXUIElement?
        let exec = UIActionExecutor(resolver: ClosureRefResolver { _ in target.map { ($0, ax.frame($0) ?? .zero) } },
                                    gate: gate(), launcher: launcher)
        let opened = await exec.execute(.openApp(name: "System Settings"), screen: nil)
        XCTAssertTrue(opened.ok, opened.message)
        guard let pid = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.systempreferences").first?.processIdentifier
        else { return XCTFail("System Settings not running") }
        var win: AXUIElement?
        XCTAssertTrue(waitUntil(5) { win = focusedWindow(pid); return win.flatMap { w in find(w) { role($0) == "AXOutline" } } != nil })
        guard let win, let outline = find(win, { role($0) == "AXOutline" }) else { return XCTFail("no sidebar") }
        let rows = (attr(outline, kAXRowsAttribute) as? [AXUIElement]) ?? []
        func row(_ n: String) -> AXUIElement? { rows.first { find($0) { label($0) == n } != nil } }
        func selectedName() -> String {
            ((attr(outline, kAXSelectedRowsAttribute) as? [AXUIElement])?.first).flatMap { r in find(r) { !label($0).isEmpty }.map(label) } ?? "-"
        }
        func shot(_ el: AXUIElement, _ name: String) -> ScreenSnapshot {
            ScreenSnapshot(appName: "System Settings", bundleID: "com.apple.systempreferences", pid: pid, windowTitle: title(win),
                           targets: [Target(ref: 1, role: ax.role(el) ?? "", label: name, frame: ax.frame(el) ?? .zero)])
        }
        var numbers: [String] = []
        // Diagnostic: does a bare AX selection of the row switch the pane?
        if let a = row("Appearance"), let g = row("General") {
            AXUIElementSetAttributeValue(outline, kAXSelectedRowsAttribute as CFString, [a] as CFArray)
            _ = waitUntil(2) { ax.paneHeading(pid: pid) == "Appearance" }
            AXUIElementSetAttributeValue(outline, kAXSelectedRowsAttribute as CFString, [g] as CFArray)
            try await Task.sleep(nanoseconds: 1_500_000_000)
            numbers.append("bare AXSelectedRows Appearance -> General: selected=\(selectedName()) title=\"\(title(win))\" heading=\"\(ax.paneHeading(pid: pid) ?? "nil")\"")
        }
        // Press the row, then the row's labelled button, each time starting from another pane.
        for (start, goal, useButton) in [("Appearance", "General", false), ("Sound", "General", true), ("General", "Appearance", true)] {
            guard let from = row(start), let to = row(goal) else { XCTFail("no row \(start)/\(goal)"); continue }
            AXUIElementSetAttributeValue(outline, kAXSelectedRowsAttribute as CFString, [from] as CFArray)
            XCTAssertTrue(waitUntil(2) { selectedName() == start && (title(win) == start || ax.paneHeading(pid: pid) == start) },
                          "start pane \(start) not shown: heading \(ax.paneHeading(pid: pid) ?? "nil")")
            target = useButton ? find(to) { role($0) == "AXButton" && label($0) == goal } : to
            guard let el = target else { XCTFail("no \(goal) element"); continue }
            let t0 = Date()
            let r = await exec.execute(.press(ref: 1), screen: shot(el, goal))
            let ms = Int(Date().timeIntervalSince(t0) * 1000)
            XCTAssertTrue(r.ok, r.message)
            XCTAssertEqual(selectedName(), goal, r.message)
            let heading = ax.paneHeading(pid: pid) ?? "nil"
            XCTAssertTrue(title(win) == goal || heading == goal, "pane shows title \(title(win)) heading \(heading)")
            numbers.append("settings sidebar \(start) -> \(goal) via \(useButton ? "button" : "row"): selected=\(selectedName()) "
                           + "title=\"\(title(win))\" heading=\"\(heading)\" in \(ms) ms - \(r.message)")
        }
        appendNumbers("Live System Settings sidebar", numbers)
    }
}
