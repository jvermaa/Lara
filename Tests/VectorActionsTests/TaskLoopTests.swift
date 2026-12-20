import XCTest
import CoreGraphics
import VectorCore
@testable import VectorActions

final class TaskLoopTests: XCTestCase {
    var session: MockSession!
    var watcher: MockWatcher!
    var exec: MockExecutor!
    var gate: MockGate!
    let start = Fixtures.screen()

    func loop(_ replies: [Action], options: TaskLoop.Options = TaskLoop.Options(changeTimeout: 0.01)) -> TaskLoop {
        session = MockSession(replies)
        watcher = MockWatcher(start)
        exec = MockExecutor()
        gate = MockGate()
        // Default reaction: each screen action adds one control, so a change is always seen.
        exec.handler = { [unowned self] a in
            let s = self.watcher.current!
            self.watcher.react(to: Fixtures.with(s, adding: [Target(ref: 100 + s.targets.count, role: "StaticText",
                                                                    label: "after \(a.name)")]))
            return ActionResult(action: a, ok: true, message: "did \(a.name)")
        }
        return TaskLoop(session: session, watcher: watcher, executor: exec, gate: gate, options: options)
    }

    func testSingleStep() async {
        let l = loop([.press(ref: 1), .done(summary: "Saved")])
        var tl = CommandTimeline(command: "press save")
        tl.speechEnd = Date()
        let out = await l.run(command: "press save", timeline: tl)
        XCTAssertTrue(out.completed)
        XCTAssertEqual(out.steps, 2)
        XCTAssertEqual(out.results.map(\.action), [.press(ref: 1), .done(summary: "Saved")])
        XCTAssertEqual(out.spoken, "Saved")
        XCTAssertEqual(exec.executed.filter { !$0.isTerminal }, [.press(ref: 1)])
        XCTAssertEqual(l.lastStopReason, .finished)
        // Turn order: full screen, command, model reply, result, delta, model reply.
        XCTAssertEqual(session.turns.map(\.kind), [.screen, .command, .action, .result, .delta, .action])
        XCTAssertTrue(session.texts(.delta)[0].contains("+ [104] StaticText \"after press\""))
        XCTAssertEqual(session.texts(.command), ["Command: \"press save\""])
        XCTAssertTrue(session.prefills[2], "result is prefilled while waiting for the screen")
        // Timeline stamps.
        let t = out.timeline
        XCTAssertNotNil(t.firstToken); XCTAssertNotNil(t.actionSent); XCTAssertNotNil(t.changeSeen)
        XCTAssertLessThanOrEqual(t.actionSent!, t.changeSeen!)
        XCTAssertEqual(t.actions.count, 2)
        XCTAssertEqual(t.modelTimings.count, 2)
        XCTAssertEqual(t.ok, true)
        XCTAssertEqual(t.app, "TextEdit")
    }

    func testSayOnly() async {
        let l = loop([.say(text: "It is sunny")])
        let out = await l.run(command: "what's the weather")
        XCTAssertTrue(out.completed)
        XCTAssertEqual(out.steps, 1)
        XCTAssertEqual(out.spoken, "It is sunny")
        XCTAssertEqual(exec.executed, [.say(text: "It is sunny")])
        XCTAssertEqual(gate.checks, 0, "terminal actions post nothing and skip the gate")
    }

    func testMultiStep() async {
        let l = loop([.openApp(name: "TextEdit"), .keyCombo(keys: "cmd+n"), .typeText(text: "hello"), .done(summary: "")])
        let out = await l.run(command: "write hello in a new document")
        XCTAssertTrue(out.completed)
        XCTAssertEqual(exec.executed.filter { !$0.isTerminal }, [.openApp(name: "TextEdit"), .keyCombo(keys: "cmd+n"),
                                                                 .typeText(text: "hello")])
        XCTAssertEqual(session.texts(.result).count, 3)
        XCTAssertEqual(session.texts(.delta).count, 3)
        XCTAssertEqual(session.texts(.screen).count, 1, "the full screen goes in once")
        XCTAssertEqual(out.timeline.actions.count, 4)
    }

    func testRetryLimitSameFailingAction() async {
        let l = loop(Array(repeating: .press(ref: 9), count: 5))
        exec.handler = { ActionResult(action: $0, ok: false, message: "ref 9 is not on screen") }
        let out = await l.run(command: "press the thing")
        XCTAssertFalse(out.completed)
        XCTAssertEqual(exec.executed.count, 2)
        XCTAssertEqual(l.lastStopReason, .repeatedFailure)
        XCTAssertNotNil(out.spoken)
    }

    func testRetryLimitNoChange() async {
        let l = loop(Array(repeating: .keyCombo(keys: "cmd+c"), count: 5))
        exec.handler = { ActionResult(action: $0, ok: true, message: "pressed") }   // screen never reacts
        let out = await l.run(command: "copy")
        XCTAssertEqual(exec.executed.count, 2)
        XCTAssertEqual(l.lastStopReason, .repeatedFailure)
        XCTAssertTrue(session.texts(.delta).allSatisfy { $0.contains("no visible change") })
        XCTAssertNil(out.timeline.changeSeen)
    }

    func testDifferentFailuresKeepGoing() async {
        let l = loop([.press(ref: 8), .press(ref: 9), .done(summary: "")])
        exec.handler = { ActionResult(action: $0, ok: false, message: "nope") }
        let out = await l.run(command: "x")
        XCTAssertTrue(out.completed)
        XCTAssertEqual(exec.executed.filter { !$0.isTerminal }.count, 2)
    }

    func testStepLimit() async {
        let replies = (1...20).map { Action.typeText(text: "\($0)") }
        let l = loop(replies, options: TaskLoop.Options(maxSteps: 3, changeTimeout: 0.01))
        let out = await l.run(command: "type forever")
        XCTAssertEqual(out.steps, 3)
        XCTAssertFalse(out.completed)
        XCTAssertEqual(l.lastStopReason, .stepLimit)
    }

    func testNoMatch() async {
        let l = loop([.noMatch(reason: "there is no Save button")])
        let out = await l.run(command: "press save")
        XCTAssertFalse(out.completed)
        XCTAssertEqual(l.lastStopReason, .noMatch)
        XCTAssertEqual(out.spoken, "I couldn't do that: there is no Save button")
        XCTAssertEqual(out.results.count, 1)
    }

    func testStoppedBeforeStart() async {
        let l = loop([.press(ref: 1)])
        gate.isStopped = true
        let out = await l.run(command: "press save")
        XCTAssertEqual(out.steps, 0)
        XCTAssertEqual(session.completions, 0)
        XCTAssertEqual(l.lastStopReason, .stoppedByUser)
    }

    func testStopDuringRun() async {
        let l = loop([.press(ref: 1), .press(ref: 2), .done(summary: "")])
        let base = exec.handler
        exec.handler = { [unowned self] a in self.gate.isStopped = true; return base(a) }
        let out = await l.run(command: "two presses")
        XCTAssertEqual(exec.executed, [.press(ref: 1)])
        XCTAssertEqual(l.lastStopReason, .stoppedByUser)
        XCTAssertFalse(out.completed)
    }

    func testStopDuringGenerationPreventsAction() async {
        let l = loop([.press(ref: 1)])
        session.replies = [.success(.press(ref: 1))]
        // Stop arrives while the model is generating: simulate via the gate flag flipping on first check.
        gate.verdict = { [unowned self] _, _ in self.gate.isStopped = true; return .allow }
        let out = await l.run(command: "press")
        XCTAssertEqual(exec.executed, [])
        XCTAssertEqual(l.lastStopReason, .stoppedByUser)
        XCTAssertEqual(out.results.count, 0)
    }

    func testWaitsWhilePaused() async {
        let l = loop([.press(ref: 1), .done(summary: "")])
        l.options.pausePoll = 0.02
        gate.isPaused = true
        let g = gate!
        Task { try? await Task.sleep(nanoseconds: 250_000_000); g.isPaused = false }
        let t0 = Date()
        let out = await l.run(command: "press")
        XCTAssertTrue(out.completed)
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(t0), 0.2)
    }

    func testPausedTooLong() async {
        let l = loop([.press(ref: 1)])
        l.options.pausePoll = 0.01; l.options.maxPauseWait = 0.05
        gate.isPaused = true
        _ = await l.run(command: "press")
        XCTAssertEqual(l.lastStopReason, .pausedTooLong)
        XCTAssertEqual(exec.executed, [])
    }

    func testConfirmDenied() async {
        let l = loop([.mailSend, .done(summary: "sent")])
        gate.verdict = { a, _ in a.alwaysNeedsConfirmation ? .confirm(prompt: "Send this email?") : .allow }
        gate.answer = false
        let out = await l.run(command: "send it")
        XCTAssertEqual(exec.executed, [])
        XCTAssertEqual(gate.prompts, ["Send this email?"])
        XCTAssertEqual(l.lastStopReason, .declined)
        XCTAssertFalse(out.completed)
        XCTAssertTrue(out.results[0].needsConfirmation)
        XCTAssertEqual(session.completions, 1, "a denied confirm is terminal: the model is not asked again")
    }

    func testConfirmAcceptedRunsApproved() async {
        let l = loop([.press(ref: 4), .done(summary: "")])
        gate.verdict = { a, _ in a == .press(ref: 4) ? .confirm(prompt: "Press Send?") : .allow }
        gate.answer = true
        let out = await l.run(command: "press send")
        XCTAssertTrue(out.completed)
        XCTAssertEqual(exec.executed.first, .press(ref: 4))
        XCTAssertEqual(exec.approvals.first!, .press(ref: 4))
    }

    func testExecutorConfirmRequestDeniedIsTerminal() async {
        let l = loop([.press(ref: 4), .press(ref: 4)])
        exec.handler = { ActionResult(action: $0, ok: false, message: "needs confirmation: Send?", needsConfirmation: true) }
        gate.answer = false
        _ = await l.run(command: "press send")
        XCTAssertEqual(exec.executed.count, 1)
        XCTAssertEqual(l.lastStopReason, .declined)
    }

    func testSecureFieldBlockIsTerminal() async {
        let l = loop([.setValue(ref: 3, value: "hunter2"), .setValue(ref: 3, value: "hunter2")])
        gate.verdict = { a, s in
            if case .setValue(let r, _) = a, s?.target(ref: r)?.isSecure == true { return .block(reason: "secure text field") }
            return .allow
        }
        let out = await l.run(command: "type my password")
        XCTAssertEqual(exec.executed, [])
        XCTAssertEqual(l.lastStopReason, .blocked)
        XCTAssertFalse(out.results[0].ok)
        XCTAssertEqual(session.completions, 1, "no retry after a block")
        XCTAssertTrue(out.spoken!.contains("secure text field"))
    }

    func testExecutorBlockIsTerminal() async {
        // The real executor refuses (secure field) even though the loop's gate allowed it.
        let l = loop([.setValue(ref: 3, value: "x"), .setValue(ref: 3, value: "x")])
        let ui = UIActionExecutor(gate: gate, input: MockInput(), ax: MockAX(), launcher: MockLauncher())
        let t = TaskLoop(session: session, watcher: watcher, executor: ui, gate: gate,
                         options: TaskLoop.Options(changeTimeout: 0.01))
        _ = l  // only used to build the mocks
        let out = await t.run(command: "x")
        XCTAssertEqual(t.lastStopReason, .blocked)
        XCTAssertTrue(out.results[0].isBlocked)
        XCTAssertEqual(session.completions, 1)
    }

    func testEndToEndWithRealExecutorAndMockInput() async {
        _ = loop([.press(ref: 1), .typeText(text: "hi"), .done(summary: "ok")])
        let input = MockInput(), ax = MockAX()
        ax.pressOK = false
        // Typed text shows in the focused field, so the executor sees it arrive (unseen typing ends the command).
        ax.focusedText = ""
        input.onType = { ax.focusedText = (ax.focusedText ?? "") + $0 }
        let ui = UIActionExecutor(gate: gate, input: input, ax: ax, launcher: MockLauncher())
        let w = watcher!
        let t = TaskLoop(session: session, watcher: w, executor: ui, gate: gate, options: TaskLoop.Options(changeTimeout: 0.01))
        let out = await t.run(command: "click save and type hi")
        XCTAssertTrue(out.completed)
        XCTAssertEqual(input.events, [.click(CGPoint(x: 120, y: 110)), .type("hi")])
        XCTAssertGreaterThanOrEqual(gate.postInputs, 2)
    }

    func testPendingDeltaBetweenCommands() async {
        let l = loop([.done(summary: ""), .done(summary: ""), .done(summary: "")])
        _ = await l.run(command: "one")
        // The user changed something between commands.
        watcher.current = Fixtures.with(watcher.current!, adding: [Target(ref: 50, role: "Button", label: "Fresh")])
        _ = await l.run(command: "two")
        XCTAssertEqual(session.turns.map(\.kind), [.screen, .command, .action, .delta, .command, .action])
        XCTAssertTrue(session.texts(.delta)[0].contains("+ [50] Button \"Fresh\""))
        // A different window: full screen again.
        watcher.current = Fixtures.screen(app: "Safari", window: "Apple")
        _ = await l.run(command: "three")
        XCTAssertEqual(session.texts(.screen).count, 2)
    }

    func testSyncPendingScreenPrefills() async {
        let l = loop([.done(summary: "")])
        await l.syncPendingScreen()
        XCTAssertEqual(session.turns.map(\.kind), [.screen])
        XCTAssertEqual(session.prefills, [true])
        _ = await l.run(command: "x")
        XCTAssertEqual(session.texts(.screen).count, 1, "not sent twice")
    }

    func testResetResendsScreen() async {
        let l = loop([.done(summary: ""), .done(summary: "")])
        _ = await l.run(command: "one")
        session.needsReset = true
        _ = await l.run(command: "two")
        XCTAssertEqual(session.resets, 1)
        XCTAssertEqual(session.turns.map(\.kind), [.screen, .command, .action])
    }

    func testModelErrorStops() async {
        _ = loop([])
        session.replies = [.failure(VectorError.serverFailed("down"))]
        let t = TaskLoop(session: session, watcher: watcher, executor: exec, gate: gate)
        let out = await t.run(command: "x")
        XCTAssertEqual(t.lastStopReason, .modelError)
        XCTAssertFalse(out.completed)
    }

    func testBadReplyThenGood() async {
        _ = loop([])
        session.replies = [.failure(VectorError.badAction("missing ref")), .success(.done(summary: "ok"))]
        let t = TaskLoop(session: session, watcher: watcher, executor: exec, gate: gate)
        let out = await t.run(command: "x")
        XCTAssertTrue(out.completed)
        XCTAssertEqual(session.texts(.note), ["Invalid action: missing ref"])
    }

    func testGateSeesFreshestScreen() async {
        let l = loop([.press(ref: 1), .press(ref: 104), .done(summary: "")])
        var seen: [Int] = []
        gate.verdict = { _, s in seen.append(s?.targets.count ?? -1); return .allow }
        _ = await l.run(command: "x")
        XCTAssertEqual(seen, [4, 5], "second check sees the control the first press revealed")
    }

    func testTimelineLogged() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("vector-actions-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: url) }
        let l = loop([.done(summary: "")])
        l.logger = TimelineLogger(url: url)
        _ = await l.run(command: "log me")
        let text = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(text.contains("log me"))
    }
}
