import XCTest
@testable import VectorCore

final class VectorCoreTests: XCTestCase {
    func testActionRoundTrip() throws {
        let all: [Action] = [
            .openApp(name: "Safari"), .press(ref: 7), .setValue(ref: 3, value: "hi"), .typeText(text: "a \"b\""),
            .keyCombo(keys: "cmd+s"), .scroll(direction: .down, amount: 3, ref: nil), .circle(ref: 2),
            .noMatch(reason: "nothing"), .done(summary: "ok"), .say(text: "hello"),
            .calendarShowDay(date: "tomorrow"), .calendarReadEvent(title: "Standup", date: nil),
            .calendarMoveEvent(title: "Standup", date: "2026-12-20", to: "15:00"),
            .musicPlayPlaylist(name: "Focus"), .mailOpen(query: "invoice"), .mailReply(body: "Thanks"),
            .mailAttach(path: "/tmp/a.txt"), .mailSaveDraft, .mailSend, .screenshot(path: nil),
            .screenRecord(seconds: 5, path: nil),
            .quitApp(name: "TextEdit"),
            .calendarAddEvent(EventFields(title: "Lunch", start: "2026-12-22T12:00", end: "1 hour", allDay: false,
                                          location: "Cafe", notes: "n", calendar: "Assistant Test")),
            .calendarEditEvent(title: "Lunch", date: "2026-12-22", changes: EventFields(title: "Brunch", start: "11:00")),
            .calendarDeleteEvent(title: "Brunch", date: nil),
            .openURL(url: "https://example.com", browser: "Safari"),
            .mailCompose(to: "sam@example.invalid", subject: "Hi", body: "Hello"), .mailAddText(text: "PS"),
            .menu(path: "View > Show Sidebar"),
        ]
        + Action.fileNames.map { Action.file(op: $0, arguments: ["path": .string("Desktop/notes.txt")]) }
        + Action.webNames.map { Action.web(op: $0, arguments: ["text": .string("Next")]) }
        XCTAssertEqual(Set(all.map(\.name)), Set(Action.allNames))
        for a in all { XCTAssertEqual(try Action.parse(json: a.jsonString), a) }
    }

    func testParseModelReply() throws {
        XCTAssertEqual(try Action.parse(json: #"{"name": "press", "arguments": {"ref": 12}}"#), .press(ref: 12))
        XCTAssertEqual(try Action.parse(json: #"{"name":"mail_send","arguments":{}}"#), .mailSend)
        XCTAssertThrowsError(try Action.parse(json: #"{"name":"fly","arguments":{}}"#))
        XCTAssertTrue(Action.mailSend.alwaysNeedsConfirmation)
    }

    func testCompactText() {
        let t = Target(ref: 4, role: "CheckBox", label: "Dark mode", value: "1", isFocused: true)
        XCTAssertEqual(t.compactLine, "[4] CheckBox \"Dark mode\" =1 *")
        let d = ScreenDelta(appName: "TextEdit", windowTitle: "Untitled", menuTitle: "File", added: [t])
        XCTAssertTrue(d.compactText.hasPrefix("App: TextEdit | Window: Untitled | Menu open: File\n+ [4]"))
    }

    func testConfigAndTimeline() throws {
        let c = VectorConfig.fromEnvironment(["VECTOR_ROOT": "/tmp/v", "VECTOR_TIER": "lite", "VECTOR_PORT": "9001"])
        XCTAssertEqual(c.tier, .lite); XCTAssertEqual(c.port, 9001); XCTAssertEqual(c.host, "127.0.0.1")
        XCTAssertTrue(c.serverBinary.hasSuffix("vendor/llama.cpp/build/bin/llama-server"))
        var t = CommandTimeline(command: "open safari")
        let t0 = Date(); t.speechEnd = t0; t.actionSent = t0.addingTimeInterval(0.8)
        XCTAssertEqual(t.commandToActionSeconds!, 0.8, accuracy: 1e-6)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("vector-\(UUID().uuidString).jsonl")
        let log = TimelineLogger(url: url); log.log(t); log.log(t)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8).split(separator: "\n").count, 2)
        try? FileManager.default.removeItem(at: url)
    }
}
