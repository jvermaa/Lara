import AppKit
import VectorCore
import VectorKit
import VectorOverlay
import VectorVoice
import VectorActions
import VectorScreen
import VectorModel

/// What the menu shows.
enum AppPhase: Equatable {
    case notStarted(String), starting, ready, listening, transcribing, thinking, speaking, paused, stopped, error(String)

    var text: String {
        switch self {
        case .notStarted(let why): return "Not started: \(why)"
        case .starting: return "Starting…"
        case .ready: return "Ready"
        case .listening: return "Listening…"
        case .transcribing: return "Transcribing…"
        case .thinking: return "Working…"
        case .speaking: return "Speaking…"
        case .paused: return "Paused (Resume to continue)"
        case .stopped: return "Stopped (Resume to run commands again)"
        case .error(let e): return "Error: \(e)"
        }
    }

    /// Drawn beside the menu-bar "L" in place of the pointer; nil = the pointer (ready, starting).
    var symbol: String? {
        switch self {
        case .listening: return "mic.fill"
        case .transcribing, .thinking: return "ellipsis"
        case .speaking: return "speaker.wave.2.fill"
        case .paused: return "pause.fill"
        case .stopped: return "stop.fill"
        case .error, .notStarted: return "exclamationmark"
        default: return nil
        }
    }
}

/// The only place the app names VectorKit / VectorVoice / VectorActions types: push-to-talk -> transcriber ->
/// assistant -> speaker, with the overlay HUD timer and the safety-gate confirmation dialog.
@MainActor
final class AssistantController {
    private(set) var config: VectorConfig
    private(set) var assistant: Assistant?
    private var ptt: HotkeyPushToTalk?
    private var current: Task<Void, Never>?
    private(set) var phase: AppPhase = .notStarted("waiting for permissions")
    /// Pause chosen before the assistant existed; once it runs, the assistant's own state is the truth.
    private var pausedEarly = false
    /// A command (voice or typed) is between its start and `finish`.
    private(set) var busy = false
    private var stateTimer: Timer?
    /// Called with every finished command (the self-test reads it).
    var onOutcome: ((CommandOutcome) -> Void)?
    /// Model, prefix and first screen are loaded (`Assistant.start` returned).
    private(set) var assistantReady = false
    /// The speech model is loaded (its first load after a cache clear takes ~30 s).
    private(set) var voiceReady = false
    /// Waiters for `assistantReady && voiceReady` (a key press during loading is kept, not dropped).
    private var readyWaiters: [CheckedContinuation<Bool, Never>] = []
    /// Called once when everything is loaded and push-to-talk is armed.
    var onReady: (() -> Void)?
    private(set) var serverNote: String?
    var onPhase: ((AppPhase) -> Void)?
    let log: AppLog
    /// A `vector daemon` is up: commands go to its warm session and this app runs no model session or screen
    /// sync of its own. Two sessions on the server's single slot evict each other's cache, and every command
    /// then re-reads the whole prefix and screen (seconds instead of a fraction of one).
    private(set) var viaDaemon = false
    /// This app's own session is started (prefix warm, screen sync running).
    private var localStarted = false
    private var daemonTick = 0
    private var checkingDaemon = false
    private var socketPath: String { DaemonPaths.socket(config) }

    nonisolated private static func daemonUp(_ path: String) async -> Bool {
        await Task.detached { DaemonClient.isUp(socketPath: path) }.value
    }
    nonisolated private static func daemonSend(_ req: DaemonRequest, _ path: String) async -> DaemonResponse? {
        await Task.detached { DaemonClient.send(req, socketPath: path) }.value
    }

    static let tierKey = "modelTier"

    init(config: VectorConfig, log: AppLog) {
        var c = config
        if ProcessInfo.processInfo.environment["VECTOR_TIER"] == nil,
           let saved = UserDefaults.standard.string(forKey: Self.tierKey), let t = ModelTier(rawValue: saved) { c.tier = t }
        self.config = c
        self.log = log
    }

    var hotkeyName: String {
        let n = Hotkey.fromEnvironment().name
        return n.replacingOccurrences(of: "_", with: " ").capitalized
    }

    private func set(_ p: AppPhase) { guard p != phase else { return }; phase = p; onPhase?(p) }

    /// Stop is set by the menu, by `vector stop` or by Esc-Esc in the safety gate: read it from the assistant.
    var stopped: Bool { assistant?.isStopped ?? false }
    var paused: Bool { assistant?.isPaused ?? pausedEarly }

    /// The phase when nothing is listening, transcribing or speaking.
    private func restingPhase() -> AppPhase {
        guard assistant != nil else { return phase }
        if stopped { return .stopped }
        if paused { return .paused }
        return busy ? .thinking : .ready
    }

    /// Esc-Esc stops through the safety gate without telling the app: keep the icon and menu in step with it.
    private func startStateTimer() {
        stateTimer?.invalidate()
        stateTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.syncPhase()
                self.daemonTick += 1
                if self.daemonTick % 3 == 0 { self.checkDaemon() }
            }
        }
    }

    /// Follow a `vector daemon` that comes up or goes away while the app runs: never two sessions on one slot.
    private func checkDaemon() {
        guard assistantReady, !busy, !checkingDaemon, let a = assistant else { return }
        checkingDaemon = true
        let path = socketPath
        Task { [weak self] in
            let up = await Self.daemonUp(path)
            guard let self else { return }
            self.checkingDaemon = false
            guard self.assistant === a, !self.busy, self.assistantReady, up != self.viaDaemon else { return }
            if up {
                self.viaDaemon = true
                self.stopLocalSession(a)
                self.log("vector daemon came up on \(path): commands go to its warm session; own session and screen sync stopped")
            } else {
                self.log("vector daemon on \(path) went away: starting this app's own session")
                self.viaDaemon = false
                self.assistantReady = false
                do { try await self.startLocalSession(a, again: true) } catch { self.log("own session failed to start: \(error)") }
                self.assistantReady = true
            }
        }
    }

    /// Start this app's own session: prefix warm-up, screen watcher and the background screen push.
    private func startLocalSession(_ a: Assistant, again: Bool) async throws {
        let restore = pinScreenAwayFromSelf(a)
        defer { restore() }
        let times = try await a.start(prepareVoice: false)
        localStarted = true
        log("assistant started: \(times)")
        // The daemon had the slot meanwhile: forget what this session believed the server holds, push the screen again.
        if again { await a.resetConversation() }
    }

    private func stopLocalSession(_ a: Assistant) {
        guard localStarted else { return }
        let wasPaused = a.isPaused, wasStopped = a.isStopped
        a.shutdown()                 // watcher and input monitoring off; it also sets Stop, which is not the user's
        a.resume()
        if wasPaused { a.pause() }
        if wasStopped { a.stop() }
        localStarted = false
    }

    /// Re-read the real state; only touches the resting phases (never interrupts listening or speaking).
    func syncPhase() {
        switch phase {
        case .ready, .thinking, .paused, .stopped: set(restingPhase())
        default: break
        }
    }

    // MARK: Lifecycle

    var isReady: Bool { assistantReady && voiceReady }

    private func waitUntilReady() async -> Bool {
        if isReady { return true }
        if assistant == nil { return false }
        return await withCheckedContinuation { readyWaiters.append($0) }
    }

    private func releaseWaiters(_ ok: Bool) {
        let w = readyWaiters; readyWaiters = []
        for c in w { c.resume(returning: ok) }
    }

    /// HUD line while loading; the menu-bar icon can be hidden behind the notch, so the HUD is the visible state.
    private func loading(_ note: String) {
        log("loading: \(note)")
        Overlay.shared.hudShow(stage: "starting", note: note)
    }

    func start() async {
        guard assistant == nil else { return }
        set(.starting)
        assistantReady = false; voiceReady = false
        log("starting assistant, tier \(config.tier.rawValue), server \(config.baseURL.absoluteString)")
        loading("Lara starting: loading the model…")
        do {
            let a = try Assistant.live(config: config, voice: true)
            a.speakReplies = false                       // the app speaks, so Stop can cut it off
            a.confirmHandler = { [weak self] prompt in
                Overlay.shared.hudSet(stage: .confirming)
                self?.log("confirm? \(prompt)")
                let yes = await Dialogs.confirmAsync(prompt)
                self?.log("confirm answer: \(yes ? "yes" : "no")")
                return yes
            }
            wireOverlay(a)
            assistant = a
            // Push-to-talk is armed first: a press while the models load is recorded and runs once they are ready.
            try startPushToTalk()
            if pausedEarly { a.pause() }
            startStateTimer()
            // Speech model in the background, in parallel with the language model.
            let voice = Task { [weak self] () -> Double in
                let t = Date()
                if let tr = a.parts.transcriber { try? await tr.prepare() }
                let s = Date().timeIntervalSince(t)
                self?.voiceLoaded(s)
                return s
            }
            if await Self.daemonUp(socketPath) {
                viaDaemon = true
                log("vector daemon is up on \(socketPath): commands go to its warm session (no second session on the model server)")
            } else {
                do { try await startLocalSession(a, again: false) } catch { voice.cancel(); throw error }
            }
            assistantReady = true
            serverNote = await serverModelNote()
            if let n = serverNote { log(n) }
            if !voiceReady { loading("loading speech model…") }
            _ = await voice.value
            becameReady()
        } catch {
            log("start failed: \(error)")
            Overlay.shared.hudFinish(ok: false, note: "Lara could not start: \(error)")
            releaseWaiters(false)
            set(.error(String(describing: error)))
        }
    }

    private func voiceLoaded(_ seconds: Double) {
        voiceReady = true
        log(String(format: "speech model loaded in %.1f s", seconds))
    }

    private func becameReady() {
        guard isReady else { return }
        let key = hotkeyName
        log("ready: push-to-talk armed on \(key)")
        set(restingPhase())
        let note = "Lara ready: hold \(key) to talk"
        if !busy {
            Overlay.shared.hudShow(stage: "ready", note: note)
            DispatchQueue.main.asyncAfter(deadline: .now() + 6) {
                if Overlay.shared.hudState.stage == "ready" { Overlay.shared.hudHide() }
            }
        }
        releaseWaiters(true)
        onReady?()
    }

    /// The screen reader must never read Vector's own windows: its accessibility tree would be answered in-process on
    /// the reader's background thread, which AppKit aborts on (the crash after Run setup, when Vector's own windows
    /// were in front for the first read). Until the first screen is read, pin the reader to the app in front (or
    /// Finder when Vector itself is in front); after that the reader keeps the last other app on its own.
    private func pinScreenAwayFromSelf(_ a: Assistant) -> () -> Void {
        guard let src = (a.parts.watcher as? AXScreenWatcher)?.source, src.pinnedPID == nil else { return {} }
        let me = getpid()
        var pid = NSWorkspace.shared.frontmostApplication?.processIdentifier
        if pid == nil || pid == me {
            pid = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first?.processIdentifier
        }
        guard let target = pid, target != me else { return {} }
        src.pinnedPID = target
        log("first screen read pinned to pid \(target) (\(NSRunningApplication(processIdentifier: target)?.localizedName ?? "?"))")
        return { src.pinnedPID = nil }
    }

    func shutdown() {
        stateTimer?.invalidate(); stateTimer = nil
        assistantReady = false; voiceReady = false
        releaseWaiters(false)
        if let a = assistant { pausedEarly = a.isPaused }
        ptt?.stop(); ptt = nil
        current?.cancel(); current = nil
        assistant?.parts.speaker?.stopSpeaking()
        // Watcher and input monitoring off too: after a tier switch the old assistant kept pushing every screen
        // change into the one model slot (20 Dec, 20:16-20:23: three assistants at once, commands never ran).
        assistant?.shutdown()
        assistant?.parts.server?.stop()                  // only stops a server this app launched
        assistant = nil
        viaDaemon = false; localStarted = false
    }

    /// Switch between the 35B and the Lite model: tear down, restart with the other tier.
    func setTier(_ t: ModelTier) async {
        guard t != config.tier else { return }
        UserDefaults.standard.set(t.rawValue, forKey: Self.tierKey)
        config.tier = t
        let wasStarted = assistant != nil
        shutdown()
        log("model tier -> \(t.rawValue)")
        if wasStarted { await start() }
    }

    /// The executor's pre-press hook drives the highlight; a circle action also gets the long oval.
    private func wireOverlay(_ a: Assistant) {
        let hook: (CGRect) -> Void = { f in
            Overlay.shared.willAct(frame: f)
            Overlay.shared.hudSet(stage: .acting)
        }
        var uis: [UIActionExecutor] = []
        if let ui = a.parts.executor as? UIActionExecutor { uis.append(ui) }
        if let chain = a.parts.executor as? CompositeExecutor {
            uis += chain.executors.compactMap { $0 as? UIActionExecutor }
        }
        for ui in uis where ui.willAct == nil { ui.willAct = hook }
        log("overlay hooked into \(uis.count) UI executor(s)")
    }

    private func startPushToTalk() throws {
        let p = HotkeyPushToTalk()
        p.onUtterance = { [weak self] u in
            MainActor.assumeIsolated { self?.heard(samples: u.samples, speechEnd: u.speechEnd) }
        }
        p.onCancel = { [weak self] why in
            MainActor.assumeIsolated {
                self?.keyHeld = false; self?.keyDownAt = nil
                self?.log("push-to-talk cancelled: \(why)")
                if let self, self.phase == .listening { Overlay.shared.hudHide(); self.set(self.restingPhase()) }
            }
        }
        try p.start(onSpeechStart: { [weak self] in MainActor.assumeIsolated { self?.speechStarted() } },
                    onSpeechEnd: { _ in })
        ptt = p
        log("push-to-talk on \(p.hotkey.name)")
    }

    // MARK: Commands

    private func speechStarted() {
        keyHeld = true; keyDownAt = Date()
        // Never record over our own voice: the key cuts the spoken reply at once.
        assistant?.parts.speaker?.stopSpeaking()
        guard assistant != nil, !busy else { return }
        if stopped || paused {
            Overlay.shared.hudShow(stage: .paused, note: stopped ? "stopped: choose Resume in the Lara menu" : "paused: choose Resume in the Lara menu")
            return
        }
        assistant?.parts.speaker?.stopSpeaking()
        Overlay.shared.hudShow(stage: .listening, note: isReady ? nil : "still loading: your command runs when ready")
        logHUD("key down")
        set(.listening)
    }

    private func heard(samples: [Float], speechEnd: Date) {
        let down = keyDownAt
        keyHeld = false; keyDownAt = nil
        guard let a = assistant, !busy, !stopped, !paused else { return }
        // A recording that overlaps a spoken reply may hold the reply itself: never run it as a command.
        // Key down cuts the reply at once, so a fraction of a second of overlap is normal; more means our voice is in it.
        let start = down ?? speechEnd.addingTimeInterval(-Double(samples.count) / 16000)
        if let since = speakingSince,
           min(speechEnd, speakingUntil ?? Date()).timeIntervalSince(max(start, since)) > 0.5 {
            log("recording dropped: it overlapped the spoken reply")
            Overlay.shared.hudFinish(ok: false, reply: "I didn't catch that over my own voice. Please say it again.", note: nil)
            return
        }
        busy = true
        current = Task { [weak self] in await self?.handleVoice(a, samples: samples, speechEnd: speechEnd) }
    }

    private func handleVoice(_ a: Assistant, samples: [Float], speechEnd: Date) async {
        let hud = Overlay.shared
        if !isReady {
            log("utterance during loading: kept until ready")
            hud.hudShow(stage: "starting", note: voiceReady ? "still loading the model: your command runs when ready"
                                                             : "still loading the speech model: your command runs when ready")
            guard await waitUntilReady() else { return fail("Lara could not start") }
        }
        hud.hudBegin(speechEnd: speechEnd, stage: .transcribing)
        set(.transcribing)
        guard let tr = a.parts.transcriber else { return fail("no speech recognizer loaded") }
        let text: String
        do {
            text = try await tr.transcribe(samples: samples, sampleRate: 16000).text
                .trimmingCharacters(in: .whitespacesAndNewlines)
        } catch { return fail("transcribe: \(error)") }
        guard !text.isEmpty else {
            // Say what the recording held, so a silent microphone and a recognizer that dropped speech can be told apart.
            let peak = samples.reduce(Float(0)) { max($0, abs($1)) }
            let rms = samples.isEmpty ? 0 : (samples.reduce(Float(0)) { $0 + $1 * $1 } / Float(samples.count)).squareRoot()
            let loudStart = samples.firstIndex { abs($0) > 0.02 }.map { String(format: "%.2f s", Double($0) / 16000) } ?? "never"
            log(String(format: "heard nothing: %.2f s of audio, peak %.4f, rms %.5f, first sound above 0.02 at %@",
                       Double(samples.count) / 16000, peak, rms, loudStart))
            return fail("heard nothing")
        }
        hud.hudSet(transcript: text)
        hud.hudSet(stage: .thinking)
        log(String(format: "transcript \"%@\" %.3f s after release", text, Date().timeIntervalSince(speechEnd)))
        logHUD("transcript")
        set(.thinking)
        countsAtStart = sessionCounts(a)
        let outcome = await run(a, text, source: "voice", speechEnd: speechEnd, transcriptReady: Date())
        await finish(a, outcome)
    }

    func runTyped(_ text: String) {
        guard let a = assistant else { return }
        guard isReady else { Dialogs.info("Lara is still loading", "Try again in a few seconds."); return }
        if stopped || paused {
            Dialogs.info("Lara is \(stopped ? "stopped" : "paused")", "Choose Resume in the Lara menu first.")
            return
        }
        guard !busy else { Dialogs.info("Lara is busy", "Another command is still running; Stop it first."); return }
        busy = true
        current = Task { [weak self] in
            guard let self else { return }
            let t0 = Date()
            Overlay.shared.hudBegin(speechEnd: t0, transcript: text, stage: .thinking)
            self.set(.thinking)
            self.countsAtStart = self.sessionCounts(a)
            let outcome = await self.run(a, text, source: "typed", speechEnd: t0, transcriptReady: t0)
            await self.finish(a, outcome)
        }
    }

    /// Self-test only: one typed command straight to the session that would run it (this app's or the daemon's),
    /// past the menu's own Stop/Pause guard, to prove the session refuses it too.
    func runForSelfTest(_ text: String) async -> CommandOutcome {
        guard let a = assistant else {
            var tl = CommandTimeline(command: text, source: "typed", app: nil); tl.note = "not started"
            return CommandOutcome(timeline: tl, results: [], completed: false, steps: 0)
        }
        let t0 = Date()
        let o = await run(a, text, source: "typed (self-test)", speechEnd: t0, transcriptReady: t0)
        log("selftest command \"\(text)\" while stopped: steps=\(o.steps) note=\(o.timeline.note ?? "")")
        return o
    }

    /// One command, on this app's session or on the running daemon's.
    private func run(_ a: Assistant, _ text: String, source: String, speechEnd: Date, transcriptReady: Date) async -> CommandOutcome {
        guard viaDaemon else {
            return await a.run(command: text, source: source, speechEnd: speechEnd, transcriptReady: transcriptReady, maxSteps: nil)
        }
        // Confirmations are answered no: the daemon has no dialog to ask with (and sending is refused anyway).
        let req = DaemonRequest(op: "run", command: text, confirm: false, submittedAt: speechEnd.timeIntervalSince1970)
        if let r = await Self.daemonSend(req, socketPath), var o = r.outcome {
            o.timeline.source = source + " via daemon"
            o.timeline.transcriptReady = transcriptReady
            return o
        }
        log("vector daemon did not answer: running on this app's own session")
        viaDaemon = false
        do { try await startLocalSession(a, again: true) } catch {
            var tl = CommandTimeline(command: text, source: source, app: nil)
            tl.speechEnd = speechEnd; tl.transcriptReady = transcriptReady; tl.ok = false; tl.note = "no session: \(error)"
            return CommandOutcome(timeline: tl, results: [], completed: false, steps: 0)
        }
        return await a.run(command: text, source: source, speechEnd: speechEnd, transcriptReady: transcriptReady, maxSteps: nil)
    }

    private func finish(_ a: Assistant, _ o: CommandOutcome) async {
        let hud = Overlay.shared
        hud.hudApply(o.timeline)
        if let r = o.results.last { hud.hudSet(lastAction: r.action) }
        for r in o.results where r.ok {
            if case .circle(let ref) = r.action, let t = a.lastTargets.last(where: { $0.ref == ref }) {
                hud.circle(frame: t.frame, label: t.label.isEmpty ? nil : t.label)
            }
        }
        let reply = PlainReply.text(for: o)
        // The note line keeps the technical detail for a success; for a failure the reply already says why.
        hud.hudFinish(ok: o.completed, reply: reply, note: o.completed ? o.timeline.note : nil)
        logHUD("finished")
        let tl = o.timeline
        func gap(_ d: Date?) -> String { guard let s = tl.speechEnd, let d else { return "-" }; return String(format: "%.2f", d.timeIntervalSince(s)) }
        log("command \"\(tl.command)\" ok=\(o.completed) steps=\(o.steps) source=\(tl.source) app=\(tl.app ?? "-") "
            + "from speech end (s): transcript \(gap(tl.transcriptReady)) firstToken \(gap(tl.firstToken)) "
            + "action \(gap(tl.actionSent)) changeSeen \(gap(tl.changeSeen)) note=\(tl.note ?? "")")
        logModelSplit(a, tl)
        for r in o.results {
            log("  action \(r.action.jsonString) ok=\(r.ok) \(r.message.prefix(160))")
        }
        if let s = o.spoken { log("  reply: \(s.prefix(200))") }
        busy = false
        current = nil
        onOutcome?(o)
        if shouldSpeak(source: tl.source), !Task.isCancelled, !a.isStopped, let sp = a.parts.speaker {
            if !PlainReply.worthSaying(o) {
                log("reply not spoken: a finished action (shown on the HUD)")
            } else if keyHeld {
                log("reply not spoken: the push-to-talk key is held")
            } else {
                set(.speaking)
                speakingSince = Date(); speakingUntil = nil
                log("speaking reply (\(reply.count) chars)")
                await sp.speak(reply)
                speakingUntil = Date()
            }
        }
        // A key press during the reply already moved on to listening: leave that alone.
        if phase != .listening { set(restingPhase()) }
    }

    /// Speak the reply aloud only for spoken commands, and not when VECTOR_SPEAK=off.
    private func shouldSpeak(source: String) -> Bool {
        let env = ProcessInfo.processInfo.environment["VECTOR_SPEAK"]?.lowercased()
        if env == "off" || env == "0" || env == "no" || env == "false" { return false }
        return source.hasPrefix("voice")
    }

    /// The push-to-talk key is down (set on key down even while busy, cleared when the recording ends).
    private var keyHeld = false
    private var keyDownAt: Date?
    /// When the last spoken reply started and ended: a recording that overlaps it may hold our own voice.
    private var speakingSince: Date?
    private var speakingUntil: Date?

    /// Session call/miss counters at the end of the previous command (background pushes happen in between).
    private var lastCounts: (calls: Int, misses: Int)?
    private var countsAtStart: (calls: Int, misses: Int)?

    private func sessionCounts(_ a: Assistant) -> (calls: Int, misses: Int)? {
        guard let s = a.parts.session as? LlamaSession else { return nil }
        return (s.callCount, s.cacheMissCount)
    }

    /// Where the time went, per model call: when the prompt left (after the screen push and any wait for the
    /// session's own background pushes), first token, tokens evaluated, and whether the server reused its cache.
    private func logModelSplit(_ a: Assistant, _ tl: CommandTimeline) {
        func since(_ d: Date?) -> String {
            guard let s = tl.speechEnd, let d else { return "-" }; return String(format: "%.2f", d.timeIntervalSince(s))
        }
        var parts: [String] = []
        if let first = tl.modelTimings.first, let ft = tl.firstToken {
            parts.append("prompt sent \(since(ft.addingTimeInterval(-first.firstTokenSeconds)))")
        }
        let prefix = (a.parts.session as? LlamaSession)?.prefixTokens ?? 0
        for (i, m) in tl.modelTimings.enumerated() {
            // Everything before the newly evaluated part should have come from the cache; less than the bare prefix
            // means another client had the server's single slot in between.
            let reuse = m.cachedTokens >= max(0, m.promptTokens - m.newTokens - 16) && m.cachedTokens > 0
                ? (m.cachedTokens < prefix ? "partly (below the prefix)" : "yes") : "NO"
            parts.append(String(format: "call %d: first token %.2f s, total %.2f s, prompt %d = cached %d + evaluated %d, out %d, cache reused %@",
                                i + 1, m.firstTokenSeconds, m.totalSeconds, m.promptTokens, m.cachedTokens, m.newTokens,
                                m.outputTokens, reuse))
        }
        if !tl.source.hasSuffix("via daemon"), let now = sessionCounts(a), let start = countsAtStart {
            let before = lastCounts.map { "background calls since last command \(start.calls - $0.calls) (cache misses \(start.misses - $0.misses)); " } ?? ""
            parts.append(before + "calls in command \(now.calls - start.calls) (misses \(now.misses - start.misses)); queue wait \(String(format: "%.2f", a.lastQueueWait)) s")
            lastCounts = now
        }
        for p in parts { log("  split: \(p)") }
    }

    private func fail(_ why: String) {
        log("command failed: \(why)")
        Overlay.shared.hudFinish(ok: false, reply: PlainReply.plain(why), note: nil)
        logHUD("failed")
        busy = false
        current = nil
        set(restingPhase())
    }

    /// One line with what the HUD shows (stage, transcript, last action, note), for end-to-end checks.
    private func logHUD(_ when: String) {
        let h = Overlay.shared.hudState
        log("hud[\(when)]: stage=\(h.stage.rawValue) transcript=\(h.transcript ?? "-") action=\(h.lastAction ?? "-") note=\(h.note ?? "-") reply=\(HUDFormat.replyText(h).map { "\"\($0)\"" } ?? "-") available=\(Overlay.shared.isAvailable)")
    }

    // MARK: Controls

    /// The user's Stop: the running command ends before its next action (a model call in flight is cancelled),
    /// speech is cut, overlays go. New commands are refused until Resume, the same as Esc-Esc.
    func stopCurrent() {
        assistant?.stop()
        if viaDaemon { tellDaemon("cancel") }
        current?.cancel()                                 // only skips the spoken reply; the loop ends through stop()
        assistant?.parts.speaker?.stopSpeaking()
        Overlay.shared.clearShapes()
        Overlay.shared.hudFinish(ok: false, note: "stopped: choose Resume to run commands again")
        log("stop pressed (running command: \(busy ? "yes" : "no"))")
        set(restingPhase())
    }

    /// Pause holds the running command before its next action and ignores push-to-talk; Resume clears Pause and
    /// Stop (also an Esc-Esc stop) and lets a held command go on.
    func setPaused(_ p: Bool) {
        if p {
            pausedEarly = true
            assistant?.pause()
            if viaDaemon { tellDaemon("pause") }
            assistant?.parts.speaker?.stopSpeaking()
            Overlay.shared.hudShow(stage: .paused, note: "held until Resume; push-to-talk ignored")
        } else {
            pausedEarly = false
            assistant?.resume()
            if viaDaemon { tellDaemon("resume") }
            Overlay.shared.hudHide()
        }
        log(p ? "paused (running command: \(busy ? "held" : "none"))" : "resumed")
        if assistant == nil { set(p ? .paused : .notStarted("not started")) } else { set(restingPhase()) }
    }

    private func tellDaemon(_ op: String) {
        let path = socketPath
        Task { [weak self] in
            let r = await Self.daemonSend(DaemonRequest(op: op), path)
            self?.log("daemon \(op): \(r?.text ?? r?.error ?? "no answer")")
        }
    }

    /// Which model the server on the configured port has loaded, if it is not the one this tier expects.
    private func serverModelNote() async -> String? {
        var req = URLRequest(url: config.baseURL.appendingPathComponent("props"))
        req.timeoutInterval = 2
        guard let (data, _) = try? await URLSession.shared.data(for: req),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let path = obj["model_path"] as? String else { return nil }
        let want = config.tier == .full ? VectorConfig.fullModelFile : VectorConfig.liteModelFile
        let have = (path as NSString).lastPathComponent
        return have == want ? nil : "server on port \(config.port) runs \(have), not \(want) (it was not started by Lara; restart it to switch)"
    }
}
