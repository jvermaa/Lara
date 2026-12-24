import XCTest
import VectorCore
@testable import VectorKit

/// The special cases of one step of `Assistant`: what runs, in which order, what is noted and what is replied.
final class StepRuleTests: XCTestCase {
    typealias Executor = CommandLoopTests.Executor
    typealias Gate = CommandLoopTests.Gate

    let ex = Executor(), gate = Gate()
    var watcher = MockWatcher(.mockDemo)
    let logs = FileManager.default.temporaryDirectory.appendingPathComponent("vk-rules-\(UUID().uuidString)")
    override func setUpWithError() throws { try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true) }
    override func tearDown() { try? FileManager.default.removeItem(at: logs) }

    private func assistant(_ session: MockSession, screen: ScreenSnapshot = .mockDemo, headBudget: Int = 0) async throws -> Assistant {
        watcher = MockWatcher(screen)
        var config = VectorConfig.fromEnvironment()
        config.logsDirectory = logs
        let a = Assistant(config: config, parts: AssistantParts(
            session: session, watcher: watcher, executor: ex, safety: gate,
            logger: TimelineLogger(url: logs.appendingPathComponent("commands.jsonl"))))
        a.changeTimeout = 0.02
        a.settleAfterAction = 0.02
        a.headBudget = headBudget
        a.stackBackgroundPushes = false
        a.refreshBeforeCommand = false
        try await a.start()
        return a
    }

    private func results(_ s: MockSession) -> [String] { s.turns.filter { $0.kind == .result }.map(\.text) }
    private func completions(_ s: MockSession) -> Int { s.turns.filter { $0.role == .assistant }.count }

    /// Makes every executed action change the screen (one more control each time).
    private func changeScreenOnEveryAction(message: @escaping (Action) -> String = { "did \($0.name)" }) {
        ex.handler = { [unowned self] a in
            var next = watcher.current!
            next.targets.append(Target(ref: 100 + next.targets.count, role: "StaticText", label: "More"))
            watcher.simulate(next)
            return ActionResult(action: a, ok: true, message: message(a))
        }
    }

    // MARK: Repeated action

    func testRepeatReplySaysThePressOnce() async throws {
        let copy = Action.keyCombo(keys: "cmd+c")
        ex.handler = { ActionResult(action: $0, ok: true, message: "pressed cmd+c") }
        let a = try await assistant(MockSession(script: [copy, copy]))
        let o = await a.run(command: "copy")
        XCTAssertEqual(ex.executed, [copy])
        XCTAssertTrue(o.completed)
        XCTAssertEqual(o.timeline.note, "repeat of the previous action; stopping")
        XCTAssertEqual(o.spoken, "I pressed cmd+c once. I didn't do it again: nothing on screen changed after the first time.")
        XCTAssertEqual(o.timeline.actions, [copy.jsonString, copy.jsonString])
        XCTAssertEqual(o.steps, 2)
    }

    func testRepeatKeepsTheExecutorsReply() async throws {
        let copy = Action.keyCombo(keys: "cmd+c")
        ex.handler = { ActionResult(action: $0, ok: true, message: "pressed cmd+c", spoken: "Copied.") }
        let a = try await assistant(MockSession(script: [copy, copy]))
        let o = await a.run(command: "copy")
        XCTAssertEqual(o.spoken, "Copied.")
    }

    func testAFailedActionMayBeRepeated() async throws {
        ex.handler = { ActionResult(action: $0, ok: false, message: "nope") }
        let a = try await assistant(MockSession(script: [.press(ref: 1), .press(ref: 1), .done(summary: "")]))
        _ = await a.run(command: "x")
        XCTAssertEqual(ex.executed.count, 2)
    }

    // MARK: Moved

    func testAKeyOrPressThatMovedTheAppMayBeDoneAgain() async throws {
        for action in [Action.keyCombo(keys: "cmd+w"), .press(ref: 1), .scroll(direction: .down, amount: 3, ref: nil),
                       .web(op: "web_click", arguments: ["text": .string("Next")])] {
            let before = ex.executed.count
            changeScreenOnEveryAction()
            let a = try await assistant(MockSession(script: [action, action, .done(summary: "")]))
            let o = await a.run(command: "do it two times")
            XCTAssertEqual(ex.executed.count - before, 2, action.name)
            XCTAssertNil(o.timeline.note, action.name)
        }
    }

    func testQuitTypingAndWebTypeNeverCountAsMoved() async throws {
        for action in [Action.keyCombo(keys: "cmd+q"), .typeText(text: "hi"), .openApp(name: "Notes"),
                       .web(op: "web_type", arguments: ["text": .string("hi")])] {
            let before = ex.executed.count
            changeScreenOnEveryAction()
            let a = try await assistant(MockSession(script: [action, action, .done(summary: "")]))
            let o = await a.run(command: "x")
            XCTAssertEqual(ex.executed.count - before, 1, action.name)
            XCTAssertEqual(o.timeline.note, "repeat of the previous action; stopping", action.name)
        }
    }

    func testAChangeToAnotherAppDoesNotCountAsMoved() async throws {
        ex.handler = { [unowned self] a in
            watcher.simulate(ScreenSnapshot(appName: "Other", windowTitle: "W", targets: []))
            return ActionResult(action: a, ok: true, message: "did key")
        }
        let w = Action.keyCombo(keys: "cmd+w")
        let a = try await assistant(MockSession(script: [w, w]))
        let o = await a.run(command: "x")
        XCTAssertEqual(ex.executed, [w])
        XCTAssertEqual(o.timeline.note, "repeat of the previous action; stopping")
    }

    // MARK: "New" press

    private var terminalScreen: ScreenSnapshot {
        ScreenSnapshot(appName: "Editor", windowTitle: "W", targets: [Target(ref: 1, role: "Button", label: "New Terminal (⌃`)")])
    }

    func testANewPressIsNotRepeatedEvenWhenTheScreenChanged() async throws {
        changeScreenOnEveryAction()
        let a = try await assistant(MockSession(script: [.press(ref: 1), .press(ref: 1)]), screen: terminalScreen)
        let o = await a.run(command: "open a new terminal")
        XCTAssertEqual(ex.executed, [.press(ref: 1)])
        XCTAssertTrue(o.completed)
        XCTAssertEqual(o.spoken, "Pressed New Terminal.")
        XCTAssertEqual(o.timeline.note, "repeat of a \"new\" press; stopping")
    }

    func testANewPressIsRepeatedWhenSeveralAreAsked() async throws {
        changeScreenOnEveryAction()
        let a = try await assistant(MockSession(script: [.press(ref: 1), .press(ref: 1), .done(summary: "")]), screen: terminalScreen)
        _ = await a.run(command: "open two new terminals")
        XCTAssertEqual(ex.executed, [.press(ref: 1), .press(ref: 1)])
    }

    // MARK: First step before typing

    func testTypingFirstIsAskedForTheFirstStepOnce() async throws {
        let type = Action.typeText(text: "ls")
        let s = MockSession(script: [type, .press(ref: 1), type, .done(summary: "")])
        let a = try await assistant(s)
        let o = await a.run(command: "Open the terminal and then type ls")
        XCTAssertEqual(ex.executed, [.press(ref: 1), type])
        XCTAssertEqual(o.timeline.note, "asked for the first step (open the terminal) before typing")
        XCTAssertEqual(results(s).first, "not done: the command asks to open the terminal first. "
            + "Do that step now, unless the screen already shows it done; type after it.")
        XCTAssertEqual(o.steps, 4)
        XCTAssertTrue(o.completed)
    }

    func testTypingAgainAfterTheReminderRuns() async throws {
        let type = Action.typeText(text: "ls")
        let a = try await assistant(MockSession(script: [type, type, .done(summary: "")]))
        _ = await a.run(command: "open the terminal and then type ls")
        XCTAssertEqual(ex.executed, [type])
    }

    // MARK: Partly read screen

    /// A screen long enough to be pushed in two parts with a head budget of 40 characters.
    private var longScreen: ScreenSnapshot {
        ScreenSnapshot(appName: "Browser", windowTitle: "Page",
                       targets: [Target(ref: 1, role: "Button", label: "Move")]
                        + (2...14).map { Target(ref: $0, role: "Button", label: "Filler control number \($0)") })
    }

    func testAPressTheCommandDoesNotNameWaitsForTheRestOfTheScreen() async throws {
        let s = MockSession(script: [.press(ref: 1), .press(ref: 2), .done(summary: "")])
        let a = try await assistant(s, screen: longScreen, headBudget: 40)
        XCTAssertTrue(a.screenPartlyPushed)
        let o = await a.run(command: "click the disabled thing")
        XCTAssertEqual(ex.executed, [.press(ref: 2)])
        XCTAssertEqual(o.timeline.note, "read the rest of the screen before pressing \"Move\"")
        XCTAssertEqual(s.turns.map(\.kind).prefix(6), [.screen, .command, .action, .delta, .result, .action])
        XCTAssertEqual(results(s).first, "not done: the rest of the screen is above. Choose again from the whole screen.")
        XCTAssertFalse(a.screenPartlyPushed)
    }

    func testAPressTheCommandNamesIsAnsweredFromTheFirstPart() async throws {
        let a = try await assistant(MockSession(script: [.press(ref: 1), .done(summary: "")]), screen: longScreen, headBudget: 40)
        let o = await a.run(command: "click move")
        XCTAssertEqual(ex.executed, [.press(ref: 1)])
        XCTAssertEqual(o.timeline.note, "answered from the first part of the screen")
    }

    func testNoMatchOnAPartlyReadScreenAsksAgainAndIsNotCounted() async throws {
        let s = MockSession(script: [.noMatch(reason: "not here"), .noMatch(reason: "still not here")])
        let a = try await assistant(s, screen: longScreen, headBudget: 40)
        let o = await a.run(command: "press the other thing")
        XCTAssertEqual(o.timeline.note, "asked again after the rest of the screen was read; no_match")
        XCTAssertEqual(o.spoken, "still not here")
        XCTAssertEqual(o.steps, 1)
        XCTAssertEqual(o.timeline.actions, [Action.noMatch(reason: "still not here").jsonString])
        XCTAssertEqual(s.turns.map(\.kind), [.screen, .command, .action, .delta, .action])
    }

    // MARK: Toggle already off

    func testAToggleThatIsOffIsNotPressedToTurnItOff() async throws {
        let a = try await assistant(MockSession(script: [.press(ref: 3)]))
        let o = await a.run(command: "turn off remember me")
        XCTAssertTrue(ex.executed.isEmpty)
        XCTAssertEqual(gate.checks, 0)
        XCTAssertFalse(o.completed)
        XCTAssertEqual(o.spoken, "\"Remember me\" is already off.")
        XCTAssertEqual(o.timeline.note, "toggle already off")
        XCTAssertEqual(o.results.map(\.message), ["not pressed: \"Remember me\" is already off"])
        XCTAssertNil(o.timeline.actionSent)
        XCTAssertEqual(a.lastTargets.map(\.ref), [3])
    }

    func testAnUnlabelledToggleIsNamedByItsRole() async throws {
        let screen = ScreenSnapshot(appName: "A", windowTitle: "W", targets: [Target(ref: 1, role: "checkBox", label: "", value: "0")])
        let a = try await assistant(MockSession(script: [.press(ref: 1)]), screen: screen)
        let o = await a.run(command: "uncheck it")
        XCTAssertEqual(o.spoken, "CheckBox is already off.")
    }

    func testAVetoComesBeforeTheToggleRule() async throws {
        let a = try await assistant(MockSession(script: [.press(ref: 3)]))
        a.actionVeto = { _, _ in "navigate only" }
        let o = await a.run(command: "turn off remember me")
        XCTAssertEqual(o.timeline.note, "refused: navigate only")
        XCTAssertNil(o.spoken)
    }

    // MARK: open_app falls back to a folder

    private func folder(_ name: String, app: String?) -> Action {
        var args: [String: JSONValue] = ["path": .string(name)]
        if let app { args["app"] = .string(app) }
        return .file(op: "open_file", arguments: args)
    }

    func testAnUnknownAppIsOpenedAsAFolderInTheNamedAppThenWithoutIt() async throws {
        ex.handler = { a in
            if case .openApp = a { return ActionResult(action: a, ok: false, message: "no app called \"Helix\"") }
            if case .file(_, let args) = a, args["app"] != nil { return ActionResult(action: a, ok: false, message: "no app called \"vs code\"") }
            return ActionResult(action: a, ok: true, message: "opened the folder Helix")
        }
        let s = MockSession(script: [.openApp(name: "Helix"), .done(summary: "")])
        let a = try await assistant(s)
        let o = await a.run(command: "open Helix and VS Code")
        XCTAssertEqual(ex.executed, [.openApp(name: "Helix"), folder("Helix", app: "vs code"), folder("Helix", app: nil)])
        XCTAssertEqual(o.timeline.actions.prefix(2), [Action.openApp(name: "Helix").jsonString, folder("Helix", app: nil).jsonString])
        XCTAssertEqual(results(s), ["ok: no app called \"Helix\"; opened the folder Helix"])
        XCTAssertTrue(o.completed)
    }

    func testAFolderFallbackStopsAtAnyOtherFailure() async throws {
        ex.handler = { a in
            if case .openApp = a { return ActionResult(action: a, ok: false, message: "no app called \"Helix\"") }
            return ActionResult(action: a, ok: false, message: "I couldn't find Helix")
        }
        let s = MockSession(script: [.openApp(name: "Helix"), .done(summary: "")])
        let a = try await assistant(s)
        _ = await a.run(command: "open Helix and VS Code")
        XCTAssertEqual(ex.executed, [.openApp(name: "Helix"), folder("Helix", app: "vs code")])
        XCTAssertEqual(results(s), ["failed: no app called \"Helix\""])
    }

    func testTheGateCanRefuseTheFolderFallback() async throws {
        ex.handler = { ActionResult(action: $0, ok: false, message: "no app called \"Helix\"") }
        gate.verdict = { a, _ in if case .file = a { return .confirm(prompt: "Open?") }; return .allow }
        let a = try await assistant(MockSession(script: [.openApp(name: "Helix"), .done(summary: "")]))
        _ = await a.run(command: "open Helix")
        XCTAssertEqual(ex.executed, [.openApp(name: "Helix")])
        XCTAssertEqual(gate.checks, 2)
    }

    // MARK: Results that end the command

    func testAnUnfinishedQuitEndsTheCommand() async throws {
        ex.handler = { ActionResult(action: $0, ok: false, message: "asked Notes to quit, but it is still open") }
        let s = MockSession(script: [.quitApp(name: "Notes"), .quitApp(name: "Notes")])
        let a = try await assistant(s)
        let o = await a.run(command: "quit notes")
        XCTAssertEqual(ex.executed, [.quitApp(name: "Notes")])
        XCTAssertEqual(o.spoken, "I asked Notes to quit, but it is still open.")
        XCTAssertNil(o.timeline.note)
        XCTAssertFalse(o.completed)
        XCTAssertTrue(results(s).isEmpty)
    }

    func testABlockedFileActionEndsTheCommand() async throws {
        ex.handler = { ActionResult(action: $0, ok: false, message: "blocked:  not in that folder") }
        let edit = Action.file(op: "edit_file", arguments: ["path": .string("notes.txt")])
        let s = MockSession(script: [edit, edit])
        let a = try await assistant(s)
        let o = await a.run(command: "edit notes")
        XCTAssertEqual(ex.executed, [edit])
        XCTAssertEqual(o.spoken, "I can't do that: not in that folder")
        XCTAssertEqual(o.timeline.note, "blocked:  not in that folder")
        XCTAssertTrue(results(s).isEmpty)
    }

    func testABlockedPressDoesNotEndTheCommand() async throws {
        ex.handler = { ActionResult(action: $0, ok: false, message: "blocked: another app came to the front") }
        let s = MockSession(script: [.press(ref: 1), .done(summary: "")])
        let a = try await assistant(s)
        _ = await a.run(command: "x")
        XCTAssertEqual(results(s), ["failed: blocked: another app came to the front"])
    }

    func testUnconfirmedTypingIsNotedAndNotSentBack() async throws {
        ex.handler = { ActionResult(action: $0, ok: true, message: "I typed \"hi\" but couldn't confirm it appeared.") }
        let s = MockSession(script: [.typeText(text: "hi"), .typeText(text: "hi")])
        let a = try await assistant(s)
        let o = await a.run(command: "type hi", source: "typed", speechEnd: Date(), transcriptReady: nil, maxSteps: 1)
        XCTAssertEqual(o.timeline.note, "I typed \"hi\" but couldn't confirm it appeared.")
        XCTAssertFalse(o.completed)
        XCTAssertTrue(results(s).isEmpty)
    }

    func testTheStepLimitIsNoted() async throws {
        let a = try await assistant(MockSession(script: [.press(ref: 1)]))
        let o = await a.run(command: "x", source: "typed", speechEnd: Date(), transcriptReady: nil, maxSteps: 1)
        XCTAssertEqual(o.timeline.note, "step limit (1) reached")
        XCTAssertEqual(o.spoken, "I stopped after 1 steps without finishing. Done so far: did press.")
    }

    // MARK: Fast finish

    private func finalSession(_ script: [Action]) -> MockSession {
        let s = MockSession(script: script)
        s.rawReply = { String($0.jsonString.dropLast()) + ",\"final\":true}" }
        return s
    }

    func testAFinalSelfCheckedActionEndsTheCommand() async throws {
        ex.handler = { ActionResult(action: $0, ok: true, message: "opened Notes (com.example.notes)") }
        let s = finalSession([.openApp(name: "Notes")])
        let a = try await assistant(s)
        let o = await a.run(command: "open notes")
        XCTAssertTrue(o.completed)
        XCTAssertEqual(o.spoken, "Opened Notes.")
        XCTAssertEqual(o.timeline.note, "finished on the action's own check")
        XCTAssertEqual(o.steps, 1)
        XCTAssertEqual(completions(s), 2, "the model's reply and the done written for it")
        XCTAssertEqual(s.turns.suffix(2).map(\.text),
                       ["ok: opened Notes (com.example.notes)", #"{"name":"done","arguments":{"summary":"Opened Notes."}}"#])
    }

    func testNoFastFinishForMoreStepsAPressAFailureOrAnUncheckedWebResult() async throws {
        let web = Action.web(op: "web_click", arguments: ["text": .string("Next")])
        let cases: [(Action, String, Bool, String)] = [
            (.openApp(name: "Notes"), "opened Notes", true, "open notes and then type hi"),
            (.press(ref: 1), "pressed it", true, "press search"),
            (.openApp(name: "Notes"), "did not open", false, "open notes"),
            (web, "clicked Next", true, "click next"),
        ]
        for (action, message, ok, command) in cases {
            ex.handler = { ActionResult(action: $0, ok: ok, message: message) }
            let a = try await assistant(finalSession([action, .done(summary: "")]))
            let o = await a.run(command: command)
            XCTAssertEqual(o.steps, 2, command)
        }
        ex.handler = { ActionResult(action: $0, ok: true, message: "clicked Next; now on Page 2") }
        let a = try await assistant(finalSession([web, .done(summary: "")]))
        let o = await a.run(command: "click next")
        XCTAssertEqual(o.steps, 1)
    }

    func testOnlyAFirstActionMayFinishFast() async throws {
        let a = try await assistant(finalSession([.press(ref: 1), .openApp(name: "Notes"), .done(summary: "")]))
        let o = await a.run(command: "x")
        XCTAssertEqual(o.steps, 3)
    }

    // MARK: The model's own replies

    func testDoneRepliesWithWhatWasPressedRatherThanTheModelsGuess() async throws {
        ex.handler = { ActionResult(action: $0, ok: true, message: "pressed cmd+n") }
        let a = try await assistant(MockSession(script: [.keyCombo(keys: "cmd+n"), .done(summary: "Made a window")]))
        let o = await a.run(command: "x")
        XCTAssertEqual(o.spoken, "Pressed ⌘N.")
    }

    func testDoneRepliesWithItsSummaryOtherwise() async throws {
        let a = try await assistant(MockSession(script: [.press(ref: 1), .done(summary: "Searched")]))
        let o = await a.run(command: "x")
        XCTAssertEqual(o.spoken, "Searched")
    }

    func testNoMatchAfterAFailedFileActionKeepsItsReply() async throws {
        ex.handler = { ActionResult(action: $0, ok: false, message: "missing", spoken: "I couldn't find a folder called X.") }
        let a = try await assistant(MockSession(script: [folder("X", app: nil), .noMatch(reason: "nothing")]))
        let o = await a.run(command: "open x")
        XCTAssertEqual(o.spoken, "I couldn't find a folder called X.")
    }

    // MARK: "yes"

    func testYesRunsThePendingActionUnderThePreviousCommand() async throws {
        gate.verdict = { _, _ in .confirm(prompt: "Press Send?") }
        gate.answer = false
        let s = MockSession(script: [.press(ref: 5)])
        let a = try await assistant(s)
        var commands: [String] = []
        a.executeWithCommand = { command, body in commands.append(command); return await body() }
        _ = await a.run(command: "press send")
        let sent = s.turns
        let o = await a.run(command: "yes")
        XCTAssertEqual(commands, ["press send"])
        XCTAssertEqual(ex.executed, [.press(ref: 5)])
        XCTAssertEqual(ex.approvals, [.press(ref: 5)])
        XCTAssertEqual(s.turns, sent, "a yes begins no new command")
        XCTAssertEqual(o.spoken, "did press")
    }

    // MARK: What the model is sent

    func testTurnsOfAMultiStepCommand() async throws {
        let s = MockSession(script: [.typeText(text: "Ada"), .press(ref: 1), .typeText(text: "Ada"), .press(ref: 4), .done(summary: "ok")])
        changeScreenOnEveryAction()
        let a = try await assistant(s)
        _ = await a.run(command: "Lara, open search and then type Ada")
        let screen = """
        App: MockApp | Window: Mock Window
        [1] Button "Search"
        [2] TextField "Name"
        [3] CheckBox "Remember me" =0
        [4] Link "Pricing"
        [5] Button "Send"
        [6] SecureTextField "Password"
        """
        XCTAssertEqual(s.turns.map { "\($0.role.rawValue) \($0.kind.rawValue): \($0.text)" }, [
            "user screen: " + screen,
            "user command: open search and then type Ada",
            "assistant action: " + Action.typeText(text: "Ada").jsonString,
            "user result: not done: the command asks to open search first. Do that step now, unless the screen already shows it done; type after it.",
            "assistant action: " + Action.press(ref: 1).jsonString,
            "user result: ok: did press",
            "user delta: " + delta(106),
            "assistant action: " + Action.typeText(text: "Ada").jsonString,
            "user result: ok: did type_text",
            "user delta: " + delta(107),
            "assistant action: " + Action.press(ref: 4).jsonString,
            "user result: ok: did press",
            "user delta: " + delta(108),
            "assistant action: " + Action.done(summary: "ok").jsonString,
        ])
    }

    private func delta(_ ref: Int) -> String {
        ScreenDelta(appName: "MockApp", windowTitle: "Mock Window",
                    added: [Target(ref: ref, role: "StaticText", label: "More")]).compactText
    }
}
