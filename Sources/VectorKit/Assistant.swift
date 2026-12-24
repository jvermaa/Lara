import Foundation
import AppKit
import VectorActions
import VectorCore

/// The pieces the assistant is built from. Every field is a VectorCore protocol,
/// so tests swap in mocks and `Wiring.swift` supplies the real modules.
public struct AssistantParts {
    public var server: ModelServer?
    public var session: ModelSession
    public var watcher: ScreenWatcher
    public var executor: ActionExecutor
    public var safety: SafetyGate
    public var transcriber: Transcriber?
    public var speaker: Speaker?
    public var grammar: String?
    public var logger: TimelineLogger

    public init(server: ModelServer? = nil, session: ModelSession, watcher: ScreenWatcher, executor: ActionExecutor,
                safety: SafetyGate, transcriber: Transcriber? = nil, speaker: Speaker? = nil, grammar: String? = nil,
                logger: TimelineLogger) {
        self.server = server; self.session = session; self.watcher = watcher; self.executor = executor
        self.safety = safety; self.transcriber = transcriber; self.speaker = speaker; self.grammar = grammar
        self.logger = logger
    }
}

/// Runs jobs one at a time, in the order they were submitted.
final class SerialTasks: @unchecked Sendable {
    private let lock = NSLock()
    private var tail: Task<Void, Never>?

    func run<T: Sendable>(_ body: @escaping @Sendable () async -> T) async -> T {
        lock.lock()
        let prev = tail
        let t = Task<T, Never> { await prev?.value; return await body() }
        tail = Task { _ = await t.value }
        lock.unlock()
        return await t.value
    }

    func enqueue(_ body: @escaping @Sendable () async -> Void) {
        lock.lock()
        let prev = tail
        tail = Task { await prev?.value; await body() }
        lock.unlock()
    }
}

/// Facade that wires model, screen, actions, safety and voice together.
///
/// The screen is kept in the model's cache in the background: every focus, window or value change
/// reported by the watcher is appended to the session with `prefill` on, so when a command arrives
/// the model only has to read the command itself.
public final class Assistant: @unchecked Sendable {
    public let config: VectorConfig
    public let parts: AssistantParts

    /// Answers confirmation prompts. Nil: ask the safety gate (which asks the user).
    public var confirmHandler: ((String) async -> Bool)?
    /// Test hook: return a reason to refuse an action before it runs (e.g. "navigate only" in System Settings).
    public var actionVeto: ((Action, ScreenSnapshot?) -> String?)?
    /// Say replies aloud through the speaker.
    public var speakReplies = false
    /// Seconds to wait for the screen to change after an action.
    public var changeTimeout: TimeInterval = 1.0
    /// Runs the executor with the command known to it (the live wiring sets the executor's task-local command,
    /// which is how a press on a Finder item becomes "open" when the user said open).
    public var executeWithCommand: ((String, @Sendable () async -> ActionResult) async -> ActionResult)?
    private var currentCommand = ""
    private var commandInFlight: String?
    private var needsCleanStart = false
    /// Called when a command starts being worked on (after the command turn is sent).
    public var onCommandStart: (() -> Void)?
    /// Called after each executed action (the app shell shows progress with it; the stop test stops here).
    public var afterAction: ((ActionResult) -> Void)?
    /// Closes a menu the assistant left open (the live wiring uses the screen source's cancelOpenMenu).
    public var closeOpenMenu: (() -> Bool)?

    /// Every turn sent to the model, one JSON line each, in app/logs/turns.jsonl (git-ignored; real screen text).
    private let turnLogLock = NSLock()
    private func send(_ turn: Turn, prefill: Bool) async throws {
        let line: [String: Any] = ["time": Date().timeIntervalSince1970, "kind": "\(turn.kind)", "prefill": prefill,
                                   "command": currentCommand, "text": turn.text]
        if let d = try? JSONSerialization.data(withJSONObject: line), var str = String(data: d, encoding: .utf8) {
            str += "\n"
            let url = config.logsDirectory.appendingPathComponent("turns.jsonl")
            turnLogLock.lock()
            // Real screen text: keep at most 20 MB plus one older file.
            if let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int, size > 20_000_000 {
                let old = url.appendingPathExtension("1")
                try? FileManager.default.removeItem(at: old)
                try? FileManager.default.moveItem(at: url, to: old)
            }
            if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(str.data(using: .utf8)!); try? h.close() }
            else { try? str.data(using: .utf8)!.write(to: url) }
            turnLogLock.unlock()
        }
        try await parts.session.appendTurn(turn, prefill: prefill)
    }
    /// After an action changed the screen: how long to keep reading while it is still changing.
    public var settleAfterAction: TimeInterval = 1.5
    /// Diagnostic: force a screen re-read before each command instead of trusting the background sync.
    public var refreshBeforeCommand = false

    /// Builds a grammar limited to the refs on screen now (so the model cannot name a control that is not there).
    public var refsGrammar: (([Int]) -> String)?
    /// When set, a command is aborted before any action if the frontmost app is not in this list
    /// (something like Slack or Messages popped up during an unattended run). Compared lowercased.
    public var frontmostAllowlist: Set<String>?
    /// Called just before the safety gate is asked about an action: lets the wiring tell the gate what it cannot see
    /// in the snapshot (the URL of the browser's front tab).
    public var prepareGate: ((Action, ScreenSnapshot?) async -> Void)?
    /// Extra targets for a screen the accessibility tree describes poorly (the browser bridge). Called when a whole
    /// screen is about to be sent; what it returns is appended to that screen and stays valid until the window changes.
    public var augmentScreen: ((ScreenSnapshot) async -> [Target])?
    private var extra: (app: String, window: String, targets: [Target])?

    /// The screen as the model sees it: the watcher's snapshot plus any extra targets for the same window.
    public var effectiveScreen: ScreenSnapshot? {
        guard var s = parts.watcher.current else { return nil }
        if let e = extra, e.app == s.appName, e.window == s.windowTitle { s.targets += e.targets }
        return s
    }

    /// The control behind each ref-carrying action of the last command, as it was when the action ran.
    public private(set) var lastTargets: [Target] = []

    /// Seconds the last command's model calls spent waiting for the (single, shared) model slot.
    public private(set) var lastQueueWait: Double = 0
    public private(set) var lastTranscript: Transcript?
    public private(set) var lastError: String?
    /// An action that is waiting for the user's yes.
    public private(set) var pendingConfirmation: (action: Action, prompt: String)?

    private let queue = SerialTasks()
    private let stateLock = NSLock()
    private var pending: [ScreenDelta] = []
    private var screenSent = false
    private var started = false
    private var syncCount = 0
    private var syncSeconds = 0.0

    public init(config: VectorConfig = .fromEnvironment(), parts: AssistantParts) {
        self.config = config
        self.parts = parts
        self.refreshBeforeCommand = ProcessInfo.processInfo.environment["VECTOR_TEST_REFRESH"] == "1"
    }

    // MARK: Lifecycle

    /// Start the server if it is not answering, load the prefix, begin watching the screen and push the first screen.
    /// Returns seconds spent, by stage.
    @discardableResult
    public func start(prepareVoice: Bool = false) async throws -> [String: Double] {
        var times: [String: Double] = [:]
        if started { return times }
        var t = Date()
        if let server = parts.server, !server.isRunning {
            if await !Self.healthy(config.baseURL) { times["server"] = try await server.start() }
        }
        t = Date()
        _ = try await parts.session.warmUp()
        times["warmUp"] = Date().timeIntervalSince(t)
        t = Date()
        try parts.watcher.start { [weak self] delta in self?.screenChanged(delta) }
        if parts.watcher.current == nil { _ = try? await parts.watcher.refresh() }
        await queue.run { [self] in await flushScreen(prefill: true) }
        times["firstScreen"] = Date().timeIntervalSince(t)
        parts.safety.startMonitoring { [weak self] in self?.parts.speaker?.stopSpeaking() }
        if prepareVoice, let tr = parts.transcriber {
            t = Date()
            try? await tr.prepare()
            times["voice"] = Date().timeIntervalSince(t)
        }
        started = true
        return times
    }

    /// Shut the assistant down (watcher and input monitoring off). Not the user's Stop: that is `stop()`.
    public func shutdown() {
        stop()
        parts.watcher.stop()
        parts.safety.stopMonitoring()
        started = false
    }

    // MARK: Stop, pause, resume (menu bar, `vector stop`, daemon)

    private let controlLock = NSLock()
    private var stopRequested = false
    private var pauseRequested = false
    private var modelCall: Task<Completion, Error>?
    /// When Stop was last pressed, and how long the running command took to return after it.
    public private(set) var stopRequestedAt: Date?
    public private(set) var lastStopLatency: TimeInterval?

    /// True after `stop()` until `resume()`.
    public var isStopped: Bool { controlLock.lock(); defer { controlLock.unlock() }; return stopRequested || parts.safety.isStopped }
    /// True after `pause()` until `resume()` (or while the safety gate reports the user typing).
    public var isPaused: Bool { controlLock.lock(); defer { controlLock.unlock() }; return pauseRequested }

    /// The user's Stop: the running command ends now. A model call in flight is cancelled and no further action
    /// is executed; new commands are refused until `resume()`.
    public func stop() {
        controlLock.lock()
        if !stopRequested { stopRequestedAt = Date() }
        stopRequested = true
        let call = modelCall
        controlLock.unlock()
        call?.cancel()
    }

    /// Hold the running command before its next action until `resume()` (or `stop()`).
    public func pause() { controlLock.lock(); pauseRequested = true; controlLock.unlock() }

    /// Clear Stop and Pause (also the safety gate's own Esc-Esc stop).
    public func resume() {
        controlLock.lock(); stopRequested = false; pauseRequested = false; controlLock.unlock()
        parts.safety.resume()
    }

    private final class Box<T>: @unchecked Sendable {
        private let lock = NSLock(); private var v: T?; private var finished = false
        func set(_ x: T) { lock.lock(); v = x; finished = true; lock.unlock() }
        var value: T? { lock.lock(); defer { lock.unlock() }; return v }
        var done: Bool { lock.lock(); defer { lock.unlock() }; return finished }
    }

    /// Runs `op`, but returns nil within about 15 ms of `stop()` instead of waiting for it. The abandoned work is
    /// cancelled; whatever it still does (a model call finishing on the server, a screen read) has no effect on the
    /// stopped command, because nothing is executed after a Stop.
    /// Also returns nil (cancelling `op`) once `deadline` has passed.
    private func untilStopped<T: Sendable>(deadline: Date = .distantFuture, _ op: @escaping @Sendable () async -> T) async -> T? {
        if isStopped { return nil }
        let box = Box<T>()
        let t = Task { box.set(await op()) }
        while !box.done {
            if isStopped || Date() > deadline { t.cancel(); return nil }
            try? await Task.sleep(nanoseconds: 15_000_000)
        }
        return box.value
    }

    /// A model call that `stop()` ends at once (the HTTP request is cancelled).
    private func cancellableComplete(grammar: String?, maxTokens: Int, deadline: Date) async throws -> Completion {
        let session = parts.session
        let t = Task { try await session.complete(grammar: grammar, maxTokens: maxTokens) }
        controlLock.lock(); modelCall = t; let already = stopRequested; controlLock.unlock()
        if already { t.cancel() }
        defer { controlLock.lock(); modelCall = nil; controlLock.unlock() }
        let r: Result<Completion, Error>? = await untilStopped(deadline: deadline) { await t.result }
        guard let r else { t.cancel(); throw CancellationError() }
        return try r.get()
    }

    /// True when a llama-server answers `/health` with ok at this address.
    public static func healthy(_ base: URL, timeout: TimeInterval = 1.5) async -> Bool {
        var req = URLRequest(url: base.appendingPathComponent("health"))
        req.timeoutInterval = timeout
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200 else { return false }
        return String(data: data, encoding: .utf8)?.contains("ok") ?? false
    }

    // MARK: Background screen sync

    /// Timing trace of the background screen sync (app/logs/sync.log; names and sizes only, no screen text).
    public func trace(_ what: String) {
        let line = String(format: "%.3f %@\n", Date().timeIntervalSince1970, what)
        let url = config.logsDirectory.appendingPathComponent("sync.log")
        turnLogLock.lock(); defer { turnLogLock.unlock() }
        if let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int, size > 5_000_000 { try? FileManager.default.removeItem(at: url) }
        if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); try? h.close() }
        else { try? line.data(using: .utf8)!.write(to: url) }
    }

    /// Least time between two background pushes within one screen (a new app or window goes at once).
    public var backgroundPushInterval: TimeInterval = 4
    private var backgroundFlushScheduled = false
    private var lastBackgroundFlush = Date.distantPast
    /// Commands that have arrived and not started yet: background pushes give way to them.
    private var commandsWaiting = 0
    /// Live wiring: drop the background pushes not started yet (returns once the piece in flight is done).
    public var cancelBackgroundPush: (() async -> Void)?

    /// Changes that are not worth model time on their own: a playing video's seek slider and clock, or a list that
    /// was rebuilt with the same rows under new refs. They still go to the model, with the next push or command.
    static func isNoise(_ d: ScreenDelta) -> Bool {
        if d.isNewScreen { return false }
        func key(_ t: Target) -> String { "\(t.role)|\(t.label)|\(t.value ?? "")" }
        if !d.removed.isEmpty, d.changed.isEmpty, d.removed.map(key).sorted() == d.added.map(key).sorted() { return true }
        return d.added.isEmpty && d.removed.isEmpty && d.changed.allSatisfy { t in
            t.role == "Slider" || t.role == "ProgressIndicator" || t.label.range(of: #"\d+ (Minutes?|Seconds?)|\d+:\d\d"#, options: .regularExpression) != nil
        }
    }

    private func screenChanged(_ delta: ScreenDelta) {
        trace("change app=\(delta.appName) new=\(delta.isNewScreen) +\(delta.added.count) -\(delta.removed.count) ~\(delta.changed.count)")
        guard !delta.isEmpty else { return }       // title-only changes ("Audio playing", memory use) never reach the model
        stateLock.lock()
        // Changed values of the same controls replace each other: a slider moving for minutes is one line, not hundreds.
        if delta.added.isEmpty, delta.removed.isEmpty, !delta.isNewScreen, var last = pending.last,
           !last.isNewScreen, last.added.isEmpty, last.removed.isEmpty {
            let refs = Set(delta.changed.map(\.ref))
            last.changed = last.changed.filter { !refs.contains($0.ref) } + delta.changed
            last.windowTitle = delta.windowTitle; last.menuTitle = delta.menuTitle
            pending[pending.count - 1] = last
        } else if pending.count >= 40 {
            // Held back for long (noise only): the whole screen goes next time, so keep just that mark.
            pending = [ScreenDelta(appName: delta.appName, windowTitle: delta.windowTitle, menuTitle: delta.menuTitle, isNewScreen: true)]
        } else {
            pending.append(delta)
        }
        let schedule = delta.isNewScreen || (!backgroundFlushScheduled && !Self.isNoise(delta))
        if schedule { backgroundFlushScheduled = true }
        let wait = delta.isNewScreen ? 0 : max(0, backgroundPushInterval - Date().timeIntervalSince(lastBackgroundFlush))
        stateLock.unlock()
        guard schedule else { return }
        // At most one background push waits at a time, and pushes within one screen are spaced out.
        Task { [self] in
            if wait > 0 { try? await Task.sleep(nanoseconds: UInt64(wait * 1e9)) }
            queue.enqueue { [self] in
                stateLock.lock(); backgroundFlushScheduled = false; lastBackgroundFlush = Date(); stateLock.unlock()
                await flushScreen(prefill: true)
            }
        }
    }

    private var commandWaiting: Bool { stateLock.lock(); defer { stateLock.unlock() }; return commandsWaiting > 0 }

    private func takePending() -> [ScreenDelta] {
        stateLock.lock(); defer { stateLock.unlock() }
        let p = pending; pending = []
        return p
    }

    /// Live wiring: would appending this turn overflow the context, and a reset that keeps the command in progress.
    public var needsResetBefore: ((Turn) -> Bool)?
    public var resetKeepingCommand: (() async throws -> Void)?
    // MARK: Head-first push of a newly fronted app
    //
    // Reading a screen into the model costs about 3.7 ms per token plus 0.2 s per call (measured on the server):
    // a 550-token System Settings window is 2.2 s, so a command spoken half a second after switching apps waited
    // 1.7 s for it. A newly fronted app is therefore pushed in two parts: the first `headBudget` characters of
    // the list at once (window content comes first in the list; the focused control is always included), and the
    // rest once the model has been idle for a moment. A command that arrives in between is answered from the first
    // part; if the model finds nothing there (no_match), the rest is sent and it is asked again.

    /// Characters of control lines in the first part (about 2.5 characters per token). 0 switches the split off.
    public var headBudget = Int(ProcessInfo.processInfo.environment["VECTOR_HEAD_CHARS"] ?? "") ?? 420
    /// Live wiring: returns when the model has finished reading everything pushed so far.
    public var waitForModelIdle: (() async -> Void)?
    /// Diagnostic (before/after measurement only): the old behaviour, every background push sent at once.
    public var stackBackgroundPushes = ProcessInfo.processInfo.environment["VECTOR_STACK_PUSHES"] == "1"
    private var tail: ScreenDelta?
    private var tailID = 0
    public private(set) var headFirstPushes = 0
    public private(set) var answeredFromHead = 0
    public private(set) var secondRounds = 0

    /// True while the second part of the current screen has not been sent to the model yet.
    public var screenPartlyPushed: Bool { stateLock.lock(); defer { stateLock.unlock() }; return tail != nil }

    private func takeTail() -> ScreenDelta? {
        stateLock.lock(); defer { stateLock.unlock() }
        let t = tail; tail = nil
        return t
    }

    /// Send the held-back part of the screen now (as added controls). Serial queue or the command loop only.
    private func pushTail(prefill: Bool) async {
        guard let t = takeTail() else { return }
        trace("push tail app=\(t.appName) targets=\(t.added.count) prefill=\(prefill)")
        do { try await send(Turn(role: .user, kind: .delta, text: t.compactText), prefill: prefill) }
        catch { lastError = "screen sync: \(error)"; screenSent = false }
    }

    /// Background: send the next piece of the held-back part. False when there is nothing more to send (done,
    /// replaced by a newer screen, the app is no longer in front, or a command is running and will ask for it).
    private func pushTailPiece(id: Int, pid: pid_t?) async -> Bool {
        if commandInFlight != nil || commandWaiting { return false }
        if let front = frontPID?(), let pid, pid > 0, front != pid, front != getpid() {
            // Drop it: that app is pushed again, whole, when it comes back to the front. (The screen now in
            // front has already been pushed; nothing about it changes here.)
            stateLock.lock(); if tailID == id { tail = nil }; stateLock.unlock()
            return false
        }
        stateLock.lock()
        guard var t = tail, tailID == id else { stateLock.unlock(); return false }
        // Small pieces: the model cannot be interrupted while it reads one, so a switch to another app waits
        // for the piece in progress (about 0.2 s + 3.7 ms per token; 240 characters is roughly half a second).
        let (piece, rest) = Self.splitForHead(t.added, budget: min(headBudget, 240))
        t.added = rest
        tail = rest.isEmpty ? nil : t
        stateLock.unlock()
        var d = t; d.added = piece
        trace("push tail piece app=\(d.appName) targets=\(piece.count) left=\(rest.count)")
        do { try await send(Turn(role: .user, kind: .delta, text: d.compactText), prefill: true) }
        catch { lastError = "screen sync: \(error)"; screenSent = false; return false }
        return !rest.isEmpty
    }

    /// Split a list at the budget; the focused control always goes in the first part.
    static func splitForHead(_ targets: [Target], budget: Int) -> (head: [Target], rest: [Target]) {
        var used = 0, cut = targets.count
        for (i, t) in targets.enumerated() {
            used += t.compactLine.count + 1
            if used > budget { cut = max(i, 1); break }
        }
        guard cut < targets.count else { return (targets, []) }
        var head = Array(targets[..<cut]), rest = Array(targets[cut...])
        if let f = rest.firstIndex(where: \.isFocused) { head.append(rest.remove(at: f)) }
        return (head, rest)
    }

    /// Process id of the app in front right now (live wiring only).
    public var frontPID: (() -> pid_t?)?
    public private(set) var skippedStalePushes = 0

    /// Lists such as the System Settings sidebar report every entry twice: a Row and, inside it, a Button with the
    /// same name. The model only needs one line per entry (the Row; the executor finds the button inside it), which
    /// halves the tokens of such a screen and so the time before the first command on it can be answered.
    static func slim(_ targets: [Target]) -> [Target] {
        var out: [Target] = []
        out.reserveCapacity(targets.count)
        for t in targets {
            if let prev = out.last, !t.label.isEmpty, t.label == prev.label,
               t.role.lowercased() == "button", ["row", "cell"].contains(prev.role.lowercased()), t.value == nil || t.value == prev.value {
                continue
            }
            out.append(t)
        }
        return out
    }

    /// Push whatever changed on screen into the session. Runs on the serial queue only.
    private func flushScreen(prefill: Bool, as kind: Turn.Kind = .delta) async {
        // The model cannot be interrupted while it reads a background push. So never stack one behind another:
        // wait for the one in progress, then send only what is in front by then (apps passed through on the way
        // are skipped below instead of each costing the next command its reading time).
        if prefill, !stackBackgroundPushes { await waitForModelIdle?() }
        // A command is waiting: it sends what is pending itself, right after this returns.
        if prefill, commandWaiting { trace("flush skipped: a command is waiting"); return }
        let deltas = takePending()
        let t0 = Date()
        trace("flush start prefill=\(prefill) deltas=\(deltas.count)")
        defer { trace("flush end prefill=\(prefill)") }
        do {
            if parts.session.needsReset {
                // Forced by the context limit: the session keeps the command in progress and a summary of its steps.
                try await parts.session.reset()
                screenSent = false
            }
            let lines = deltas.reduce(0) { $0 + $1.added.count + $1.removed.count + $1.changed.count }
            let current = parts.watcher.current
            // A new app or window, a first screen, or a pile of changes bigger than the screen itself: send it whole.
            let whole = !screenSent || deltas.contains(where: \.isNewScreen)
                || (current != nil && lines > max(40, current!.targets.count))
            if whole {
                guard var snap = current else { return }
                // A background push of an app that is no longer in front is wasted model time, and the command
                // for the app that IS in front would wait behind it. Skip it; that app is pushed again on return.
                // (Not when this process itself is in front, e.g. its own "type a command" window: the watcher
                // keeps showing the last app then, and that is the screen the command will be about.)
                if prefill, let front = frontPID?(), let pid = snap.pid, pid > 0, front != pid, front != getpid() {
                    screenSent = false
                    skippedStalePushes += 1
                    return
                }
                extra = nil
                if let more = await augmentScreen?(snap), !more.isEmpty {
                    extra = (snap.appName, snap.windowTitle, more)
                    snap.targets += more
                }
                snap.targets = Self.slim(snap.targets)
                _ = takeTail()                      // a new screen replaces whatever was still held back
                var held: ScreenDelta?
                if prefill, headBudget > 0, commandInFlight == nil {
                    let (head, rest) = Self.splitForHead(snap.targets, budget: headBudget)
                    // Worth it only when the second part is a real saving (more than ~60 tokens).
                    if rest.reduce(0, { $0 + $1.compactLine.count }) > 150 {
                        held = ScreenDelta(appName: snap.appName, windowTitle: snap.windowTitle, menuTitle: snap.menuTitle, added: rest)
                        snap.targets = head
                    }
                }
                let turn = Turn(role: .user, kind: .screen, text: snap.compactText)
                // Would this screen push the conversation over the limit? Reset first (mid-command the session
                // keeps the command and its steps) instead of sending a prompt the server would refuse.
                if needsResetBefore?(turn) == true {
                    if commandInFlight != nil, let keep = resetKeepingCommand { try await keep() } else { try await parts.session.reset() }
                }
                trace("push screen app=\(snap.appName) targets=\(snap.targets.count) chars=\(turn.text.count)")
                try await send(turn, prefill: prefill)
                screenSent = true
                if let held {
                    headFirstPushes += 1
                    stateLock.lock(); tail = held; tailID += 1; let id = tailID; stateLock.unlock()
                    // The rest follows once the model has read the first part and half a second has passed
                    // without a command; a command in between is answered from the first part.
                    let pid = snap.pid
                    Task { [self] in
                        await waitForModelIdle?()
                        try? await Task.sleep(nanoseconds: 500_000_000)
                        // In pieces, so that a switch to another app (or a command) never waits behind more than
                        // one piece of a screen that is no longer the one that matters.
                        var more = true
                        while more {
                            more = await queue.run { [self] in await pushTailPiece(id: id, pid: pid) }
                            if more { await waitForModelIdle?() }
                        }
                    }
                }
            } else {
                for var d in deltas where !d.isEmpty {
                    d.added = Self.slim(d.added); d.removed = Self.slim(d.removed); d.changed = Self.slim(d.changed)
                    try await send(Turn(role: .user, kind: kind, text: d.compactText), prefill: prefill)
                }
                if deltas.isEmpty { return }
            }
            syncCount += 1
            syncSeconds += Date().timeIntervalSince(t0)
        } catch {
            lastError = "screen sync: \(error)"
            screenSent = false
        }
    }

    /// (number of background pushes, total seconds spent in them)
    public var syncStats: (count: Int, seconds: Double) { (syncCount, syncSeconds) }

    /// Wait until every queued screen push has reached the model.
    public func waitForSync() async { await queue.run { } }

    /// Forget the conversation and resend the current screen (used between unrelated tests).
    public func resetConversation() async {
        await queue.run { [self] in
            _ = takePending()
            try? await parts.session.reset()
            screenSent = false
            _ = try? await parts.watcher.refresh()
            _ = takePending()
            await flushScreen(prefill: true)
        }
    }

    /// Read the screen now.
    public func screen(refresh: Bool = true) async -> ScreenSnapshot? {
        if refresh || parts.watcher.current == nil { _ = try? await parts.watcher.refresh() }
        return parts.watcher.current
    }

    // MARK: Commands

    /// Run one typed or transcribed command to completion.
    public func run(command: String) async -> CommandOutcome {
        await run(command: command, source: "typed", speechEnd: Date(), transcriptReady: nil, maxSteps: nil)
    }

    public func run(command: String, source: String, speechEnd: Date, transcriptReady: Date?,
                    maxSteps: Int?) async -> CommandOutcome {
        // The command goes before background pushes: those queued give way, and the one the model is reading
        // stops after its current piece (what was not sent goes out with the command's own call).
        stateLock.lock(); commandsWaiting += 1; stateLock.unlock()
        await cancelBackgroundPush?()
        return await queue.run { [self] in
            stateLock.lock(); commandsWaiting -= 1; stateLock.unlock()
            return await runLocked(command: command, source: source, speechEnd: speechEnd,
                                   transcriptReady: transcriptReady, maxSteps: maxSteps)
        }
    }

    /// Transcribe an audio file and run what was said. "Speech end" is the moment the file is handed over.
    public func runAudio(file: URL) async -> CommandOutcome {
        let speechEnd = Date()
        guard let tr = parts.transcriber else {
            return failed(command: "", source: "audio", speechEnd: speechEnd, note: "no transcriber available")
        }
        do {
            let transcript = try await tr.transcribe(file: file)
            lastTranscript = transcript
            let text = transcript.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else {
                return failed(command: "", source: "audio", speechEnd: speechEnd, note: "empty transcript")
            }
            return await run(command: text, source: "audio", speechEnd: speechEnd, transcriptReady: Date(), maxSteps: nil)
        } catch {
            return failed(command: "", source: "audio", speechEnd: speechEnd, note: "transcribe: \(error)")
        }
    }

    /// Run samples from push-to-talk (16 kHz mono).
    public func runAudio(samples: [Float], sampleRate: Double = 16000, speechEnd: Date = Date()) async -> CommandOutcome {
        guard let tr = parts.transcriber else {
            return failed(command: "", source: "voice", speechEnd: speechEnd, note: "no transcriber available")
        }
        do {
            let transcript = try await tr.transcribe(samples: samples, sampleRate: sampleRate)
            lastTranscript = transcript
            let text = transcript.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else {
                return failed(command: "", source: "voice", speechEnd: speechEnd, note: "empty transcript")
            }
            return await run(command: text, source: "voice", speechEnd: speechEnd, transcriptReady: Date(), maxSteps: nil)
        } catch {
            return failed(command: "", source: "voice", speechEnd: speechEnd, note: "transcribe: \(error)")
        }
    }

    private func failed(command: String, source: String, speechEnd: Date, note: String) -> CommandOutcome {
        var tl = CommandTimeline(command: command, source: source, app: parts.watcher.current?.appName)
        tl.speechEnd = speechEnd; tl.ok = false; tl.note = note
        parts.logger.log(tl)
        return CommandOutcome(timeline: tl, results: [], completed: false, steps: 0)
    }

    private static let yesWords: Set<String> = ["yes", "yes please", "confirm", "confirmed", "do it", "go ahead", "yes send it", "yep", "yeah"]
    private static let noWords: Set<String> = ["no", "cancel", "stop", "don't", "do not", "never mind", "nope"]

    /// "Lara, open YouTube" / "hey Lara open YouTube" -> "open YouTube": the name addresses the assistant, it is not
    /// part of the task. Left alone when nothing follows the name.
    static func withoutName(_ command: String) -> String {
        let rest = command.replacingOccurrences(of: #"^\s*(?:(?:hey|hi|ok|okay)[\s,]+)?lara\b[\s,.:!]*"#, with: "",
                                                options: [.regularExpression, .caseInsensitive])
        return rest.isEmpty ? command : rest
    }

    private func runLocked(command: String, source: String, speechEnd: Date, transcriptReady: Date?,
                           maxSteps: Int?) async -> CommandOutcome {
        let command = Self.withoutName(command)
        let session = parts.session, watcher = parts.watcher, safety = parts.safety
        var tl = CommandTimeline(command: command, source: source, app: watcher.current?.appName)
        tl.speechEnd = speechEnd; tl.transcriptReady = transcriptReady
        var results: [ActionResult] = []
        var completed = false, steps = 0
        var spoken: String?
        var notes: [String] = []

        func finish() -> CommandOutcome {
            tl.ok = completed
            if !notes.isEmpty { tl.note = notes.joined(separator: "; ") }
            parts.logger.log(tl)
            commandInFlight = nil
            if isStopped, let at = stopRequestedAt, at >= (tl.speechEnd ?? .distantPast) { lastStopLatency = Date().timeIntervalSince(at) }
            if speakReplies, let s = spoken, let sp = parts.speaker { Task { await sp.speak(s) } }
            // Near the context limit: reset now, while the owner reads the reply, instead of in the middle of the next
            // command (a mid-command reset re-read the prefix and held a model call 9.7 s).
            if parts.session.tokensUsed > config.resetAtTokens - 4000 {
                Task { [self] in
                    await queue.run { [self] in
                        guard !commandWaiting, parts.session.tokensUsed > config.resetAtTokens - 4000 else { return }
                        trace("idle reset at \(parts.session.tokensUsed) tokens")
                        try? await parts.session.reset(); screenSent = false
                        await flushScreen(prefill: true)
                    }
                }
            }
            return CommandOutcome(timeline: tl, results: results, completed: completed, steps: steps, spoken: spoken)
        }

        if isStopped { notes.append("stopped by the user; resume first"); return finish() }
        if needsCleanStart {          // the previous command was stopped mid-way: start from a clean conversation
            needsCleanStart = false
            try? await parts.session.reset(); screenSent = false
        }

        // A yes or no answering a pending confirmation never reaches the model.
        let plain = command.lowercased().trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        if let p = pendingConfirmation {
            if Self.yesWords.contains(plain) {
                pendingConfirmation = nil
                tl.actions.append(p.action.jsonString)
                tl.actionSent = Date()
                let r = await perform(p.action, screen: effectiveScreen, approved: true)
                results.append(r); steps = 1; completed = r.ok; spoken = r.spoken ?? r.message
                if Self.isUnconfirmedTyping(r) { completed = false; notes.append(r.message) }
                return finish()
            }
            if Self.noWords.contains(plain) {
                pendingConfirmation = nil
                tl.actionSent = Date(); completed = true; spoken = "Cancelled."
                notes.append("confirmation declined")
                return finish()
            }
            pendingConfirmation = nil
        }

        safety.beginCommand(command)     // owner mode: risky actions must be covered by THIS command's own words
        if refreshBeforeCommand { _ = try? await watcher.refresh() }
        if watcher.current == nil { _ = try? await watcher.refresh() }
        if let n = watcher.current?.readNote { notes.append(n) }     // thin tree: the screen came from text recognition
        await flushScreen(prefill: false)
        do {
            try await send(Turn(role: .user, kind: .command, text: command), prefill: false)
        } catch {
            notes.append("model: \(error)"); return finish()
        }

        commandInFlight = command
        onCommandStart?()
        let limit = maxSteps ?? config.maxSteps
        lastTargets = []
        lastQueueWait = 0
        currentCommand = command
        var failures = 0
        var stoppedMidCall = false
        var last: (action: Action, ok: Bool, moved: Bool)?
        var pressedNew: [(ref: Int, label: String)] = []     // "New Terminal" and the like pressed in this command
        var firstStepAsked = false
        // A command ends within `commandTimeLimit` seconds of work (time held by the user's Pause not counted).
        var deadline = Date().addingTimeInterval(commandTimeLimit)
        var timedOut = false
        var unconfirmed = false
        loop: while steps < limit {
            if isStopped { notes.append("stopped by the user"); break }
            while isPaused && !isStopped { try? await Task.sleep(nanoseconds: 50_000_000); deadline += 0.05 }   // Pause: hold until Resume or Stop
            if isStopped { notes.append("stopped by the user"); break }
            if Date() > deadline { timedOut = true; break }
            var waited = 0.0
            while safety.isPaused && waited < 5 {          // the user is typing or moving the mouse: hold
                try? await Task.sleep(nanoseconds: 100_000_000); waited += 0.1
            }
            if safety.isPaused { notes.append("paused: the user is using the keyboard or mouse"); break }

            let t0 = Date()
            let c: Completion
            var grammar = parts.grammar
            if let build = refsGrammar, let snap = effectiveScreen { grammar = build(snap.targets.map(\.ref)) }
            do { c = try await cancellableComplete(grammar: grammar, maxTokens: 128, deadline: deadline) }
            catch {
                if !isStopped, Date() > deadline { timedOut = true; stoppedMidCall = true; break }
                // A done cut off mid-summary still ends the command: the work it reports on is already done.
                if case VectorError.badAction(let m) = error, m.contains(#"{"name":"done""#), let r = results.last, r.ok {
                    notes.append("done summary cut off")
                    completed = true; spoken = Self.pressedReply(r) ?? r.spoken ?? r.message
                    break
                }
                notes.append(isStopped ? "stopped by the user" : "model: \(error)")
                if isStopped { stoppedMidCall = true }
                break
            }
            // Stop or Pause may have arrived while the model was answering: nothing it chose is executed after a Stop.
            while isPaused && !isStopped { try? await Task.sleep(nanoseconds: 50_000_000); deadline += 0.05 }
            if isStopped { notes.append("stopped by the user"); break }
            tl.modelTimings.append(c.timings)
            // The call can sit in a queue (one model slot, shared): count back from when it returned.
            let returned = Date()
            let queued = returned.timeIntervalSince(t0) - c.timings.totalSeconds
            if tl.firstToken == nil {
                tl.firstToken = returned.addingTimeInterval(-max(0, c.timings.totalSeconds - c.timings.firstTokenSeconds))
            }
            lastQueueWait += max(0, queued)
            if queued > 0.5 { notes.append(String(format: "model call waited %.1f s for the server", queued)) }
            let action = c.action
            steps += 1
            tl.actions.append(action.jsonString)
            let screen = effectiveScreen

            switch action {
            case .done(let s):
                if tl.actionSent == nil { tl.actionSent = Date() }
                completed = results.isEmpty || results.contains(where: \.ok)
                // After a key or press the reply says what was pressed, not what the model guesses it led to.
                if spoken == nil, let p = results.last.flatMap(Self.pressedReply) { spoken = p }
                if spoken == nil, !s.isEmpty { spoken = s }
                break loop
            case .noMatch(let reason):
                if screenPartlyPushed, results.isEmpty {
                    // Nothing fitting in the first part of the screen: give the model the rest and ask again.
                    secondRounds += 1
                    notes.append("asked again after the rest of the screen was read")
                    tl.actions.removeLast(); steps -= 1
                    await pushTail(prefill: false)
                    continue loop
                }
                if tl.actionSent == nil { tl.actionSent = Date() }
                // After a failed file action its own plain reply ("I couldn't find a folder called X in Downloads") stands.
                if let r = results.last, !r.ok, case .file = r.action, let s = r.spoken { spoken = s }
                else { spoken = reason.isEmpty ? "I can't find that on this screen." : reason }
                notes.append("no_match")
                break loop
            case .say(let text):
                if tl.actionSent == nil { tl.actionSent = Date() }
                spoken = text; completed = true
                break loop
            default: break
            }

            // The model repeating an action that just worked, when the screen did not move on, means it has nothing more
            // to do (or would loop).
            if let l = last, l.ok, l.action == action, !l.moved {
                notes.append("repeat of the previous action; stopping")
                completed = true
                if spoken == nil, let m = results.last?.message, m.hasPrefix("pressed ") {
                    spoken = "I \(m) once. I didn't do it again: nothing on screen changed after the first time."
                }
                break
            }
            // "Open a new terminal" is one press of New Terminal, even when the screen changed after it.
            if case .press(let ref) = action, let done = pressedNew.first(where: {
                $0.ref == ref || $0.label.caseInsensitiveCompare(screen?.target(ref: ref)?.label ?? "") == .orderedSame
            }), !Self.asksForSeveral(command) {
                notes.append("repeat of a \"new\" press; stopping")
                completed = true
                if spoken == nil { spoken = "Pressed \(done.label.components(separatedBy: " (").first ?? done.label)." }
                break
            }
            // "Open the terminal and then type ls": the first step is done first, unless the screen shows it done.
            if steps == 1, results.isEmpty, !firstStepAsked, case .typeText = action, let first = Self.stepBeforeTyping(command) {
                firstStepAsked = true
                notes.append("asked for the first step (\(first)) before typing")
                do {
                    try await send(Turn(role: .user, kind: .result, text: "not done: the command asks to \(first) first. "
                        + "Do that step now, unless the screen already shows it done; type after it."), prefill: false)
                } catch { notes.append("model: \(error)"); break }
                continue loop
            }

            // Only the first part of the screen is read and the press is on a control the command does not name: read
            // the rest before pressing ("click the disabled button" pressed Chrome's "Move" from the toolbar).
            if screenPartlyPushed, results.isEmpty, let label = Self.clickLabel(action, screen), !Self.names(command, label) {
                secondRounds += 1
                notes.append("read the rest of the screen before pressing \"\(label)\"")
                await pushTail(prefill: false)
                do {
                    try await send(Turn(role: .user, kind: .result, text: "not done: the rest of the screen is above. "
                        + "Choose again from the whole screen."), prefill: false)
                } catch { notes.append("model: \(error)"); break }
                continue loop
            }

            switch action {
            case .press(let r), .setValue(let r, _), .circle(let r), .scroll(_, _, let r?):
                if let t = screen?.target(ref: r) { lastTargets.append(t) }
            default: break
            }
            if let allowed = frontmostAllowlist {
                // Raw clicks and keys go to whatever is in front, so the front app must be on the list.
                // App actions (calendar, mail, music, capture) are scripted and do not depend on focus.
                let front = Self.frontmostAppName().lowercased()
                var ok = true
                switch action {
                case .press, .setValue, .typeText, .keyCombo, .scroll, .circle: ok = allowed.contains(front)
                case .openApp(let n), .quitApp(let n): ok = allowed.contains(n.lowercased())
                default: break
                }
                if !ok {
                    results.append(ActionResult(action: action, ok: false, message: "refused: \(front) is in front and is not on the allowed list"))
                    notes.append("aborted: frontmost app \(front) is not allowed")
                    break
                }
            }
            if let why = actionVeto?(action, screen) {
                results.append(ActionResult(action: action, ok: false, message: "refused: \(why)"))
                notes.append("refused: \(why)")
                break
            }
            // A toggle already off is not pressed to turn it off: that press would turn it on ("remove my like" on a
            // like button that reads =0).
            if case .press(let ref) = action, let t = screen?.target(ref: ref), t.value == "0", Self.asksOff(command) {
                let what = t.label.isEmpty ? t.role : "\"\(t.label)\""
                results.append(ActionResult(action: action, ok: false, message: "not pressed: \(what) is already off"))
                notes.append("toggle already off")
                spoken = "\(what.prefix(1).uppercased() + what.dropFirst()) is already off."
                break
            }
            await prepareGate?(action, screen)
            var verdict = safety.check(action, screen: screen), approved = false
            if action.alwaysNeedsConfirmation, verdict == .allow { verdict = .confirm(prompt: "Send this email?") }
            switch verdict {
            case .block(let reason):
                results.append(ActionResult(action: action, ok: false, message: "blocked: \(reason)"))
                notes.append("blocked: \(reason)")
                spoken = "I can't do that: \(reason)"
                break loop
            case .confirm(let prompt):
                let yes: Bool
                if let h = confirmHandler { yes = await h(prompt) } else { yes = await safety.confirm(prompt) }
                approved = yes
                if !yes {
                    if tl.actionSent == nil { tl.actionSent = Date() }
                    pendingConfirmation = (action, prompt)
                    results.append(ActionResult(action: action, ok: false, message: "waiting for confirmation: \(prompt)",
                                                spoken: prompt, needsConfirmation: true))
                    notes.append("needs confirmation")
                    spoken = prompt
                    break loop
                }
            case .allow: break
            }

            if tl.actionSent == nil { tl.actionSent = Date() }
            if screenPartlyPushed, results.isEmpty { answeredFromHead += 1; notes.append("answered from the first part of the screen") }
            var r = await perform(action, screen: screen, approved: approved)
            // "Open Helix and VS Code": Helix is a project folder, not an app. Open the folder, in the app the command
            // names when it names one.
            if !r.ok, case .openApp(let name) = action, r.message.hasPrefix("no app called") {
                let rest = Self.otherWords(command, without: name)
                let apps: [String?] = rest.isEmpty ? [nil] : [rest, nil]
                for app in apps {
                    var args: [String: JSONValue] = ["path": .string(name)]
                    if let app { args["app"] = .string(app) }
                    let f = Action.file(op: "open_file", arguments: args)
                    guard safety.check(f, screen: screen) == .allow else { break }
                    let fr = await perform(f, screen: screen)
                    if fr.ok { tl.actions.append(f.jsonString); r = fr; r.message = "no app called \"\(name)\"; " + fr.message; break }
                    if !fr.message.hasPrefix("no app called") { break }
                }
            }
            if r.ok, case .press(let ref) = action, let l = screen?.target(ref: ref)?.label,
               l.lowercased().hasPrefix("new ") || l.lowercased() == "new" {
                pressedNew.append((ref, l))
            }
            afterAction?(r)
            results.append(r)
            if let s = r.spoken { spoken = s }
            // A quit that did not finish ends the command as it is: an unsaved-changes question is the owner's.
            if !r.ok, r.message.contains("to quit, but it is still open") { spoken = "I " + r.message + "."; break }
            // Typed text not seen arriving ends the command: never reported as done, never typed a second time.
            if Self.isUnconfirmedTyping(r) { unconfirmed = true; notes.append(r.message); spoken = r.message; break }
            // A file change the limits refused ends the command, like a gate block: the next try was the same edit on
            // another file of that name (a blocked edit of the project open in VS Code went to ~/Desktop's copy).
            if r.isBlocked, case .file = action {
                notes.append(r.message)
                spoken = "I can't do that: " + r.message.dropFirst(ActionResult.blockedPrefix.count).trimmingCharacters(in: .whitespaces)
                break
            }

            if isStopped { notes.append("stopped by the user"); break }
            // Fast finish: a first action the model marked final, whose executor checked its own outcome, ends the
            // command on its Result: no wait for the screen, no second call just to say done.
            if steps == 1, r.ok, c.rawText.contains("\"final\":true"), Action.selfChecking.contains(action.name),
               { if case .web = action { return r.message.contains("; now on ") }; return true }(), !Self.asksForMore(command) {
                completed = true
                if spoken == nil { spoken = Self.sentence(r.message) }
                notes.append("finished on the action's own check")
                let done = (try? JSONEncoder().encode(spoken ?? "")).flatMap { String(data: $0, encoding: .utf8) } ?? "\"\""
                try? await send(Turn(role: .user, kind: .result, text: "ok: " + r.message), prefill: false)
                try? await send(Turn(role: .assistant, kind: .action, text: "{\"name\":\"done\",\"arguments\":{\"summary\":\(done)}}"), prefill: false)
                break
            }
            // File actions other than reveal/open never change the screen: no need to wait for it.
            var offScreen = false
            if case .file(let op, _) = action { offScreen = !["reveal_file", "open_file"].contains(op) }
            let wait = r.ok && !offScreen ? changeTimeout : 0.2
            let delta = await untilStopped { await watcher.waitForChange(timeout: wait) } ?? nil
            if isStopped { notes.append("stopped by the user"); break }
            if let d = delta, !d.isEmpty {
                if tl.changeSeen == nil { tl.changeSeen = Date() }
                stateLock.lock()
                if pending.isEmpty { pending.append(d) }
                stateLock.unlock()
                // A page or folder that is still loading reports its first change early. Keep reading until the
                // screen has been still for a moment, so the next step sees the finished screen, not a half-drawn one.
                let settleEnd = Date().addingTimeInterval(settleAfterAction)
                while Date() < settleEnd, !isStopped,
                      let more = await untilStopped({ await watcher.waitForChange(timeout: 0.35) }) ?? nil, !more.isEmpty {
                    stateLock.lock()
                    if pending.isEmpty { pending.append(more) }
                    stateLock.unlock()
                }
            }
            do {
                let text = (r.ok ? "ok: " : "failed: ") + r.message
                try await send(Turn(role: .user, kind: .result, text: text), prefill: false)
            } catch { notes.append("model: \(error)"); break }
            await pushTail(prefill: false)          // later steps see the whole screen
            await flushScreen(prefill: false)
            // A key, press or scroll after which the same app moved on (another window or tab, controls came or went: a
            // tab closed) may be done again ("close both tabs"). Typing, quitting and anything that left the app never is.
            let after = effectiveScreen
            var moved = false
            if let b = screen, let a = after, a.appName == b.appName, a.windowTitle != b.windowTitle || a.targets.count != b.targets.count {
                switch action {
                case .keyCombo(let k): moved = KeyCombo.parse(k) != [KeyStroke(code: 12, flags: .maskCommand)]
                case .press, .scroll: moved = true
                case .web(let op, _): moved = op != "web_type"
                default: break
                }
            }
            last = (action, r.ok, moved)

            if !r.ok {
                failures += 1
                if failures > config.maxRetries {
                    notes.append("gave up after \(failures) failed actions")
                    spoken = Self.stuckReply("after \(failures) failed tries", results: results)
                    break
                }
            }
        }
        if stoppedMidCall || (isStopped && steps > 0) { needsCleanStart = true }
        if timedOut {
            notes.append(String(format: "time limit (%.0f s) reached", commandTimeLimit))
            spoken = Self.stuckReply(String(format: "after %.0f seconds", commandTimeLimit), results: results)
        } else if steps >= limit && !completed && !unconfirmed {
            notes.append("step limit (\(limit)) reached")
            spoken = Self.stuckReply("after \(limit) steps", results: results)
        }
        return finish()
    }

    /// The executor posted the text but did not see it on screen (its result is still `ok`).
    static func isUnconfirmedTyping(_ r: ActionResult) -> Bool {
        if case .typeText = r.action { return r.message.hasPrefix(UIActionExecutor.unconfirmedTyping) }
        return false
    }

    /// Seconds a command may work before it is ended (with a reply saying what was done and where it got stuck).
    public var commandTimeLimit: TimeInterval = Double(ProcessInfo.processInfo.environment["VECTOR_COMMAND_SECONDS"] ?? "") ?? 60

    /// "I stopped after 8 steps without finishing. Done so far: …. Where it got stuck: …"
    static func stuckReply(_ when: String, results: [ActionResult]) -> String {
        func say(_ r: ActionResult) -> String {
            let s = (r.spoken ?? r.message).trimmingCharacters(in: CharacterSet(charactersIn: " .\n"))
            return s.count > 120 ? String(s.prefix(117)) + "..." : s
        }
        var out = "I stopped \(when) without finishing."
        let done = results.filter(\.ok)
        if done.isEmpty { out += " Nothing was done yet." }
        else { out += " Done so far: " + done.suffix(3).map(say).joined(separator: "; ") + "." }
        if let f = results.last(where: { !$0.ok }) { out += " Where it got stuck: " + say(f) + "." }
        return out
    }

    /// The command plainly asks for more than one step: "and then", "then", "after that", or "and" / a comma before
    /// another verb ("open Safari and search for cats").
    static func asksForMore(_ command: String) -> Bool {
        let l = " " + command.lowercased().replacingOccurrences(of: ",", with: " , ") + " "
        if [" then ", " after that ", " afterwards ", " also "].contains(where: l.contains) { return true }
        let verbs: Set<String> = ["open", "play", "close", "quit", "type", "search", "go", "click", "press", "send", "write",
                                  "make", "create", "move", "rename", "copy", "delete", "trash", "save", "add", "show", "find",
                                  "read", "reply", "attach", "put", "start", "pause", "stop", "scroll", "select", "run", "tell",
                                  "set", "change", "turn", "like", "subscribe", "email", "mail", "text", "call", "look", "check",
                                  "switch", "edit", "replace", "paste", "enter", "submit", "watch", "listen", "schedule", "book"]
        let w = l.split(separator: " ").map(String.init)
        return zip(w, w.dropFirst()).contains { ($0 == "and" || $0 == ",") && verbs.contains($1) }
    }

    /// The command asks to turn something off or take it back ("unlike", "remove my like", "turn off", "uncheck").
    static func asksOff(_ command: String) -> Bool {
        command.lowercased().range(of: #"\b(un(like|check|tick|follow|star|pin|select)\w*|remove|undo|take back|turn off|switch off|disable)\b"#,
                                   options: .regularExpression) != nil
    }

    /// The label of what a press or web_click acts on.
    static func clickLabel(_ action: Action, _ screen: ScreenSnapshot?) -> String? {
        switch action {
        case .press(let r): return screen?.target(ref: r)?.label
        case .web(let op, let a) where op == "web_click": return a["text"]?.stringValue
        default: return nil
        }
    }

    /// The command names this label: a word (not a filler) in both, or one the start of the other ("subscribe" and
    /// "Subscribe to X", "pause" and "Pause (k)").
    static func names(_ command: String, _ label: String) -> Bool {
        let skip: Set<String> = ["the", "this", "that", "and", "then", "click", "press", "tap", "hit", "button", "open", "please",
                                 "can", "you", "lara", "one", "for", "with", "into", "from", "screen",
                                 "to", "it", "me", "my", "of", "in", "on", "an", "at", "is", "or", "be"]
        func words(_ s: String) -> [String] {
            s.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init).filter { $0.count >= 2 && !skip.contains($0) }
        }
        let l = words(label)
        return words(command).contains { c in l.contains { $0 == c || ($0.count >= 4 && c.count >= 4 && ($0.hasPrefix(c) || c.hasPrefix($0))) } }
    }

    /// The command asks for more than one of something ("open two new tabs", "new terminal twice").
    static func asksForSeveral(_ command: String) -> Bool {
        let many: Set<String> = ["two", "three", "four", "five", "six", "2", "3", "4", "5", "6", "both", "twice", "times", "several", "more"]
        return !many.isDisjoint(with: command.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init))
    }

    /// "open the terminal and then type ls" -> "open the terminal": a step the command puts before its typing.
    static func stepBeforeTyping(_ command: String) -> String? {
        let p = #"^(?:(?:okay|ok|so|hey|please|now|um|uh|can you|could you|would you|will you)[\s,]+)*"#
            + #"((?:open|go to|switch to|show|focus|click|select|bring up|launch|start)\b.*?)[\s,]+(?:and then|then|and)\s+type\b"#
        let l = command.lowercased()
        guard let m = try? NSRegularExpression(pattern: p).firstMatch(in: l, range: NSRange(l.startIndex..., in: l)),
              let r = Range(m.range(at: 1), in: l) else { return nil }
        return String(l[r])
    }

    /// "Open Helix and VS Code" without "Helix" -> "vs code": what the command names besides the thing it opens.
    static func otherWords(_ command: String, without name: String) -> String {
        let skip: Set<String> = ["open", "launch", "start", "the", "a", "my", "project", "folder", "and", "in", "with", "inside",
                                 "using", "on", "please", "can", "could", "would", "you", "lara", "then", "up", "app", "now",
                                 "um", "uh", "okay", "ok", "hey", "it", "for", "me"]
        func words(_ s: String) -> [String] { s.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init) }
        let own = Set(words(name))
        return words(command).filter { !own.contains($0) && !skip.contains($0) }.joined(separator: " ")
    }

    /// "pressed shift+cmd+b" -> "Pressed ⇧⌘B."; "pressed Preview Documentation (accessibility press)" -> "Pressed
    /// Preview Documentation.". Nil for anything that is not a plain key or press.
    static func pressedReply(_ r: ActionResult) -> String? {
        guard r.ok else { return nil }
        switch r.action {
        case .keyCombo:
            guard r.message.hasPrefix("pressed ") else { return nil }
            let sym = ["fn": "fn ", "ctrl": "⌃", "alt": "⌥", "shift": "⇧", "cmd": "⌘"]
            let combos = r.message.dropFirst(8).components(separatedBy: ", ").map { c -> String in
                let p = c.components(separatedBy: "+")
                guard p.count > 1, let key = p.last, !key.isEmpty else { return c.count == 1 ? c.uppercased() : c }
                return p.dropLast().map { sym[$0] ?? $0 }.joined() + (key.count == 1 ? key.uppercased() : key)
            }
            return "Pressed " + combos.joined(separator: ", ") + "."
        case .press:
            guard r.message.hasPrefix("pressed ") || r.message.hasPrefix("selected ") else { return nil }
            // "pressed Button "Pause (k)" [167] (accessibility press)" -> "Pressed "Pause"." : no role, no ref.
            let plain = r.message.replacingOccurrences(of: #"^(\w+) \w+ (?=")"#, with: "$1 ", options: .regularExpression)
                .replacingOccurrences(of: #"\s*\[\d+\]"#, with: "", options: .regularExpression)
            return sentence(plain)
        default:
            return nil
        }
    }

    /// An executor's Result as a short sentence: "Opened YouTube (https://www.youtube.com/) in Google Chrome" ->
    /// "Opened YouTube in Google Chrome."
    static func sentence(_ message: String) -> String {
        var s = message.replacingOccurrences(of: #"\s*\([^()]*\)"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let f = s.first { s = f.uppercased() + s.dropFirst() }
        if let l = s.last, !".!?".contains(l) { s += "." }
        return s
    }

    /// Name of the app that is in front right now.
    public static func frontmostAppName() -> String {
        NSWorkspace.shared.frontmostApplication?.localizedName ?? ""
    }

    /// Execute one action the gate allowed, or the owner confirmed (`approved`: executors that check the gate again
    /// skip its confirmation for it). (Mail decides itself whether a send may happen: owner mode only.)
    private func perform(_ action: Action, screen: ScreenSnapshot?, approved: Bool = false) async -> ActionResult {
        guard parts.executor.canExecute(action) else {
            return ActionResult(action: action, ok: false, message: "no executor handles \(action.name)")
        }
        parts.safety.agentWillPostInput()
        let executor = parts.executor, act = action, wrap = executeWithCommand, command = currentCommand
        return await ActionApproval.$approved.withValue(approved ? action : nil) {
            if let wrap { return await wrap(command) { await executor.execute(act, screen: screen) } }
            return await executor.execute(act, screen: screen)
        }
    }
}
