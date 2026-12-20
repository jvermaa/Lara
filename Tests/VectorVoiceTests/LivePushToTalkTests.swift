import AVFoundation
import CoreAudio
import CoreGraphics
import Foundation
import XCTest
import VectorCore
@testable import VectorVoice

/// End-to-end acoustic loop (VECTOR_LIVE=1 only): the real HotkeyPushToTalk with its CGEvent tap and the real
/// microphone; a synthetic right-Option press, `afplay` of a `say` file through the built-in speakers, release
/// 300 ms after playback, then Parakeet. One batch = one output volume (VECTOR_VOICE_LIVE_VOLUME, default 35)
/// x the voices in VECTOR_VOICE_LIVE_VOICES (default "Samantha,Daniel"). Takes app/tmp/screen.lock and always
/// restores the output volume and releases the key and the lock.
final class LivePushToTalkTests: XCTestCase {
    static let commands = [
        "open Safari", "click the Save button", "move my three p m meeting to four",
        "play my Internet Songs playlist", "record my screen for five seconds", "scroll down",
        "reply to the last email from Anna", "set the volume to fifty percent", "go back to the previous page",
        "create a new note called groceries", "search the web for weather in Berlin", "close this window",
    ]

    struct Row: Codable {
        var volume: Int, voice: String, reference: String, transcript: String
        var exactMatch: Bool, wordAccuracy: Double
        var playedSeconds: Double, capturedSeconds: Double
        var releaseToTranscriptSeconds: Double, transcribeSeconds: Double
        var engineStartSeconds: Double?, peak: Float, rms: Float, viaTap: Bool
        var firstSampleSeconds: Double? = nil, firstWordOK: Bool? = nil, leadSeconds: Double? = nil
    }

    let env = ProcessInfo.processInfo.environment
    var lockDir: URL { VectorConfig.fromEnvironment().tempDirectory.appendingPathComponent("screen.lock") }

    func testAcousticLoop() throws {
        guard env["VECTOR_LIVE"] == "1" else { throw XCTSkip("set VECTOR_LIVE=1 for the acoustic loop") }
        guard MicCapture.permission == .authorized else { throw XCTSkip("no Microphone permission") }
        let output = try shell("/usr/sbin/system_profiler", ["SPAudioDataType"])
        guard output.range(of: #"Speakers:\s*\n\s*\n\s*Default Output Device: Yes"#, options: .regularExpression) != nil
        else { throw XCTSkip("default output is not the built-in speakers: acoustic loop not possible now") }

        let volume = Int(env["VECTOR_VOICE_LIVE_VOLUME"] ?? "35") ?? 35
        let voices = (env["VECTOR_VOICE_LIVE_VOICES"] ?? "Samantha,Daniel").split(separator: ",").map(String.init)
        let commands = env["VECTOR_VOICE_LIVE_LIMIT"].flatMap(Int.init).map { Array(Self.commands.prefix($0)) }
            ?? Self.commands

        // Everything slow happens before taking the lock.
        let tr = ParakeetTranscriber(allowDownload: false)
        try wait { try await tr.prepare() }
        var files: [(String, String, URL, Double)] = []
        for v in voices {
            for (i, c) in commands.enumerated() {
                let url = try VoiceFixtures.say(c, name: "live\(i)", voice: v)
                let f = try AVAudioFile(forReading: url)
                files.append((v, c, url, Double(f.length) / f.processingFormat.sampleRate))
            }
        }

        // VECTOR_VOICE_LIVE_LEAD=0.1: speech starts that long after the press (in-process AVAudioPlayer scheduled on
        // the output clock). VECTOR_VOICE_MIC_LEGACY=1: set the engine up on every press (the old path) to compare.
        let lead = env["VECTOR_VOICE_LIVE_LEAD"].flatMap(Double.init)
        let legacy = env["VECTOR_VOICE_MIC_LEGACY"] == "1"
        let mic = MicCapture(keepReady: !legacy)
        let ptt = HotkeyPushToTalk(hotkey: .rightOption, capture: mic)
        var utterance: Utterance?
        var cancelled: String?
        ptt.onUtterance = { utterance = $0 }
        ptt.onCancel = { cancelled = $0 }

        try acquireLock()
        let originalVolume = Int(try osa("output volume of (get volume settings)")) ?? 50
        try? "\(originalVolume)\n".write(to: lockDir.appendingPathComponent("volume.orig"), atomically: true, encoding: .utf8)
        var keyDown = false
        defer {
            if keyDown { postRightOption(down: false) }
            _ = try? osa("set volume output volume \(originalVolume)")
            ptt.stop()
            releaseLock()
        }
        _ = try osa("set volume output volume \(volume)")
        try ptt.start(onSpeechStart: {}, onSpeechEnd: { _ in })
        spin(0.3)

        var rows: [Row] = []
        let batchStart = Date()
        for (voice, ref, url, played) in files {
            XCTAssertLessThan(Date().timeIntervalSince(batchStart), 170, "batch must stay under 3 minutes")
            utterance = nil; cancelled = nil
            var viaTap = true
            if let lead {
                let player = try AVAudioPlayer(contentsOf: url)
                player.prepareToPlay()
                postRightOption(down: true); keyDown = true
                player.play(atTime: player.deviceCurrentTime + lead)
                spin(0.05)
                if case .holding = ptt.machine.state {} else { viaTap = false; ptt.handle(.flagsChanged(61, flags: 0x80040)) }
                spin(lead)
                while player.isPlaying { spin(0.01) }
            } else {
                postRightOption(down: true); keyDown = true
                spin(0.25)
                if case .holding = ptt.machine.state {} else {
                    viaTap = false                              // tap did not see the synthetic event: drive directly
                    ptt.handle(.flagsChanged(61, flags: 0x80040))
                }
                spin(0.1)
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/usr/bin/afplay")
                p.arguments = [url.path]
                try p.run()
                while p.isRunning { spin(0.01) }
            }
            spin(0.3)
            postRightOption(down: false); keyDown = false
            if !viaTap { ptt.handle(.flagsChanged(61, flags: 0)) }
            let deadline = Date().addingTimeInterval(2)
            while utterance == nil && cancelled == nil && Date() < deadline { spin(0.01) }
            guard let u = utterance else { XCTFail("no utterance for \(ref): \(cancelled ?? "timeout")"); continue }
            var t: Transcript?
            try wait { t = try await tr.transcribe(samples: u.samples, sampleRate: 16_000) }
            let ready = Date()
            let text = t?.text ?? ""
            let peak = u.samples.map(abs).max() ?? 0
            let rms = sqrt(u.samples.reduce(0) { $0 + $1 * $1 } / Float(max(u.samples.count, 1)))
            let row = Row(volume: volume, voice: voice, reference: ref, transcript: text,
                          exactMatch: CommandText.matches(ref, text),
                          wordAccuracy: CommandText.wordAccuracy(reference: ref, hypothesis: text),
                          playedSeconds: played, capturedSeconds: u.seconds,
                          releaseToTranscriptSeconds: ready.timeIntervalSince(u.speechEnd),
                          transcribeSeconds: t?.transcribeSeconds ?? -1,
                          engineStartSeconds: (ptt.capture as? MicCapture)?.engineStartSeconds,
                          peak: peak, rms: rms, viaTap: viaTap,
                          firstSampleSeconds: mic.firstSampleSeconds,
                          firstWordOK: CommandText.tokens(ref).first == CommandText.tokens(text).first,
                          leadSeconds: lead)
            rows.append(row)
            print(String(format: "[live] vol %d %-8@ %@ first %@ firstSample %.3fs acc %.2f played %.2fs captured %.2fs release->text %.3fs peak %.3f  ref=%@  got=%@",
                         volume, voice, row.exactMatch ? "OK  " : "MISS", row.firstWordOK == true ? "ok" : "LOST",
                         mic.firstSampleSeconds ?? -1, row.wordAccuracy, played, u.seconds,
                         row.releaseToTranscriptSeconds, peak, ref, text))
            spin(0.4)
        }

        let n = Double(max(rows.count, 1))
        let summary: [String: Double] = [
            "volume": Double(volume), "n": Double(rows.count),
            "exact": Double(rows.filter(\.exactMatch).count),
            "meanWordAccuracy": rows.map(\.wordAccuracy).reduce(0, +) / n,
            "meanReleaseToTranscript": rows.map(\.releaseToTranscriptSeconds).reduce(0, +) / n,
            "maxReleaseToTranscript": rows.map(\.releaseToTranscriptSeconds).max() ?? 0,
            "meanCapturedMinusPlayed": rows.map { $0.capturedSeconds - $0.playedSeconds }.reduce(0, +) / n,
            "meanPeak": Double(rows.map(\.peak).reduce(0, +)) / n,
            "viaTap": Double(rows.filter(\.viaTap).count),
            "engineStartSeconds": rows.compactMap(\.engineStartSeconds).first ?? -1,
            "meanEngineStart": rows.compactMap(\.engineStartSeconds).reduce(0, +) / n,
            "meanFirstSample": rows.compactMap(\.firstSampleSeconds).reduce(0, +) / n,
            "maxFirstSample": rows.compactMap(\.firstSampleSeconds).max() ?? -1,
            "firstWordOK": Double(rows.filter { $0.firstWordOK == true }.count),
            "lead": lead ?? -1, "legacy": legacy ? 1 : 0,
        ]
        print("[live] summary \(summary.sorted { $0.key < $1.key }.map { "\($0.key)=\(String(format: "%.3f", $0.value))" }.joined(separator: " "))")
        struct Out: Codable { var date: Date; var summary: [String: Double]; var rows: [Row] }
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]; enc.dateEncodingStrategy = .iso8601
        let logs = VectorConfig.fromEnvironment().logsDirectory
        try? FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        try enc.encode(Out(date: Date(), summary: summary, rows: rows))
            .write(to: logs.appendingPathComponent("voice-live-vol\(volume)\(lead.map { "-lead\(Int($0 * 1000))" } ?? "")\(legacy ? "-legacy" : "").json"))
    }

    /// Press-to-first-sample for the old path (engine set up on every press) and the kept-ready path, and whether
    /// the input device runs (= orange indicator) outside a press. VECTOR_LIVE=1; holds the screen lock, no sound.
    func testMicStartLatency() throws {
        guard env["VECTOR_LIVE"] == "1" else { throw XCTSkip("set VECTOR_LIVE=1") }
        guard MicCapture.permission == .authorized else { throw XCTSkip("no Microphone permission") }
        try acquireLock()
        defer { releaseLock() }
        var report: [String: Double] = [:]
        for keepReady in [false, true] {
            let mic = MicCapture(keepReady: keepReady)
            if keepReady { try mic.prewarm() }
            spin(0.3)
            XCTAssertFalse(inputRunningSomewhere(), "mic must be off before the press (keepReady \(keepReady))")
            var starts: [Double] = [], firsts: [Double] = [], arrivals: [Double] = []
            for _ in 0..<8 {
                try mic.begin()
                spin(0.4)
                XCTAssertTrue(inputRunningSomewhere(), "mic should run while held")
                _ = mic.end()
                spin(0.3)
                XCTAssertFalse(inputRunningSomewhere(), "mic must be off after release (keepReady \(keepReady))")
                starts.append(mic.engineStartSeconds ?? -1)
                firsts.append(mic.firstSampleSeconds ?? -1)
                arrivals.append(mic.firstBufferArrivalSeconds ?? -1)
            }
            let tag = keepReady ? "ready" : "legacy"
            func stat(_ xs: [Double]) -> String {
                String(format: "first %.3f  mean(rest) %.3f  min %.3f  max %.3f", xs[0],
                       xs.dropFirst().reduce(0, +) / Double(xs.count - 1), xs.min()!, xs.max()!)
            }
            print("[mic] \(tag) begin() call:      \(stat(starts))")
            print("[mic] \(tag) press->first sample: \(stat(firsts))")
            print("[mic] \(tag) press->first buffer: \(stat(arrivals))")
            report["\(tag).beginCallMean"] = starts.dropFirst().reduce(0, +) / 7
            report["\(tag).firstSampleMean"] = firsts.dropFirst().reduce(0, +) / 7
            report["\(tag).firstBufferMean"] = arrivals.dropFirst().reduce(0, +) / 7
        }
        print("[mic] summary \(report.sorted { $0.key < $1.key }.map { "\($0.key)=\(String(format: "%.3f", $0.value))" }.joined(separator: " "))")
    }

    /// kAudioDevicePropertyDeviceIsRunningSomewhere of the default input: what drives the orange mic indicator.
    private func inputRunningSomewhere() -> Bool {
        var dev = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice,
                                              mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &dev)
        var running = UInt32(0)
        size = UInt32(MemoryLayout<UInt32>.size)
        addr.mSelector = kAudioDevicePropertyDeviceIsRunningSomewhere
        AudioObjectGetPropertyData(dev, &addr, 0, nil, &size, &running)
        return running != 0
    }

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

    // MARK: helpers

    private func postRightOption(down: Bool) {
        let src = CGEventSource(stateID: .hidSystemState)
        guard let e = CGEvent(keyboardEventSource: src, virtualKey: 61, keyDown: down) else { return }
        e.type = .flagsChanged
        e.flags = CGEventFlags(rawValue: down ? 0x80000 | 0x40 | 0x100 : 0x100)
        SyntheticInput.mark(e)
        e.post(tap: .cghidEventTap)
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

    private func idleSeconds() -> Double {
        let out = (try? shell("/bin/sh", ["-c", "ioreg -c IOHIDSystem | awk '/HIDIdleTime/ {print $NF/1000000000; exit}'"])) ?? "0"
        return Double(out.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
    }

    /// The screen lock, taken only when free and the human has been idle for over 60 s (waits up to 15 min).
    private func acquireLock() throws {
        let deadline = Date().addingTimeInterval(Double(env["VECTOR_VOICE_LOCK_WAIT"] ?? "900") ?? 900)
        while Date() < deadline {
            if idleSeconds() > 60,
               (try? FileManager.default.createDirectory(at: lockDir, withIntermediateDirectories: false)) != nil {
                try "voice\n".write(to: lockDir.appendingPathComponent("owner"), atomically: true, encoding: .utf8)
                return
            }
            Thread.sleep(forTimeInterval: 5)
        }
        throw XCTSkip("screen lock busy or user active for 15 min")
    }

    private func releaseLock() {
        try? FileManager.default.removeItem(at: lockDir.appendingPathComponent("owner"))
        try? FileManager.default.removeItem(at: lockDir.appendingPathComponent("volume.orig"))
        rmdir(lockDir.path)
    }

    private func osa(_ script: String) throws -> String {
        try shell("/usr/bin/osascript", ["-e", script]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func shell(_ exe: String, _ args: [String]) throws -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        let pipe = Pipe(); p.standardOutput = pipe
        try p.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }
}
