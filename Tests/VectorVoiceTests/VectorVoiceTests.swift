import AVFoundation
import XCTest
import VectorCore
@testable import VectorVoice

final class CommandTextTests: XCTestCase {
    func testNumbersAndTimes() {
        XCTAssertEqual(CommandText.normalize("Move my 3 PM meeting to 4."), "move my 3 pm meeting to 4")
        XCTAssertEqual(CommandText.normalize("move my three pm meeting to four"), "move my 3 pm meeting to 4")
        XCTAssertEqual(CommandText.normalize("Move my 3pm meeting to 4:30 p.m."), "move my 3 pm meeting to 4 30 pm")
        XCTAssertEqual(CommandText.normalize("four thirty PM"), "4 30 pm")
        XCTAssertEqual(CommandText.normalize("at four o'clock"), "at 4")
        XCTAssertEqual(CommandText.normalize("Set volume to fifty percent"), "set volume to 50 percent")
        XCTAssertEqual(CommandText.normalize("set volume to 50%"), "set volume to 50 percent")
        XCTAssertEqual(CommandText.normalize("twenty-five"), "25")
        XCTAssertEqual(CommandText.normalize("one hundred and twenty three"), "123")
        XCTAssertEqual(CommandText.normalize("two thousand five hundred"), "2500")
        XCTAssertEqual(CommandText.normalize("1,000 items"), "1000 items")
        XCTAssertEqual(CommandText.normalize("three four"), "3 4")
        XCTAssertEqual(CommandText.normalize("open the second tab"), "open the 2nd tab")
        XCTAssertEqual(CommandText.normalize("open the 2nd tab"), "open the 2nd tab")
        XCTAssertEqual(CommandText.normalize("lunch at noon"), "lunch at 12 pm")
        XCTAssertEqual(CommandText.normalize("version 2.5"), "version 2.5")
    }

    func testPunctuationAndCase() {
        XCTAssertEqual(CommandText.normalize("Open Safari."), "open safari")
        XCTAssertEqual(CommandText.normalize("Click the \"Save\" button!"), "click the save button")
        XCTAssertEqual(CommandText.normalize("What's on my calendar?"), "whats on my calendar")
        XCTAssertEqual(CommandText.normalize("Turn on Wi-Fi"), "turn on wifi")
        XCTAssertEqual(CommandText.normalize("Tom & Jerry"), "tom and jerry")
        XCTAssertTrue(CommandText.matches("Move my 3 PM meeting to 4.", "move my three pm meeting to four"))
    }

    func testWordErrorRate() {
        XCTAssertEqual(CommandText.wordErrorRate(reference: "open safari", hypothesis: "Open Safari."), 0)
        XCTAssertEqual(CommandText.wordErrorRate(reference: "click the save button", hypothesis: "click save button"),
                       0.25, accuracy: 1e-9)
        XCTAssertEqual(CommandText.wordErrorRate(reference: "open safari", hypothesis: "open the safari app"),
                       1.0, accuracy: 1e-9)
        XCTAssertEqual(CommandText.wordAccuracy(reference: "open safari", hypothesis: "open the safari app"), 0)
        XCTAssertEqual(CommandText.wordAccuracy(reference: "move my three pm meeting to four",
                                                hypothesis: "Move my 3 p.m. meeting to 4."), 1)
    }
}

final class PushToTalkStateMachineTests: XCTestCase {
    let ralt: UInt64 = 0x80000 | 0x40     // kCGEventFlagMaskAlternate | right-option device bit
    let lalt: UInt64 = 0x80000 | 0x20

    func testHoldAndRelease() {
        var m = PushToTalkStateMachine(hotkey: .rightOption)
        XCTAssertEqual(m.handle(.flagsChanged(61, flags: ralt), at: 10), .began)
        XCTAssertEqual(m.handle(.flagsChanged(61, flags: ralt), at: 10.1), nil)   // duplicate press
        XCTAssertEqual(m.handle(.flagsChanged(61, flags: 0x100), at: 11.5), .ended(duration: 1.5))
        XCTAssertEqual(m.state, .idle)
    }

    func testLeftOptionDoesNotTrigger() {
        var m = PushToTalkStateMachine(hotkey: .rightOption)
        XCTAssertNil(m.handle(.flagsChanged(58, flags: lalt), at: 1))
        XCTAssertNil(m.handle(.flagsChanged(58, flags: 0), at: 2))
        XCTAssertEqual(m.state, .idle)
    }

    func testBothOptionsHeldReleaseRightEnds() {
        var m = PushToTalkStateMachine(hotkey: .rightOption)
        XCTAssertNil(m.handle(.flagsChanged(58, flags: lalt), at: 1))
        XCTAssertEqual(m.handle(.flagsChanged(61, flags: lalt | 0x40), at: 2), .began)
        // Releasing right while left is still down: alternate mask still set but right device bit clear.
        XCTAssertEqual(m.handle(.flagsChanged(61, flags: lalt), at: 3), .ended(duration: 1))
    }

    func testShortTapCancelled() {
        var m = PushToTalkStateMachine(hotkey: .rightOption, minHold: 0.15)
        XCTAssertEqual(m.handle(.flagsChanged(61, flags: ralt), at: 1), .began)
        XCTAssertEqual(m.handle(.flagsChanged(61, flags: 0), at: 1.05), .cancelled("tap"))
        XCTAssertEqual(m.state, .idle)
    }

    func testChordCancelsAndWaitsForRelease() {
        var m = PushToTalkStateMachine(hotkey: .rightOption)
        XCTAssertEqual(m.handle(.flagsChanged(61, flags: ralt), at: 1), .began)
        XCTAssertEqual(m.handle(.keyDown(0, isRepeat: false), at: 1.2), .cancelled("chord"))   // Option+A
        XCTAssertNil(m.handle(.keyUp(0), at: 1.3))
        XCTAssertNil(m.handle(.flagsChanged(61, flags: 0), at: 1.5))
        XCTAssertEqual(m.state, .idle)
        XCTAssertEqual(m.handle(.flagsChanged(61, flags: ralt), at: 2), .began)               // usable again
    }

    func testMaxHoldEnds() {
        var m = PushToTalkStateMachine(hotkey: .rightOption, maxHold: 5)
        XCTAssertEqual(m.handle(.flagsChanged(61, flags: ralt), at: 0), .began)
        XCTAssertNil(m.handle(.tick, at: 4))
        XCTAssertEqual(m.handle(.tick, at: 5), .ended(duration: 5))
        XCTAssertNil(m.handle(.flagsChanged(61, flags: 0), at: 6))
        XCTAssertEqual(m.state, .idle)
    }

    func testOrdinaryKeyHotkeyIgnoresAutorepeat() {
        var m = PushToTalkStateMachine(hotkey: .f13)
        XCTAssertEqual(m.handle(.keyDown(105, isRepeat: false), at: 0), .began)
        XCTAssertNil(m.handle(.keyDown(105, isRepeat: true), at: 0.5))
        XCTAssertEqual(m.handle(.keyUp(105), at: 1), .ended(duration: 1))
    }

    func testHotkeyParsing() {
        XCTAssertEqual(Hotkey.named("right_option"), .rightOption)
        XCTAssertEqual(Hotkey.named("Right Option"), .rightOption)
        XCTAssertEqual(Hotkey.named("ralt"), .rightOption)
        XCTAssertEqual(Hotkey.named("F13"), .f13)
        XCTAssertEqual(Hotkey.named("keycode:99")?.keyCode, 99)
        XCTAssertNil(Hotkey.named("banana"))
        XCTAssertEqual(Hotkey.fromEnvironment([:]), .rightOption)
        XCTAssertEqual(Hotkey.fromEnvironment(["VECTOR_PTT_KEY": "right_command"]), .rightCommand)
    }
}

/// Records nothing; returns a fixed buffer. Lets the push-to-talk flow run without a microphone.
final class FakeCapture: AudioCapture {
    var began = 0, ended = 0, cancelled = 0
    func begin() throws { began += 1 }
    func end() -> [Float] { ended += 1; return [Float](repeating: 0.1, count: 16_000) }
    func cancel() { cancelled += 1 }
}

final class HotkeyPushToTalkFlowTests: XCTestCase {
    func testFlowHandsSamplesAndSpeechEndOnRelease() throws {
        let cap = FakeCapture()
        let ptt = HotkeyPushToTalk(hotkey: .rightOption, capture: cap)
        var started = 0
        var got: [Float]?
        var utt: Utterance?
        // Wire the callbacks without creating the event tap (start() would need Input Monitoring).
        ptt.onUtterance = { utt = $0 }
        try startWithoutTap(ptt, onStart: { started += 1 }, onEnd: { got = $0 })
        let t0 = Date()
        ptt.handle(.flagsChanged(61, flags: 0x80040), at: t0)
        XCTAssertEqual(started, 1); XCTAssertEqual(cap.began, 1)
        let release = t0.addingTimeInterval(1.2)
        ptt.handle(.flagsChanged(61, flags: 0), at: release)
        XCTAssertEqual(got?.count, 16_000)
        XCTAssertEqual(ptt.lastSpeechEnd, release)
        XCTAssertEqual(utt?.speechEnd, release)
        XCTAssertEqual(utt?.seconds ?? 0, 1, accuracy: 1e-9)

        // A tap is discarded and the recorder cancelled.
        var cancelReason: String?
        ptt.onCancel = { cancelReason = $0 }
        ptt.handle(.flagsChanged(61, flags: 0x80040), at: t0.addingTimeInterval(5))
        ptt.handle(.flagsChanged(61, flags: 0), at: t0.addingTimeInterval(5.05))
        XCTAssertEqual(cancelReason, "tap"); XCTAssertEqual(cap.cancelled, 1); XCTAssertEqual(cap.ended, 1)
    }

    /// Same as start() minus the CGEvent tap.
    private func startWithoutTap(_ p: HotkeyPushToTalk, onStart: @escaping () -> Void,
                                 onEnd: @escaping ([Float]) -> Void) throws {
        p.setCallbacksForTesting(onSpeechStart: onStart, onSpeechEnd: onEnd)
    }
}

final class ResamplerTests: XCTestCase {
    /// Dominant frequency by zero crossings.
    private func frequency(_ s: [Float], rate: Double) -> Double {
        var crossings = 0
        for i in 1..<s.count where (s[i - 1] < 0) != (s[i] < 0) { crossings += 1 }
        return Double(crossings) / 2 / (Double(s.count) / rate)
    }

    func testMicStyleStereo48kTo16kMonoInChunks() throws {
        let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: false)!
        let r = try StreamingResampler(inputFormat: fmt)
        var out: [Float] = []
        var phase = 0
        for _ in 0..<50 {                                  // 50 x 960 frames = 1.0 s, like 20 ms tap buffers
            let b = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 960)!
            b.frameLength = 960
            for i in 0..<960 {
                let v = Float(0.5 * sin(2 * Double.pi * 440 * Double(phase + i) / 48_000))
                b.floatChannelData![0][i] = v
                b.floatChannelData![1][i] = v
            }
            phase += 960
            out += try r.append(b)
        }
        out += try r.finish()
        XCTAssertEqual(Double(out.count), 16_000, accuracy: 64)
        let mid = Array(out[2000..<14000])
        XCTAssertEqual(frequency(mid, rate: 16_000), 440, accuracy: 5)
        let peak = mid.map(abs).max() ?? 0
        XCTAssertEqual(Double(peak), 0.5, accuracy: 0.08)   // downmixed, not summed or dropped
    }

    func testResample44kMono() throws {
        let n = 44_100
        let s = (0..<n).map { Float(0.3 * sin(2 * Double.pi * 1000 * Double($0) / 44_100)) }
        let out = try AudioConversion.resample(s, from: 44_100)
        XCTAssertEqual(Double(out.count), 16_000, accuracy: 64)
        XCTAssertEqual(frequency(Array(out[1000..<15000]), rate: 16_000), 1000, accuracy: 10)
        XCTAssertEqual(try AudioConversion.resample([1, 2, 3], from: 16_000), [1, 2, 3])
    }

    func testReadSayFile() throws {
        let url = try VoiceFixtures.say("open Safari", name: "open_safari")
        let s = try AudioConversion.readFile(url)
        XCTAssertGreaterThan(s.count, 8_000)                 // > 0.5 s
        XCTAssertLessThan(s.count, 16_000 * 3)
        XCTAssertGreaterThan(s.map(abs).max() ?? 0, 0.05)
    }
}

final class SystemSpeakerTests: XCTestCase {
    /// Silent (volume 0): checks the utterance completes and that stopSpeaking interrupts quickly.
    func testSpeakCompletesAndIsInterruptible() async throws {
        let sp = SystemSpeaker()
        sp.volume = 0
        let t0 = Date()
        await sp.speak("Done.")
        let short = Date().timeIntervalSince(t0)
        XCTAssertLessThan(short, 8)

        let long = String(repeating: "This is a long reply that would take a while to read out. ", count: 6)
        let t1 = Date()
        let task = Task { await sp.speak(long) }
        try await Task.sleep(nanoseconds: 600_000_000)
        sp.stopSpeaking()
        await task.value
        let interrupted = Date().timeIntervalSince(t1)
        XCTAssertLessThan(interrupted, 3, "stopSpeaking should end speak() promptly")
        print("[voice] speaker: short utterance \(String(format: "%.2f", short)) s, interrupted after \(String(format: "%.2f", interrupted)) s")
    }
}

enum VoiceFixtures {
    static var dir: URL {
        let d = VectorConfig.fromEnvironment().tempDirectory.appendingPathComponent("voice", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    /// `say -o` writes an AIFF (no sound is played). Cached by name.
    static func say(_ text: String, name: String, voice: String? = nil) throws -> URL {
        let url = dir.appendingPathComponent("\(name)\(voice.map { "_" + $0 } ?? "").aiff")
        if FileManager.default.fileExists(atPath: url.path) { return url }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        p.arguments = (voice.map { ["-v", $0] } ?? []) + ["-o", url.path, text]
        try p.run(); p.waitUntilExit()
        guard p.terminationStatus == 0 else { throw VectorError.other("say failed for \(text)") }
        return url
    }

    /// 16 kHz 16-bit WAV via afconvert, to exercise a second file format.
    static func wav16k(from aiff: URL) throws -> URL {
        let url = aiff.deletingPathExtension().appendingPathExtension("wav")
        if FileManager.default.fileExists(atPath: url.path) { return url }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/afconvert")
        p.arguments = ["-f", "WAVE", "-d", "LEI16@16000", "-c", "1", aiff.path, url.path]
        try p.run(); p.waitUntilExit()
        guard p.terminationStatus == 0 else { throw VectorError.other("afconvert failed") }
        return url
    }
}
