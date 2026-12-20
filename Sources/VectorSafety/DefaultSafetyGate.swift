import Foundation
import VectorCore

/// The real SafetyGate: rule-based `check`, pluggable `confirm`, double-Esc stop and pause-on-human-input.
public final class DefaultSafetyGate: SafetyGate, @unchecked Sendable {
    private let lock = NSLock()
    private var machine: InputStateMachine
    private var onStop: (() -> Void)?
    private var _confirmer: Confirmer?
    private let policy: SafetyPolicy
    private let clock: @Sendable () -> TimeInterval
    private let environment: [String: String]
    private let monitor = InputMonitor()
    public let defaultConfirmer: Confirmer
    /// nil: follow `GuardPolicy` (the app setting; always safe during tests). Explicit modes exist only for the guard suite,
    /// which checks verdicts without executing anything.
    private let explicitMode: GuardMode?
    private var softLayerOnly: Bool
    private var _command: String?
    /// The current command has posted input of its own. Until then the owner's own typing or clicking does not pause it:
    /// a fresh command is never refused because the owner was using the Mac while it was thinking.
    private var _acted = true
    /// Hard guard on (safe mode, and always during tests). Owner mode: false.
    public var hardGuardEnabled: Bool {
        if softLayerOnly { return false }
        return (explicitMode ?? GuardPolicy.effective) == .safe
    }
    public var mode: GuardMode { hardGuardEnabled ? .safe : .owner }
    public let guardLog: GuardLog
    private var _context: GuardContext?

    /// - Parameters:
    ///   - confirmer: how to ask the user. nil: `VECTOR_CONFIRM` env if set, else the CLI stdin y/N prompt (30 s timeout denies).
    ///   - clock: seconds from a monotonic origin; injected by tests.
    public init(confirmer: Confirmer? = nil,
                policy: SafetyPolicy = .standard,
                config: InputStateMachine.Config = .init(),
                environment: [String: String] = ProcessInfo.processInfo.environment,
                guardLogURL: URL? = nil,
                mode: GuardMode? = nil,
                clock: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self._confirmer = confirmer
        self.policy = policy
        self.machine = InputStateMachine(config: config)
        self.clock = clock
        self.environment = environment
        self.defaultConfirmer = Confirmers.cli()
        self.explicitMode = mode
        self.softLayerOnly = false
        self.guardLog = guardLogURL.map { GuardLog(url: $0) } ?? GuardLog.standard()
    }

    /// Unit tests of the soft layer only (internal: not reachable from the app or the CLI). The first argument has no
    /// default on purpose: with one, `DefaultSafetyGate(environment:guardLogURL:clock:)` resolved to this init inside the
    /// module (and under `@testable import`) and silently switched the hard guard off.
    convenience init(softLayerOnlyWith confirmer: Confirmer?, environment: [String: String] = [:], guardLogURL: URL?,
                     clock: @escaping @Sendable () -> TimeInterval) {
        self.init(confirmer: confirmer, environment: environment, guardLogURL: guardLogURL, clock: clock)
        self.softLayerOnly = true
    }

    /// Tell the guard what is frontmost / which page is open (overrides the snapshot). nil clears it.
    public func setGuardContext(_ c: GuardContext?) { lock.withLock { _context = c } }
    /// Convenience for the browser agent: the URL of the active tab ("" or nil = unknown, treated as non-local).
    public func setPageURL(_ url: String?) {
        lock.withLock { var c = _context ?? GuardContext(); c.pageURL = url; _context = c }
    }

    /// A new command from the owner: its words authorise risky actions (owner mode), and input before it (the push-to-talk
    /// key, the mouse) does not pause it. Pause-on-input applies again once it has acted.
    public func beginCommand(_ text: String) {
        lock.withLock { _command = text; _acted = false; machine.clearPause() }
    }

    /// Plug in the app shell's dialog / voice confirmer (or nil to fall back to the CLI default).
    public func setConfirmer(_ c: Confirmer?) { lock.lock(); _confirmer = c; lock.unlock() }

    // MARK: SafetyGate

    public var isStopped: Bool { lock.lock(); defer { lock.unlock() }; return machine.stopped }
    /// Paused only while an action is in progress: after the command's first own input, the owner typing or clicking holds it.
    public var isPaused: Bool { lock.lock(); defer { lock.unlock() }; return _acted && machine.isPaused(at: clock()) }

    public func check(_ action: Action, screen: ScreenSnapshot?) -> SafetyVerdict {
        check(action, screen: screen, context: lock.withLock { _context })
    }

    /// Same, with an explicit context for this one call.
    public func check(_ action: Action, screen: ScreenSnapshot?, context: GuardContext?) -> SafetyVerdict {
        // Answering aloud and finishing never touch the machine, so they pass even when stopped or paused.
        switch action {
        case .say, .done, .noMatch: return .allow
        default: break
        }
        lock.lock(); let stopped = machine.stopped, paused = _acted && machine.isPaused(at: clock()); lock.unlock()
        if stopped { return .block(reason: "Stopped: Esc was pressed twice. Say or call resume to continue.") }
        if paused { return .block(reason: "Paused: you are using the keyboard or mouse.") }
        let app = context?.appName ?? screen?.appName
        if !hardGuardEnabled && !softLayerOnly {
            // OWNER MODE: the owner can do anything; only their own words authorise sending, paying and deleting.
            let command = lock.withLock { _command }
            func note(_ kind: String, _ why: String) {
                guardLog.append(kind: kind, action: action, reason: why, app: app, mode: "owner", command: command)
            }
            if let why = IntentCheck.refusal(for: action, screen: screen, command: command) {
                note("refused", why); return .block(reason: why)
            }
            // Paying and deleting are asked about even when the command asks for them: a misheard word or a wrong
            // control can't be taken back. (Sending asks too, through Action.alwaysNeedsConfirmation.)
            if let r = IntentCheck.risk(of: action, screen: screen),
               r.kind == .destroy || r.kind == .spend && IntentCheck.takesMoney(r.what) {
                var prompt = r.kind == .spend ? "Press \(r.what)? That pays or orders." : "Go ahead with \(r.what)? That deletes."
                if case .file(_, let a) = action, let p = a["path"]?.stringValue {
                    prompt = "Move \((p as NSString).lastPathComponent) to the Trash?"
                }
                note("confirm", prompt); return .confirm(prompt: prompt)
            }
            // Secure fields stay untouched (their contents are the owner's secrets); the policy's other confirmations
            // are not asked.
            let v = policy.evaluate(action, screen: screen)
            if case .block(let why) = v { note("refused", why); return v }
            note("allowed", "owner mode")
            return .allow
        }
        if hardGuardEnabled {
            if let why = HardGuard.evaluate(action, screen: screen, context: context) {
                guardLog.append(kind: "block", action: action, reason: why, app: app)
                return .block(reason: why)
            }
            let v = policy.evaluate(action, screen: screen)
            if case .confirm(let prompt) = v {
                // Nothing can approve it: resolved as denied without asking.
                let why = "hard guard: denied without asking (\(prompt))"
                guardLog.append(kind: "confirm_denied", action: action, reason: why, app: app)
                return .block(reason: why)
            }
            return v
        }
        return policy.evaluate(action, screen: screen)
    }

    /// Order: `VECTOR_CONFIRM` (test mode) > plugged-in confirmer > CLI stdin prompt. A stopped gate always says no.
    /// The user's click or key press while answering is not treated as an interruption: the pause is cleared afterwards.
    public func confirm(_ prompt: String) async -> Bool {
        if isStopped { return false }
        if hardGuardEnabled { return false }     // no confirmer and no VECTOR_CONFIRM can approve while the guard is on
        let plugged = lock.withLock { _confirmer }
        let asker = Confirmers.fromEnvironment(environment) ?? plugged ?? defaultConfirmer
        let answer = await asker(prompt)
        lock.withLock { machine.clearPause() }
        return answer && !isStopped
    }

    public func startMonitoring(onStop: @escaping () -> Void) {
        lock.lock(); self.onStop = onStop; lock.unlock()
        monitor.start { [weak self] event in
            guard let self else { return }
            self.handleInput(event, at: self.clock())
        }
    }

    public func stopMonitoring() {
        monitor.stop()
        lock.lock(); onStop = nil; lock.unlock()
    }

    public func agentWillPostInput() {
        lock.lock(); _acted = true; machine.agentWillPostInput(at: clock()); lock.unlock()
    }

    public func resume() { lock.lock(); machine.resume(); lock.unlock() }

    // MARK: Beyond the protocol

    /// `.running`, or `.unavailable(reason)` when the event tap could not be created (Input Monitoring not granted).
    /// Also treat events posted by this process as the agent's, even without the marker (default off).
    public var ownProcessIsSynthetic: Bool {
        get { monitor.ownProcessIsSynthetic }
        set { monitor.ownProcessIsSynthetic = newValue }
    }

    public var monitorStatus: InputMonitor.Status { monitor.status }

    /// Extend the agent's own-input ignore window beyond the default (e.g. a long AppleScript keystroke run).
    public func agentWillPostInput(window: TimeInterval) {
        lock.lock(); _acted = true; machine.agentWillPostInput(at: clock(), window: window); lock.unlock()
    }

    /// Feed one event (used by the tap; also by a shell that has its own event source, and by tests).
    @discardableResult
    public func handleInput(_ event: InputEvent, at t: TimeInterval) -> InputStateMachine.Outcome {
        lock.lock()
        let outcome = machine.ingest(event, at: t)
        let callback = outcome == .stopped ? onStop : nil
        lock.unlock()
        callback?()      // outside the lock; runs on the monitor thread
        return outcome
    }

    /// Wait until the pause lifts. Returns false if the gate is stopped, or `timeout` passes first.
    public func waitUntilRunnable(timeout: TimeInterval = 30) async -> Bool {
        let deadline = clock() + timeout
        while true {
            if isStopped { return false }
            let remaining = lock.withLock { machine.pauseRemaining(at: clock()) }
            if remaining <= 0 { return true }
            if clock() >= deadline { return false }
            try? await Task.sleep(nanoseconds: UInt64(min(remaining, 0.25) * 1_000_000_000))
        }
    }
}
