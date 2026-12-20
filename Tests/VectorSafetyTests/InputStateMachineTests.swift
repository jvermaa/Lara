import XCTest
import VectorCore
@testable import VectorSafety

final class InputStateMachineTests: XCTestCase {
    func testDoubleEscWithinWindowStops() {
        var m = InputStateMachine()
        XCTAssertEqual(m.ingest(InputEvent(.escapeDown), at: 100.0), .paused)
        XCTAssertFalse(m.stopped)
        XCTAssertEqual(m.ingest(InputEvent(.escapeDown), at: 100.5), .stopped)
        XCTAssertTrue(m.stopped)
    }

    func testBoundaryExactly600msStops() {
        var m = InputStateMachine()
        m.ingest(InputEvent(.escapeDown), at: 10.0)
        XCTAssertEqual(m.ingest(InputEvent(.escapeDown), at: 10.6), .stopped)
    }

    func testSlowEscDoesNotStop() {
        var m = InputStateMachine()
        m.ingest(InputEvent(.escapeDown), at: 10.0)
        XCTAssertEqual(m.ingest(InputEvent(.escapeDown), at: 10.61), .paused)
        XCTAssertFalse(m.stopped)
        // The second slow Esc becomes the first of a new pair.
        XCTAssertEqual(m.ingest(InputEvent(.escapeDown), at: 11.0), .stopped)
    }

    func testEscOtherKeyEscDoesNotStop() {
        var m = InputStateMachine()
        m.ingest(InputEvent(.escapeDown), at: 1.0)
        m.ingest(InputEvent(.keyDown), at: 1.2)
        XCTAssertEqual(m.ingest(InputEvent(.escapeDown), at: 1.4), .paused)
        XCTAssertFalse(m.stopped)
    }

    func testMouseBetweenEscsDoesNotCancel() {
        var m = InputStateMachine()
        m.ingest(InputEvent(.escapeDown), at: 1.0)
        m.ingest(InputEvent(.mouse), at: 1.2)
        XCTAssertEqual(m.ingest(InputEvent(.escapeDown), at: 1.4), .stopped)
    }

    func testThreeEscsStopOnceThenNewPair() {
        var m = InputStateMachine()
        m.ingest(InputEvent(.escapeDown), at: 0)
        XCTAssertEqual(m.ingest(InputEvent(.escapeDown), at: 0.2), .stopped)
        XCTAssertEqual(m.ingest(InputEvent(.escapeDown), at: 0.3), .paused)   // third starts a new pair
        XCTAssertEqual(m.ingest(InputEvent(.escapeDown), at: 0.4), .stopped)
    }

    func testAnyHumanInputPauses() {
        for kind in [InputEvent.Kind.keyDown, .mouse, .escapeDown] {
            var m = InputStateMachine()
            XCTAssertFalse(m.isPaused(at: 5))
            m.ingest(InputEvent(kind), at: 5)
            XCTAssertTrue(m.isPaused(at: 5.1), "\(kind)")
        }
    }

    func testPauseEndsAfterQuietPeriod() {
        var m = InputStateMachine()
        m.ingest(InputEvent(.mouse), at: 5)
        XCTAssertTrue(m.isPaused(at: 6.9))
        XCTAssertFalse(m.isPaused(at: 7.0))
        // New input restarts the quiet period.
        m.ingest(InputEvent(.keyDown), at: 6.5)
        XCTAssertTrue(m.isPaused(at: 8.4))
        XCTAssertFalse(m.isPaused(at: 8.5))
    }

    func testResumeClearsPauseAndStop() {
        var m = InputStateMachine()
        m.ingest(InputEvent(.escapeDown), at: 1.0)
        m.ingest(InputEvent(.escapeDown), at: 1.1)
        XCTAssertTrue(m.stopped); XCTAssertTrue(m.isPaused(at: 1.2))
        m.resume()
        XCTAssertFalse(m.stopped); XCTAssertFalse(m.isPaused(at: 1.2))
        // Esc history is cleared too: one Esc after resume is not a pair.
        XCTAssertEqual(m.ingest(InputEvent(.escapeDown), at: 1.3), .paused)
        XCTAssertFalse(m.stopped)
    }

    func testMarkedSyntheticEventsAreIgnored() {
        var m = InputStateMachine()
        XCTAssertEqual(m.ingest(InputEvent(.escapeDown, isMarkedSynthetic: true), at: 1.0), .ignored)
        XCTAssertEqual(m.ingest(InputEvent(.escapeDown, isMarkedSynthetic: true), at: 1.1), .ignored)
        XCTAssertFalse(m.stopped); XCTAssertFalse(m.isPaused(at: 1.2))
        XCTAssertEqual(m.ingest(InputEvent(.mouse, isMarkedSynthetic: true), at: 1.2), .ignored)
        XCTAssertFalse(m.isPaused(at: 1.3))
    }

    func testIgnoreWindow() {
        var m = InputStateMachine()
        m.agentWillPostInput(at: 10.0)              // default 0.4 s
        XCTAssertEqual(m.ingest(InputEvent(.keyDown), at: 10.2), .ignored)
        XCTAssertFalse(m.isPaused(at: 10.3))
        XCTAssertEqual(m.ingest(InputEvent(.keyDown), at: 10.5), .paused)    // window over: human
        XCTAssertTrue(m.isPaused(at: 10.6))
    }

    func testIgnoreWindowExtendsAndNeverShrinks() {
        var m = InputStateMachine()
        m.agentWillPostInput(at: 10.0, window: 2.0)
        m.agentWillPostInput(at: 10.1)              // shorter: must not shrink the first
        XCTAssertEqual(m.ingest(InputEvent(.mouse), at: 11.9), .ignored)
        XCTAssertEqual(m.ingest(InputEvent(.mouse), at: 12.1), .paused)
    }

    func testEscInsideIgnoreWindowIsNotCounted() {
        var m = InputStateMachine()
        m.agentWillPostInput(at: 0)
        m.ingest(InputEvent(.escapeDown), at: 0.1)
        m.ingest(InputEvent(.escapeDown), at: 0.2)
        XCTAssertFalse(m.stopped)
    }

    func testClearPauseKeepsStop() {
        var m = InputStateMachine()
        m.ingest(InputEvent(.escapeDown), at: 1)
        m.ingest(InputEvent(.escapeDown), at: 1.1)
        m.clearPause()
        XCTAssertFalse(m.isPaused(at: 1.2)); XCTAssertTrue(m.stopped)
    }

    func testPauseRemaining() {
        var m = InputStateMachine()
        XCTAssertEqual(m.pauseRemaining(at: 0), 0)
        m.ingest(InputEvent(.mouse), at: 10)
        XCTAssertEqual(m.pauseRemaining(at: 10.5), 1.5, accuracy: 1e-9)
        XCTAssertEqual(m.pauseRemaining(at: 13), 0)
    }
}
