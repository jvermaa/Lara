import XCTest
import VectorCore
@testable import VectorKit

/// The word rules of a command and the replies the assistant composes itself.
final class CommandTextTests: XCTestCase {
    private func check<T: Equatable>(_ table: [(String, T)], _ rule: (String) -> T, line: UInt = #line) {
        for (input, want) in table { XCTAssertEqual(rule(input), want, input, line: line) }
    }

    func testWithoutName() {
        check([("Lara, open YouTube", "open YouTube"), ("hey Lara open YouTube", "open YouTube"),
               ("ok, lara: stop", "stop"), ("Lara", "Lara"), ("open Lara's folder", "open Lara's folder"),
               ("Larry, open it", "Larry, open it")], CommandText.withoutName)
    }

    func testAsksForMore() {
        check([("open Safari and search for cats", true), ("open it, close the tab", true), ("open it then wait", true),
               ("open rock and roll", false), ("open the terminal", false)], CommandText.asksForMore)
    }

    func testAsksOff() {
        check([("unlike this", true), ("remove my like", true), ("turn off dark mode", true), ("uncheck it", true),
               ("like this", false), ("turn on dark mode", false), ("open Unity", false)], CommandText.asksOff)
    }

    func testAsksForSeveral() {
        check([("open two new tabs", true), ("new terminal twice", true), ("open 3 tabs", true),
               ("open a new tab", false), ("open tab2", false)], CommandText.asksForSeveral)
    }

    func testNames() {
        check([("Subscribe to X", true), ("Pause (k)", true), ("Move", false), ("Open the button", false),
               ("Subs", true)], { CommandText.names("please subscribe and pause the button", $0) })
        XCTAssertFalse(CommandText.names("new tab", "Tabs"), "a word under four letters must be equal")
    }

    func testStepBeforeTyping() {
        check([("open the terminal and then type ls", "open the terminal"),
               ("Okay, can you go to Notes, then type hi", "go to notes"),
               ("click the box and type a", "click the box"),
               ("type ls", nil), ("write a note and type it", nil)], CommandText.stepBeforeTyping)
    }

    func testOtherWords() {
        XCTAssertEqual(CommandText.otherWords("Open Helix and VS Code", without: "Helix"), "vs code")
        XCTAssertEqual(CommandText.otherWords("please open my Helix project", without: "Helix"), "")
    }

    func testClickLabel() {
        let screen = ScreenSnapshot.mockDemo
        XCTAssertEqual(CommandText.clickLabel(.press(ref: 1), screen), "Search")
        XCTAssertEqual(CommandText.clickLabel(.web(op: "web_click", arguments: ["text": .string("Next")]), nil), "Next")
        XCTAssertNil(CommandText.clickLabel(.web(op: "web_type", arguments: ["text": .string("Next")]), nil))
        XCTAssertNil(CommandText.clickLabel(.circle(ref: 1), screen))
    }

    private func result(_ action: Action, _ message: String, ok: Bool = true, spoken: String? = nil) -> ActionResult {
        ActionResult(action: action, ok: ok, message: message, spoken: spoken)
    }

    func testPressedReply() {
        let key = Action.keyCombo(keys: "x"), press = Action.press(ref: 1)
        XCTAssertEqual(PlainReply.pressedReply(result(key, "pressed shift+cmd+b")), "Pressed ⇧⌘B.")
        XCTAssertEqual(PlainReply.pressedReply(result(key, "pressed cmd+t, escape")), "Pressed ⌘T, escape.")
        XCTAssertEqual(PlainReply.pressedReply(result(press, "pressed Button \"Pause (k)\" [167] (accessibility press)")),
                       "Pressed \"Pause\".")
        XCTAssertNil(PlainReply.pressedReply(result(press, "did press")))
        XCTAssertNil(PlainReply.pressedReply(result(key, "pressed cmd+b", ok: false)))
        XCTAssertNil(PlainReply.pressedReply(result(.openApp(name: "Notes"), "pressed cmd+b")))
    }

    func testSentence() {
        check([("opened YouTube (https://example.com/) in Google Chrome", "Opened YouTube in Google Chrome."),
               ("done!", "Done!"), ("", "")], PlainReply.sentence)
    }

    func testStuckReply() {
        let a = Action.press(ref: 1)
        XCTAssertEqual(PlainReply.stuckReply("after 8 steps", results: []),
                       "I stopped after 8 steps without finishing. Nothing was done yet.")
        let results = [result(a, "one"), result(a, "two."), result(a, "no", ok: false), result(a, "three"),
                       result(a, "x", spoken: "Four.")]
        XCTAssertEqual(PlainReply.stuckReply("after 8 steps", results: results),
                       "I stopped after 8 steps without finishing. Done so far: two; three; Four. Where it got stuck: no.")
        let long = PlainReply.stuckReply("now", results: [result(a, String(repeating: "a", count: 121))])
        XCTAssertTrue(long.hasSuffix(String(repeating: "a", count: 117) + "...."))
    }
}
