import Foundation

public struct Transcript: Codable, Equatable, Sendable {
    public var text: String
    public var audioSeconds: Double      // length of the audio
    public var transcribeSeconds: Double // time spent recognising
    public var engine: String            // "parakeet", "speechanalyzer"
    public init(text: String, audioSeconds: Double, transcribeSeconds: Double, engine: String) {
        self.text = text; self.audioSeconds = audioSeconds
        self.transcribeSeconds = transcribeSeconds; self.engine = engine
    }
}

/// On-device speech recognition.
public protocol Transcriber: AnyObject {
    /// Load models so the first real command is not slow.
    func prepare() async throws
    func transcribe(file: URL) async throws -> Transcript
    /// 16 kHz mono float samples (push-to-talk buffer).
    func transcribe(samples: [Float], sampleRate: Double) async throws -> Transcript
}

/// Spoken replies with the system voice.
public protocol Speaker: AnyObject {
    func speak(_ text: String) async
    func stopSpeaking()
}

/// Push-to-talk: hold the hotkey, speak, release.
public protocol PushToTalk: AnyObject {
    /// `onSpeechEnd` fires at key release with the recorded samples (16 kHz mono).
    func start(onSpeechStart: @escaping () -> Void, onSpeechEnd: @escaping ([Float]) -> Void) throws
    func stop()
}
