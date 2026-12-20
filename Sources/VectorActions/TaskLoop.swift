import Foundation
import VectorCore

/// Diff of two snapshots by ref (the screen module keeps refs stable while a window lives).
public enum ScreenDiff {
    public static func delta(from old: ScreenSnapshot, to new: ScreenSnapshot) -> ScreenDelta {
        let newScreen = old.appName != new.appName || old.pid != new.pid || old.windowTitle != new.windowTitle
        if newScreen {
            return ScreenDelta(appName: new.appName, windowTitle: new.windowTitle, menuTitle: new.menuTitle,
                               added: new.targets, isNewScreen: true)
        }
        var oldByRef: [Int: Target] = [:]
        for t in old.targets { oldByRef[t.ref] = t }
        var added: [Target] = [], changed: [Target] = []
        var seen = Set<Int>()
        for t in new.targets {
            seen.insert(t.ref)
            if let o = oldByRef[t.ref] {
                if o.role != t.role || o.label != t.label || o.value != t.value || o.isFocused != t.isFocused
                    || o.isSelected != t.isSelected { changed.append(t) }
            } else { added.append(t) }
        }
        let removed = old.targets.filter { !seen.contains($0.ref) }
        return ScreenDelta(appName: new.appName, windowTitle: new.windowTitle, menuTitle: new.menuTitle,
                           added: added, removed: removed, changed: changed)
    }

    /// True when the two snapshots show the same thing (capture time ignored).
    public static func same(_ a: ScreenSnapshot, _ b: ScreenSnapshot) -> Bool {
        a.appName == b.appName && a.pid == b.pid && a.windowTitle == b.windowTitle && a.menuTitle == b.menuTitle
            && a.targets == b.targets
    }
}

/// The act, check, continue loop for one command.
public final class TaskLoop {
    public struct Options {
        public var maxSteps: Int = 8
        /// The same action failing (or changing nothing) this many times in a row stops the loop.
        public var sameFailureLimit: Int = 2
        /// How long to wait for the screen to react after an action.
        public var changeTimeout: TimeInterval = 1.5
        /// After the first change, keep collecting follow-up changes while they keep arriving within this window.
        public var settleWindow: TimeInterval = 0.12
        public var grammar: String?
        public var maxTokens: Int = 160
        public var pausePoll: TimeInterval = 0.1
        /// Give up if the user keeps the agent paused longer than this.
        public var maxPauseWait: TimeInterval = 120
        /// A delta with more lines than this share of the screen is replaced by the full screen.
        public var fullScreenRatio: Double = 0.6

        public init(maxSteps: Int = 8, sameFailureLimit: Int = 2, changeTimeout: TimeInterval = 1.5,
                    grammar: String? = nil, maxTokens: Int = 160) {
            self.maxSteps = maxSteps; self.sameFailureLimit = sameFailureLimit; self.changeTimeout = changeTimeout
            self.grammar = grammar; self.maxTokens = maxTokens
        }
        public init(config: VectorConfig, grammar: String?) {
            self.init(maxSteps: config.maxSteps, sameFailureLimit: max(1, config.maxRetries), grammar: grammar)
        }
    }

    /// Why the loop ended.
    public enum StopReason: String, Sendable {
        case finished          // done / say
        case noMatch
        case stoppedByUser
        case pausedTooLong
        case declined          // the user said no to a confirmation
        case blocked           // the safety gate refused
        case repeatedFailure
        case unconfirmed       // typed text was not seen arriving: said so, not retyped
        case stepLimit
        case modelError
    }

    public let session: ModelSession
    public let watcher: ScreenWatcher
    public let executor: ActionExecutor
    public let gate: SafetyGate
    public var options: Options
    public var logger: TimelineLogger?
    /// Progress hook: called after each executed step (for the UI / logs).
    public var onStep: ((Int, ActionResult) -> Void)?

    /// The screen as the model last saw it; nil means the next turn sends the full screen.
    public private(set) var lastSent: ScreenSnapshot?
    public private(set) var lastStopReason: StopReason?
    private var command = ""

    public init(session: ModelSession, watcher: ScreenWatcher, executor: ActionExecutor, gate: SafetyGate,
                options: Options = Options(), logger: TimelineLogger? = nil) {
        self.session = session; self.watcher = watcher; self.executor = executor; self.gate = gate
        self.options = options; self.logger = logger
    }

    /// Forget what the model has seen (call after `session.reset()` done elsewhere).
    public func invalidateScreen() { lastSent = nil }

    /// Push the pending screen change into the model cache now (e.g. while the user is still speaking),
    /// so the command turn only pays for its own tokens.
    public func syncPendingScreen() async {
        if session.needsReset { try? await session.reset(); lastSent = nil }
        try? await appendScreenContext(prefill: true)
    }

    // MARK: run

    public func run(command: String, timeline: CommandTimeline? = nil) async -> CommandOutcome {
        self.command = command
        var tl = timeline ?? CommandTimeline(command: command)
        if tl.speechEnd == nil { tl.speechEnd = Date() }
        var results: [ActionResult] = []
        var steps = 0
        var spoken: String?
        var completed = false
        var reason: StopReason = .stepLimit
        var failStreak = 0
        var lastFailed: Action?
        var badReplies = 0

        func finish() -> CommandOutcome {
            lastStopReason = reason
            tl.ok = completed
            if tl.note == nil { tl.note = reason.rawValue }
            if tl.app == nil { tl.app = watcher.current?.appName }
            let out = CommandOutcome(timeline: tl, results: results, completed: completed, steps: steps, spoken: spoken)
            logger?.log(tl)
            return out
        }

        // Command turn, preceded by whatever changed on screen since the model last looked.
        do {
            if session.needsReset { try await session.reset(); lastSent = nil }
            try await appendScreenContext(prefill: false)
            try await session.appendTurn(Turn(role: .user, kind: .command, text: "Command: \"\(command)\""), prefill: false)
        } catch {
            reason = .modelError; tl.note = "model error: \(error)"; spoken = "Something went wrong with the model."
            return finish()
        }

        while steps < options.maxSteps {
            if let r = await holdForUser() { reason = r; spoken = r == .stoppedByUser ? nil : "I stopped because you were busy."; return finish() }

            if session.needsReset {
                do {
                    try await session.reset(); lastSent = nil
                    try await appendScreenContext(prefill: false)
                    let progress = results.map { "- \($0.action.name): \($0.message)" }.joined(separator: "\n")
                    try await session.appendTurn(Turn(role: .user, kind: .command, text: "Command: \"\(command)\""
                        + (progress.isEmpty ? "" : "\nDone so far:\n" + progress)), prefill: false)
                } catch {
                    reason = .modelError; tl.note = "model error: \(error)"; spoken = "Something went wrong with the model."
                    return finish()
                }
            }

            // Ask the model for the next action.
            let asked = Date()
            let completion: Completion
            do {
                completion = try await session.complete(grammar: options.grammar, maxTokens: options.maxTokens)
            } catch {
                if case VectorError.badAction(let msg) = error {
                    // Unreadable reply: tell the model and let it try again (counts toward the failure streak).
                    steps += 1
                    badReplies += 1
                    if badReplies >= options.sameFailureLimit {
                        reason = .modelError; tl.note = "model error: \(msg)"; spoken = "Something went wrong with the model."
                        return finish()
                    }
                    try? await session.appendTurn(Turn(role: .user, kind: .note, text: "Invalid action: \(msg)"), prefill: false)
                    continue
                }
                reason = .modelError; tl.note = "model error: \(error)"; spoken = "Something went wrong with the model."
                return finish()
            }
            let action = completion.action
            if tl.firstToken == nil {
                let ft = completion.timings.firstTokenSeconds
                tl.firstToken = ft > 0 ? asked.addingTimeInterval(ft) : Date()
            }
            tl.modelTimings.append(completion.timings)
            tl.actions.append(action.jsonString)
            steps += 1

            // Terminal actions end the loop.
            if action.isTerminal {
                if tl.actionSent == nil { tl.actionSent = Date() }
                let r = executor.canExecute(action) ? await executor.execute(action, screen: watcher.current)
                                                    : Self.terminalResult(action)
                results.append(r); onStep?(steps, r)
                spoken = r.spoken ?? Self.terminalResult(action).spoken
                if case .noMatch = action { reason = .noMatch; completed = false } else { reason = .finished; completed = true }
                return finish()
            }

            // Re-check the user before touching the screen: they may have pressed Esc during generation.
            if let r = await holdForUser() { reason = r; spoken = r == .stoppedByUser ? nil : "I stopped because you were busy."; return finish() }

            // Safety gate.
            var approved = false
            var verdict = gate.check(action, screen: watcher.current)
            while case .block = verdict, gate.isPaused, !gate.isStopped {
                if let r = await holdForUser() { reason = r; return finish() }
                verdict = gate.check(action, screen: watcher.current)
            }
            switch verdict {
            case .allow: break
            case .block(let why):
                let r = ActionResult(action: action, ok: false, message: "blocked: \(why)")
                results.append(r); onStep?(steps, r)
                reason = gate.isStopped ? .stoppedByUser : .blocked
                spoken = reason == .stoppedByUser ? nil : "I can't do that: \(why)."
                return finish()
            case .confirm(let prompt):
                if await gate.confirm(prompt) { approved = true } else {
                    let r = ActionResult(action: action, ok: false, message: "the user declined: \(prompt)", needsConfirmation: true)
                    results.append(r); onStep?(steps, r)
                    reason = .declined; spoken = "Okay, I won't."
                    return finish()
                }
            }
            if gate.isStopped { reason = .stoppedByUser; return finish() }

            // Act.
            if tl.actionSent == nil { tl.actionSent = Date() }
            var r = await run(action, approved: approved)
            if r.needsConfirmation, !approved {
                // An executor asked for confirmation the gate did not: ask now, then run it approved.
                if await gate.confirm(r.message) {
                    approved = true
                    r = await run(action, approved: true)
                } else {
                    results.append(r); onStep?(steps, r)
                    reason = .declined; spoken = "Okay, I won't."
                    return finish()
                }
            }
            results.append(r); onStep?(steps, r)
            if case .typeText = action, r.message.hasPrefix(UIActionExecutor.unconfirmedTyping) {
                // Never reported as done whatever the model would say next, and never typed a second time.
                reason = .unconfirmed; tl.note = r.message; spoken = r.message
                return finish()
            }
            if r.isBlocked {
                // The gate refused inside the executor (nothing was posted): terminal, never retried.
                reason = gate.isStopped ? .stoppedByUser : .blocked
                tl.note = r.message
                spoken = reason == .stoppedByUser ? nil : "I can't do that: \(r.message.dropFirst(ActionResult.blockedPrefix.count).trimmingCharacters(in: .whitespaces))."
                return finish()
            }
            try? await session.appendTurn(Turn(role: .user, kind: .result,
                                               text: "Result: \(r.ok ? "ok" : "failed") - \(r.message)"), prefill: true)

            // Check: wait for the screen to react, then tell the model what changed.
            let changed = await waitForChange(stamp: &tl)
            if !changed {
                try? await session.appendTurn(Turn(role: .user, kind: .delta, text: "Screen changes:\n(no visible change)"),
                                              prefill: false)
            }

            // Continue, unless the same action keeps failing.
            if !r.ok || !changed {
                failStreak = (lastFailed == action) ? failStreak + 1 : 1
                lastFailed = action
            } else { failStreak = 0; lastFailed = nil }
            if failStreak >= options.sameFailureLimit {
                reason = .repeatedFailure
                tl.note = "repeated failure: \(action.name) - \(r.message)"
                spoken = r.ok ? "That didn't seem to do anything, so I stopped." : "I couldn't do that: \(r.message)."
                return finish()
            }
        }
        reason = .stepLimit
        spoken = "I stopped after \(options.maxSteps) steps without finishing."
        return finish()
    }

    // MARK: helpers

    private func run(_ action: Action, approved: Bool) async -> ActionResult {
        let screen = watcher.current
        return await ActionContext.$command.withValue(command) {
            if approved {
                return await ActionApproval.$approved.withValue(action) { await executor.execute(action, screen: screen) }
            }
            return await executor.execute(action, screen: screen)
        }
    }

    static func terminalResult(_ a: Action) -> ActionResult {
        switch a {
        case .done(let s): return ActionResult(action: a, ok: true, message: "task finished", spoken: s.isEmpty ? nil : s)
        case .say(let t): return ActionResult(action: a, ok: true, message: "answered aloud", spoken: t)
        case .noMatch(let r):
            return ActionResult(action: a, ok: true, message: "nothing on screen matches" + (r.isEmpty ? "" : ": \(r)"),
                                spoken: r.isEmpty ? "I couldn't find that on the screen." : "I couldn't do that: \(r)")
        default: return ActionResult(action: a, ok: false, message: "not terminal")
        }
    }

    /// Returns nil to go on; a reason to stop. Waits while the user is busy with mouse or keyboard.
    private func holdForUser() async -> StopReason? {
        if gate.isStopped { return .stoppedByUser }
        guard gate.isPaused else { return nil }
        let end = Date().addingTimeInterval(options.maxPauseWait)
        while gate.isPaused {
            if gate.isStopped { return .stoppedByUser }
            if Date() > end { return .pausedTooLong }
            try? await Task.sleep(nanoseconds: UInt64(options.pausePoll * 1_000_000_000))
        }
        return gate.isStopped ? .stoppedByUser : nil
    }

    /// Wait for the reaction to an action; append what changed. Returns false when nothing changed.
    private func waitForChange(stamp tl: inout CommandTimeline) async -> Bool {
        var deltas: [ScreenDelta] = []
        if let first = await watcher.waitForChange(timeout: options.changeTimeout) {
            if tl.changeSeen == nil { tl.changeSeen = Date() }
            deltas.append(first)
            // Collect the rest of a burst (a window opening sends several).
            while deltas.count < 6, let more = await watcher.waitForChange(timeout: options.settleWindow) { deltas.append(more) }
        }
        // Prefer the cumulative diff of what the model saw against the current screen.
        if let cur = watcher.current, let last = lastSent, !ScreenDiff.same(cur, last) {
            if tl.changeSeen == nil { tl.changeSeen = Date() }
            try? await appendScreenContext(prefill: false)
            return true
        }
        let real = deltas.filter { !$0.isEmpty }
        guard !real.isEmpty else { return false }
        let text = real.map(\.compactText).joined(separator: "\n")
        try? await session.appendTurn(Turn(role: .user, kind: .delta, text: "Screen changes:\n" + text), prefill: false)
        if lastSent == nil, let cur = watcher.current { lastSent = cur }
        return true
    }

    /// Send the full screen if the model has not seen it (or it switched), else the delta, else nothing.
    private func appendScreenContext(prefill: Bool) async throws {
        var cur = watcher.current
        if cur == nil { _ = try? await watcher.refresh(); cur = watcher.current }
        guard let cur else { return }
        if let last = lastSent {
            if ScreenDiff.same(last, cur) { return }
            let d = ScreenDiff.delta(from: last, to: cur)
            let lines = d.added.count + d.removed.count + d.changed.count
            let big = Double(lines) > options.fullScreenRatio * Double(max(cur.targets.count, 1)) && cur.targets.count > 4
            if !d.isNewScreen, !big {
                try await session.appendTurn(Turn(role: .user, kind: .delta, text: "Screen changes:\n" + d.compactText),
                                             prefill: prefill)
                lastSent = cur
                return
            }
        }
        try await session.appendTurn(Turn(role: .user, kind: .screen, text: "Screen:\n" + cur.compactText), prefill: prefill)
        lastSent = cur
    }
}
