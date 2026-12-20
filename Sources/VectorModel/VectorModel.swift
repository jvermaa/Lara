import Foundation
import VectorCore

public enum VectorModelInfo {
    public static let name = "VectorModel"
}

/// The model side of the core loop: one server, one session.
///
///     let model = ModelRuntime(config: .fromEnvironment(), profile: "Name: ...")
///     try await model.start()                       // adopts a running server or spawns one, then warms the prefix
///     let c = try await model.session.decide(command: "open the downloads folder", screen: snapshot)
///
/// "Lite" is the same code with `config.tier = .lite` (or VECTOR_TIER=lite): the 4B GGUF, no vision projector.
public final class ModelRuntime: @unchecked Sendable {
    public let config: VectorConfig
    public let server: LlamaServer
    public let session: LlamaSession

    public init(config: VectorConfig = .fromEnvironment(), profile: String = "") {
        self.config = config
        self.server = LlamaServer(config: config)
        self.session = LlamaSession(config: config, profile: profile, server: server)
    }

    /// Server up, prefix cached. Returns seconds until the server was ready and the warm-up timings.
    @discardableResult
    public func start() async throws -> (readySeconds: Double, warmUp: StageTimings) {
        let ready = try await server.start()
        let warm = try await session.warmUp()
        return (ready, warm)
    }

    public func stop() { server.stop() }

    /// A runtime for the other tier. The current server is stopped first (even an adopted one):
    /// only one model may be loaded at a time. Call `start()` on the result.
    public func switching(to tier: ModelTier, profile: String = "") -> ModelRuntime {
        guard tier != config.tier else { return self }
        server.stopIncludingAdopted()
        var c = config
        c.tier = tier
        c.modelPath = nil
        return ModelRuntime(config: c, profile: profile)
    }
}
