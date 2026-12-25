import XCTest
import VectorCore
import VectorKit

/// Commands run through the whole loop: model, grammar, gate, executor, screen, reply.
final class CommandTests: EndToEndCase {
    func testAFormIsFilledStepByStep() async throws {
        let w = try await makeWorld()
        w.mac.show("Safari", [El("TextField", "Name", value: "old"), El("CheckBox", "Remember me", value: "0"),
                              El("TextField", "City", value: "")])
        let r = await w.run("fill in Ada from London and remember me",
                            act("set_value", #""ref":1,"value":"Ada""#), press(2),
                            act("set_value", #""ref":3,"value":"London""#), done("Filled in the form."))
        XCTAssertEqual(w.mac.value(of: "Name"), "Ada")
        XCTAssertEqual(w.mac.value(of: "City"), "London")
        XCTAssertEqual(w.mac.value(of: "Remember me"), "1")
        XCTAssertTrue(r.completed)
    }

    func testEachStepIsChosenFromTheScreenTheLastOneLeft() async throws {
        let w = try await makeWorld()
        w.mac.show("Safari", [El("Button", "Settings")])
        w.mac.onPress["Settings"] = { [mac = w.mac] in mac.show("Safari", "Settings", [El("Button", "Back"), El("Button", "Wi-Fi")]) }
        w.model.brain = { prompt in ref("Wi-Fi", in: prompt).map(press) ?? press(1) }
        await w.run("open settings and then wi-fi")
        XCTAssertEqual(Array(w.mac.events.prefix(2)), ["press Settings", "press Wi-Fi"])
    }

    func testAScreenThatChangedBetweenCommandsIsWhatTheNextOneActsOn() async throws {
        let w = try await makeWorld()
        w.mac.show("Safari", [El("Button", "Reload")])
        await w.run("reload", press(1))
        w.mac.show("Notes", [El("Button", "New Note"), El("Button", "Share")])
        w.model.brain = { prompt in ref("New Note", in: prompt).map(press) ?? act("no_match", #""reason":"not there""#) }
        let r = await w.run("new note")
        XCTAssertTrue(r.completed)
        XCTAssertEqual(w.mac.events.last, "press New Note")
    }

    func testOneSelfCheckedActionEndsTheCommand() async throws {
        let w = try await makeWorld()
        let r = await w.run("open notes", act("open_app", #""name":"Notes""#, final: true), say("still going"))
        XCTAssertEqual(w.mac.events, ["open Notes"])
        XCTAssertTrue(r.completed)
        XCTAssertNotEqual(r.reply, "still going")
    }

    func testACommandThatAsksForMoreIsNotCutShort() async throws {
        let w = try await makeWorld()
        await w.run("open notes and then open safari",
                    act("open_app", #""name":"Notes""#, final: true), act("open_app", #""name":"Safari""#))
        XCTAssertEqual(w.mac.events, ["open Notes", "open Safari"])
    }

    func testWhenNothingMatchesNothingIsDoneAndTheUserIsTold() async throws {
        let w = try await makeWorld()
        let r = await w.run("press the export button", act("no_match", #""reason":"There is no Export button here.""#))
        XCTAssertFalse(r.completed)
        XCTAssertEqual(r.reply, "There is no Export button here.")
        XCTAssertEqual(w.mac.events, [])
    }

    func testAQuestionIsAnsweredAloudAndAnActionIsSilent() async throws {
        let w = try await makeWorld()
        w.mac.show("Safari", [El("Button", "Reload")])
        let answer = await w.run("which app is this", say("This is Safari."))
        XCTAssertEqual(answer.reply, "This is Safari.")
        XCTAssertTrue(PlainReply.worthSaying(answer.outcome))
        XCTAssertEqual(w.mac.events, [])
        let action = await w.run("can you reload this?", press(1))
        XCTAssertFalse(PlainReply.worthSaying(action.outcome))
    }

    func testAPressThatChangedNothingIsNotRepeated() async throws {
        let w = try await makeWorld()
        w.mac.show("Safari", [El("Button", "Refresh")])
        let r = await w.run("refresh", press(1), press(1), press(1))
        XCTAssertEqual(w.mac.events, ["press Refresh"])
        XCTAssertTrue(r.completed)
    }

    func testAKeyThatMovedTheAppOnCanBePressedAgain() async throws {
        let w = try await makeWorld()
        w.mac.show("Safari", "Tab 1", [El("Button", "A"), El("Button", "B"), El("Button", "C")])
        w.mac.onKey = { [mac = w.mac] _ in mac.show("Safari", "Tab 2", [El("Button", "A"), El("Button", "B")]) }
        let closeTab = act("key_combo", #""keys":"cmd+w""#)
        await w.run("close both tabs", closeTab, closeTab, done())
        XCTAssertEqual(w.mac.events.filter { $0 == "key cmd+w" }.count, 2)
    }

    func testANewTabIsOpenedOnceUnlessSeveralWereAskedFor() async throws {
        let w = try await makeWorld()
        for (command, presses) in [("open a new tab", 1), ("open two new tabs", 2)] {
            var tabs = 0
            let mac = w.mac
            func show() { mac.show("Safari", "Tab \(tabs)", [El("Button", "New Tab")] + (0..<tabs).map { El("Tab", "t\($0)") }) }
            show()
            mac.onPress["New Tab"] = { tabs += 1; show() }
            let before = mac.events.count
            await w.run(command, press(1), press(1), done())
            XCTAssertEqual(mac.events.count - before, presses, command)
        }
    }

    func testAfterRepeatedFailuresLaraGivesUpAndSaysWhereItStuck() async throws {
        let w = try await makeWorld()
        let r = await w.run("open my editor", act("open_app", #""name":"Alpha""#), act("open_app", #""name":"Beta""#),
                            act("open_app", #""name":"Gamma""#), act("open_app", #""name":"Notes""#))
        XCTAssertEqual(w.mac.events, [])
        XCTAssertFalse(r.completed)
        XCTAssertTrue(r.reply.hasPrefix("I stopped after 3 failed tries without finishing. Nothing was done yet."), r.reply)
        XCTAssertTrue(r.reply.contains("Gamma"))
    }

    func testAnEndlessTaskStopsAtTheStepLimitAndSaysWhatWasDone() async throws {
        let w = try await makeWorld(maxSteps: 3)
        w.mac.show("Safari", [El("Button", "A"), El("Button", "B")])
        let r = await w.run("keep going", press(1), press(2), press(1), press(2))
        XCTAssertEqual(w.mac.events.count, 3)
        XCTAssertFalse(r.completed)
        XCTAssertTrue(r.reply.hasPrefix("I stopped after 3 steps without finishing. Done so far:"), r.reply)
    }

    func testASlowModelIsCutOffAtTheTimeLimit() async throws {
        let w = try await makeWorld()
        w.mac.show("Safari", [El("Button", "A")])
        w.assistant.commandTimeLimit = 0.2
        w.model.thinkingSeconds = 0.6
        let r = await w.run("press a", press(1))
        XCTAssertEqual(w.mac.events, [])
        XCTAssertFalse(r.completed)
        XCTAssertTrue(r.reply.hasPrefix("I stopped after 0 seconds without finishing."), r.reply)
    }

    func testWhenTheModelServerIsDownTheUserIsToldAndNothingHappens() async throws {
        let w = try await makeWorld()
        w.model.stop()
        let r = await w.run("open notes")
        XCTAssertFalse(r.completed)
        XCTAssertEqual(r.reply, "The language model isn't answering. Try again in a moment.")
        XCTAssertEqual(w.mac.events, [])
    }

    func testAModelTalkingRubbishDoesNothing() async throws {
        let w = try await makeWorld()
        w.mac.show("Safari", [El("Button", "A")])
        w.model.unchecked = true
        for reply in ["Sure! I will press A for you.", #"{"name":"format_disk","arguments":{}}"#, ""] {
            let r = await w.run("press a", reply)
            XCTAssertFalse(r.completed, reply)
        }
        XCTAssertEqual(w.mac.events, [])
    }

    func testASummaryCutOffAfterTheWorkWasDoneStillCountsAsDone() async throws {
        let w = try await makeWorld()
        w.mac.show("Safari", [El("Button", "Reload")])
        w.model.unchecked = true
        let r = await w.run("reload this", press(1), #"{"name":"done","arguments":{"summary":"I have relo"#)
        XCTAssertTrue(r.completed)
        XCTAssertEqual(w.mac.events, ["press Reload"])
    }

    func testTypedTextThatNeverAppearsIsReportedAndNotTypedAgain() async throws {
        let w = try await makeWorld()
        w.mac.show("Notes", [El("TextArea", "Note", value: "", focused: true)])
        w.mac.typingShows = false
        let r = await w.run("type hello world", typeText("hello world"), typeText("hello world"))
        XCTAssertEqual(w.mac.events, ["type hello world"])
        XCTAssertFalse(r.completed)
        XCTAssertEqual(r.reply, "I typed \"hello world\" but couldn't confirm it appeared.")
    }

    func testReturnIsPressedOnlyOnceTheTextIsSeen() async throws {
        let w = try await makeWorld()
        w.mac.show("Safari", [El("TextField", "Search", value: "", focused: true)])
        let seen = await w.run("search for cats", typeText(#"cats\n"#))
        XCTAssertTrue(seen.completed)
        XCTAssertEqual(w.mac.events, ["type cats", "key return"])
        w.mac.typingShows = false
        let unseen = await w.run("search for dogs", typeText(#"dogs\n"#))
        XCTAssertEqual(w.mac.events, ["type cats", "key return", "type dogs"])
        XCTAssertFalse(unseen.completed)
    }

    func testTypingGoesIntoTheOnlyTextAreaWhenNothingIsFocused() async throws {
        let w = try await makeWorld()
        w.mac.show("Notes", [El("Button", "New Note"), El("TextArea", "Note body", value: "")])
        w.mac.clipboard = "a phone number"
        let r = await w.run("write buy milk", typeText("buy milk"))
        XCTAssertEqual(w.mac.clipboard, "a phone number")
        XCTAssertEqual(w.mac.value(of: "Note body"), "buy milk")
        XCTAssertTrue(r.completed)
    }

    func testAValueThatLandsInAnotherFieldIsPutBackAndNotClaimed() async throws {
        let w = try await makeWorld()
        w.mac.show("Safari", [El("TextField", "Name", value: "Ada", focused: true), El("TextField", "Email", value: "")])
        w.mac.writesFollowFocus = true
        w.mac.focusStuck = true
        let r = await w.run("put ada@example.invalid in the email field",
                            act("set_value", #""ref":2,"value":"ada@example.invalid""#))
        XCTAssertEqual(w.mac.value(of: "Name"), "Ada")
        XCTAssertEqual(w.mac.value(of: "Email"), "")
        XCTAssertFalse(r.completed)
    }

    func testAFinderFolderThatDoesNotOpenIsNotClaimed() async throws {
        let w = try await makeWorld()
        w.mac.show("Finder", "Desktop", [El("Image", "Reports")])
        let stuck = await w.run("open the Reports folder", press(1))
        XCTAssertFalse(stuck.completed)
        XCTAssertTrue(stuck.reply.contains("did not open"), stuck.reply)
        w.mac.onPress["Reports"] = { [mac = w.mac] in mac.show("Finder", "Reports", []) }
        let opened = await w.run("open the Reports folder", press(1))
        XCTAssertTrue(opened.completed, opened.reply)
    }

    func testASettingsPageThatDoesNotChangeIsNotClaimed() async throws {
        let w = try await makeWorld()
        w.mac.show("System Settings", "Appearance", [El("Row", "General")])
        let stuck = await w.run("show the general settings", press(1))
        XCTAssertFalse(stuck.completed, stuck.reply)
        w.mac.onPress["General"] = { [mac = w.mac] in mac.show("System Settings", "General", [El("Row", "General")]) }
        let shown = await w.run("show the general settings", press(1))
        XCTAssertTrue(shown.completed, shown.reply)
    }

    func testNothingIsTypedIntoAnAppThatJumpedInFront() async throws {
        let w = try await makeWorld()
        w.mac.show("Notes", [El("TextArea", "Note", value: "", focused: true)])
        w.mac.onReadFocused = { [mac = w.mac] in mac.show("Slack", [El("TextArea", "Message", value: "", focused: true)]) }
        let r = await w.run("write buy milk", typeText("buy milk"))
        XCTAssertEqual(w.mac.events, [])
        XCTAssertFalse(r.completed)
    }

    func testAToggleThatIsAlreadyOffIsLeftAlone() async throws {
        let w = try await makeWorld()
        w.mac.show("Safari", [El("CheckBox", "Like", value: "0")])
        let r = await w.run("remove my like", press(1))
        XCTAssertEqual(w.mac.events, [])
        XCTAssertEqual(r.reply, "\"Like\" is already off.")
    }

    func testAStepAskedForBeforeTypingIsDoneFirst() async throws {
        let w = try await makeWorld()
        w.mac.show("Safari", [El("TextField", "Address", value: "", focused: true)])
        w.mac.onPress["Address"] = {}
        await w.run("open notes and then type hello", typeText("hello"), act("open_app", #""name":"Notes""#), done())
        XCTAssertEqual(w.mac.events, ["open Notes"])
    }

    func testAQuitThatWaitsOnUnsavedChangesIsNotReportedDone() async throws {
        let w = try await makeWorld()
        w.mac.running = ["TextEdit"]
        w.mac.keepsOpen = ["TextEdit"]
        let r = await w.run("quit textedit", act("quit_app", #""name":"TextEdit""#), done("Quit TextEdit."))
        XCTAssertFalse(r.completed)
        XCTAssertEqual(r.reply, "I asked TextEdit to quit, but it is still open.")
    }

    func testCommandQQuitsTheFrontApp() async throws {
        let w = try await makeWorld()
        w.mac.show("Notes", [])
        let r = await w.run("quit this", act("key_combo", #""keys":"cmd+q""#))
        XCTAssertEqual(w.mac.events, ["quit Notes"])
        XCTAssertTrue(r.completed)
    }

    func testAnAppThatIsNotInstalledIsSaidPlainly() async throws {
        let w = try await makeWorld()
        let r = await w.run("open photoshop", act("open_app", #""name":"Photoshop""#))
        XCTAssertFalse(r.completed)
        XCTAssertTrue(r.reply.contains("Photoshop"), r.reply)
    }

    func testAControlFarDownABigScreenCanBeUsed() async throws {
        let w = try await makeWorld()
        w.mac.show("Safari", (1...90).map { El("Button", "Item number \($0)") })
        w.model.brain = { prompt in ref("Item number 87", in: prompt).map(press) ?? act("no_match", #""reason":"not there""#) }
        let r = await w.run("press item number 87")
        XCTAssertTrue(r.completed)
        XCTAssertEqual(w.mac.events, ["press Item number 87"])
    }

    func testALongSessionThatFillsTheContextStillFindsTheControl() async throws {
        let w = try await makeWorld(context: 9000)
        var target = ""
        // Picks only from what is still in the prompt, so a reset that lost the screen or the command shows.
        var chatting = false
        w.model.brain = { prompt in
            if chatting { return say(String(repeating: "and so on ", count: 120)) }
            guard prompt.contains("Command: \"press \(target)\""), let n = ref(target, in: prompt) else {
                return act("no_match", #""reason":"lost""#)
            }
            return press(n)
        }
        for round in 1...7 {
            w.mac.show("Safari", "Page \(round)", (1...40).map { El("Button", "Page \(round) item \($0)") })
            target = "Page \(round) item 3"
            let r = await w.run("press \(target)")
            XCTAssertTrue(r.completed, "round \(round): \(r.reply)")
            XCTAssertEqual(w.mac.events.last, "press \(target)")
        }
        // Long chat over an unchanged screen: after a reset the model must be shown that screen again.
        for round in 1...12 {
            chatting = true
            await w.run("tell me a story")
            chatting = false
            let r = await w.run("press \(target)")
            XCTAssertTrue(r.completed, "story \(round): \(r.reply)")
        }
        // One command long enough to fill the context by itself: the button must still be there at the end.
        w.mac.show("Safari", "Form", [El("TextField", "Notes", value: ""), El("Button", "Finish")])
        var filled = 0
        w.model.brain = { prompt in
            guard let field = ref("Notes", in: prompt), let button = ref("Finish", in: prompt) else {
                return act("no_match", #""reason":"lost""#)
            }
            if filled == 6 { return press(button) }
            filled += 1
            return act("set_value", #""ref":\#(field),"value":"\#(String(repeating: "note \(filled) ", count: 250))""#)
        }
        await w.run("fill in the notes and then press finish")
        XCTAssertTrue(w.mac.events.contains("press Finish"))
    }

    func testTheCommandLineCanRunAndStopCommandsThroughTheDaemon() async throws {
        let w = try await makeWorld()
        w.mac.show("Safari", [El("Button", "Reload")])
        let path = "/tmp/vt-\(getpid())-\(Int.random(in: 0..<99999)).sock"
        let daemon = DaemonServer(assistant: w.assistant, socketPath: path)
        try daemon.start()
        defer { daemon.shutdown() }
        func send(_ request: DaemonRequest) async -> DaemonResponse? {
            await Task.detached { DaemonClient.send(request, socketPath: path) }.value
        }
        w.model.queue([press(1)])
        let run = await send(DaemonRequest(op: "run", command: "reload the page"))
        XCTAssertEqual(run?.outcome?.completed, true)
        _ = await send(DaemonRequest(op: "stop"))
        w.model.queue([press(1)])
        let after = await send(DaemonRequest(op: "run", command: "reload the page"))
        XCTAssertNotEqual(after?.outcome?.completed, true)
        XCTAssertEqual(w.mac.events, ["press Reload"])
    }
}
