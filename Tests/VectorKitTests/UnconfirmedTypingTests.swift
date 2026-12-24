import XCTest
import VectorCore
@testable import VectorKit

/// Typed text that was not seen arriving ends the command (DECISIONS.md "typing"): never "done", never typed again.
final class UnconfirmedTypingTests: XCTestCase {
    /// Answers type_text the way UIActionExecutor does: `ok` with the message saying how the check went.
    final class TypingExecutor: ActionExecutor, @unchecked Sendable {
        private(set) var executed: [Action] = []
        let message: String
        init(_ message: String) { self.message = message }
        func canExecute(_ action: Action) -> Bool { true }
        func execute(_ action: Action, screen: ScreenSnapshot?) async -> ActionResult {
            executed.append(action)
            return ActionResult(action: action, ok: true, message: message)
        }
    }

    /// Asks before typing, so the text goes out on the owner's "yes".
    final class AskingGate: SafetyGate, @unchecked Sendable {
        var isStopped = false
        var isPaused = false
        func check(_ action: Action, screen: ScreenSnapshot?) -> SafetyVerdict { .confirm(prompt: "Type it?") }
        func confirm(_ prompt: String) async -> Bool { false }
        func startMonitoring(onStop: @escaping () -> Void) {}
        func stopMonitoring() {}
        func agentWillPostInput() {}
        func resume() {}
    }

    /// A reply the model marked final, which lets a first action that checked itself end the command as completed.
    final class FinalSession: ModelSession, @unchecked Sendable {
        let prefix = "p", tokensUsed = 0, contextLimit = 16384, needsReset = false
        private(set) var completions = 0
        func warmUp() async throws -> StageTimings { StageTimings() }
        func appendTurn(_ turn: Turn, prefill: Bool) async throws {}
        func complete(grammar: String?, maxTokens: Int) async throws -> Completion {
            completions += 1
            return Completion(action: .typeText(text: "reset password"),
                              rawText: #"{"name":"type_text","arguments":{"text":"reset password"},"final":true}"#,
                              timings: StageTimings())
        }
        func reset() async throws {}
    }

    // Words PlainReply would otherwise turn into a refusal ("I never touch password or payment fields.").
    let unseen = "I typed \"reset password\" but couldn't confirm it appeared."

    private func assistant(_ executor: TypingExecutor, gate: SafetyGate = SimpleGate(),
                           script: [Action] = [], session: ModelSession? = nil) -> Assistant {
        let log = TimelineLogger(url: FileManager.default.temporaryDirectory
            .appendingPathComponent("vk-\(UUID().uuidString).jsonl"))
        let a = Assistant(config: .fromEnvironment(),
                          parts: AssistantParts(session: session ?? MockSession(script: script), watcher: MockWatcher(.mockDemo),
                                                executor: executor, safety: gate, logger: log))
        a.changeTimeout = 0.02
        return a
    }

    private let typeTwice: [Action] = [.typeText(text: "reset password"), .typeText(text: "reset password"),
                                       .done(summary: "typed it")]

    func testUnconfirmedTypingEndsTheCommandAndIsNotTypedAgain() async throws {
        let ex = TypingExecutor(unseen)
        let a = assistant(ex, script: typeTwice)
        try await a.start()
        let o = await a.run(command: "write reset password")
        XCTAssertEqual(ex.executed, [.typeText(text: "reset password")])
        XCTAssertFalse(o.completed)
        XCTAssertEqual(o.spoken, unseen)
        XCTAssertEqual(PlainReply.text(for: o), unseen)
    }

    func testUnconfirmedTypingOnTheLastStepKeepsItsMessage() async throws {
        let ex = TypingExecutor(unseen)
        let a = assistant(ex, script: typeTwice)
        try await a.start()
        let o = await a.run(command: "write reset password", source: "typed", speechEnd: Date(),
                            transcriptReady: nil, maxSteps: 1)
        XCTAssertFalse(o.completed)
        XCTAssertEqual(o.spoken, unseen)
    }

    func testUnconfirmedTypingAfterYesIsNotCompleted() async throws {
        let ex = TypingExecutor(unseen)
        let a = assistant(ex, gate: AskingGate(), script: typeTwice)
        try await a.start()
        _ = await a.run(command: "write reset password")
        XCTAssertTrue(ex.executed.isEmpty)
        let o = await a.run(command: "yes")
        XCTAssertEqual(ex.executed, [.typeText(text: "reset password")])
        XCTAssertFalse(o.completed)
        XCTAssertEqual(PlainReply.text(for: o), unseen)
    }

    func testAFinalReplyDoesNotMakeUnconfirmedTypingCompleted() async throws {
        let ex = TypingExecutor(unseen), s = FinalSession()
        let a = assistant(ex, session: s)
        try await a.start()
        let o = await a.run(command: "write reset password")
        XCTAssertEqual(ex.executed.count, 1)
        XCTAssertEqual(s.completions, 1)
        XCTAssertFalse(o.completed)
        XCTAssertFalse(o.timeline.ok ?? true)
        XCTAssertEqual(PlainReply.text(for: o), unseen)
        XCTAssertTrue(PlainReply.worthSaying(o))
    }

    func testConfirmedTypingGoesOn() async throws {
        let ex = TypingExecutor("typed \"reset password\" (14 characters); it shows on screen")
        let a = assistant(ex, script: [.typeText(text: "reset password"), .done(summary: "")])
        try await a.start()
        let o = await a.run(command: "write reset password")
        XCTAssertTrue(o.completed)
        XCTAssertEqual(o.steps, 2)
    }
}
