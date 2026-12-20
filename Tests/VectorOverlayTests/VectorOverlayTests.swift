import XCTest
import AppKit
import VectorCore
@testable import VectorOverlay

final class GeometryTests: XCTestCase {
    // Primary 1512x982 (MacBook Pro 14 at default scaling); a 1920x1080 display to the right, top-aligned;
    // a 1920x1080 display above the primary.
    let primary = CGRect(x: 0, y: 0, width: 1512, height: 982)
    let right = CGRect(x: 1512, y: 982 - 1080, width: 1920, height: 1080)   // AppKit: tops aligned
    let above = CGRect(x: -200, y: 982, width: 1920, height: 1080)

    func testPrimaryConversion() {
        // A 100x30 button 50 pt below the top-left corner of the primary display.
        let ax = CGRect(x: 10, y: 50, width: 100, height: 30)
        let ak = OverlayGeometry.appKitRect(fromAX: ax, primaryHeight: 982)
        XCTAssertEqual(ak, CGRect(x: 10, y: 982 - 80, width: 100, height: 30))
        XCTAssertEqual(OverlayGeometry.axRect(fromAppKit: ak, primaryHeight: 982), ax)
        XCTAssertEqual(OverlayGeometry.appKitPoint(fromAX: CGPoint(x: 5, y: 0), primaryHeight: 982), CGPoint(x: 5, y: 982))
    }

    func testRightDisplay() {
        // AX: right display's top-left is (1512, 0); a control at its top-left corner.
        let ax = CGRect(x: 1600, y: 20, width: 80, height: 24)
        let ak = OverlayGeometry.appKitRect(fromAX: ax, primaryHeight: 982)
        XCTAssertEqual(ak, CGRect(x: 1600, y: 938, width: 80, height: 24))
        XCTAssertEqual(OverlayGeometry.screens(touching: ak, screens: [primary, right, above]), [1])
        let local = OverlayGeometry.localRect(ak, inScreen: right)
        // Right display spans AppKit y -98...982, so local y = 938 + 98.
        XCTAssertEqual(local, CGRect(x: 88, y: 1036, width: 80, height: 24))
        XCTAssertEqual(local.maxY, right.height - 20)   // 20 pt from the top of that display
    }

    func testDisplayAbovePrimary() {
        // Above the primary display, AX y is negative.
        let ax = CGRect(x: 0, y: -1000, width: 50, height: 50)
        let ak = OverlayGeometry.appKitRect(fromAX: ax, primaryHeight: 982)
        XCTAssertEqual(ak.minY, 1932)
        XCTAssertEqual(OverlayGeometry.owningScreen(for: ak, screens: [primary, right, above]), 2)
        let local = OverlayGeometry.localRect(ak, inScreen: above)
        XCTAssertEqual(local, CGRect(x: 200, y: 950, width: 50, height: 50))
    }

    func testSpanningRectTouchesBothByOverlap() {
        let ax = CGRect(x: 1500, y: 100, width: 100, height: 20)   // 12 pt on primary, 88 on right
        let ak = OverlayGeometry.appKitRect(fromAX: ax, primaryHeight: 982)
        XCTAssertEqual(OverlayGeometry.screens(touching: ak, screens: [primary, right]), [1, 0])
    }

    func testOffscreenFallsBackToNearest() {
        let ak = CGRect(x: 5000, y: 500, width: 10, height: 10)
        XCTAssertTrue(OverlayGeometry.screens(touching: ak, screens: [primary, right]).isEmpty)
        XCTAssertEqual(OverlayGeometry.owningScreen(for: ak, screens: [primary, right]), 1)
        XCTAssertNil(OverlayGeometry.owningScreen(for: ak, screens: []))
    }

    func testNegativeSizeIsStandardized() {
        let ax = CGRect(x: 110, y: 80, width: -100, height: -30)
        XCTAssertEqual(OverlayGeometry.appKitRect(fromAX: ax, primaryHeight: 982),
                       CGRect(x: 10, y: 902, width: 100, height: 30))
    }

    func testCircleAndHighlightRects() {
        let r = CGRect(x: 100, y: 100, width: 80, height: 24)
        let c = OverlayGeometry.circleRect(around: r)
        XCTAssertEqual(c.midX, r.midX, accuracy: 0.001); XCTAssertEqual(c.midY, r.midY, accuracy: 0.001)
        XCTAssertGreaterThan(c.width, r.width); XCTAssertGreaterThan(c.height, r.height)
        XCTAssertGreaterThanOrEqual(c.height, 36)
        let big = OverlayGeometry.circleRect(around: CGRect(x: 0, y: 0, width: 1000, height: 600))
        XCTAssertLessThanOrEqual(big.width, 1000 + 60 + 10); XCTAssertLessThanOrEqual(big.height, 600 + 60 + 10)
        let tiny = OverlayGeometry.circleRect(around: CGRect(x: 0, y: 0, width: 4, height: 4))
        XCTAssertEqual(tiny.width, 36); XCTAssertEqual(tiny.height, 36)
        XCTAssertEqual(OverlayGeometry.highlightRect(around: r), CGRect(x: 96, y: 96, width: 88, height: 32))
    }

    func testHUDOrigin() {
        let vis = CGRect(x: 0, y: 0, width: 1512, height: 949)
        XCTAssertEqual(OverlayGeometry.hudOrigin(size: CGSize(width: 340, height: 70), visibleFrame: vis),
                       CGPoint(x: 1512 - 352, y: 949 - 82))
    }
}

final class HUDFormatTests: XCTestCase {
    func testElapsed() {
        XCTAssertEqual(HUDFormat.elapsed(0), "0.00 s")
        XCTAssertEqual(HUDFormat.elapsed(0.429), "0.42 s")
        XCTAssertEqual(HUDFormat.elapsed(1.999), "1.99 s")
        XCTAssertEqual(HUDFormat.elapsed(12.37), "12.3 s")
        XCTAssertEqual(HUDFormat.elapsed(65.2), "1:05")
        XCTAssertEqual(HUDFormat.elapsed(-3), "0.00 s")
    }

    func testTruncate() {
        XCTAssertEqual(HUDFormat.truncate("open   the\nfile", max: 40), "open the file")
        XCTAssertEqual(HUDFormat.truncate("abcdefghij", max: 5), "abcd…")
        XCTAssertEqual(HUDFormat.truncate("abcde", max: 5), "abcde")
    }

    func testActionSummary() {
        XCTAssertEqual(HUDFormat.actionSummary(.press(ref: 7)), "press ref=7")
        XCTAssertEqual(HUDFormat.actionSummary(.setValue(ref: 3, value: "hello")), "set_value ref=3 value=\"hello\"")
        XCTAssertEqual(HUDFormat.actionSummary(.mailSaveDraft), "mail_save_draft")
        XCTAssertEqual(HUDFormat.actionSummary(json: #"{"name":"press","arguments":{"ref":12}}"#), "press ref=12")
        XCTAssertEqual(HUDFormat.actionSummary(json: "garbage"), "garbage")
    }

    func testLinesWhileTimingAndFrozen() {
        let t0 = Date(timeIntervalSince1970: 1000)
        var s = HUDState(stage: .thinking, speechEnd: t0, transcript: "open Safari")
        XCTAssertTrue(s.isTiming)
        XCTAssertEqual(HUDFormat.lines(s, now: t0.addingTimeInterval(0.84)),
                       ["Lara · thinking · 0.84 s", "“open Safari”"])
        s.lastAction = "press ref=7"; s.stage = .done; s.stoppedAt = t0.addingTimeInterval(1.2)
        XCTAssertFalse(s.isTiming)
        // Frozen: later "now" does not move the timer.
        XCTAssertEqual(HUDFormat.lines(s, now: t0.addingTimeInterval(30)),
                       ["Lara · done · 1.20 s", "“open Safari”", "→ press ref=7"])
    }

    func testLinesWithoutTimer() {
        XCTAssertEqual(HUDFormat.lines(HUDState(stage: .listening)), ["Lara · listening"])
        let long = String(repeating: "x", count: 100)
        let l = HUDFormat.lines(HUDState(stage: .idle, transcript: long), width: 20)
        XCTAssertEqual(l[1].count, 20); XCTAssertTrue(l[1].hasSuffix("…"))
    }

    func testApplyTimeline() {
        let t0 = Date(timeIntervalSince1970: 2000)
        var tl = CommandTimeline(command: "click OK", source: "voice")
        tl.speechEnd = t0
        var s = HUDState()
        s.apply(tl); XCTAssertEqual(s.stage, .transcribing); XCTAssertEqual(s.transcript, "click OK")
        tl.transcriptReady = t0.addingTimeInterval(0.2); s.apply(tl); XCTAssertEqual(s.stage, .thinking)
        tl.firstToken = t0.addingTimeInterval(0.7); s.apply(tl); XCTAssertEqual(s.stage, .acting)
        tl.actionSent = t0.addingTimeInterval(0.9); tl.actions = [Action.press(ref: 4).jsonString]
        s.apply(tl); XCTAssertEqual(s.stage, .checking); XCTAssertEqual(s.lastAction, "press ref=4")
        tl.changeSeen = t0.addingTimeInterval(1.1); tl.ok = true
        s.apply(tl); XCTAssertEqual(s.stage, .done)
        XCTAssertEqual(s.elapsed(now: t0.addingTimeInterval(99))!, 1.1, accuracy: 1e-4)
    }

    func testStageFinality() {
        XCTAssertTrue(HUDStage.done.isFinal); XCTAssertTrue(HUDStage.failed.isFinal)
        XCTAssertFalse(HUDStage.thinking.isFinal); XCTAssertEqual(HUDStage("custom").rawValue, "custom")
    }
}

final class OverlayAPITests: XCTestCase {
    /// willAct must not delay the press: the call only queues work.
    func testWillActReturnsImmediatelyOffMain() {
        let o = Overlay(); o.drawsOnScreen = false
        let start = Date()
        DispatchQueue.global().sync { for _ in 0..<100 { o.willAct(frame: CGRect(x: 10, y: 10, width: 40, height: 20)) } }
        XCTAssertLessThan(Date().timeIntervalSince(start), 0.05)
    }

    func testDegenerateFramesIgnored() {
        let o = Overlay(); o.drawsOnScreen = false
        o.highlight(frame: .zero); o.circle(frame: .null); o.circle(frame: .infinite)
        XCTAssertEqual(o.activeShapes, 0)
        let snap = ScreenSnapshot(appName: "X", windowTitle: "W", targets: [Target(ref: 1, role: "Button", label: "OK")])
        XCTAssertFalse(o.circle(ref: 1, in: snap))   // zero frame
        XCTAssertFalse(o.circle(ref: 9, in: snap))   // unknown ref
    }
}

/// Live: draws on the real screen (VECTOR_LIVE=1, takes app/tmp/screen.lock).
final class OverlayLiveTests: XCTestCase {
    static let tmp: URL = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("tmp")

    private func withScreenLock(_ body: () throws -> Void) throws {
        let lock = Self.tmp.appendingPathComponent("screen.lock")
        let deadline = Date().addingTimeInterval(1200)
        while (try? FileManager.default.createDirectory(at: lock, withIntermediateDirectories: false)) == nil {
            if Date() > deadline { throw XCTSkip("screen lock busy for 20 min") }
            Thread.sleep(forTimeInterval: 2)
        }
        try? "shell".write(to: lock.appendingPathComponent("owner"), atomically: true, encoding: .utf8)
        defer {
            try? FileManager.default.removeItem(at: lock.appendingPathComponent("owner"))
            try? FileManager.default.removeItem(at: lock)
        }
        try body()
    }

    /// Capture an AX-coordinate rect of the screen with screencapture (needs Screen Recording).
    private func capture(_ ax: CGRect, to name: String) throws -> NSBitmapImageRep {
        let url = Self.tmp.appendingPathComponent(name)
        try? FileManager.default.removeItem(at: url)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        p.arguments = ["-x", "-R\(Int(ax.minX)),\(Int(ax.minY)),\(Int(ax.width)),\(Int(ax.height))", url.path]
        try p.run(); p.waitUntilExit()
        let data = try XCTUnwrap(try? Data(contentsOf: url), "no screenshot at \(url.path)")
        return try XCTUnwrap(NSBitmapImageRep(data: data))
    }

    /// Fraction of pixels whose colour differs noticeably between two captures.
    private func changedFraction(_ a: NSBitmapImageRep, _ b: NSBitmapImageRep) -> Double {
        let w = min(a.pixelsWide, b.pixelsWide), h = min(a.pixelsHigh, b.pixelsHigh)
        var changed = 0, total = 0
        for y in stride(from: 0, to: h, by: 2) {
            for x in stride(from: 0, to: w, by: 2) {
                guard let ca = a.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                      let cb = b.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                let d = abs(ca.redComponent - cb.redComponent) + abs(ca.greenComponent - cb.greenComponent)
                    + abs(ca.blueComponent - cb.blueComponent)
                if d > 0.12 { changed += 1 }
                total += 1
            }
        }
        return total == 0 ? 0 : Double(changed) / Double(total)
    }

    private func spin(_ seconds: TimeInterval) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }

    @MainActor
    func testHighlightCircleAndHUDChangePixels() throws {
        guard ProcessInfo.processInfo.environment["VECTOR_LIVE"] == "1" else { throw XCTSkip("set VECTOR_LIVE=1") }
        guard OverlayHost.hasWindowServer else { throw XCTSkip("no window server") }
        try withScreenLock {
            let o = Overlay.shared
            // A spot in the middle of the primary display, in AX coordinates.
            let primary = try XCTUnwrap(NSScreen.screens.first).frame
            let target = CGRect(x: primary.midX - 60, y: primary.midY - 20, width: 120, height: 40)
            let region = target.insetBy(dx: -50, dy: -50)

            let before = try capture(region, to: "overlay_before.png")

            // Highlight held for 1 s (a long pulse so the capture lands inside it).
            o.highlight(frame: target, duration: 1.0)
            spin(0.45)
            let duringHighlight = try capture(region, to: "overlay_highlight.png")
            spin(0.8)
            XCTAssertTrue(o.isIdle, "highlight should be gone after its duration")

            // Circle held for 1 s.
            o.circle(frame: target, label: "OK button", hold: 1.0)
            spin(0.6)
            let duringCircle = try capture(region, to: "overlay_circle.png")
            spin(1.0)
            XCTAssertTrue(o.isIdle, "circle should be gone after its hold")
            let after = try capture(region, to: "overlay_after.png")

            // HUD in the top-right corner of the main display.
            let t0 = Date()
            o.hudBegin(speechEnd: t0, transcript: "click the OK button", stage: .thinking)
            o.hudSet(lastAction: .press(ref: 7))
            spin(0.5)
            let main = try XCTUnwrap(NSScreen.main ?? NSScreen.screens.first)
            let hudAX = OverlayGeometry.axRect(fromAppKit: CGRect(x: main.visibleFrame.maxX - 360, y: main.visibleFrame.maxY - 100,
                                                                  width: 360, height: 100), primaryHeight: primary.height)
            let hud = try capture(hudAX, to: "overlay_hud.png")
            o.hudHide()
            spin(0.3)
            let noHud = try capture(hudAX, to: "overlay_hud_hidden.png")

            let hl = changedFraction(before, duringHighlight)
            let ci = changedFraction(before, duringCircle)
            let rest = changedFraction(before, after)
            let hu = changedFraction(noHud, hud)
            let line = String(format: "- live overlay pixels changed: highlight %.1f%%, circle %.1f%%, after %.1f%%, HUD %.1f%% (%@)\n",
                              hl * 100, ci * 100, rest * 100, hu * 100, "\(Date())")
            print(line)
            try? appendNumbers(line)
            XCTAssertGreaterThan(hl, 0.05, "highlight did not change pixels")
            XCTAssertGreaterThan(ci, 0.01, "circle did not change pixels")
            XCTAssertGreaterThan(hu, 0.05, "HUD did not change pixels")
        }
    }

    private func appendNumbers(_ s: String) throws {
        let dir = Self.tmp.appendingPathComponent("numbers")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("shell.md")
        if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(Data(s.utf8)); h.closeFile() }
        else { try ("# shell agent numbers\n\n" + s).write(to: url, atomically: true, encoding: .utf8) }
    }
}
