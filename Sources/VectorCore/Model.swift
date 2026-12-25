import Foundation

/// Per-stage timings of one model call, in seconds.
public struct StageTimings: Codable, Equatable, Sendable {
    public var promptTokens: Int        // tokens in the whole prompt
    public var cachedTokens: Int        // of which reused from the cache
    public var newTokens: Int           // actually evaluated this call
    public var outputTokens: Int
    public var firstTokenSeconds: Double
    public var totalSeconds: Double

    public init(promptTokens: Int = 0, cachedTokens: Int = 0, newTokens: Int = 0, outputTokens: Int = 0,
                firstTokenSeconds: Double = 0, totalSeconds: Double = 0) {
        self.promptTokens = promptTokens; self.cachedTokens = cachedTokens; self.newTokens = newTokens
        self.outputTokens = outputTokens; self.firstTokenSeconds = firstTokenSeconds; self.totalSeconds = totalSeconds
    }
}

public enum TurnRole: String, Codable, Sendable { case system, user, assistant }

/// One entry of the append-only log that follows the fixed prefix.
public struct Turn: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable { case screen, delta, command, action, result, note }
    public var role: TurnRole
    public var kind: Kind
    public var text: String
    public init(role: TurnRole, kind: Kind, text: String) { self.role = role; self.kind = kind; self.text = text }
}

public struct Completion: Sendable {
    public var action: Action
    public var rawText: String
    public var timings: StageTimings
    public init(action: Action, rawText: String, timings: StageTimings) {
        self.action = action; self.rawText = rawText; self.timings = timings
    }
}

/// A conversation with the loaded model: fixed cached prefix, then an append-only log.
public protocol ModelSession: AnyObject {
    /// System prompt + tool schema + user profile. Set once, never edited.
    var prefix: String { get }
    /// Tokens currently in context (prefix + log).
    var tokensUsed: Int { get }
    var contextLimit: Int { get }
    /// True when the next turn should be preceded by `reset` + a fresh full screen.
    var needsReset: Bool { get }

    /// Load the prefix into the server's cache. Call once after the server is up.
    func warmUp() async throws -> StageTimings
    /// Append to the log without generating. With `prefill` true the tokens are pushed into
    /// the server cache now (background sync), so the next completion only pays for what is new.
    func appendTurn(_ turn: Turn, prefill: Bool) async throws
    /// Generate one grammar-constrained action from the log so far. The reply is appended to the log.
    func complete(grammar: String?, maxTokens: Int) async throws -> Completion
    /// Drop the log, keep the cached prefix.
    func reset() async throws

    /// True when this turn should be preceded by a reset (it would overflow the context).
    func needsReset(before turn: Turn) -> Bool
    /// Reset in the middle of a command: the command and its steps are kept.
    func resetKeepingCommand() async throws
    /// Returns when the model has finished reading everything pushed so far.
    func waitForModelIdle() async
    /// Drop the background pushes not started yet (returns once the piece in flight is done).
    func cancelBackgroundPush() async
}

/// For sessions with no context limit of their own and no background pushes (mocks).
public extension ModelSession {
    func needsReset(before turn: Turn) -> Bool { false }
    func resetKeepingCommand() async throws { try await reset() }
    func waitForModelIdle() async {}
    func cancelBackgroundPush() async {}
}

/// Owns the llama-server child process (127.0.0.1 only).
public protocol ModelServer: AnyObject {
    var isRunning: Bool { get }
    var baseURL: URL { get }
    /// Start if needed and wait until it answers health checks. Returns seconds to ready.
    func start() async throws -> Double
    func stop()
}
