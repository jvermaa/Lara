import Foundation
import VectorCore

/// What the server reported for one call, beyond `StageTimings`.
public struct ServerTimings: Codable, Equatable, Sendable {
    public var promptMs: Double = 0             // time spent evaluating new prompt tokens
    public var predictedMs: Double = 0          // time spent generating
    public var promptPerSecond: Double = 0
    public var predictedPerSecond: Double = 0
    public var stopType: String = ""            // "eos", "limit", "word"
}

/// Did the server reuse what it should have? Checked on every call from its evaluated-token count.
public struct CacheReuse: Codable, Equatable, Sendable {
    public var expectedCached: Int      // tokens the session believes are already in the server's cache
    public var actualCached: Int        // tokens the server says it reused
    public var evaluated: Int           // tokens the server actually evaluated
    public var ok: Bool                 // actualCached is within a few tokens of expectedCached
}

/// One raw /completion result.
struct RawCompletion {
    var content: String
    var timings: StageTimings
    var server: ServerTimings
}

/// Minimal streaming client for llama-server's raw /completion endpoint.
struct LlamaClient: Sendable {
    let baseURL: URL
    private static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 120
        c.waitsForConnectivity = false
        c.httpMaximumConnectionsPerHost = 2
        return URLSession(configuration: c)
    }()

    static func body(prompt: String, grammar: String?, maxTokens: Int) -> [String: Any] {
        var b: [String: Any] = ["prompt": prompt, "n_predict": maxTokens, "cache_prompt": true,
                                "temperature": 0, "stream": true, "id_slot": 0]
        if let g = grammar, !g.isEmpty { b["grammar"] = g }
        return b
    }

    func complete(prompt: String, grammar: String?, maxTokens: Int) async throws -> RawCompletion {
        var req = URLRequest(url: baseURL.appendingPathComponent("completion"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: Self.body(prompt: prompt, grammar: grammar, maxTokens: maxTokens))
        let t0 = Date()
        let bytes: URLSession.AsyncBytes, resp: URLResponse
        do { (bytes, resp) = try await Self.session.bytes(for: req) }
        catch { throw VectorError.serverFailed("no answer from \(baseURL.absoluteString): \(error.localizedDescription)") }
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        var content = "", firstToken: Double?, final: [String: Any]?, errorText = ""
        for try await line in bytes.lines {
            guard status == 200 else { errorText += line; continue }
            guard line.hasPrefix("data: "), let data = line.dropFirst(6).data(using: .utf8),
                  let ev = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            if let err = ev["error"] { throw VectorError.serverFailed("server error: \(err)") }
            if let piece = ev["content"] as? String, !piece.isEmpty {
                if firstToken == nil { firstToken = Date().timeIntervalSince(t0) }
                content += piece
            }
            if ev["stop"] as? Bool == true { final = ev }
        }
        guard status == 200 else { throw VectorError.serverFailed("HTTP \(status): \(errorText.prefix(300))") }
        guard let final else { throw VectorError.serverFailed("stream ended without a final event") }
        let total = Date().timeIntervalSince(t0)
        return Self.result(content: content, final: final, firstToken: firstToken ?? total, total: total)
    }

    /// Build timings from the final event. `cache_n` = reused, `prompt_n` = evaluated now.
    static func result(content: String, final: [String: Any], firstToken: Double, total: Double) -> RawCompletion {
        let tm = final["timings"] as? [String: Any] ?? [:]
        func num(_ k: String) -> Double { (tm[k] as? NSNumber)?.doubleValue ?? 0 }
        let cached = Int(num("cache_n")), new = Int(num("prompt_n"))
        let timings = StageTimings(promptTokens: cached + new, cachedTokens: cached, newTokens: new,
                                   outputTokens: Int(num("predicted_n")), firstTokenSeconds: firstToken, totalSeconds: total)
        let server = ServerTimings(promptMs: num("prompt_ms"), predictedMs: num("predicted_ms"),
                                   promptPerSecond: num("prompt_per_second"), predictedPerSecond: num("predicted_per_second"),
                                   stopType: final["stop_type"] as? String ?? "")
        return RawCompletion(content: content, timings: timings, server: server)
    }
}

/// A conversation with the loaded model: fixed prefix (system prompt, tool schema, user profile),
/// then an append-only log, sent as raw text to /completion with the server's prompt cache on.
public final class LlamaSession: ModelSession, @unchecked Sendable {
    public let prefix: String
    public let contextLimit: Int
    public let resetAtTokens: Int
    /// Used when `complete` is given no grammar: every action, any ref.
    public let defaultGrammar: String
    /// Tokens the reused count may fall short by before a call counts as a cache miss
    /// (the server always re-evaluates the last few tokens of a matching prompt).
    public static let reuseSlack = 16
    /// Size of one piece of a background push; 0 = one call for everything pending (the default).
    /// Whole pushes are fastest when the pushed text is still wanted: a command that arrives meanwhile needs
    /// all of it evaluated anyway. Pieces cost about 0.14 s each but bound how long a cancel, a reset or a
    /// command waits for text that is being dropped: 512 bytes is about 220 tokens, 0.5-0.6 s.
    public var backgroundChunkBytes = 0

    private let client: LlamaClient
    private let server: ModelServer?
    private let lock = NSLock()
    private var log: PromptLog
    private var tail: Task<Void, Never>?        // serialises calls to the single slot
    // What the server's slot is believed to hold after our last call, and its token count.
    private var serverText = ""
    private var serverTokens = 0
    private var serverOutputTokens = 0
    private var prefixTokenCount = 0            // measured at warm-up (0 = not yet measured)
    private var _lastTimings = StageTimings()
    private var _lastServer = ServerTimings()
    private var _lastReuse: CacheReuse?
    private var _lastResetReuse: CacheReuse?
    private var _misses = 0
    private var _calls = 0
    private var _resets = 0
    private var _forcedResets = 0
    private var pushEpoch = 0
    private var _pushCancels = 0

    /// - profile: stable facts about the user; part of the fixed prefix.
    /// - server: if given, it is (re)started when a call finds nothing listening.
    public init(config: VectorConfig = .fromEnvironment(), profile: String = "",
                systemText: String = ModelPrompt.systemText, server: ModelServer? = nil) {
        self.prefix = ModelPrompt.prefix(profile: profile, systemText: systemText)
        self.contextLimit = config.contextTokens
        self.resetAtTokens = config.resetAtTokens
        self.defaultGrammar = ActionGrammar.full
        self.client = LlamaClient(baseURL: config.baseURL)
        self.server = server
        self.log = PromptLog(prefix: prefix)
    }

    // MARK: state

    /// Tokens in context: the server's count for what it has seen, plus an estimate for text not yet sent.
    public var tokensUsed: Int {
        lock.withLock {
            let text = log.textSoFar
            if !serverText.isEmpty, text.hasPrefix(serverText) {
                return serverTokens + serverOutputTokens + Self.estimateTokens(text.utf8.count - serverText.utf8.count)
            }
            let p = prefixTokenCount > 0 ? prefixTokenCount : Self.estimateTokens(prefix.utf8.count)
            return p + Self.estimateTokens(log.body.utf8.count)
        }
    }
    public var needsReset: Bool { tokensUsed >= resetAtTokens || !fits(appending: "", replyTokens: Self.replyReserve) }
    /// Tokens kept free for the reply and the closing markers.
    public static let replyReserve = 160
    /// Would the context still hold the log plus this text plus a reply? (Conservative estimate.)
    public func fits(appending text: String, replyTokens: Int = LlamaSession.replyReserve) -> Bool {
        tokensUsed + Self.estimateTokens(text.utf8.count) + replyTokens + 16 <= contextLimit
    }
    /// True when this turn should be preceded by a reset: the reset point is passed, or the turn would not fit.
    public func needsReset(before turn: Turn) -> Bool {
        needsReset || !fits(appending: ModelPrompt.render(turn))
    }
    public var turns: [Turn] { lock.withLock { log.turns } }
    /// The exact text a completion would send now.
    public var promptText: String { lock.withLock { log.completionPrompt } }
    public var prefixTokens: Int { lock.withLock { prefixTokenCount } }
    public var lastTimings: StageTimings { lock.withLock { _lastTimings } }
    public var lastServerTimings: ServerTimings { lock.withLock { _lastServer } }
    /// Cache check of the most recent call.
    public var lastCacheReuse: CacheReuse? { lock.withLock { _lastReuse } }
    /// Cache check of the prefix re-sync after the last `reset()`: `ok` false means the prefix had to be re-read.
    public var lastResetReuse: CacheReuse? { lock.withLock { _lastResetReuse } }
    /// Calls where the server re-read tokens it should have had cached.
    public var cacheMissCount: Int { lock.withLock { _misses } }
    public var callCount: Int { lock.withLock { _calls } }
    public var resetCount: Int { lock.withLock { _resets } }
    /// Resets the session made itself because a whole screen would not have fitted.
    public var forcedResetCount: Int { lock.withLock { _forcedResets } }

    /// Screen lists run about 2 bytes per token (digits and brackets are single tokens); stay on the high side.
    static func estimateTokens(_ bytes: Int) -> Int { max(0, (bytes + 1) / 2) }

    // MARK: ModelSession

    public func warmUp() async throws -> StageTimings {
        try await serialized { [self] in
            let r = try await call(prompt: prefix, grammar: nil, maxTokens: 0, reply: false)
            lock.withLock { prefixTokenCount = r.timings.promptTokens }
            return r.timings
        }
    }

    public func appendTurn(_ turn: Turn, prefill: Bool) async throws {
        // A whole screen that would not fit replaces everything before it: drop the log here (keeping the
        // command in progress) instead of sending a prompt the server must refuse.
        if turn.kind == .screen, !fits(appending: ModelPrompt.render(turn)) {
            lock.withLock { log.resetKeepingCommand(); _resets += 1; _forcedResets += 1; pushEpoch += 1 }
        }
        lock.withLock { log.append(turn) }
        guard prefill else { return }
        // Background sync: push the text now; the next completion queues behind it and pays only for what is new.
        enqueueBackgroundPush()
    }

    /// What a background push has delivered so far.
    public struct BackgroundAppendState: Equatable, Sendable {
        /// Tokens the server holds for this session's text (its own count from the last finished call).
        public var tokensOnServer: Int
        /// Bytes of the log not sent yet (0 = the server has everything).
        public var bytesPending: Int
        /// Estimate of the tokens still to be evaluated.
        public var tokensPendingEstimate: Int
        public var isComplete: Bool { bytesPending == 0 }
    }

    public var backgroundAppendState: BackgroundAppendState {
        lock.withLock {
            let text = log.textSoFar
            let sent = text.hasPrefix(serverText) ? serverText.utf8.count : 0
            let pending = text.utf8.count - sent
            return BackgroundAppendState(tokensOnServer: sent > 0 ? serverTokens + serverOutputTokens : 0,
                                         bytesPending: pending, tokensPendingEstimate: Self.estimateTokens(pending))
        }
    }

    /// Stop background pushes: the pieces not yet started are dropped, and this returns once the piece in
    /// flight (at most `backgroundChunkBytes`) has finished. Everything the server evaluated stays cached and
    /// counted; the rest stays in the log and goes out with the next `complete`, or with `resumeBackgroundAppend()`.
    /// (The server cannot stop inside a piece: it finishes the batch it is decoding before it sees a cancel.)
    @discardableResult
    public func cancelBackgroundAppend() async -> BackgroundAppendState {
        let t: Task<Void, Never>? = lock.withLock { pushEpoch += 1; _pushCancels += 1; return tail }
        await t?.value
        return backgroundAppendState
    }

    /// Push whatever the server does not have yet, in the background (after a cancel, or a failed push).
    public func resumeBackgroundAppend() { enqueueBackgroundPush() }

    /// Calls to `cancelBackgroundAppend()`.
    public var backgroundCancelCount: Int { lock.withLock { _pushCancels } }

    private func enqueueBackgroundPush() {
        let epoch = lock.withLock { pushEpoch }
        enqueue { [self] in
            // Sent in pieces so that a command never waits for more than one piece, and so that a cancel
            // keeps what was evaluated. Several turns queued while a call ran go out with the first later call.
            while true {
                let next: String? = lock.withLock {
                    guard pushEpoch == epoch else { return nil }
                    return Self.nextPiece(of: log.textSoFar, after: serverText, prefix: prefix, maxBytes: backgroundChunkBytes)
                }
                guard let next else { return }
                guard (try? await call(prompt: next, grammar: nil, maxTokens: 0, reply: false)) != nil else { return }
            }
        }
    }

    /// The text to send next: what the server has, plus up to `maxBytes` more, cut after a line end when there is one.
    /// nil when there is nothing to add.
    static func nextPiece(of target: String, after sent: String, prefix: String, maxBytes: Int) -> String? {
        if target == sent { return nil }
        let base: Substring = target.hasPrefix(sent) && !sent.isEmpty ? target.prefix(sent.count)
            : (target.hasPrefix(prefix) && sent.hasPrefix(prefix) ? target.prefix(prefix.count) : target.prefix(0))
        let rest = target[base.endIndex...]
        if rest.isEmpty { return String(target) }
        if maxBytes <= 0 || rest.utf8.count <= maxBytes { return String(target) }
        var end = rest.utf8.index(rest.utf8.startIndex, offsetBy: maxBytes)
        while String.Index(end, within: rest) == nil { end = rest.utf8.index(before: end) }
        var cut = rest[..<end]
        if let nl = cut.lastIndex(of: "\n") { cut = rest[...nl] }
        if cut.isEmpty { cut = rest[..<end] }
        return String(base) + String(cut)
    }

    public func complete(grammar: String?, maxTokens: Int) async throws -> Completion {
        // A command has priority: background pieces not yet started are dropped (this call sends all of the text),
        // so it waits for at most the one piece in flight.
        lock.withLock { pushEpoch += 1 }
        return try await serialized { [self] in
            let prompt = lock.withLock { log.completionPrompt }
            let r = try await call(prompt: prompt, grammar: grammar ?? defaultGrammar, maxTokens: maxTokens, reply: true)
            let text = r.content.trimmingCharacters(in: .whitespacesAndNewlines)
            let action: Action
            do { action = try Action.parse(json: text) }
            catch {
                let why = r.server.stopType == "limit" ? "cut off at \(maxTokens) tokens" : "\(error)"
                throw VectorError.badAction("\(why): \(text.prefix(200))")
            }
            lock.withLock { log.appendReply(r.content) }
            return Completion(action: action, rawText: r.content, timings: r.timings)
        }
    }

    /// Drop the log, keep the cached prefix. When the reset is forced by the context limit (`needsReset`)
    /// and a command is still being worked on, the command and a one-line summary of its steps are kept,
    /// so the next reply is still chosen for that command. A reset at any other time drops everything.
    public func reset() async throws { try await reset(keepingCommand: needsReset) }

    /// - keepingCommand: carry the command in progress (if any) and its step summary across the reset.
    public func reset(keepingCommand: Bool) async throws {
        lock.withLock {
            if keepingCommand { log.resetKeepingCommand() } else { log.reset() }
            _resets += 1
            pushEpoch += 1                       // pieces of the dropped text that have not started are not sent
        }
        // Put the slot back on the bare prefix in the background. Usually the server still has it
        // (a few tokens evaluated); if its checkpoint for that point is gone the prefix is re-read
        // here, off the command path. `lastResetReuse` says which happened.
        enqueue { [self] in
            guard (try? await call(prompt: prefix, grammar: nil, maxTokens: 0, reply: false)) != nil else { return }
            lock.withLock { _lastResetReuse = _lastReuse }
        }
    }

    // MARK: conveniences

    /// Grammar-constrained reply limited to the refs on screen now (nil = any ref).
    public func complete(refs: [Int]?, allowed: Set<String>? = nil, maxTokens: Int = 96) async throws -> Completion {
        try await complete(grammar: ActionGrammar.build(refs: refs, allowed: allowed), maxTokens: maxTokens)
    }

    /// One step: reset if near the limit, send the full screen if the log is empty (else `delta`),
    /// add the command, and return the action. Refs are limited to `screen.targets`.
    public func decide(command: String?, screen: ScreenSnapshot?, delta: ScreenDelta? = nil,
                       allowed: Set<String>? = nil, maxTokens: Int = 96) async throws -> Completion {
        if needsReset { try await reset() }
        let hasScreen = turns.contains { $0.kind == .screen }
        if let screen, !hasScreen {
            try await appendTurn(Turn(role: .user, kind: .screen, text: screen.compactText), prefill: false)
        } else if let delta, !delta.isEmpty {
            try await appendTurn(Turn(role: .user, kind: .delta, text: delta.compactText), prefill: false)
        }
        if let command { try await appendTurn(Turn(role: .user, kind: .command, text: command), prefill: false) }
        return try await complete(refs: screen?.targets.map(\.ref), allowed: allowed, maxTokens: maxTokens)
    }

    /// Wait until background prefills have finished.
    public func waitForPrefill() async {
        let t = lock.withLock { tail }
        await t?.value
    }

    // MARK: internals

    private func enqueue(_ op: @escaping @Sendable () async -> Void) {
        lock.withLock {
            let prev = tail
            tail = Task { await prev?.value; await op() }
        }
    }

    private func serialized<T>(_ op: @escaping () async throws -> T) async throws -> T {
        let task: Task<T, Error> = lock.withLock {
            let prev = tail
            let t = Task { () throws -> T in await prev?.value; return try await op() }
            tail = Task { _ = try? await t.value }
            return t
        }
        return try await task.value
    }

    /// One server call plus the cache bookkeeping. Runs only inside the serial queue.
    private func call(prompt: String, grammar: String?, maxTokens: Int, reply: Bool) async throws -> RawCompletion {
        let expected: Int = lock.withLock {
            if !serverText.isEmpty, prompt.hasPrefix(serverText) { return serverTokens }
            if prefixTokenCount > 0, serverText.hasPrefix(prefix), prompt.hasPrefix(prefix) { return prefixTokenCount }
            return 0
        }
        var r: RawCompletion
        do { r = try await client.complete(prompt: prompt, grammar: grammar, maxTokens: maxTokens) }
        catch let e as VectorError {
            // Nothing listening: bring the server up once and try again.
            guard case .serverFailed(let m) = e, m.hasPrefix("no answer"), let server else { throw e }
            _ = try await server.start()
            r = try await client.complete(prompt: prompt, grammar: grammar, maxTokens: maxTokens)
        }
        lock.withLock {
            // Generated tokens are in the cache too, but re-tokenised text can differ by a few: count the prompt only.
            serverText = prompt + (reply ? r.content : "")
            serverTokens = r.timings.promptTokens
            serverOutputTokens = reply ? r.timings.outputTokens : 0
            let ok = r.timings.cachedTokens >= expected - Self.reuseSlack
            _lastReuse = CacheReuse(expectedCached: expected, actualCached: r.timings.cachedTokens,
                                    evaluated: r.timings.newTokens, ok: ok)
            if !ok { _misses += 1 }
            _calls += 1
            _lastTimings = r.timings
            _lastServer = r.server
        }
        return r
    }
}
