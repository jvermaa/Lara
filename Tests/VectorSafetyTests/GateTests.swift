import XCTest
import Foundation
import VectorCore
@testable import VectorSafety

/// Thread-safe fake clock.
final class FakeClock: @unchecked Sendable {
    private let l = NSLock(); private var t: TimeInterval = 1000
    var now: TimeInterval { l.lock(); defer { l.unlock() }; return t }
    func advance(_ d: TimeInterval) { l.lock(); t += d; l.unlock() }
}

final class GateTests: XCTestCase {
    func makeGate(_ clock: FakeClock = FakeClock(), confirmer: Confirmer? = nil,
                  env: [String: String] = [:]) -> DefaultSafetyGate {
        // These tests cover the soft layer only (internal init; the app and CLI cannot reach it).
        DefaultSafetyGate(softLayerOnlyWith: confirmer, environment: env,
                          guardLogURL: FileManager.default.temporaryDirectory.appendingPathComponent("vsafety-\(UUID().uuidString).jsonl"),
                          clock: { clock.now })
    }
    let sendScreen = ScreenSnapshot(appName: "A", windowTitle: "W", targets: [Target(ref: 1, role: "Button", label: "Send")])

    // MARK: check + state

    func testCheckDelegatesToPolicy() {
        let g = makeGate()
        if case .confirm = g.check(.press(ref: 1), screen: sendScreen) {} else { XCTFail() }
        XCTAssertEqual(g.check(.openApp(name: "Notes"), screen: nil), .allow)
    }

    func testPausedBlocksActionsButNotSpeech() {
        let c = FakeClock(); let g = makeGate(c)
        g.handleInput(InputEvent(.mouse), at: c.now)
        XCTAssertTrue(g.isPaused)
        if case .block = g.check(.openApp(name: "Notes"), screen: nil) {} else { XCTFail() }
        XCTAssertEqual(g.check(.say(text: "hi"), screen: nil), .allow)
        c.advance(2.1)
        XCTAssertFalse(g.isPaused)
        XCTAssertEqual(g.check(.openApp(name: "Notes"), screen: nil), .allow)
    }

    func testStopFiresCallbackOnceAndBlocksUntilResume() {
        let c = FakeClock(); let g = makeGate(c)
        var stops = 0
        // Install the callback without a live tap: monitoring status may be unavailable, the callback is still stored.
        g.startMonitoring { stops += 1 }
        g.handleInput(InputEvent(.escapeDown), at: c.now)
        c.advance(0.3)
        g.handleInput(InputEvent(.escapeDown), at: c.now)
        XCTAssertEqual(stops, 1)
        XCTAssertTrue(g.isStopped)
        if case .block = g.check(.openApp(name: "Notes"), screen: nil) {} else { XCTFail() }
        XCTAssertEqual(g.check(.say(text: "stopped"), screen: nil), .allow)
        g.resume()
        XCTAssertFalse(g.isStopped); XCTAssertFalse(g.isPaused)
        XCTAssertEqual(g.check(.openApp(name: "Notes"), screen: nil), .allow)
        g.stopMonitoring()
    }

    func testAgentWillPostInputIgnoresUnmarkedEvents() {
        let c = FakeClock(); let g = makeGate(c)
        g.agentWillPostInput()
        c.advance(0.1)
        XCTAssertEqual(g.handleInput(InputEvent(.keyDown), at: c.now), .ignored)
        XCTAssertFalse(g.isPaused)
        c.advance(0.5)
        XCTAssertEqual(g.handleInput(InputEvent(.keyDown), at: c.now), .paused)
        XCTAssertTrue(g.isPaused)
    }

    func testWaitUntilRunnable() async {
        let c = FakeClock(); let g = makeGate(c)
        let ok0 = await g.waitUntilRunnable(timeout: 1)
        XCTAssertTrue(ok0)
        g.handleInput(InputEvent(.mouse), at: c.now)
        Task { try? await Task.sleep(nanoseconds: 100_000_000); c.advance(3) }
        let ok = await g.waitUntilRunnable(timeout: 10)
        XCTAssertTrue(ok)
        g.handleInput(InputEvent(.escapeDown), at: c.now); g.handleInput(InputEvent(.escapeDown), at: c.now + 0.1)
        let stopped = await g.waitUntilRunnable(timeout: 1)
        XCTAssertFalse(stopped)
    }

    // MARK: confirm

    func testPluggedConfirmerAnswers() async {
        let g = makeGate(confirmer: { p in p.contains("yes") })
        let a = await g.confirm("say yes"); let b = await g.confirm("nope")
        XCTAssertTrue(a); XCTAssertFalse(b)
    }

    func testEnvironmentOverridesConfirmer() async {
        let deny = makeGate(confirmer: Confirmers.alwaysAllow, env: ["VECTOR_CONFIRM": "deny"])
        let allow = makeGate(confirmer: Confirmers.alwaysDeny, env: ["VECTOR_CONFIRM": "ALLOW"])
        let d = await deny.confirm("x"); let a = await allow.confirm("x")
        XCTAssertFalse(d); XCTAssertTrue(a)
    }

    func testSetConfirmerLater() async {
        let g = makeGate(env: [:])
        g.setConfirmer(Confirmers.alwaysAllow)
        let r = await g.confirm("x")
        XCTAssertTrue(r)
    }

    func testConfirmDeniedWhenStopped() async {
        let c = FakeClock(); let g = makeGate(c, confirmer: Confirmers.alwaysAllow)
        g.handleInput(InputEvent(.escapeDown), at: c.now); g.handleInput(InputEvent(.escapeDown), at: c.now + 0.1)
        let r = await g.confirm("x")
        XCTAssertFalse(r)
    }

    func testAnsweringClearsPause() async {
        let c = FakeClock()
        let g = makeGate(c, confirmer: { _ in
            c.advance(0.1)
            return true
        })
        g.handleInput(InputEvent(.mouse), at: c.now)     // the click on the dialog
        XCTAssertTrue(g.isPaused)
        let r = await g.confirm("x")
        XCTAssertTrue(r)
        XCTAssertFalse(g.isPaused)
    }

    // MARK: CLI confirmer

    func testIsYes() {
        for y in ["y", "Y", "yes", " YES \n", "yeah", "ok"] { XCTAssertTrue(Confirmers.isYes(y), y) }
        for n in ["", "n", "no", "maybe", "yes please", nil] { XCTAssertFalse(Confirmers.isYes(n), n ?? "nil") }
    }

    func testEnvParsing() async {
        XCTAssertNil(Confirmers.fromEnvironment([:]))
        XCTAssertNil(Confirmers.fromEnvironment(["VECTOR_CONFIRM": "banana"]))
        let a = await Confirmers.fromEnvironment(["VECTOR_CONFIRM": "allow"])!("x")
        let d = await Confirmers.fromEnvironment(["VECTOR_CONFIRM": "deny"])!("x")
        XCTAssertTrue(a); XCTAssertFalse(d)
    }

    private func pipeFDs() -> (read: Int32, write: Int32) {
        var fds: [Int32] = [0, 0]
        XCTAssertEqual(pipe(&fds), 0)
        return (fds[0], fds[1])
    }

    func testCLIConfirmerReadsYes() async {
        let (r, w) = pipeFDs(); defer { close(r) }
        _ = "yes\n".withCString { write(w, $0, 4) }; close(w)
        let ok = await Confirmers.cli(timeout: 2, inputFD: r, output: FileHandle.nullDevice)("Send?")
        XCTAssertTrue(ok)
    }

    func testCLIConfirmerNoAndEOFDeny() async {
        do {
            let (r, w) = pipeFDs(); defer { close(r) }
            _ = "n\n".withCString { write(w, $0, 2) }; close(w)
            let ok = await Confirmers.cli(timeout: 2, inputFD: r, output: FileHandle.nullDevice)("?")
            XCTAssertFalse(ok)
        }
        do {
            let (r, w) = pipeFDs(); defer { close(r) }
            close(w)   // EOF
            let ok = await Confirmers.cli(timeout: 2, inputFD: r, output: FileHandle.nullDevice)("?")
            XCTAssertFalse(ok)
        }
    }

    func testCLIConfirmerTimeoutDenies() async {
        let (r, w) = pipeFDs(); defer { close(r); close(w) }
        let t0 = Date()
        let ok = await Confirmers.cli(timeout: 0.3, inputFD: r, output: FileHandle.nullDevice)("?")
        XCTAssertFalse(ok)
        let dt = Date().timeIntervalSince(t0)
        XCTAssertGreaterThanOrEqual(dt, 0.29); XCTAssertLessThan(dt, 2)
    }
}
