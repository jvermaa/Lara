import Foundation

public enum ModelTier: String, Codable, Sendable { case full, lite }

public enum VectorError: Error, CustomStringConvertible, Sendable {
    case notImplemented(String)
    case badAction(String)
    case modelNotFound(String)
    case serverFailed(String)
    case permission(String)
    case timeout(String)
    case blocked(String)
    case other(String)

    public var description: String {
        switch self {
        case .notImplemented(let s): return "not implemented: \(s)"
        case .badAction(let s): return "bad action: \(s)"
        case .modelNotFound(let s): return "model not found: \(s)"
        case .serverFailed(let s): return "model server failed: \(s)"
        case .permission(let s): return "permission needed: \(s)"
        case .timeout(let s): return "timed out: \(s)"
        case .blocked(let s): return "blocked: \(s)"
        case .other(let s): return s
        }
    }
}

/// Paths and settings. Every field has an environment override (VECTOR_*).
public struct VectorConfig: Codable, Equatable, Sendable {
    public var repoRoot: URL             // the folder that holds app/, vendor/, bench/
    public var tier: ModelTier
    public var modelPath: String?        // explicit GGUF path; otherwise found in the Hugging Face cache
    public var mmprojPath: String
    public var serverBinary: String
    public var host: String              // always loopback
    public var port: Int
    public var contextTokens: Int
    public var resetAtTokens: Int        // reset to the prefix and resend the screen near this
    public var maxSteps: Int             // act/check/continue limit
    public var maxRetries: Int           // per-step retry limit
    public var logsDirectory: URL
    public var tempDirectory: URL

    public static let fullModelRepo = "models--lmstudio-community--Qwen3.6-35B-A3B-GGUF"
    public static let fullModelFile = "Qwen3.6-35B-A3B-Q4_K_M.gguf"
    public static let liteModelRepo = "models--lmstudio-community--Qwen3.5-4B-GGUF"
    public static let liteModelFile = "Qwen3.5-4B-Q4_K_M.gguf"
    public static let mmprojFile = "mmproj-Qwen3.6-35B-A3B-BF16.gguf"

    public init(repoRoot: URL, tier: ModelTier = .full, modelPath: String? = nil, mmprojPath: String? = nil,
                serverBinary: String? = nil, host: String = "127.0.0.1", port: Int = 8791,
                contextTokens: Int = 16384, resetAtTokens: Int = 15000, maxSteps: Int = 8, maxRetries: Int = 2,
                logsDirectory: URL? = nil, tempDirectory: URL? = nil) {
        self.repoRoot = repoRoot; self.tier = tier; self.modelPath = modelPath
        let app = repoRoot.appendingPathComponent("app")
        self.mmprojPath = mmprojPath ?? app.appendingPathComponent("models/\(Self.mmprojFile)").path
        self.serverBinary = serverBinary ?? repoRoot.appendingPathComponent("vendor/llama.cpp/build/bin/llama-server").path
        self.host = host; self.port = port; self.contextTokens = contextTokens; self.resetAtTokens = resetAtTokens
        self.maxSteps = maxSteps; self.maxRetries = maxRetries
        self.logsDirectory = logsDirectory ?? app.appendingPathComponent("logs")
        self.tempDirectory = tempDirectory ?? app.appendingPathComponent("tmp")
    }

    /// Walk up from a starting folder until one holds `app/Package.swift`.
    public static func findRepoRoot(from start: URL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)) -> URL {
        var dir = start.standardizedFileURL
        for _ in 0..<8 {
            if FileManager.default.fileExists(atPath: dir.appendingPathComponent("app/Package.swift").path) { return dir }
            if FileManager.default.fileExists(atPath: dir.appendingPathComponent("Package.swift").path),
               dir.lastPathComponent == "app" { return dir.deletingLastPathComponent() }
            dir = dir.deletingLastPathComponent()
        }
        // Fall back to the source checkout this file was compiled from: .../app/Sources/VectorCore/Config.swift
        return URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
    }

    /// Defaults plus VECTOR_ROOT, VECTOR_TIER (full|lite), VECTOR_MODEL, VECTOR_MMPROJ, VECTOR_SERVER_BIN,
    /// VECTOR_PORT, VECTOR_CTX, VECTOR_RESET_AT, VECTOR_MAX_STEPS, VECTOR_MAX_RETRIES, VECTOR_LOGS, VECTOR_TMP.
    public static func fromEnvironment(_ env: [String: String] = ProcessInfo.processInfo.environment) -> VectorConfig {
        let root = env["VECTOR_ROOT"].map { URL(fileURLWithPath: $0) } ?? findRepoRoot()
        var c = VectorConfig(repoRoot: root, tier: ModelTier(rawValue: env["VECTOR_TIER"] ?? "") ?? .full,
                             modelPath: env["VECTOR_MODEL"], mmprojPath: env["VECTOR_MMPROJ"],
                             serverBinary: env["VECTOR_SERVER_BIN"])
        if let p = env["VECTOR_PORT"].flatMap(Int.init) { c.port = p }
        if let n = env["VECTOR_CTX"].flatMap(Int.init) { c.contextTokens = n; c.resetAtTokens = min(c.resetAtTokens, n - 1400) }
        if let n = env["VECTOR_RESET_AT"].flatMap(Int.init) { c.resetAtTokens = n }
        if let n = env["VECTOR_MAX_STEPS"].flatMap(Int.init) { c.maxSteps = n }
        if let n = env["VECTOR_MAX_RETRIES"].flatMap(Int.init) { c.maxRetries = n }
        if let p = env["VECTOR_LOGS"] { c.logsDirectory = URL(fileURLWithPath: p) }
        if let p = env["VECTOR_TMP"] { c.tempDirectory = URL(fileURLWithPath: p) }
        return c
    }

    public var baseURL: URL { URL(string: "http://\(host):\(port)")! }

    /// The GGUF to load: the explicit path, else the newest snapshot in the Hugging Face cache.
    public func resolvedModelPath(home: URL = FileManager.default.homeDirectoryForCurrentUser) throws -> String {
        if let p = modelPath {
            guard FileManager.default.fileExists(atPath: p) else { throw VectorError.modelNotFound(p) }
            return p
        }
        let (repo, file) = tier == .full ? (Self.fullModelRepo, Self.fullModelFile) : (Self.liteModelRepo, Self.liteModelFile)
        let snaps = home.appendingPathComponent(".cache/huggingface/hub/\(repo)/snapshots")
        let dirs = (try? FileManager.default.contentsOfDirectory(atPath: snaps.path)) ?? []
        for d in dirs.sorted().reversed() {
            let p = snaps.appendingPathComponent(d).appendingPathComponent(file).path
            if FileManager.default.fileExists(atPath: p) { return p }
        }
        throw VectorError.modelNotFound("\(file) under \(snaps.path)")
    }

    public var hasMmproj: Bool { FileManager.default.fileExists(atPath: mmprojPath) }
}
