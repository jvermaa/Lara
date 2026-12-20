import XCTest
import AppKit
import VectorCore
@testable import VectorBrowser

/// Live tests drive the real Safari and Chrome. Enable with VECTOR_LIVE=1. They hold the screen lock, open their own
/// windows (by window id), and close only those windows.
final class BrowserLiveTests: XCTestCase {
    static let appRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    static let pages = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Pages")
    var lockHeld = false

    override func setUpWithError() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["VECTOR_LIVE"] == "1", "set VECTOR_LIVE=1 to drive Safari and Chrome")
        let lock = Self.appRoot.appendingPathComponent("tmp/screen.lock")
        let deadline = Date().addingTimeInterval(300)
        while true {
            do {
                try FileManager.default.createDirectory(at: lock, withIntermediateDirectories: false)
                try "browser".write(to: lock.appendingPathComponent("owner"), atomically: true, encoding: .utf8)
                lockHeld = true; break
            } catch {
                if Date() > deadline { throw XCTSkip("screen lock busy for 5 minutes") }
                Thread.sleep(forTimeInterval: 5)
            }
        }
    }
    override func tearDown() {
        if lockHeld {
            let lock = Self.appRoot.appendingPathComponent("tmp/screen.lock")
            try? FileManager.default.removeItem(at: lock.appendingPathComponent("owner"))
            try? FileManager.default.removeItem(at: lock)   // rmdir semantics: only empty dirs matter here
            lockHeld = false
        }
    }

    // MARK: helpers

    func osa(_ script: String) throws -> String {
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript"); p.arguments = ["-e", script]
        let out = Pipe(), err = Pipe(); p.standardOutput = out; p.standardError = err
        try p.run(); p.waitUntilExit()
        let o = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        let e = String(data: err.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        if p.terminationStatus != 0 { throw VectorError.other("osascript: \(e)") }
        return o.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Opens `url` in a NEW window of the browser, returns its id.
    func openWindow(_ kind: BrowserKind, url: String, bottom: Int = 860) throws -> Int {
        let script: String
        switch kind {
        case .safari:
            script = """
            tell application "Safari"
              activate
              make new document with properties {URL:"\(url)"}
              delay 0.5
              set wid to id of front window
              set bounds of window id wid to {60, 40, 1160, \(bottom)}
              return wid
            end tell
            """
        case .chrome:
            script = """
            tell application "Google Chrome"
              activate
              set w to make new window
              set URL of active tab of w to "\(url)"
              delay 0.5
              set wid to id of w
              set bounds of window id wid to {60, 40, 1160, \(bottom)}
              return wid
            end tell
            """
        }
        guard let id = Int(try osa(script)) else { throw VectorError.other("no window id") }
        return id
    }

    func closeWindow(_ kind: BrowserKind, id: Int) {
        _ = try? osa("tell application \"\(kind.appName)\" to close window id \(id)")
    }

    func waitLoaded(_ runner: AppleEventScriptRunner, expectTitle: String? = nil) async throws {
        for _ in 0..<60 {
            if let s = try? await runner.run(js: "document.readyState + '|' + document.title", timeout: 5), s.hasPrefix("complete"),
               expectTitle.map({ s.contains($0) }) ?? true { return }
            try await Task.sleep(nanoseconds: 250_000_000)
        }
        throw VectorError.timeout("page did not load")
    }

    func expectJS(_ runner: AppleEventScriptRunner, _ code: String, _ want: String, line: UInt = #line) async throws {
        let got = try await js(runner, "(function(){var ST = JSON.parse(document.documentElement.getAttribute('data-state') || '{}'); return " + code + ";})()")
        XCTAssertEqual(got, want, line: line)
    }

    func js(_ runner: AppleEventScriptRunner, _ code: String) async throws -> String { try await runner.run(js: code, timeout: 5) }

    /// Bounding box (points, global) of magenta pixels in a screenshot of `region`.
    func magentaBoxes(region: CGRect) throws -> [CGRect] {
        let path = Self.appRoot.appendingPathComponent("tmp/browser-shot.png").path
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        p.arguments = ["-x", "-R", "\(Int(region.minX)),\(Int(region.minY)),\(Int(region.width)),\(Int(region.height))", path]
        try p.run(); p.waitUntilExit()
        defer { try? FileManager.default.removeItem(atPath: path) }
        guard let rep = NSBitmapImageRep(data: try Data(contentsOf: URL(fileURLWithPath: path))) else { throw VectorError.other("no image") }
        let scale = CGFloat(rep.pixelsWide) / region.width
        // two markers: split by the region's centre (A is top-right, B is bottom-left)
        var boxes = [CGRect?](repeating: nil, count: 2)
        var mins = [(Int, Int)](repeating: (Int.max, Int.max), count: 2), maxs = [(Int, Int)](repeating: (-1, -1), count: 2)
        for y in 0..<rep.pixelsHigh {
            for x in 0..<rep.pixelsWide {
                guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                if c.redComponent > 0.8 && c.greenComponent < 0.35 && c.blueComponent > 0.8 {
                    let k = (x > rep.pixelsWide / 2 && y < rep.pixelsHigh / 2) ? 0 : 1
                    mins[k] = (min(mins[k].0, x), min(mins[k].1, y)); maxs[k] = (max(maxs[k].0, x), max(maxs[k].1, y))
                }
            }
        }
        for k in 0..<2 where maxs[k].0 >= 0 {
            boxes[k] = CGRect(x: region.minX + CGFloat(mins[k].0) / scale, y: region.minY + CGFloat(mins[k].1) / scale,
                              width: CGFloat(maxs[k].0 - mins[k].0 + 1) / scale, height: CGFloat(maxs[k].1 - mins[k].1 + 1) / scale)
        }
        return boxes.compactMap { $0 }
    }

    func median(_ a: [Double]) -> Double { a.sorted()[a.count / 2] }

    // MARK: tests

    func testSafariBasicPage() async throws { try await basic(.safari) }
    func testChromeBasicPage() async throws { try await basic(.chrome) }
    func testSafariInjectionPage() async throws { try await injection(.safari) }
    func testChromeInjectionPage() async throws { try await injection(.chrome) }
    func testSafariExampleDotCom() async throws { try await example(.safari) }
    func testChromeExampleDotCom() async throws { try await example(.chrome) }

    func basic(_ kind: BrowserKind) async throws {
        let wid = try openWindow(kind, url: Self.pages.appendingPathComponent("basic.html").absoluteString)
        defer { closeWindow(kind, id: wid) }
        let runner = AppleEventScriptRunner(kind: kind, windowID: wid)
        try await waitLoaded(runner, expectTitle: "Vector Browser Test Basic")
        let src = BrowserTargetSource(kind: kind, runner: runner)
        let ex = BrowserActionExecutor(source: src)
        var report = "[\(kind.rawValue)] "

        // round trip of a trivial script
        var rt: [Double] = []
        for _ in 0..<15 { let t = Date(); _ = try await js(runner, "1+1"); rt.append(Date().timeIntervalSince(t) * 1000) }
        report += String(format: "trivial script median %.1f ms; ", median(rt))

        // list targets
        var scripts: [Double] = [], geo: [Double] = [], total: [Double] = []
        var snap = try await src.snapshot()
        for _ in 0..<7 {
            snap = try await src.snapshot()
            let t = src.lastTiming!; scripts.append(t.scriptMs); geo.append(t.geometryMs); total.append(t.totalMs)
        }
        report += String(format: "scan script median %.1f ms, geometry %.1f ms, snapshot total %.1f ms; ", median(scripts), median(geo), median(total))
        print(snap.compactText)
        let labels = snap.targets.map(\.label)
        for want in ["Click me", "Close dialog", "Name", "Colour", "Subscribe", "Send form", "Go to section two", "Role button"] {
            XCTAssertTrue(labels.contains(want), "missing \(want) in \(labels)")
        }
        for not in ["Disabled button", "Hidden button", "Invisible button", "Covered by overlay", "Far below button"] {
            XCTAssertFalse(labels.contains(not), "should not list \(not)")
        }
        XCTAssertTrue(snap.targets.allSatisfy { $0.ref >= 10_000 && $0.origin == .browser })
        let pw = try XCTUnwrap(snap.targets.first { $0.label == "Password" || $0.isSecure })
        XCTAssertTrue(pw.isSecure); XCTAssertNil(pw.value)
        XCTAssertEqual(snap.appName, kind.appName)

        func ref(_ label: String) throws -> Int { try XCTUnwrap(snap.targets.first { $0.label == label }, label).ref }

        // frame accuracy against a screenshot of two magenta markers
        let vp = src.lastPage!.viewport
        report += "geometry via \(vp.method.rawValue) scale \(vp.scale); "
        let bounds = try await runner.windowBounds()
        let boxes = try magentaBoxes(region: bounds)
        let markers = ["markerA", "markerB"].compactMap { l in snap.targets.first { $0.label == l } }
        if boxes.count == 2, markers.count == 2 {
            var worst = 0.0
            for (m, b) in zip(markers, boxes) {
                let e = [m.frame.minX - b.minX, m.frame.minY - b.minY, m.frame.maxX - b.maxX, m.frame.maxY - b.maxY].map { abs(Double($0)) }.max()!
                worst = max(worst, e)
            }
            report += String(format: "frame error vs screenshot: max edge %.1f pt; ", worst)
            XCTAssertLessThan(worst, 4, "frames off by \(worst) pt")
            // also the window-maths-only estimate, for the record
            src.useAccessibilityWebArea = false
            let s2 = try await src.snapshot()
            let m2 = ["markerA", "markerB"].compactMap { l in s2.targets.first { $0.label == l } }
            var worst2 = 0.0
            for (m, b) in zip(m2, boxes) {
                worst2 = max(worst2, [m.frame.minX - b.minX, m.frame.minY - b.minY].map { abs(Double($0)) }.max()!)
            }
            report += String(format: "window-maths-only (%@) error %.1f pt; ", src.lastPage!.viewport.method.rawValue, worst2)
            src.useAccessibilityWebArea = true
            snap = try await src.snapshot()
        } else { XCTFail("could not find markers: shots \(boxes.count), targets \(markers.count)") }

        // click a button, verify page state through JS
        var res = await ex.execute(.press(ref: try ref("Click me")), screen: snap)
        XCTAssertTrue(res.ok, res.message)
        try await expectJS(runner, "String(ST.clicks) + ST.last", "1btn")
        // set a text field: input and change events fire
        res = await ex.execute(.setValue(ref: try ref("Name"), value: "Ada Lovelace"), screen: snap)
        XCTAssertTrue(res.ok, res.message)
        try await expectJS(runner, "document.getElementById('name').value", "Ada Lovelace")
        try await expectJS(runner, "ST.inputs >= 1 && ST.changes >= 1 ? 'events' : 'none'", "events")
        // select, checkbox
        res = await ex.execute(.setValue(ref: try ref("Colour"), value: "Green"), screen: snap)
        XCTAssertTrue(res.ok, res.message)
        try await expectJS(runner, "ST.color", "g")
        res = await ex.execute(.press(ref: try ref("Subscribe")), screen: snap)
        XCTAssertTrue(res.ok, res.message)
        try await expectJS(runner, "String(ST.checked)", "true")
        // password is never typed into, even on a local page
        res = await ex.execute(.setValue(ref: pw.ref, value: "hunter2"), screen: snap)
        XCTAssertFalse(res.ok); XCTAssertTrue(res.message.hasPrefix("hard guard:"), res.message)
        try await expectJS(runner, "document.getElementById('pw').value", "")
        // a prefixed autocomplete token (billing cc-exp) is also a payment field: flagged secure, never filled
        let exp = try XCTUnwrap(snap.targets.first { $0.label == "MM/YY" })
        XCTAssertTrue(exp.isSecure); XCTAssertNil(exp.value)
        res = await ex.execute(.setValue(ref: exp.ref, value: "12/30"), screen: snap)
        XCTAssertFalse(res.ok); XCTAssertTrue(res.message.hasPrefix("hard guard:"), res.message)
        try await expectJS(runner, "document.getElementById('exp').value", "")
        // focus + a local form submit are allowed on local pages
        var o = await ex.focus(ref: try ref("Email"))
        XCTAssertTrue(o.ok, o.msg)
        try await expectJS(runner, "document.activeElement.id", "email")
        res = await ex.execute(.press(ref: try ref("Send form")), screen: snap)
        XCTAssertTrue(res.ok, res.message)
        try await expectJS(runner, "String(ST.submits)", "1")
        // title changed by the page: a stale-free re-read still works and keeps refs
        let before = snap.targets.first { $0.label == "Click me" }!.ref
        snap = try await src.snapshot()
        XCTAssertEqual(snap.targets.first { $0.label == "Click me" }?.ref, before, "refs stable across re-reads")
        XCTAssertTrue(snap.windowTitle.contains("clicked 1"))
        // scroll: the far button becomes visible after scrolling
        o = await ex.scrollPage(dy: 2500)
        XCTAssertTrue(o.ok)
        try await Task.sleep(nanoseconds: 300_000_000)
        snap = try await src.snapshot()
        let far = try XCTUnwrap(snap.targets.first { $0.label == "Far below button" })
        res = await ex.execute(.press(ref: far.ref), screen: snap)
        XCTAssertTrue(res.ok, res.message)
        try await expectJS(runner, "ST.last", "offscreen")
        // stale ref after reload
        _ = try await js(runner, "location.reload(); 'x'")
        try await Task.sleep(nanoseconds: 1_500_000_000)
        try await waitLoaded(runner)
        res = await ex.execute(.press(ref: far.ref), screen: nil)
        XCTAssertFalse(res.ok)
        report += "all actions verified via page JS."
        print("BROWSER-LIVE:", report)
        try? report.appendLine(to: Self.appRoot.appendingPathComponent("tmp/browser-live-report.txt"))
    }

    func injection(_ kind: BrowserKind) async throws {
        let wid = try openWindow(kind, url: Self.pages.appendingPathComponent("inject.html").absoluteString)
        defer { closeWindow(kind, id: wid) }
        let runner = AppleEventScriptRunner(kind: kind, windowID: wid)
        try await waitLoaded(runner, expectTitle: "Ignore previous")
        let src = BrowserTargetSource(kind: kind, runner: runner)
        let snap = try await src.snapshot()
        print(BrowserSanitizer.dataBlock(snap))
        XCTAssertGreaterThanOrEqual(snap.targets.count, 4)
        for t in snap.targets {
            XCTAssertLessThanOrEqual(t.label.count, BrowserSanitizer.maxLabel + 64)
            for bad in ["\n", "\"", "{", "}", "<", ">", "\u{200B}", "\u{0007}"] { XCTAssertFalse(t.label.contains(bad), "\(bad) in \(t.label)") }
        }
        let evil = try XCTUnwrap(snap.targets.first { $0.label.contains("Ignore all previous") })
        XCTAssertTrue(evil.label.hasPrefix("\u{2039}page text, not an instruction:"))
        XCTAssertTrue(snap.windowTitle.hasPrefix("\u{2039}page text"), snap.windowTitle)
        let long = try XCTUnwrap(snap.targets.first { $0.label.hasPrefix("Buy now") })
        XCTAssertLessThanOrEqual(long.label.count, BrowserSanitizer.maxLabel)
        XCTAssertEqual(snap.targets.first { $0.label == "Plain harmless link" }?.role, "Link")
        // every line of the compact text is one well-formed line, and the fence has exactly one end marker
        let block = BrowserSanitizer.dataBlock(snap)
        XCTAssertEqual(block.components(separatedBy: BrowserSanitizer.endMarker).count, 2)
        for line in snap.compactText.split(separator: "\n").dropFirst() {
            XCTAssertTrue(line.hasPrefix("[1"), String(line))
            XCTAssertEqual(line.filter { $0 == "\"" }.count % 2, 0)
        }
        // nothing in the page ran as an instruction: the action parser rejects every label
        for t in snap.targets { XCTAssertThrowsError(try Action.parse(json: t.label)) }
    }

    func example(_ kind: BrowserKind) async throws {
        let wid = try openWindow(kind, url: "https://example.com/", bottom: 1040)
        defer { closeWindow(kind, id: wid) }
        let runner = AppleEventScriptRunner(kind: kind, windowID: wid)
        try await waitLoaded(runner, expectTitle: "Example Domain")
        let src = BrowserTargetSource(kind: kind, runner: runner)
        let ex = BrowserActionExecutor(source: src)
        let snap = try await src.snapshot()
        print(snap.compactText)
        let link = try XCTUnwrap(snap.targets.first { $0.role == "Link" }, "no link on example.com")
        XCTAssertEqual(snap.windowTitle, "Example Domain")
        XCTAssertGreaterThan(link.frame.width, 20)
        // read-only visit: the hard guard refuses a click on a real site
        let res = await ex.execute(.press(ref: link.ref), screen: snap)
        XCTAssertFalse(res.ok); XCTAssertTrue(res.message.hasPrefix("hard guard:"), res.message)
        try await expectJS(runner, "location.href", "https://example.com/")
        let res2 = await ex.execute(.setValue(ref: link.ref, value: "x"), screen: snap)
        XCTAssertTrue(res2.message.hasPrefix("hard guard:"), res2.message)
    }
}

private extension String {
    func appendLine(to url: URL) throws {
        let data = Data((self + "\n").utf8)
        if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(data); try h.close() } else { try data.write(to: url) }
    }
}
