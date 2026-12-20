import XCTest
import CoreGraphics
import VectorCore
@testable import VectorSafety

/// Live: drives the real event stream. Enabled with VECTOR_LIVE=1; takes the shared screen lock.
final class LiveTests: XCTestCase {
    static var appDir: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    private func takeScreenLock() throws -> () -> Void {
        let lock = Self.appDir.appendingPathComponent("tmp/screen.lock")
        let fm = FileManager.default
        let deadline = Date().addingTimeInterval(180)
        while true {
            do {
                try fm.createDirectory(at: lock, withIntermediateDirectories: false)
                break
            } catch {
                if Date() > deadline { throw XCTSkip("screen lock busy") }
                Thread.sleep(forTimeInterval: 5)
            }
        }
        try? "safety".write(to: lock.appendingPathComponent("owner"), atomically: true, encoding: .utf8)
        return {
            try? fm.removeItem(at: lock.appendingPathComponent("owner"))
            try? fm.removeItem(at: lock)
        }
    }

    private func post(key: CGKeyCode, marked: Bool) {
        let src = CGEventSource(stateID: .hidSystemState)
        for down in [true, false] {
            guard let e = CGEvent(keyboardEventSource: src, virtualKey: key, keyDown: down) else { continue }
            if marked { SyntheticInput.mark(e) }
            e.post(tap: .cghidEventTap)
            Thread.sleep(forTimeInterval: 0.02)
        }
    }

    private func waitFor(_ timeout: TimeInterval, _ cond: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end { if cond() { return true }; Thread.sleep(forTimeInterval: 0.02) }
        return cond()
    }

    func testLiveEscEscStopsAndMarkedKeyDoesNotPause() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["VECTOR_LIVE"] == "1", "set VECTOR_LIVE=1")
        let release = try takeScreenLock()
        defer { release() }

        let gate = DefaultSafetyGate()
        let stopped = expectation(description: "stop")
        gate.startMonitoring { stopped.fulfill() }
        defer { gate.stopMonitoring() }
        if case .unavailable(let why) = gate.monitorStatus {
            throw XCTSkip("BLOCKED: event tap unavailable: \(why)")
        }
        XCTAssertEqual(gate.monitorStatus, .running)

        // 1. A marked synthetic key (F13, harmless) must not pause.
        post(key: 105, marked: true)
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertFalse(gate.isPaused, "marked synthetic key paused the agent")

        // 2. The same key inside agentWillPostInput's window, unmarked, must not pause either.
        gate.agentWillPostInput()
        post(key: 105, marked: false)
        Thread.sleep(forTimeInterval: 0.2)
        XCTAssertFalse(gate.isPaused, "key inside ignore window paused the agent")
        Thread.sleep(forTimeInterval: 0.4)

        // 3. An unmarked key outside any window counts as the human: pauses.
        post(key: 105, marked: false)
        XCTAssertTrue(waitFor(1) { gate.isPaused }, "unmarked key did not pause")
        gate.resume()
        XCTAssertFalse(gate.isPaused)

        // 4. Marked Esc-Esc is ignored.
        post(key: 53, marked: true); post(key: 53, marked: true)
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertFalse(gate.isStopped)

        // 5. Unmarked Esc, Esc within 600 ms stops.
        post(key: 53, marked: false)
        Thread.sleep(forTimeInterval: 0.15)
        post(key: 53, marked: false)
        wait(for: [stopped], timeout: 2)
        XCTAssertTrue(gate.isStopped)
        gate.resume()
    }
}
