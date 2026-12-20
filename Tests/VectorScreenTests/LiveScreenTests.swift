import XCTest
import AppKit
import ApplicationServices
import VectorCore
@testable import VectorScreen

/// Drives the real screen: only with VECTOR_LIVE=1, and only while holding app/tmp/screen.lock.
/// Harmless actions only: opens apps, opens one menu and cancels it, edits a temp file in TextEdit.
final class LiveScreenTests: XCTestCase {
    static let appDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    static var tmp: URL { appDir.appendingPathComponent("tmp") }
    static var lockDir: URL { tmp.appendingPathComponent("screen.lock") }
    var haveLock = false
    var rows: [String] = []

    override func setUp() async throws {
        guard ProcessInfo.processInfo.environment["VECTOR_LIVE"] == "1" else { throw XCTSkip("set VECTOR_LIVE=1 for live screen tests") }
        guard AXTargetSource.isTrusted else { throw XCTSkip("no Accessibility permission") }
        let fm = FileManager.default
        for _ in 0..<60 {
            if (try? fm.createDirectory(at: Self.lockDir, withIntermediateDirectories: false)) != nil {
                try? "screen".write(to: Self.lockDir.appendingPathComponent("owner"), atomically: true, encoding: .utf8)
                haveLock = true
                break
            }
            try await Task.sleep(nanoseconds: 5_000_000_000)
        }
        if !haveLock { throw XCTSkip("screen lock busy for 5 minutes") }
    }

    override func tearDown() async throws {
        if haveLock {
            try? FileManager.default.removeItem(at: Self.lockDir.appendingPathComponent("owner"))
            rmdir(Self.lockDir.path)
            haveLock = false
        }
    }

    func ms(_ t0: CFAbsoluteTime) -> Double { (CFAbsoluteTimeGetCurrent() - t0) * 1000 }
    func f(_ x: Double) -> String { String(format: "%.0f", x) }

    /// Bring an app to the front, optionally opening a file/URL in it. Returns its pid.
    func open(bundle: String, item: URL? = nil) async throws -> pid_t {
        guard let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle) else { throw XCTSkip("\(bundle) not installed") }
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = true
        let app: NSRunningApplication
        if let item { app = try await NSWorkspace.shared.open([item], withApplicationAt: appURL, configuration: cfg) }
        else { app = try await NSWorkspace.shared.openApplication(at: appURL, configuration: cfg) }
        for _ in 0..<50 {
            if AX.frontmostPID() == app.processIdentifier { break }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        try await Task.sleep(nanoseconds: 800_000_000)
        return app.processIdentifier
    }

    struct Measured { var snapshotMs = 0.0, lines = 0, tokens = 0, elements = 0, truncated = false
        var menuDeltaMs: Double?, menuReadMs: Double?, menuItems = 0, closeMs: Double?
        var rereadMs: Double?, subtreeMs: Double?, subtreeElements = 0 }

    /// Snapshot timing, then open one menu through a ref and watch the delta arrive, then cancel it.
    func measure(_ name: String, watcher: AXScreenWatcher, menu: String?) async throws -> Measured {
        let source = watcher.source
        var m = Measured()
        var times: [Double] = []
        var snap = try await source.snapshot()
        for _ in 0..<3 {
            let t0 = CFAbsoluteTimeGetCurrent()
            snap = try await source.snapshot()
            times.append(ms(t0))
        }
        m.snapshotMs = times.sorted()[1]
        m.lines = snap.targets.count; m.tokens = ScreenDiff.estimateTokens(snap.compactText)
        m.elements = source.lastStats.elementsVisited; m.truncated = snap.truncated
        XCTAssertFalse(snap.targets.isEmpty, "\(name): empty list")
        XCTAssertEqual(Set(snap.targets.map(\.ref)).count, snap.targets.count)
        let display = AX.displayBounds()
        for t in snap.targets { XCTAssertTrue(t.frame.intersects(display), "\(name): off-screen \(t.compactLine)") }
        for t in snap.targets { XCTAssertNotNil(source.element(for: t.ref), "\(name): no element for ref \(t.ref)") }
        try? snap.compactText.write(to: Self.appDir.appendingPathComponent("logs/screen-live-\(name).txt"), atomically: true, encoding: .utf8)

        // Partial re-read: one element, then one subtree.
        if let t = snap.targets.first(where: { $0.role != "MenuBarItem" }) {
            var r: [Double] = []
            for _ in 0..<3 { _ = await source.reread(ref: t.ref); XCTAssertTrue(source.lastStats.partial); r.append(source.lastStats.milliseconds) }
            m.rereadMs = r.sorted()[1]
            let again = await source.reread(ref: t.ref)
            XCTAssertEqual(again?.targets.map(\.ref), snap.targets.map(\.ref), "\(name): refs stable across a partial re-read")
            _ = await source.rereadSubtree(ref: t.ref)
            if source.lastStats.partial { m.subtreeMs = source.lastStats.milliseconds; m.subtreeElements = source.lastStats.elementsVisited }
        }

        // A change: open a menu bar menu by pressing its ref, wait for the delta, cancel.
        _ = try await watcher.refresh()
        if let menu, let item = watcher.current?.targets.first(where: { $0.role == "MenuBarItem" && $0.label == menu }) {
            watcher.mark()
            let t0 = CFAbsoluteTimeGetCurrent()
            let h = source.element(for: item.ref)!
            DispatchQueue.global().async { AXUIElementPerformAction(h.element, kAXPressAction as CFString) }
            let d = await watcher.waitForChange(timeout: 3)
            m.menuDeltaMs = ms(t0)
            m.menuReadMs = watcher.lastReadMilliseconds
            XCTAssertEqual(d?.menuTitle, menu, "\(name): delta carries the opened menu's title")
            XCTAssertEqual(d?.windowTitle, watcher.current?.windowTitle)
            XCTAssertEqual(d?.isNewScreen, false)
            XCTAssertTrue(d?.removed.isEmpty ?? false, "\(name): menu open removed \(d?.removed.map(\.compactLine) ?? [])")
            m.menuItems = d?.added.filter { $0.role == "MenuItem" }.count ?? 0
            XCTAssertGreaterThan(m.menuItems, 1, "\(name): menu items listed")
            // Cancel the menu through the first item's parent menu.
            if let first = d?.added.first(where: { $0.role == "MenuItem" }), let fh = source.element(for: first.ref),
               let menuEl = AX.element(fh.element, "AXParent") {
                let t1 = CFAbsoluteTimeGetCurrent()
                AXUIElementPerformAction(menuEl, kAXCancelAction as CFString)
                let c = await watcher.waitForChange(timeout: 3)
                m.closeMs = ms(t1)
                XCTAssertNil(c?.menuTitle, "\(name): menu closed")
                XCTAssertEqual(c?.removed.filter { $0.role == "MenuItem" }.count, m.menuItems, "\(name): closing removes exactly the menu's items")
            } else {
                AXUIElementPerformAction(h.element, kAXCancelAction as CFString)
            }
            try await Task.sleep(nanoseconds: 300_000_000)
        }
        rows.append("| \(name) | \(f(m.snapshotMs)) | \(m.elements)\(m.truncated ? " (cut)" : "") | \(m.lines) | \(m.tokens) | "
            + "\(m.rereadMs.map { String(format: "%.1f", $0) } ?? "-") | \(m.subtreeMs.map { String(format: "%.1f", $0) } ?? "-") (\(m.subtreeElements) el) | "
            + "\(m.menuDeltaMs.map(f) ?? "-") (read \(m.menuReadMs.map(f) ?? "-"), \(m.menuItems) items) | \(m.closeMs.map(f) ?? "-") |")
        return m
    }

    func testLiveApps() async throws {
        let fm = FileManager.default
        try? fm.createDirectory(at: Self.tmp.appendingPathComponent("screen-live"), withIntermediateDirectories: true)
        try? fm.createDirectory(at: Self.appDir.appendingPathComponent("logs"), withIntermediateDirectories: true)
        let txt = Self.tmp.appendingPathComponent("screen-live/note.txt")
        try "vector screen test\n".write(to: txt, atomically: true, encoding: .utf8)
        let html = Self.tmp.appendingPathComponent("screen-live/form.html")
        try """
        <html><head><title>Vector screen test</title></head><body><h1>Vector screen test</h1>
        <form onsubmit="return false"><label>Name <input id="n" type="text"></label>
        <label>Password <input id="p" type="password" value="hunter2"></label>
        <label><input type="checkbox" id="c"> Remember me</label> <button type="button">Continue</button></form>
        \((0..<400).map { "<p><a href='#a\($0)'>Far link \($0)</a></p>" }.joined())
        </body></html>
        """.write(to: html, atomically: true, encoding: .utf8)

        let previous = NSWorkspace.shared.frontmostApplication
        let wasRunning = Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
        let source = AXTargetSource()
        let watcher = AXScreenWatcher(source: source)
        var syncs: [ScreenSync] = []
        var deltas = 0
        let syncLock = NSLock()
        watcher.onScreenSync = { s in syncLock.lock(); syncs.append(s); syncLock.unlock() }
        try watcher.start { _ in syncLock.lock(); deltas += 1; syncLock.unlock() }
        defer {
            watcher.stop()
            for b in ["com.apple.TextEdit", "com.apple.systempreferences", "com.apple.Notes"] where !wasRunning.contains(b) {
                NSRunningApplication.runningApplications(withBundleIdentifier: b).first?.terminate()
            }
            previous?.activate()
        }

        // --- Finder
        var switchMs: [String] = []
        func switchTo(_ name: String, bundle: String, item: URL? = nil) async throws {
            syncLock.lock(); let before = syncs.count; syncLock.unlock()
            let pid = try await open(bundle: bundle, item: item)
            // Background sync must have delivered this app's screen without being asked.
            var got: ScreenSync?
            for _ in 0..<30 {
                syncLock.lock(); got = syncs.dropFirst(before).last { $0.snapshot.pid == pid }; syncLock.unlock()
                if got != nil { break }
                try await Task.sleep(nanoseconds: 100_000_000)
            }
            XCTAssertNotNil(got, "\(name): background sync delivered the new app's screen")
            XCTAssertEqual(watcher.current?.pid, pid, "\(name): watcher follows the frontmost app")
            syncLock.lock()
            let firstNew = syncs.dropFirst(before).first { $0.snapshot.pid == pid }
            syncLock.unlock()
            XCTAssertEqual(firstNew?.delta.isNewScreen, true)
            switchMs.append("\(name) \(f(firstNew?.readMilliseconds ?? -1))")
        }

        try await switchTo("Finder", bundle: "com.apple.finder", item: URL(fileURLWithPath: "/Applications"))
        _ = try await measure("Finder", watcher: watcher, menu: "Edit")

        // --- TextEdit: a value change must come through as a partial re-read
        try await switchTo("TextEdit", bundle: "com.apple.TextEdit", item: txt)
        _ = try await measure("TextEdit", watcher: watcher, menu: "Format")
        _ = try await watcher.refresh()
        var typed = "-"
        if let area = watcher.current?.targets.first(where: { $0.role == "TextArea" }) {
            watcher.mark()
            let partialBefore = watcher.partialReads
            let t0 = CFAbsoluteTimeGetCurrent()
            XCTAssertTrue(source.setValue(ref: area.ref, value: "vector screen test edited\n"))
            let d = await watcher.waitForChange(timeout: 3)
            let total = ms(t0)
            XCTAssertEqual(d?.changed.map(\.ref), [area.ref], "typing changes exactly the text area: \(d?.compactText ?? "nil")")
            XCTAssertEqual(d?.added.count, 0); XCTAssertEqual(d?.removed.count, 0)
            XCTAssertTrue(d?.changed.first?.value?.contains("edited") ?? false)
            XCTAssertGreaterThan(watcher.partialReads, partialBefore, "value change handled by a partial re-read")
            typed = "\(f(total)) ms to delta, re-read \(String(format: "%.1f", watcher.lastReadMilliseconds)) ms (partial: \(watcher.lastReadWasPartial)), delta \(ScreenDiff.estimateTokens(d?.compactText ?? "")) est. tokens"
            _ = source.setValue(ref: area.ref, value: "vector screen test\n")
            _ = await watcher.waitForChange(timeout: 2)
        } else { XCTFail("TextEdit: no text area in list") }

        // --- System Settings (navigate only: one menu opened and cancelled)
        try await switchTo("System Settings", bundle: "com.apple.systempreferences")
        _ = try await measure("System Settings", watcher: watcher, menu: "View")

        // --- Safari on a local page with a password field and 400 links below the fold
        try await switchTo("Safari", bundle: "com.apple.Safari", item: html)
        try await Task.sleep(nanoseconds: 1_000_000_000)
        let sm = try await measure("Safari", watcher: watcher, menu: "History")
        let safari = try await source.snapshot()
        let pw = safari.targets.first { $0.isSecure }
        XCTAssertNotNil(pw, "Safari: password field flagged secure")
        XCTAssertNil(pw?.value, "secure field value never read")
        XCTAssertFalse(safari.compactText.contains("hunter2"))
        if let pw { XCTAssertFalse(source.setValue(ref: pw.ref, value: "x"), "secure fields refuse set value") }
        let far = safari.targets.filter { $0.label.hasPrefix("Far link") }.count
        XCTAssertLessThan(far, 60, "only on-screen links are listed (page has 400)")
        XCTAssertLessThan(sm.elements, 1500, "walk stops at the visible area")

        // --- Notes (read only): the 3.9 s app
        var notesLine = "-"
        if NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Notes") != nil {
            try await switchTo("Notes", bundle: "com.apple.Notes")
            let nm = try await measure("Notes", watcher: watcher, menu: "View")
            notesLine = "full read \(f(nm.snapshotMs)) ms (benchmark tool: 3,882 ms), one-element re-read \(nm.rereadMs.map { String(format: "%.1f", $0) } ?? "-") ms"
        }

        syncLock.lock(); let nSync = syncs.count; let reasons = Dictionary(grouping: syncs, by: \.reason).mapValues(\.count); let nDelta = deltas; syncLock.unlock()
        let out = """
        ## Live: AXTargetSource / AXScreenWatcher (\(ISO8601DateFormatter().string(from: Date())))

        | App | Snapshot ms (median of 3) | Elements visited | List lines | Est. tokens | Re-read one element ms | Re-read subtree ms | Menu open: press -> delta ms | Menu close -> delta ms |
        |---|---|---|---|---|---|---|---|---|
        \(rows.joined(separator: "\n"))

        - TextEdit value change (set through ref): \(typed)
        - Notes: \(notesLine)
        - Safari local page with 400 links: \(far) links listed, password field flagged secure, value withheld
        - App switch, background sync read ms: \(switchMs.joined(separator: ", "))
        - Background sync calls: \(nSync) \(reasons.map { "\($0.key.rawValue)=\($0.value)" }.sorted().joined(separator: " ")); onChange deltas: \(nDelta); notifications: \(watcher.notificationCount); partial reads: \(watcher.partialReads); full reads: \(watcher.fullReads)

        """
        print(out)
        let url = Self.tmp.appendingPathComponent("numbers/screen.md")
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try out.write(to: url, atomically: true, encoding: .utf8)
        try? fm.removeItem(at: Self.tmp.appendingPathComponent("screen-live"))
    }

    static func idleSeconds() -> Double {
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/sbin/ioreg"); p.arguments = ["-c", "IOHIDSystem"]
        let pipe = Pipe(); p.standardOutput = pipe
        guard (try? p.run()) != nil else { return 0 }
        let text = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        guard let line = text.split(separator: "\n").first(where: { $0.contains("HIDIdleTime") }),
              let ns = Double(line.split(separator: " ").last ?? "") else { return 0 }
        return ns / 1e9
    }
    func escape() {
        let src = CGEventSource(stateID: .combinedSessionState)
        for down in [true, false] { CGEvent(keyboardEventSource: src, virtualKey: 53, keyDown: down)?.post(tap: .cghidEventTap) }
    }

    /// Exit-test evidence: (1) pressing a menu-bar title yields a delta with the menu's items inside the
    /// act-check wait; (2) a scrolled sidebar reports its marker and the newly visible rows.
    func testMenuAndScrollEvidence() async throws {
        if ProcessInfo.processInfo.environment["VECTOR_IDLE_OK"] != "1", Self.idleSeconds() < 60 { throw XCTSkip("someone is using the Mac") }
        let previous = NSWorkspace.shared.frontmostApplication
        let wasRunning = Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
        let source = AXTargetSource()
        let watcher = AXScreenWatcher(source: source)
        var emitted: [String] = []
        let l = NSLock()
        try watcher.start { d in l.withLock { emitted.append(d.compactText) } }
        defer {
            watcher.stop()
            for b in ["com.apple.TextEdit", "com.apple.systempreferences"] where !wasRunning.contains(b) {
                NSRunningApplication.runningApplications(withBundleIdentifier: b).first?.terminate()
            }
            previous?.activate()
        }
        var log = "## Live evidence: menu deltas and scroll markers (\(ISO8601DateFormatter().string(from: Date())))\n\n"
        let txt = Self.tmp.appendingPathComponent("screen-evidence.txt")
        try "vector\n".write(to: txt, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: txt) }

        for (bundle, item, menu, expect) in [("com.apple.finder", URL(fileURLWithPath: "/Applications") as URL?, "Go", "Enclosing Folder"),
                                             ("com.apple.TextEdit", txt as URL?, "Format", "Font")] {
            let pid = try await open(bundle: bundle, item: item)
            _ = try await watcher.refresh()
            XCTAssertEqual(watcher.current?.pid, pid)
            let bar = try XCTUnwrap(watcher.current?.targets.first { $0.role == "MenuBarItem" && $0.label == menu }, "\(menu) in list")
            l.withLock { emitted = [] }
            watcher.mark()
            let t0 = CFAbsoluteTimeGetCurrent()
            let ok = source.press(ref: bar.ref)                     // synchronous, as the executor calls it
            let pressMs = ms(t0)
            let d = await watcher.waitForChange(timeout: 3)
            let totalMs = ms(t0)
            XCTAssertTrue(ok)
            XCTAssertEqual(d?.menuTitle, menu)
            XCTAssertTrue(d?.added.contains { $0.role == "MenuItem" && $0.label.contains(expect) } ?? false, "\(menu) delta lists \(expect): \(d?.compactText ?? "nil")")
            XCTAssertTrue(d?.compactText.contains("Menu open: \(menu)") ?? false)
            for t in d?.added ?? [] { XCTAssertNotNil(source.element(for: t.ref)) }
            let seenByOnChange = l.withLock { emitted.contains { $0.contains(expect) } }
            XCTAssertTrue(seenByOnChange, "onChange also delivered the menu items")
            log += "### \(menu) menu: press(ref \(bar.ref)) returned \(ok) after \(f(pressMs)) ms; waitForChange returned at \(f(totalMs)) ms with:\n\n```\n\(d?.compactText ?? "nil")\n```\n\n"
            escape()
            let c = await watcher.waitForChange(timeout: 3)
            var how = "Escape"
            var closed = c
            if watcher.current?.menuTitle != nil {
                // Escape did not reach this menu: close it through accessibility instead.
                how = "Escape had no effect; cancelOpenMenu()"
                XCTAssertTrue(source.cancelOpenMenu())
                closed = await watcher.waitForChange(timeout: 3)
            }
            XCTAssertNil(watcher.current?.menuTitle, "menu closed")
            XCTAssertEqual(closed?.removed.filter { $0.role == "MenuItem" }.count, d?.added.filter { $0.role == "MenuItem" }.count)
            XCTAssertTrue(AXTargetSource.menuWindowBounds(pid: pid).isEmpty, "no menu window left on screen")
            // A plain snapshot (no notification hint) also sees no menu now.
            let plain = try await AXTargetSource().snapshot()
            XCTAssertNil(plain.menuTitle)
            log += "\(how): delta removed \(closed?.removed.count ?? -1) lines, header `\(closed?.compactText.split(separator: "\n").first ?? "")`\n\n"
        }

        // System Settings sidebar: marker, then scroll it and read the delta.
        _ = try await open(bundle: "com.apple.systempreferences")
        _ = try await watcher.refresh()
        let before = try XCTUnwrap(watcher.current)
        let marker = try XCTUnwrap(before.targets.first { $0.role == "ScrollArea" && $0.value?.contains("more below") == true }, before.compactText)
        log += "### System Settings sidebar marker: `\(marker.compactLine)`; Keyboard listed before scroll: \(before.targets.contains { $0.label == "Keyboard" })\n\n"
        let h = try XCTUnwrap(source.element(for: marker.ref))
        watcher.mark()
        let t0 = CFAbsoluteTimeGetCurrent()
        // Scroll wheel events aimed at the marker's centre (what the executor's `scroll` does); the pointer is not moved.
        for _ in 0..<3 {
            if let e = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: -10, wheel2: 0, wheel3: 0) {
                e.location = h.center; e.post(tap: .cghidEventTap)
            }
            try await Task.sleep(nanoseconds: 60_000_000)
        }
        let d = await watcher.waitForChange(timeout: 3)
        try await Task.sleep(nanoseconds: 400_000_000)
        let d2 = watcher.pendingChange()
        let after = try XCTUnwrap(watcher.current)
        let m2 = after.targets.first { $0.ref == marker.ref }
        log += "After scrolling down (delta at \(f(ms(t0))) ms, partial re-read: \(watcher.lastReadWasPartial)): marker `\(m2?.compactLine ?? "gone")`; Keyboard listed: \(after.targets.contains { $0.label == "Keyboard" })\n\n```\n\(d?.compactText ?? "nil")\n\(d2.map { "(follow-up)\n" + $0.compactText } ?? "")\n```\n\n"
        XCTAssertNotNil(d, "scroll produced a delta")
        XCTAssertTrue(m2?.value?.contains("more above") ?? false, "marker now says more above: \(m2?.compactLine ?? "gone")")
        XCTAssertFalse((d?.added ?? []).filter { $0.role == "Row" }.isEmpty && (d2?.added ?? []).filter { $0.role == "Row" }.isEmpty, "newly visible rows are in the delta")
        // Put the sidebar back.
        for _ in 0..<6 {
            if let e = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: 10, wheel2: 0, wheel3: 0) {
                e.location = h.center; e.post(tap: .cghidEventTap)
            }
            try await Task.sleep(nanoseconds: 60_000_000)
        }
        _ = await watcher.waitForChange(timeout: 2)
        try log.write(to: Self.tmp.appendingPathComponent("numbers/screen-evidence.md"), atomically: true, encoding: .utf8)
        print(log)
    }

    /// Content added by page script (search results) must reach `current` without a whole-screen read.
    func testSafariScriptAddedContent() async throws {
        if ProcessInfo.processInfo.environment["VECTOR_IDLE_OK"] != "1", Self.idleSeconds() < 60 { throw XCTSkip("someone is using the Mac") }
        let html = Self.tmp.appendingPathComponent("screen-dynamic.html")
        try """
        <html><head><title>Vector dynamic test</title></head><body><h1>Dynamic results</h1>
        <input id="q" type="text" aria-label="Query"> <button id="go" type="button">Search</button>
        <div id="out"></div>
        <script>var n = 0; document.getElementById('go').onclick = function () { setTimeout(function () {
          var round = ++n; for (var i = 1; i <= 5; i++) { var p = document.createElement('p'); var a = document.createElement('a');
          a.href = '#r' + round + '_' + i; a.textContent = 'Result ' + round + '.' + i; p.appendChild(a); document.getElementById('out').appendChild(p); } }, 400); };
        </script></body></html>
        """.write(to: html, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: html) }
        let previous = NSWorkspace.shared.frontmostApplication
        let source = AXTargetSource()
        let watcher = AXScreenWatcher(source: source)
        watcher.recordNotifications = true
        var deltas: [(Double, ScreenDelta)] = []
        let l = NSLock()
        var t0 = CFAbsoluteTimeGetCurrent()
        try watcher.start { d in l.withLock { deltas.append(((CFAbsoluteTimeGetCurrent() - t0) * 1000, d)) } }
        defer { watcher.stop(); previous?.activate() }
        _ = try await open(bundle: "com.apple.Safari", item: html)
        try await Task.sleep(nanoseconds: 1_000_000_000)
        var log = "## Live: Safari, content added by page script 400 ms after a button press (\(ISO8601DateFormatter().string(from: Date())))\n\n"

        for (round, delays) in [(1, [TimeInterval]()), (2, [0.3, 1.0])] {
            watcher.webFollowUpDelays = delays
            _ = try await watcher.refresh()
            let button = try XCTUnwrap(watcher.current?.targets.first { $0.role == "Button" && $0.label == "Search" }, watcher.current?.compactText ?? "")
            let notesBefore = watcher.notificationLog.count
            let fullBefore = watcher.fullReads
            l.withLock { deltas = [] }
            watcher.mark()
            t0 = CFAbsoluteTimeGetCurrent()
            XCTAssertTrue(source.press(ref: button.ref))
            // Watch `current` only: no refresh, no waitForChange timeout read.
            var seenAt: Double?
            while ms(t0) < 2500 {
                if watcher.current?.targets.contains(where: { $0.label == "Result \(round).5" }) == true { seenAt = ms(t0); break }
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            let pending = watcher.pendingChange()
            let notes = Array(watcher.notificationLog.dropFirst(notesBefore))
            let counts = Dictionary(grouping: notes, by: { $0 }).mapValues(\.count).map { "\($0.key) x\($0.value)" }.sorted()
            let emitted = l.withLock { deltas.filter { $0.1.added.contains { $0.label.hasPrefix("Result \(round).") } }.first }
            log += "- Round \(round), follow-up delays \(delays): results in `current` after \(seenAt.map(f) ?? "NEVER (2500 ms)") ms (page adds them at 400 ms); onChange delta with them at \(emitted.map { f($0.0) } ?? "-") ms; full reads used: \(watcher.fullReads - fullBefore); web re-read \(String(format: "%.0f", watcher.lastReadMilliseconds)) ms; notifications: \(counts.isEmpty ? "none" : counts.joined(separator: ", "))\n"
            if round == 2 {
                XCTAssertNotNil(seenAt, "script-added results reach the watcher without a whole-screen read")
                XCTAssertEqual(pending?.added.filter { $0.label.hasPrefix("Result 2.") }.count, 5, pending?.compactText ?? "nil")
                XCTAssertNotNil(emitted, "onChange delivered the results")
                log += "\n```\n\(pending?.compactText ?? "nil")\n```\n"
            }
            try await Task.sleep(nanoseconds: 300_000_000)
        }
        // The integrator's own page: results appended synchronously inside a <ul>, plus a status live region.
        let page = Self.appDir.appendingPathComponent("TestPages/search.html")
        if FileManager.default.fileExists(atPath: page.path) {
            watcher.webFollowUpDelays = [0.3, 1.0]
            _ = try await open(bundle: "com.apple.Safari", item: page)
            try await Task.sleep(nanoseconds: 1_000_000_000)
            _ = try await watcher.refresh()
            let button = try XCTUnwrap(watcher.current?.targets.first { $0.role == "Button" && $0.label == "Search docs" }, watcher.current?.compactText ?? "")
            let notesBefore = watcher.notificationLog.count
            watcher.mark()
            t0 = CFAbsoluteTimeGetCurrent()
            XCTAssertTrue(source.press(ref: button.ref))
            let d = await watcher.waitForChange(timeout: 3)
            let at = ms(t0)
            let notes = Dictionary(grouping: watcher.notificationLog.dropFirst(notesBefore), by: { $0 }).mapValues(\.count).map { "\($0.key) x\($0.value)" }.sorted()
            XCTAssertTrue(d?.added.contains { $0.role == "Link" && $0.label == "Voice commands" } ?? false, d?.compactText ?? "nil")
            log += "\n- TestPages/search.html: mark, press \"Search docs\", waitForChange returned at \(f(at)) ms; notifications: \(notes.joined(separator: ", "))\n\n```\n\(d?.compactText ?? "nil")\n```\n"
        }
        print(log)
        let url = Self.tmp.appendingPathComponent("numbers/screen.md")
        if let h = try? FileHandle(forWritingTo: url) { _ = try? h.seekToEnd(); try? h.write(contentsOf: ("\n" + log).data(using: .utf8)!); try? h.close() }
        try? log.write(to: Self.tmp.appendingPathComponent("numbers/screen-dynamic.md"), atomically: true, encoding: .utf8)
    }

    /// Long session in one Safari window: many pages and scrolls. Refs must stay at or below the ceiling
    /// (the browser bridge owns 10000+), renumbering must arrive as a full resend, and refs must keep
    /// resolving to the right element afterwards.
    func testLongSafariSessionKeepsRefsBelowCeiling() async throws {
        if ProcessInfo.processInfo.environment["VECTOR_IDLE_OK"] != "1", Self.idleSeconds() < 60 { throw XCTSkip("someone is using the Mac") }
        let html = Self.tmp.appendingPathComponent("screen-long.html")
        try """
        <html><head><title>Vector long session</title><style>a{font-size:9px;margin-right:6px}</style></head><body>
        <script>var n = parseInt((location.search.match(/n=(\\d+)/) || [0, 1])[1]); document.title = 'Long session page ' + n;
        document.write('<p><a id="next" href="screen-long.html?n=' + (n + 1) + '">Next page ' + (n + 1) + '</a></p>');
        for (var i = 0; i < 900; i++) document.write('<a href="#p' + n + '_' + i + '">P' + n + ' link ' + i + '</a> ');</script>
        </body></html>
        """.write(to: html, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: html) }
        let previous = NSWorkspace.shared.frontmostApplication
        let source = AXTargetSource()
        let watcher = AXScreenWatcher(source: source)
        var newScreens = 0, maxRefSeen = 0, deltaCount = 0
        let l = NSLock()
        try watcher.start { d in l.withLock {
            deltaCount += 1; if d.isNewScreen { newScreens += 1 }
            maxRefSeen = max(maxRefSeen, (d.added + d.changed + d.removed).map(\.ref).max() ?? 0)
        } }
        defer { watcher.stop(); previous?.activate() }
        let pid = try await open(bundle: "com.apple.Safari", item: html)
        try await Task.sleep(nanoseconds: 1_000_000_000)
        _ = try await watcher.refresh()
        let startGeneration = source.generation
        var renumbers = 0, lastGeneration = startGeneration, pages = 1, peak = 0, scrolls = 0, missedByWatcher = 0
        let t0 = CFAbsoluteTimeGetCurrent()
        while pages < 40, ms(t0) < 75_000 {
            let cur = try XCTUnwrap(watcher.current)
            XCTAssertEqual(cur.pid, pid)
            let top = cur.targets.map(\.ref).max() ?? 0
            peak = max(peak, top)
            XCTAssertLessThanOrEqual(top, RefAllocator.ceiling, "page \(pages)")
            XCTAssertEqual(Set(cur.targets.map(\.ref)).count, cur.targets.count)
            // Scroll the page down and back on every third page (wheel events at the page marker, pointer not moved).
            if pages % 3 == 0, let m = cur.targets.first(where: { $0.role == "ScrollArea" }), let h = source.element(for: m.ref) {
                for dy in [-12, 12] as [Int32] {
                    watcher.mark()
                    if let e = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: dy, wheel2: 0, wheel3: 0) { e.location = h.center; e.post(tap: .cghidEventTap) }
                    _ = await watcher.waitForChange(timeout: 1.5)
                    scrolls += 1
                    XCTAssertLessThanOrEqual(watcher.current?.targets.map(\.ref).max() ?? 0, RefAllocator.ceiling)
                }
            }
            // Make sure the page is back at its top (wheel scrolling can stop short).
            func nextLink() -> Target? { watcher.current?.targets.first { $0.role == "Link" && $0.label == "Next page \(pages + 1)" } }
            for _ in 0..<3 where nextLink() == nil {
                if let m = watcher.current?.targets.first(where: { $0.role == "ScrollArea" }), let h = source.element(for: m.ref),
                   let e = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: 40, wheel2: 0, wheel3: 0) { e.location = h.center; e.post(tap: .cghidEventTap) }
                _ = await watcher.waitForChange(timeout: 1.0)
            }
            if nextLink() == nil { missedByWatcher += 1; _ = try await watcher.refresh() }
            let now = try XCTUnwrap(watcher.current)
            let next = try XCTUnwrap(nextLink(), "page \(pages): \(now.compactText.prefix(600))")
            watcher.mark()
            XCTAssertTrue(source.press(ref: next.ref), "ref \(next.ref) resolves and presses")
            var arrived = false
            for _ in 0..<40 {
                _ = await watcher.waitForChange(timeout: 0.25)
                if watcher.current?.windowTitle.contains("page \(pages + 1)") == true,
                   watcher.current?.targets.contains(where: { $0.label == "Next page \(pages + 2)" }) == true { arrived = true; break }
            }
            XCTAssertTrue(arrived, "pressing the ref for Next reached page \(pages + 1) (title now: \(watcher.current?.windowTitle ?? "nil"))")
            guard arrived else { break }
            pages += 1
            if source.generation != lastGeneration { renumbers += 1; lastGeneration = source.generation }
        }
        try await Task.sleep(nanoseconds: 300_000_000)
        let (ns, mr, dc) = l.withLock { (newScreens, maxRefSeen, deltaCount) }
        XCTAssertGreaterThanOrEqual(pages, 15, "session long enough to pass the ceiling")
        XCTAssertGreaterThanOrEqual(renumbers, 1, "the counter passed \(RefAllocator.ceiling) and refs were renumbered")
        XCTAssertGreaterThanOrEqual(ns, renumbers, "each renumbering was sent as a full screen")
        XCTAssertLessThanOrEqual(mr, RefAllocator.ceiling, "no delta ever carried a ref above the ceiling")
        let log = "\n## Live: long Safari session in one window (\(ISO8601DateFormatter().string(from: Date())))\n\n- \(pages) pages, \(scrolls) scrolls, \(f(ms(t0) / 1000)) s; highest ref in any snapshot \(peak), in any delta \(mr) (ceiling \(RefAllocator.ceiling), browser range starts at 10000); renumbered \(renumbers) times, each sent as a new screen (\(ns) new-screen deltas of \(dc)); Next link pressed by ref on every page, also right after renumbering; whole-screen reads needed to find it: \(missedByWatcher).\n"
        print(log)
        if let h = try? FileHandle(forWritingTo: Self.tmp.appendingPathComponent("numbers/screen.md")) { _ = try? h.seekToEnd(); try? h.write(contentsOf: log.data(using: .utf8)!); try? h.close() }
    }
}
