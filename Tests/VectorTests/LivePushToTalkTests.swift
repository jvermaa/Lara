import Foundation
import XCTest
import VectorCore
@testable import VectorVoice

/// Push-to-talk by hand with the real microphone, hotkey and speech model. Skipped unless scripts/listen.sh asks.
final class LivePushToTalkTests: XCTestCase {
    let env = ProcessInfo.processInfo.environment

    /// For the owner (scripts/listen.sh): VECTOR_VOICE_MANUAL=1. Hold the hotkey, speak, release; each transcript
    /// prints at once (stderr, unbuffered). Ends after VECTOR_VOICE_MANUAL_COUNT (3) utterances or
    /// VECTOR_VOICE_MANUAL_SECONDS (45) s. Fails unless at least one non-empty transcript was produced.
    func testManualHoldToTalk() throws {
        guard env["VECTOR_VOICE_MANUAL"] == "1" else { throw XCTSkip("set VECTOR_VOICE_MANUAL=1 to talk to it yourself") }
        setvbuf(stdout, nil, _IONBF, 0)
        func out(_ line: String) { FileHandle.standardError.write(Data("[listen] \(line)\n".utf8)) }
        let count = Int(env["VECTOR_VOICE_MANUAL_COUNT"] ?? "3") ?? 3
        let seconds = Double(env["VECTOR_VOICE_MANUAL_SECONDS"] ?? "45") ?? 45

        guard MicCapture.permission == .authorized else {
            out("FAIL: no Microphone permission for this terminal (System Settings > Privacy & Security > Microphone)")
            return XCTFail("no Microphone permission")
        }
        let tr = ParakeetTranscriber(allowDownload: false)
        guard tr.modelsAvailable else {
            out("FAIL: speech model missing at \(tr.modelDirectory.path)")
            return XCTFail("speech model missing")
        }
        out("loading speech model... (under 1 s normally; 30-45 s once after this program is rebuilt, while the Neural Engine compiles it)")
        let t0 = Date()
        try wait { try await tr.prepare() }
        out(String(format: "speech model ready in %.1f s", Date().timeIntervalSince(t0)))

        let ptt = HotkeyPushToTalk(hotkey: .fromEnvironment())
        let key = ptt.hotkey.name.replacingOccurrences(of: "_", with: " ")
        var pending: [Utterance] = []
        ptt.onUtterance = { pending.append($0) }
        ptt.onCancel = { out("ignored (\($0)): hold the key for longer than 0.15 s and press no other key") }
        do {
            try ptt.start(onSpeechStart: { out("listening...") }, onSpeechEnd: { _ in out("released, transcribing...") })
        } catch {
            out("FAIL: cannot watch the hotkey: \(error)")
            return XCTFail("hotkey: \(error)")
        }
        defer { ptt.stop() }
        let beep = Process()
        beep.executableURL = URL(fileURLWithPath: "/usr/bin/afplay")
        beep.arguments = ["/System/Library/Sounds/Glass.aiff"]
        try? beep.run()
        out("READY: hold \(key), speak, release. Listening for \(count) utterances or \(Int(seconds)) s.")

        var heard: [(text: String, latency: Double, audio: Double)] = []
        let end = Date().addingTimeInterval(seconds)
        while Date() < end && heard.count < count {
            spin(0.02)
            while !pending.isEmpty {
                let u = pending.removeFirst()
                var t: Transcript?
                try wait { t = try await tr.transcribe(samples: u.samples, sampleRate: 16_000) }
                let text = t?.text ?? ""
                let latency = Date().timeIntervalSince(u.speechEnd)
                heard.append((text, latency, u.seconds))
                out(String(format: "%d/%d heard (%.1f s audio, release->text %.2f s): \"%@\"", heard.count, count,
                           u.seconds, latency, text.isEmpty ? "(nothing recognised)" : text))
                if !text.isEmpty { out("      normalised: \(CommandText.normalize(text))") }
            }
        }
        let good = heard.filter { !$0.text.isEmpty }
        let mean = good.isEmpty ? 0 : good.map(\.latency).reduce(0, +) / Double(good.count)
        out(String(format: "SUMMARY: %d utterance(s), %d with text, mean release->text %.2f s%@", heard.count,
                   good.count, mean, heard.count < count ? " (time ran out)" : ""))
        if good.isEmpty {
            out("FAIL: no transcript produced (\(heard.isEmpty ? "the key press was never seen" : "only silence heard"))")
            XCTFail("no transcript produced")
        } else {
            out("PASS")
        }
    }

    private func spin(_ s: Double) { RunLoop.main.run(until: Date().addingTimeInterval(s)) }

    /// Run async work from this main-thread test while keeping the main run loop (event tap) alive.
    private func wait(_ work: @escaping () async throws -> Void) throws {
        var done = false
        var failure: Error?
        Task { do { try await work() } catch { failure = error }; done = true }
        while !done { spin(0.005) }
        if let failure { throw failure }
    }
}
