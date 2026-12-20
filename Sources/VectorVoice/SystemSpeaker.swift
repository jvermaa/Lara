import AVFoundation
import Foundation
import VectorCore

/// Spoken replies with the system voice (AVSpeechSynthesizer). `speak` returns when the utterance
/// finishes or is interrupted; a new `speak` or `stopSpeaking()` cuts off whatever is playing.
public final class SystemSpeaker: NSObject, Speaker, AVSpeechSynthesizerDelegate, @unchecked Sendable {
    private let synth = AVSpeechSynthesizer()
    private let lock = NSLock()
    private var waiting: [ObjectIdentifier: CheckedContinuation<Void, Never>] = [:]

    /// nil = the system default voice (Spoken Content setting).
    public var voice: AVSpeechSynthesisVoice?
    public var rate: Float = AVSpeechUtteranceDefaultSpeechRate
    /// 0...1. Tests use 0 so nothing is heard.
    public var volume: Float = 1
    /// Interrupt the current utterance when a new one starts (otherwise they queue).
    public var interruptOnSpeak = true

    public private(set) var lastStartedAt: Date?

    public init(voiceIdentifier: String? = ProcessInfo.processInfo.environment["VECTOR_VOICE_ID"]) {
        super.init()
        if let id = voiceIdentifier { voice = AVSpeechSynthesisVoice(identifier: id) }
        synth.delegate = self
    }

    public var isSpeaking: Bool { synth.isSpeaking }

    public func speak(_ text: String) async {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if interruptOnSpeak && synth.isSpeaking { synth.stopSpeaking(at: .immediate) }
        let u = AVSpeechUtterance(string: trimmed)
        u.voice = voice
        u.rate = rate
        u.volume = volume
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            lock.lock(); waiting[ObjectIdentifier(u)] = c; lock.unlock()
            lastStartedAt = Date()
            synth.speak(u)
            // Watchdog: never hang the caller if the synthesizer drops a delegate callback.
            let limit = 10 + Double(trimmed.count) / 5
            DispatchQueue.global().asyncAfter(deadline: .now() + limit) { [weak self] in self?.resume(u) }
        }
    }

    public func stopSpeaking() {
        synth.stopSpeaking(at: .immediate)
    }

    private func resume(_ u: AVSpeechUtterance) {
        lock.lock(); let c = waiting.removeValue(forKey: ObjectIdentifier(u)); lock.unlock()
        c?.resume()
    }

    public func speechSynthesizer(_ s: AVSpeechSynthesizer, didFinish u: AVSpeechUtterance) { resume(u) }
    public func speechSynthesizer(_ s: AVSpeechSynthesizer, didCancel u: AVSpeechUtterance) { resume(u) }
}
