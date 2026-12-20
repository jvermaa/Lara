import AVFoundation
import FluidAudio
import Foundation
import VectorCore

/// On-device speech recognition with NVIDIA Parakeet TDT 0.6B (v3, int8 encoder) through FluidAudio (Core ML / ANE).
///
/// Models live in FluidAudio's default cache
/// (`~/Library/Application Support/FluidAudio/Models/parakeet-tdt-0.6b-v3-coreml`). If they are already there,
/// FluidAudio's offline mode is switched on before loading, so nothing touches the network. Only when they
/// are missing and `allowDownload` is true are they fetched (once).
public final class ParakeetTranscriber: Transcriber, @unchecked Sendable {
    public let version: AsrModelVersion
    public let modelDirectory: URL
    public var allowDownload: Bool

    /// Seconds spent loading models (including a first-time download/compile) in the last load.
    public private(set) var loadSeconds: Double?
    /// Seconds the warm-up transcription took in `prepare()`.
    public private(set) var warmupSeconds: Double?
    public private(set) var downloaded = false

    private let lock = NSLock()
    private var loading: Task<AsrManager, Error>?

    public init(version: AsrModelVersion = .v3, modelDirectory: URL? = nil,
                allowDownload: Bool = ProcessInfo.processInfo.environment["VECTOR_VOICE_NO_DOWNLOAD"] == nil) {
        self.version = version
        self.modelDirectory = modelDirectory ?? AsrModels.defaultCacheDirectory(for: version)
        self.allowDownload = allowDownload
    }

    /// Models present on disk (no network needed).
    public var modelsAvailable: Bool { AsrModels.modelsExist(at: modelDirectory, version: version) }

    public static var defaultModelDirectory: URL { AsrModels.defaultCacheDirectory(for: .v3) }

    // MARK: Transcriber

    /// Load the models and run one short warm-up transcription so the first real command is fast.
    public func prepare() async throws {
        let manager = try await loadedManager()
        if warmupSeconds == nil {
            let t0 = Date()
            var state = TdtDecoderState.make(decoderLayers: version.decoderLayers)
            // 1 s of faint noise: exercises preprocessor, encoder, decoder and joint.
            var rng = SystemRandomNumberGenerator()
            let noise = (0..<16_000).map { _ in Float.random(in: -0.001...0.001, using: &rng) }
            _ = try await manager.transcribe(noise, decoderState: &state)
            warmupSeconds = Date().timeIntervalSince(t0)
        }
    }

    /// Load models without the warm-up (used to measure a cold first transcription).
    public func load() async throws { _ = try await loadedManager() }

    public func transcribe(file: URL) async throws -> Transcript {
        let samples = try AudioConversion.readFile(file)
        return try await transcribe(samples: samples, sampleRate: AudioConversion.targetSampleRate)
    }

    public func transcribe(samples: [Float], sampleRate: Double) async throws -> Transcript {
        let manager = try await loadedManager()
        var audio = try AudioConversion.resample(samples, from: sampleRate)
        let audioSeconds = Double(audio.count) / AudioConversion.targetSampleRate
        // FluidAudio rejects clips under 0.3 s; pad very short ones with silence.
        if audio.count < 8_000 { audio += [Float](repeating: 0, count: 8_000 - audio.count) }
        let t0 = Date()
        var state = TdtDecoderState.make(decoderLayers: version.decoderLayers)
        let result = try await manager.transcribe(audio, decoderState: &state)
        let secs = Date().timeIntervalSince(t0)
        return Transcript(text: result.text.trimmingCharacters(in: .whitespacesAndNewlines),
                          audioSeconds: audioSeconds, transcribeSeconds: secs, engine: "parakeet")
    }

    // MARK: Loading

    private func loadedManager() async throws -> AsrManager {
        let task: Task<AsrManager, Error> = lock.withLock {
            if let t = loading { return t }
            let t = Task { try await self.loadModels() }
            loading = t
            return t
        }
        do {
            return try await task.value
        } catch {
            lock.withLock { loading = nil }               // allow a retry after a failure
            throw error
        }
    }

    private func loadModels() async throws -> AsrManager {
        let t0 = Date()
        let models: AsrModels
        if modelsAvailable {
            ModelHub.offlineMode = true                  // never re-download or phone home
            models = try await AsrModels.load(from: modelDirectory, version: version)
        } else {
            guard allowDownload else {
                throw VectorError.modelNotFound("Parakeet models not found at \(modelDirectory.path) (download disabled)")
            }
            models = try await AsrModels.downloadAndLoad(to: modelDirectory, version: version)
            downloaded = true
        }
        let manager = AsrManager(config: .default)
        try await manager.loadModels(models)
        loadSeconds = Date().timeIntervalSince(t0)
        return manager
    }

    /// Size of the model folder on disk, in bytes.
    public static func diskBytes(at url: URL = defaultModelDirectory) -> Int64 {
        guard let e = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.totalFileAllocatedSizeKey])
        else { return 0 }
        var total: Int64 = 0
        for case let f as URL in e {
            total += Int64((try? f.resourceValues(forKeys: [.totalFileAllocatedSizeKey]))?.totalFileAllocatedSize ?? 0)
        }
        return total
    }
}
