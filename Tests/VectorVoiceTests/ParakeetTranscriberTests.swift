import Foundation
import XCTest
import VectorCore
@testable import VectorVoice

/// Runs only when the Parakeet models are on disk (or VECTOR_VOICE_DOWNLOAD=1 lets the first run fetch them),
/// so `swift test` stays green on a machine without them.
final class ParakeetTranscriberTests: XCTestCase {
    static let commands: [String] = [
        "open Safari",
        "click the Save button",
        "move my three pm meeting to four",
        "scroll down",
        "play the Internet Songs playlist",
        "reply to the last email from Anna",
        "set the volume to fifty percent",
        "go back to the previous page",
        "create a new note called groceries",
        "search the web for weather in Berlin",
        "close this window",
        "open the second tab",
    ]

    private func transcriberOrSkip() throws -> ParakeetTranscriber {
        let t = ParakeetTranscriber(allowDownload: ProcessInfo.processInfo.environment["VECTOR_VOICE_DOWNLOAD"] == "1")
        if !t.modelsAvailable && !t.allowDownload {
            throw XCTSkip("Parakeet models not at \(t.modelDirectory.path); run once with VECTOR_VOICE_DOWNLOAD=1")
        }
        return t
    }

    struct Row: Codable {
        var reference: String
        var voice: String
        var transcript: String
        var normalized: String
        var wordAccuracy: Double
        var exactMatch: Bool
        var audioSeconds: Double
        var transcribeSeconds: Double
        var secondsPerAudioSecond: Double
        var cold: Bool
    }

    /// Cold (first call after load, no warm-up) and warm latency plus word accuracy on `say` audio.
    func testBenchmarkCommands() async throws {
        let t = try transcriberOrSkip()
        let voices: [String?] = [nil, "Samantha", "Daniel"].filter { v in v == nil || Self.voiceInstalled(v!) }
        var files: [(String, String, URL)] = []
        for (i, c) in Self.commands.enumerated() {
            for v in voices { files.append((c, v ?? "default", try VoiceFixtures.say(c, name: "cmd\(i)", voice: v))) }
        }

        let t0 = Date()
        try await t.load()
        let loadSeconds = Date().timeIntervalSince(t0)

        var rows: [Row] = []
        for (idx, (ref, voice, url)) in files.enumerated() {
            let tr = try await t.transcribe(file: url)
            let acc = CommandText.wordAccuracy(reference: ref, hypothesis: tr.text)
            rows.append(Row(reference: ref, voice: voice, transcript: tr.text, normalized: CommandText.normalize(tr.text),
                            wordAccuracy: acc, exactMatch: CommandText.matches(ref, tr.text),
                            audioSeconds: tr.audioSeconds, transcribeSeconds: tr.transcribeSeconds,
                            secondsPerAudioSecond: tr.transcribeSeconds / tr.audioSeconds, cold: idx == 0))
        }
        // Repeat the first file warm so cold vs warm compares the same audio.
        let again = try await t.transcribe(file: files[0].2)

        let warm = rows.dropFirst()
        let meanAcc = rows.map(\.wordAccuracy).reduce(0, +) / Double(rows.count)
        let exact = rows.filter(\.exactMatch).count
        let warmMean = warm.map(\.transcribeSeconds).reduce(0, +) / Double(warm.count)
        let warmPerSec = warm.map(\.secondsPerAudioSecond).reduce(0, +) / Double(warm.count)
        let warmMax = warm.map(\.transcribeSeconds).max() ?? 0
        let summary: [String: Double] = [
            "loadSeconds": loadSeconds, "coldFirstSeconds": rows[0].transcribeSeconds,
            "coldFirstAudioSeconds": rows[0].audioSeconds, "sameFileWarmSeconds": again.transcribeSeconds,
            "warmMeanSeconds": warmMean, "warmMaxSeconds": warmMax, "warmSecondsPerAudioSecond": warmPerSec,
            "meanWordAccuracy": meanAcc, "exactMatches": Double(exact), "files": Double(rows.count),
            "downloaded": t.downloaded ? 1 : 0, "modelBytes": Double(ParakeetTranscriber.diskBytes(at: t.modelDirectory)),
        ]
        for r in rows {
            print(String(format: "[voice] %@ %-9@ acc %.2f %.3fs/%.2fs  ref=%@  got=%@", r.cold ? "COLD" : "warm",
                         r.voice, r.wordAccuracy, r.transcribeSeconds, r.audioSeconds, r.reference, r.transcript))
        }
        print("[voice] summary \(summary.sorted { $0.key < $1.key }.map { "\($0.key)=\(String(format: "%.3f", $0.value))" }.joined(separator: " "))")

        let logs = VectorConfig.fromEnvironment().logsDirectory
        try? FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        struct Out: Codable { var date: Date; var summary: [String: Double]; var rows: [Row] }
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]; enc.dateEncodingStrategy = .iso8601
        let name = ProcessInfo.processInfo.environment["VECTOR_VOICE_BENCH_NAME"] ?? "voice-bench"
        try enc.encode(Out(date: Date(), summary: summary, rows: rows)).write(to: logs.appendingPathComponent("\(name).json"))

        XCTAssertGreaterThan(meanAcc, 0.85)
        XCTAssertLessThan(warmMean, 1.0)
    }

    func testPrepareThenSamplesAndWav() async throws {
        let t = try transcriberOrSkip()
        try await t.prepare()
        XCTAssertNotNil(t.warmupSeconds)
        let aiff = try VoiceFixtures.say("move my three pm meeting to four", name: "cmd2")
        let wav = try VoiceFixtures.wav16k(from: aiff)
        let fromWav = try await t.transcribe(file: wav)
        XCTAssertTrue(CommandText.matches(fromWav.text, "move my three pm meeting to four"), fromWav.text)
        // The push-to-talk path: 16 kHz samples straight in.
        let samples16k = try AudioConversion.readFile(aiff)
        let r = try await t.transcribe(samples: samples16k, sampleRate: 16_000)
        XCTAssertEqual(r.engine, "parakeet")
        XCTAssertTrue(CommandText.matches(r.text, "move my three pm meeting to four"), r.text)
        // Very short / silent input must not throw.
        let silent = try await t.transcribe(samples: [Float](repeating: 0, count: 1_600), sampleRate: 16_000)
        print("[voice] prepare: load \(t.loadSeconds ?? -1) s, warm-up \(t.warmupSeconds ?? -1) s; wav: \(fromWav.text); silence: '\(silent.text)'")
    }

    static func voiceInstalled(_ name: String) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        p.arguments = ["-v", "?"]
        let pipe = Pipe(); p.standardOutput = pipe
        guard (try? p.run()) != nil else { return false }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(decoding: data, as: UTF8.self).split(separator: "\n").contains { $0.hasPrefix(name + " ") }
    }
}
