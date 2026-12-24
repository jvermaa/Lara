import XCTest
import VectorCore
@testable import VectorKit

/// The act, check, continue loop of `Assistant`, against scripted modules.
final class CommandLoopTests: XCTestCase {
    final class Executor: ActionExecutor, @unchecked Sendable {
        private(set) var executed: [Action] = []
        private(set) var approvals: [Action?] = []
        var handler: (Action) -> ActionResult = { ActionResult(action: $0, ok: true, message: "did \($0.name)") }
        func canExecute(_ action: Action) -> Bool { true }
        func execute(_ action: Action, screen: ScreenSnapshot?) async -> ActionResult {
            executed.append(action); approvals.append(ActionApproval.approved)
            return handler(action)
        }
    }

    final class Gate: SafetyGate, @unchecked Sendable {
        var isStopped = false
        var isPaused = false
        var verdict: (Action, ScreenSnapshot?) -> SafetyVerdict = { _, _ in .allow }
        var answer = true
        private(set) var checks = 0
        func check(_ action: Action, screen: ScreenSnapshot?) -> SafetyVerdict { checks += 1; return verdict(action, screen) }
        func confirm(_ prompt: String) async -> Bool { answer }
        func startMonitoring(onStop: @escaping () -> Void) {}
        func stopMonitoring() {}
        func agentWillPostInput() {}
        func resume() { isStopped = false }
    }

    /// Fails every model call with the same error.
    final class BrokenSession: ModelSession, @unchecked Sendable {
        let prefix = "p", tokensUsed = 0, contextLimit = 16384, needsReset = false
        let error: Error
        private(set) var completions = 0
        init(_ error: Error) { self.error = error }
        func warmUp() async throws -> StageTimings { StageTimings() }
        func appendTurn(_ turn: Turn, prefill: Bool) async throws {}
        func complete(grammar: String?, maxTokens: Int) async throws -> Completion { completions += 1; throw error }
        func reset() async throws {}
    }

    let ex = Executor(), gate = Gate(), watcher = MockWatcher(.mockDemo)
    let logs = FileManager.default.temporaryDirectory.appendingPathComponent("vk-loop-\(UUID().uuidString)")
    override func setUpWithError() throws { try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true) }
    override func tearDown() { try? FileManager.default.removeItem(at: logs) }

    private func assistant(_ session: ModelSession) async throws -> Assistant {
        var config = VectorConfig.fromEnvironment()
        config.logsDirectory = logs
        let a = Assistant(config: config, parts: AssistantParts(
            session: session, watcher: watcher, executor: ex, safety: gate,
            logger: TimelineLogger(url: logs.appendingPathComponent("commands.jsonl"))))
        a.changeTimeout = 0.02
        a.settleAfterAction = 0.02
        try await a.start()
        return a
    }

    private func completions(_ s: MockSession) -> Int { s.turns.filter { $0.role == .assistant }.count }

    func testSayAnswersWithoutTheGateOrTheExecutor() async throws {
        let a = try await assistant(MockSession(script: [.say(text: "It is sunny")]))
        let o = await a.run(command: "what's the weather")
        XCTAssertTrue(o.completed)
        XCTAssertEqual(o.spoken, "It is sunny")
        XCTAssertTrue(ex.executed.isEmpty)
        XCTAssertEqual(gate.checks, 0)
    }

    func testNoMatchSaysTheReasonAndDoesNothing() async throws {
        let a = try await assistant(MockSession(script: [.noMatch(reason: "there is no Save button")]))
        let o = await a.run(command: "press save")
        XCTAssertFalse(o.completed)
        XCTAssertEqual(o.spoken, "there is no Save button")
        XCTAssertTrue(ex.executed.isEmpty)
    }

    func testResultAndScreenChangeReachTheModel() async throws {
        let s = MockSession(script: [.press(ref: 1), .done(summary: "")])
        ex.handler = { [watcher] a in
            var next = ScreenSnapshot.mockDemo
            next.targets.append(Target(ref: 100, role: "StaticText", label: "Saved"))
            // After the executor returns, once the loop is waiting for the screen.
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.01) { watcher.simulate(next) }
            return ActionResult(action: a, ok: true, message: "did press")
        }
        let a = try await assistant(s)
        a.changeTimeout = 1
        let o = await a.run(command: "press search")
        XCTAssertEqual(s.turns.map(\.kind), [.screen, .command, .action, .result, .delta, .action])
        XCTAssertEqual(s.turns[3].text, "ok: did press")
        XCTAssertTrue(s.turns[4].text.contains("Saved"))
        XCTAssertNotNil(o.timeline.changeSeen)
    }

    func testGateSeesTheScreenTheLastActionLeft() async throws {
        var seen: [Int] = []
        gate.verdict = { _, s in seen.append(s?.targets.count ?? -1); return .allow }
        ex.handler = { [watcher] a in
            var next = ScreenSnapshot.mockDemo
            next.targets.append(Target(ref: 100, role: "Button", label: "New one"))
            watcher.simulate(next)
            return ActionResult(action: a, ok: true, message: "did press")
        }
        let a = try await assistant(MockSession(script: [.press(ref: 1), .press(ref: 100), .done(summary: "")]))
        _ = await a.run(command: "x")
        XCTAssertEqual(seen, [6, 7])
    }

    func testRepeatOfAnActionThatChangedNothingIsNotRunAgain() async throws {
        let copy = Action.keyCombo(keys: "cmd+c")
        let a = try await assistant(MockSession(script: [copy, copy, copy]))
        let o = await a.run(command: "copy")
        XCTAssertEqual(ex.executed, [copy])
        XCTAssertTrue(o.timeline.note?.contains("repeat of the previous action") ?? false)
    }

    func testGivesUpAfterTooManyFailures() async throws {
        ex.handler = { ActionResult(action: $0, ok: false, message: "ref 9 is not on screen") }
        let a = try await assistant(MockSession(script: Array(repeating: .press(ref: 9), count: 6)))
        let o = await a.run(command: "press the thing")
        XCTAssertEqual(ex.executed.count, VectorConfig.fromEnvironment().maxRetries + 1)
        XCTAssertFalse(o.completed)
        XCTAssertTrue(o.spoken?.hasPrefix("I stopped after") ?? false)
    }

    func testFailuresWithinTheLimitKeepGoing() async throws {
        ex.handler = { ActionResult(action: $0, ok: false, message: "nope") }
        let s = MockSession(script: [.press(ref: 1), .press(ref: 2), .done(summary: "")])
        let a = try await assistant(s)
        let o = await a.run(command: "x")
        XCTAssertEqual(ex.executed.count, 2)
        XCTAssertEqual(completions(s), 3)
        XCTAssertFalse(o.completed, "nothing worked, so done is not reported as completed")
    }

    func testStoppedBeforeStartAsksTheModelNothing() async throws {
        let s = MockSession(script: [.press(ref: 1)])
        let a = try await assistant(s)
        a.stop()
        let o = await a.run(command: "press save")
        XCTAssertEqual(o.steps, 0)
        XCTAssertEqual(completions(s), 0)
    }

    func testStopWhileActingEndsTheCommand() async throws {
        let a = try await assistant(MockSession(script: [.press(ref: 1), .press(ref: 2), .done(summary: "")]))
        ex.handler = { [unowned a] action in a.stop(); return ActionResult(action: action, ok: true, message: "did press") }
        let o = await a.run(command: "two presses")
        XCTAssertEqual(ex.executed, [.press(ref: 1)])
        XCTAssertFalse(o.completed)
    }

    func testStopWhileTheModelAnswersPreventsTheAction() async throws {
        var running: Assistant?
        let a = try await assistant(MockSession { _ in running?.stop(); return .press(ref: 1) })
        running = a
        let o = await a.run(command: "press")
        XCTAssertTrue(ex.executed.isEmpty)
        XCTAssertTrue(o.results.isEmpty)
    }

    func testWaitsWhileTheOwnerIsBusy() async throws {
        let a = try await assistant(MockSession(script: [.press(ref: 1), .done(summary: "")]))
        gate.isPaused = true
        let g = gate
        Task { try? await Task.sleep(nanoseconds: 250_000_000); g.isPaused = false }
        let t0 = Date()
        let o = await a.run(command: "press")
        XCTAssertTrue(o.completed)
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(t0), 0.2)
    }

    func testOwnerBusyTooLongEndsTheCommand() async throws {   // takes the loop's full 5 s hold
        let s = MockSession(script: [.press(ref: 1)])
        let a = try await assistant(s)
        gate.isPaused = true
        let o = await a.run(command: "press")
        XCTAssertTrue(ex.executed.isEmpty)
        XCTAssertEqual(completions(s), 0)
        XCTAssertTrue(o.timeline.note?.contains("paused") ?? false)
    }

    func testBlockAndDeniedConfirmAreNotRetried() async throws {
        for verdict in [SafetyVerdict.block(reason: "secure text field"), .confirm(prompt: "Press it?")] {
            gate.verdict = { _, _ in verdict }
            gate.answer = false
            let s = MockSession(script: [.press(ref: 1), .press(ref: 1)])
            let a = try await assistant(s)
            let o = await a.run(command: "press it")
            XCTAssertEqual(completions(s), 1)
            XCTAssertFalse(o.completed)
            XCTAssertTrue(ex.executed.isEmpty)
        }
    }

    func testAcceptedConfirmRunsTheActionApproved() async throws {
        gate.verdict = { _, _ in .confirm(prompt: "Press Send?") }
        let a = try await assistant(MockSession(script: [.press(ref: 5), .done(summary: "")]))
        let o = await a.run(command: "press send")
        XCTAssertTrue(o.completed)
        XCTAssertEqual(ex.executed, [.press(ref: 5)])
        XCTAssertEqual(ex.approvals, [.press(ref: 5)])
    }

    func testExecutorIsGivenTheSpokenCommand() async throws {
        let a = try await assistant(MockSession(script: [.press(ref: 1), .done(summary: "")]))
        var seen: [String] = []
        a.executeWithCommand = { command, body in seen.append(command); return await body() }
        _ = await a.run(command: "open the Reports folder")
        XCTAssertEqual(seen, ["open the Reports folder"])
    }

    func testScreenChangeBetweenCommandsGoesAsADelta() async throws {
        let s = MockSession(script: [.done(summary: ""), .done(summary: "")])
        let a = try await assistant(s)
        _ = await a.run(command: "one")
        var next = ScreenSnapshot.mockDemo
        next.targets.append(Target(ref: 50, role: "Button", label: "Fresh"))
        watcher.simulate(next)
        _ = await a.run(command: "two")
        XCTAssertEqual(s.turns.map(\.kind), [.screen, .command, .action, .delta, .command, .action])
        XCTAssertTrue(s.turns[3].text.contains("Fresh"))
    }

    func testFullScreenIsSentAgainAfterAReset() async throws {
        let s = MockSession(script: [.done(summary: ""), .done(summary: "")])
        let a = try await assistant(s)
        _ = await a.run(command: "one")
        try await s.appendTurn(Turn(role: .user, kind: .note, text: String(repeating: "x", count: 70_000)), prefill: false)
        _ = await a.run(command: "two")
        XCTAssertEqual(s.resets, 1)
        XCTAssertEqual(s.turns.map(\.kind), [.screen, .command, .action])
    }

    func testModelErrorEndsTheCommand() async throws {
        for error in [VectorError.serverFailed("down"), VectorError.badAction("missing ref")] {
            let s = BrokenSession(error)
            let a = try await assistant(s)
            let o = await a.run(command: "x")
            XCTAssertFalse(o.completed)
            XCTAssertEqual(s.completions, 1)
            XCTAssertTrue(o.timeline.note?.contains("model:") ?? false)
        }
    }

    func testCommandIsLogged() async throws {
        let a = try await assistant(MockSession(script: [.done(summary: "")]))
        _ = await a.run(command: "log me")
        let text = try String(contentsOf: logs.appendingPathComponent("commands.jsonl"), encoding: .utf8)
        XCTAssertTrue(text.contains("log me"))
    }
}
