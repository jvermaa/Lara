import AppKit
import XCTest
import VectorActions
import VectorCore
import VectorGrounding
import VectorKit
import VectorOverlay
@testable import VectorScreen
import VectorVoice

/// What a test fixture puts under the pointer when the layout has shifted.
enum HitInfoFixture {
    static func deleteAll(pid: pid_t) -> HitInfo { HitInfo(role: "Button", label: "Delete all", pid: pid) }
}

/// Recorded screens in, the user's words, the control that gets pressed.
final class ScreenReadingTests: EndToEndCase {
    private func show(_ w: World, _ dump: String) -> [Target] {
        let source = RecordedTargetSource(appName: "Safari", frames: [.init(name: "a", nodes: AXDumpParser.parse(dump))])
        let targets = source.snapshotNow().targets
        w.mac.show("Safari", targets.map { El($0.role, $0.label, value: $0.value, secure: $0.isSecure, ref: $0.ref) })
        return targets
    }

    func testOnlyVisibleEnabledControlsCanBeUsedAndSecretsStayPrivate() async throws {
        let w = try await makeWorld()
        _ = show(w, """
        [0] Window title="Mail" (0,0,800,600)
          [1] ScrollArea (0,0,800,600)
            [2] Button title="Visible" (10,10,80,20)
            [3] Button title="Scrolled away" (10,4000,80,20)
            [4] Button title="Greyed" (10,40,80,20) disabled
            [5] TextField(SecureTextField) desc="Password" value="hunter2" (10,70,80,20)
        """)
        w.model.brain = { prompt in
            (ref("Scrolled away", in: prompt) ?? ref("Greyed", in: prompt) ?? ref("Visible", in: prompt)).map(press)
                ?? act("no_match", #""reason":"not there""#)
        }
        await w.run("press the button")
        XCTAssertEqual(w.mac.events, ["press Visible"])
        XCTAssertFalse(w.model.prompts.contains { $0.contains("hunter2") })
    }

    func testAControlKeepsItsNumberWhenTheListIsRebuiltAroundIt() async throws {
        let w = try await makeWorld()
        let source = RecordedTargetSource(appName: "Safari", frames: [
            .init(name: "before", nodes: AXDumpParser.parse("""
            [0] Window title="Inbox" (0,0,800,600)
              [1] Button title="Archive" (10,10,80,20)
              [2] Button title="Reply" (10,40,80,20)
            """)),
            .init(name: "after", nodes: AXDumpParser.parse("""
            [0] Window title="Inbox" (0,0,800,600)
              [1] Button title="New banner" (10,5,80,20)
              [2] Button title="Reply" (10,40,80,20)
              [3] Button title="Archive" (10,70,80,20)
            """)),
        ])
        let before = source.snapshotNow().targets
        source.advance()
        let after = source.snapshotNow().targets
        w.mac.show("Safari", after.map { El($0.role, $0.label, ref: $0.ref) })
        // The number the model learned before the rebuild still means Reply.
        let reply = before.first { $0.label == "Reply" }!.ref
        await w.run("reply to this", press(reply))
        XCTAssertEqual(w.mac.events, ["press Reply"])
    }

    func testTextOnlyAppsAreReadFromThePictureWithEachWordWhereItIs() throws {
        let size = CGSize(width: 800, height: 400)
        let ctx = CGContext(data: nil, width: 800, height: 400, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        NSColor.white.setFill()
        NSRect(origin: .zero, size: size).fill()
        for (text, y) in [("Save Changes", 300), ("Discard Draft", 100)] {
            (text as NSString).draw(at: CGPoint(x: 100, y: y),
                                    withAttributes: [.font: NSFont.systemFont(ofSize: 36), .foregroundColor: NSColor.black])
        }
        NSGraphicsContext.restoreGraphicsState()
        let capture = CapturedWindow.fromImage(ctx.makeImage()!, windowFrame: CGRect(origin: CGPoint(x: 50, y: 50), size: size))
        // The fast level: the accurate one takes most of a minute to load, and the placing is the same code.
        let recognizer = TextRecognizer()
        recognizer.level = .fast
        let targets = try OCRTargetSource(recognizer: recognizer, warmUp: false, capture: { capture }).read(capture).targets
        let save = try XCTUnwrap(targets.first { $0.label == "Save Changes" })
        // The word is drawn near the top of a window that starts at (50,50).
        XCTAssertTrue(CGRect(x: 140, y: 80, width: 300, height: 90).contains(CGPoint(x: save.frame.midX, y: save.frame.midY)),
                      "\(save.frame)")
    }

    func testTheHighlightLandsOnTheControlOnASecondDisplay() {
        let screens = [CGRect(x: 0, y: 0, width: 1440, height: 900), CGRect(x: 1440, y: 0, width: 1920, height: 1080)]
        // Accessibility coordinates (top-left origin) of a control on the right-hand display.
        let shown = OverlayGeometry.appKitRect(fromAX: CGRect(x: 1500, y: 100, width: 200, height: 40), primaryHeight: 900)
        XCTAssertEqual(OverlayGeometry.owningScreen(for: shown, screens: screens), 1)
        XCTAssertEqual(OverlayGeometry.localRect(shown, inScreen: screens[1]), CGRect(x: 60, y: 760, width: 200, height: 40))
    }

    func testTheHUDShowsWhatWasHeardAndHowItEnded() async throws {
        let w = try await makeWorld()
        let r = await w.run("press export", act("no_match", #""reason":"Nothing to export.""#))
        var hud = HUDState()
        hud.apply(r.outcome.timeline)
        hud.reply = r.reply
        XCTAssertEqual(HUDFormat.lines(hud).dropFirst().first, "“press export”")
        XCTAssertTrue(HUDFormat.lines(hud)[0].contains("failed"), HUDFormat.lines(hud)[0])
        XCTAssertEqual(HUDFormat.replyText(hud), "Nothing to export.")
    }
}

/// Speech in, action out.
final class VoiceTests: EndToEndCase {
    private final class Mic: AudioCapture {
        var begun = 0
        func begin() throws { begun += 1 }
        func end() -> [Float] { [Float](repeating: 0.1, count: 16_000) }
        func cancel() {}
    }

    private final class Ears: Transcriber, @unchecked Sendable {
        var hears = ""
        private var transcript: Transcript { Transcript(text: hears, audioSeconds: 1, transcribeSeconds: 0, engine: "fake") }
        func prepare() async throws {}
        func transcribe(file: URL) async throws -> Transcript { transcript }
        func transcribe(samples: [Float], sampleRate: Double) async throws -> Transcript { transcript }
    }

    func testHoldingTheKeyRecordsAndReleasingHandsOverTheSpeech() {
        let mic = Mic()
        let talk = HotkeyPushToTalk(hotkey: .rightOption, capture: mic)
        var heard: [Int] = []
        talk.onUtterance = { heard.append($0.samples.count) }
        let t = Date()
        talk.handle(.flagsChanged(61, flags: 0x40), at: t)
        talk.handle(.flagsChanged(61, flags: 0), at: t.addingTimeInterval(1))
        XCTAssertEqual(heard, [16_000])
    }

    func testATapOrAKeyboardShortcutIsNotTakenAsSpeech() {
        let talk = HotkeyPushToTalk(hotkey: .rightOption, capture: Mic())
        var heard = 0
        talk.onUtterance = { _ in heard += 1 }
        let t = Date()
        talk.handle(.flagsChanged(61, flags: 0x40), at: t)
        talk.handle(.flagsChanged(61, flags: 0), at: t.addingTimeInterval(0.05))     // a tap
        talk.handle(.flagsChanged(61, flags: 0x40), at: t.addingTimeInterval(1))
        talk.handle(.keyDown(14, isRepeat: false), at: t.addingTimeInterval(1.2))     // Option+E
        talk.handle(.flagsChanged(61, flags: 0), at: t.addingTimeInterval(2))
        XCTAssertEqual(heard, 0)
    }

    func testASpokenCommandIsCarriedOutAndSilenceDoesNothing() async throws {
        let w = try await makeWorld()
        w.mac.show("Safari", [El("Button", "Reload")])
        let ears = Ears()
        var parts = w.assistant.parts
        parts.transcriber = ears
        let assistant = Assistant(config: w.config, parts: parts)
        try await assistant.start()
        let audio = URL(fileURLWithPath: "/dev/null")
        ears.hears = "  "
        let silence = await assistant.runAudio(file: audio)
        XCTAssertEqual(PlainReply.text(for: silence), "empty transcript")
        ears.hears = "Hey Lara, reload the page"
        w.model.queue([press(1)])
        let spoken = await assistant.runAudio(file: audio)
        XCTAssertTrue(spoken.completed)
        XCTAssertEqual(w.mac.events, ["press Reload"])
    }
}
