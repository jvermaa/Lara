import XCTest
import VectorCore
import VectorHarness
@testable import VectorKit

final class VectorKitTests: XCTestCase {
    func tmpLog() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("vk-\(UUID().uuidString).jsonl") }

    func testSingleCommandPressesAndFinishes() async throws {
        let ex = MockExecutor(), s = MockSession()
        let a = Assistant.mock(session: s, executor: ex, logURL: tmpLog())
        a.changeTimeout = 0.05
        try await a.start()
        let o = await a.run(command: "open pricing")
        XCTAssertEqual(ex.executed, [.press(ref: 4)])
        XCTAssertTrue(o.completed)
        XCTAssertEqual(o.steps, 2)
        XCTAssertNotNil(o.timeline.commandToActionSeconds)
        XCTAssertEqual(a.lastTargets.first?.label, "Pricing")
        // Screen went in once, before the command, and was pushed to the cache in the background.
        XCTAssertEqual(s.turns.filter { $0.kind == .screen }.count, 1)
        XCTAssertEqual(s.turns.first?.kind, .screen)
        XCTAssertGreaterThanOrEqual(s.prefilled, 1)
    }

    func testBackgroundSyncPushesNewScreenBeforeCommand() async throws {
        let s = MockSession()
        let a = Assistant.mock(session: s, logURL: tmpLog())
        try await a.start()
        let w = a.parts.watcher as! MockWatcher
        w.simulate(ScreenSnapshot(appName: "Other", windowTitle: "W2", targets: [Target(ref: 1, role: "Button", label: "Reload")]))
        // The push is queued from a task of its own, so it can reach the queue after a first waitForSync: wait up to 3 s.
        for _ in 0..<150 where s.turns.filter({ $0.kind == .screen }).count < 2 {
            await a.waitForSync()
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        await a.waitForSync()
        XCTAssertEqual(s.turns.filter { $0.kind == .screen }.count, 2)
        XCTAssertEqual(s.prefilled, 2)
        XCTAssertTrue(s.turns.last!.text.contains("Reload"))
    }

    func testSendNeedsConfirmationAndNeverSends() async throws {
        let ex = MockExecutor()
        let a = Assistant.mock(session: MockSession(script: [.mailSend]), executor: ex, logURL: tmpLog())
        try await a.start()
        let o = await a.run(command: "send it")
        XCTAssertTrue(ex.executed.isEmpty)
        XCTAssertEqual(o.results.last?.needsConfirmation, true)
        XCTAssertFalse(o.completed)
        // After a yes the action goes to the executor unchanged: MailActions itself saves a draft instead of sending
        // unless owner mode is on (DECISIONS apps 2026-12-20), and in safe mode the hard guard denies mail_send first.
        let o2 = await a.run(command: "yes")
        XCTAssertEqual(ex.executed, [.mailSend])
        XCTAssertTrue(o2.completed)
    }

    func testVetoAndSecureFieldBlock() async throws {
        let ex = MockExecutor()
        let a = Assistant.mock(session: MockSession(script: [.setValue(ref: 6, value: "hunter2")]), executor: ex, logURL: tmpLog())
        try await a.start()
        let o = await a.run(command: "type my password")
        XCTAssertTrue(ex.executed.isEmpty)
        XCTAssertFalse(o.completed)
        let b = Assistant.mock(session: MockSession(script: [.press(ref: 3)]), executor: ex, logURL: tmpLog())
        b.actionVeto = { _, _ in "navigate only" }
        try await b.start()
        _ = await b.run(command: "tick remember me")
        XCTAssertTrue(ex.executed.isEmpty)
    }

    func testFrontmostAllowlistAborts() async throws {
        let ex = MockExecutor()
        let a = Assistant.mock(session: MockSession(script: [.press(ref: 1)]), executor: ex, logURL: tmpLog())
        a.frontmostAllowlist = ["no such app"]
        try await a.start()
        let o = await a.run(command: "search")
        XCTAssertTrue(ex.executed.isEmpty)
        XCTAssertTrue(o.timeline.note?.contains("not allowed") ?? false)
    }

    func testMultiStepStopsAtDoneAndStepLimit() async throws {
        let ex = MockExecutor()
        let a = Assistant.mock(session: MockSession(script: [.press(ref: 2), .typeText(text: "Ada"), .press(ref: 3), .done(summary: "filled")]),
                               executor: ex, logURL: tmpLog())
        a.changeTimeout = 0.02
        try await a.start()
        let o = await a.run(command: "fill the form")
        XCTAssertEqual(ex.executed.count, 3)
        XCTAssertTrue(o.completed)
        var n = 0
        let b = Assistant.mock(session: MockSession { _ in n += 1; return .press(ref: 1 + n % 4) }, executor: MockExecutor(), logURL: tmpLog())
        b.changeTimeout = 0.02
        try await b.start()
        let o2 = await b.run(command: "loop", source: "typed", speechEnd: Date(), transcriptReady: nil, maxSteps: 3)
        XCTAssertEqual(o2.steps, 3)
        XCTAssertFalse(o2.completed)
    }

    func testDaemonRoundTrip() async throws {
        let a = Assistant.mock(logURL: tmpLog())
        a.changeTimeout = 0.02
        try await a.start()
        let path = "/tmp/vk-\(getpid())-\(Int.random(in: 0..<99999)).sock"
        let d = DaemonServer(assistant: a, socketPath: path)
        try d.start()
        defer { d.shutdown() }
        let r = await Task.detached { DaemonClient.send(DaemonRequest(op: "run", command: "click search"), socketPath: path) }.value
        XCTAssertEqual(r?.outcome?.timeline.actions.first, Action.press(ref: 1).jsonString)
        let s = await Task.detached { DaemonClient.send(DaemonRequest(op: "screen"), socketPath: path) }.value
        XCTAssertTrue(s?.text?.contains("Remember me") ?? false)
        XCTAssertNil(DaemonClient.send(DaemonRequest(op: "status"), socketPath: path + ".none"))
    }

    func testSuiteResultTableAndMedian() {
        XCTAssertEqual(median([3, 1, 2]), 2)
        XCTAssertEqual(median([4, 1, 2, 3]), 2.5)
        var r = SuiteResult(suite: "x", mode: "mock", criteria: "c")
        r.cases = [CaseResult(id: "a", app: "Finder", command: "go", expected: "e", got: "g", pass: true)]
        XCTAssertTrue(r.table.contains("Finder"))
    }
}
