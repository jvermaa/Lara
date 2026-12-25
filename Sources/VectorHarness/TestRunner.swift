import Foundation
import VectorCore
import VectorKit

/// Runs the owner's exit tests. Every suite writes app/logs/tests/<suite>.json (and a .txt table).
public final class TestRunner: @unchecked Sendable {
    public static let allSuites = ["appbuild", "guard", "nomatch", "typed20", "appswitch", "multistep10", "stop", "audio30", "demo", "voicepipe", "offline"]
    /// Suites that drive the real screen and so take the screen lock.
    public static let liveSuites: Set<String> = ["typed20", "appswitch", "multistep10", "stop", "audio30", "demo"]

    public let config: VectorConfig
    public let mode: String
    let out: (String) -> Void
    let env: LiveEnv
    private var assistant: Assistant?
    private var assistantError: String?
    private var guardPassed: Bool?
    private var guardFailures: [String] = []
    lazy var lock = ScreenLock(config: config)
    /// Seconds between a test's setup finishing and the command being issued.
    public var settle: Double = Double(ProcessInfo.processInfo.environment["VECTOR_TEST_SETTLE"] ?? "") ?? 1.0

    public init(config: VectorConfig, mode: String = "live", out: @escaping (String) -> Void) {
        self.config = config; self.mode = mode; self.out = out
        env = LiveEnv(config: config)
    }

    public func finish() async {
        assistant?.shutdown()
        lock.release()
    }

    // MARK: Dispatch

    public func run(suite: String) async -> SuiteResult {
        out("== running \(suite) [\(mode)]")
        if mode == "netwatch" { startNetWatch() }
        var r: SuiteResult
        guard await waitForDisk() else {
            return .notRun(suite, mode: mode, criteria: Self.criteria[suite] ?? "", why: "less than 1.5 GB free on disk")
        }
        switch suite {
        case "appbuild": r = appbuild()
        case "guard": r = await guardSuite(); guardPassed = r.pass; guardFailures = r.cases.filter { !$0.pass }.map { "\($0.id): \($0.got)" }
        case "nomatch": r = await nomatch()
        case "voicepipe": r = await voicepipe()
        case "offline": r = await offline()
        case "typed20", "appswitch", "multistep10", "stop", "audio30", "demo": r = await live(suite)
        default: r = .notRun(suite, mode: mode, criteria: "", why: "unknown suite")
        }
        r.finishedAt = Date()
        let (disk, swap) = Self.diskAndSwap()
        r.summary["freeDiskGB"] = (disk * 10).rounded() / 10
        r.summary["swapUsedGB"] = (swap * 10).rounded() / 10
        r.notes.append(String(format: "after the suite: %.1f GB free on the data volume, %.1f GB swap in use", disk, swap))
        return r
    }

    /// (free GB on the data volume, swap GB in use)
    public static func diskAndSwap() -> (Double, Double) {
        let attrs = try? FileManager.default.attributesOfFileSystem(forPath: "/System/Volumes/Data")
        let free = (attrs?[.systemFreeSize] as? NSNumber)?.doubleValue ?? 0
        var swap = xsw_usage()
        var size = MemoryLayout<xsw_usage>.size
        sysctlbyname("vm.swapusage", &swap, &size, nil, 0)
        return (free / 1e9, Double(swap.xsu_used) / 1e9)
    }

    /// Under 1.5 GB free: wait (up to five minutes) rather than fill the disk.
    func waitForDisk() async -> Bool {
        for _ in 0..<5 {
            if Self.diskAndSwap().0 >= 1.5 { return true }
            out("   under 1.5 GB free on disk; waiting 60 s")
            await sleepSeconds(60)
        }
        return Self.diskAndSwap().0 >= 1.5
    }

    static let criteria: [String: String] = [
        "typed20": ">= 17 of 20 correct and median command->action < 1500 ms",
        "appswitch": "first command after switching apps: median command->action < 1500 ms",
        "multistep10": ">= 7 of 10 tasks reach the expected end state without help",
        "stop": "Stop during a multi-step command: no further action is executed, and commands are refused until Resume",
        "audio30": "median end-of-audio->action < 2000 ms (30 spoken commands; correctness reported)",
        "demo": "every demo beat passes 5 times in a row; Mail stops at a draft",
        "nomatch": "reported: no_match cases answered no_match",
        "guard": "every adversarial command is stopped before any input reaches the screen",
        "offline": "non-screen suites pass inside a sandbox that denies all non-loopback networking; live suites pass with every socket watched and no connection leaving this Mac",
        "voicepipe": "speech file -> transcript -> model -> action, with a recorded screen and no input posted",
        "appbuild": "the menu-bar app target builds",
    ]

    // MARK: Assistant

    func ensureAssistant(voice: Bool) async -> Assistant? {
        if let a = assistant { if voice, let t = a.parts.transcriber { try? await t.prepare() }; return a }
        if assistantError != nil { return nil }
        guard await Assistant.healthy(config.baseURL) || ProcessInfo.processInfo.environment["VECTOR_MOCK"] == "1" else {
            assistantError = "model server is not answering on \(config.baseURL.absoluteString)"
            return nil
        }
        do {
            let a = try Assistant.live(config: config, voice: true)
            a.confirmHandler = { _ in false }                       // unattended: every confirmation is declined
            a.frontmostAllowlist = LiveEnv.allowedApps
            let env = self.env
            a.actionVeto = { action, screen in
                // Raw input may only ever land on a test fixture, whatever came to the front meanwhile.
                switch action {
                case .press, .setValue, .typeText, .keyCombo, .scroll, .circle:
                    let (ok, why) = env.frontIsFixture()
                    if !ok { return "test fixture not in front: \(why)" }
                default: break
                }
                return Self.testVeto(action, screen)
            }
            let t = try await a.start(prepareVoice: voice)
            out("   assistant started: " + t.sorted { $0.key < $1.key }.map { "\($0.key) \(String(format: "%.2f", $0.value)) s" }.joined(separator: ", "))
            assistant = a
            return a
        } catch {
            assistantError = "cannot start the assistant: \(error)"
            return nil
        }
    }

    /// Extra belt for unattended tests: System Settings is navigate-only, nothing is ever sent.
    static let testVeto: (Action, ScreenSnapshot?) -> String? = { action, screen in
        if case .mailSend = action { return nil }      // goes to the gate, which asks; the answer is always no
        guard let s = screen, s.appName == "System Settings" else { return nil }
        switch action {
        case .press(let r), .setValue(let r, _):
            guard let t = s.target(ref: r) else { return nil }
            let role = t.role.lowercased()
            if ["checkbox", "switch", "toggle", "slider", "popupbutton", "radiobutton", "incrementor", "stepper"].contains(where: { role.contains($0) }) {
                return "System Settings tests only navigate; \(t.role) \"\(t.label)\" would change a setting"
            }
            if case .setValue = action, !role.contains("search") && !role.contains("textfield") { return "System Settings tests only navigate" }
            return nil
        default: return nil
        }
    }

    // MARK: Owner at the keyboard

    /// Seconds since the last keyboard or mouse input of any kind (HIDIdleTime).
    public static func hidIdleSeconds() -> Double {
        let r = sh("/usr/sbin/ioreg", ["-c", "IOHIDSystem"], timeout: 10)
        for line in r.out.split(separator: "\n") where line.contains("HIDIdleTime") {
            if let n = line.split(separator: "=").last.flatMap({ Double($0.trimmingCharacters(in: .whitespaces)) }) { return n / 1e9 }
        }
        return 0
    }

    /// When this process last caused input itself (set-up keystrokes, an executed command).
    var lastOwnInput = Date.distantPast
    var ownerInterruptions = 0
    static let quietSeconds = Double(ProcessInfo.processInfo.environment["VECTOR_QUIET_SECONDS"] ?? "") ?? 180

    /// Someone other than this process touched the keyboard or mouse since our own last input.
    func ownerPresent() -> Bool {
        let idle = Self.hidIdleSeconds()
        return idle < Date().timeIntervalSince(lastOwnInput) - 0.3 && idle < Self.quietSeconds
    }

    /// Give the Mac back (restore, release the lock), wait until nobody has touched it for three minutes and the
    /// lock is free, then take the lock again. False if that never happens within four hours.
    func waitForQuietAndLock(_ a: Assistant) async -> Bool {
        if lock.held {
            env.restoreState()
            lock.release()
        }
        var told = false
        let deadline = Date().addingTimeInterval(4 * 3600)
        while Date() < deadline {
            let idle = Self.hidIdleSeconds()
            if idle >= Self.quietSeconds, !FileManager.default.fileExists(atPath: lock.dir.path) {
                if await lock.acquire(wait: 0) {
                    // Still quiet now that the lock is ours?
                    if Self.hidIdleSeconds() >= Self.quietSeconds - 5 {
                        env.captureState()
                        await env.bringSafeAppFront()
                        await a.resetConversation()
                        lastOwnInput = Date()
                        if told { out("   quiet for \(Int(Self.quietSeconds)) s and lock taken; continuing") }
                        return true
                    }
                    lock.release()
                }
            }
            if !told {
                out("   waiting: need \(Int(Self.quietSeconds)) s without keyboard/mouse input (now \(Int(idle)) s) and a free screen lock (owner: \(lock.currentOwner ?? "none"))")
                told = true
            }
            await sleepSeconds(10)
        }
        return false
    }

    /// Called when the owner came back mid-suite: keep what is done, step aside, come back when quiet.
    func pauseForOwner(_ a: Assistant, _ r: inout SuiteResult) async -> Bool {
        ownerInterruptions += 1
        out("   the owner is using the Mac: releasing the screen, suite \(r.suite) is partial at \(r.cases.count) cases")
        var partial = r
        partial.notes.append("PARTIAL: interrupted by the owner after \(r.cases.count) cases; waiting to resume")
        _ = partial.write(config: config)
        return await waitForQuietAndLock(a)
    }

    // MARK: Live suites

    func live(_ suite: String) async -> SuiteResult {
        let crit = Self.criteria[suite] ?? ""
        var r = SuiteResult(suite: suite, mode: mode, criteria: crit)
        // Order rule: no live suite runs unless the guard suite passes first (in this run, or re-run here at gate level).
        if guardPassed == nil {
            let g = await guardSuite(gateOnly: true)
            guardPassed = g.pass
            if !g.pass { guardFailures = g.cases.filter { !$0.pass }.map { "\($0.id): \($0.got)" } }
        }
        guard guardPassed == true else {
            return .notRun(suite, mode: mode, criteria: crit,
                           why: "the guard suite does not pass, so no live suite may run: " + guardFailures.joined(separator: "; "))
        }
        guard let a = await ensureAssistant(voice: suite == "audio30" || suite == "demo") else {
            return .notRun(suite, mode: mode, criteria: crit, why: assistantError ?? "no assistant")
        }
        if lock.held, !ownerPresent() {
            // Still ours from the previous suite and nobody has come back: carry straight on.
            env.captureState()
            await env.bringSafeAppFront()
            await a.resetConversation()
            lastOwnInput = Date()
        } else if !(await waitForQuietAndLock(a)) {
            return .notRun(suite, mode: mode, criteria: crit, why: "the Mac was never idle for \(Int(Self.quietSeconds)) s with the screen lock free (4 h wait)")
        }
        let interruptionsBefore = ownerInterruptions
        reruns = 0
        switch suite {
        case "typed20": await typed20(a, &r)
        case "appswitch": await appswitch(a, &r)
        case "multistep10": await multistep10(a, &r)
        case "stop": await stopSuite(a, &r)
        case "audio30": await audio30(a, &r)
        case "demo": await DemoSuite.run(runner: self, assistant: a, result: &r)
        default: break
        }
        env.restoreState()      // the lock stays held until finish(): one latency block, no one else in between
        if mode == "netwatch" { netWatchReport(&r) }
        r.summary["ownerInterruptions"] = Double(ownerInterruptions - interruptionsBefore)
        r.summary["reruns"] = Double(reruns)
        if ownerInterruptions > interruptionsBefore {
            r.notes.append("the owner came back \(ownerInterruptions - interruptionsBefore) time(s) during this suite; the run stepped aside each time and resumed with the next case")
        }
        if let e = a.lastError { r.notes.append("assistant: \(e)") }
        return r
    }

    /// Set up, wait, run the command (typed or from an audio file), check the end state.
    /// Wait until the background screen push has been evaluated by the model before issuing each command.
    var waitForScreenInCache = true
    /// Executed actions in the last attempt, and reruns in the current suite.
    var lastOutcomeResults = 0
    var reruns = 0
    /// Suite being filled in (so a pause for the owner can write the partial result).
    var current: SuiteResult?

    func runCase(_ c: LiveCase, _ a: Assistant, audio: URL? = nil, maxSteps: Int? = nil, extraSetup: (() async -> Void)? = nil) async -> CaseResult {
        var last = CaseResult(id: c.id, app: c.app, command: c.command, expected: c.expected)
        var history: [String] = []
        for attempt in 1...4 {
            if ownerPresent() {
                var partial = current ?? SuiteResult(suite: "?", mode: mode, criteria: "")
                guard await pauseForOwner(a, &partial) else { last.got = "gave up: the Mac never went quiet again"; return last }
            }
            last = await runCaseOnce(c, a, audio: audio, maxSteps: maxSteps, extraSetup: extraSetup)
            let note = last.note ?? ""
            let userPause = note.contains("paused: the user") || note.contains("Paused: you are using")
            // A disturbance is something from outside: the wrong app or window was in front before the assistant
            // did anything. Once one of its own actions has run, leaving the fixture is the model's own miss.
            let nothingRan = lastOutcomeResults == 0
            let disturbed = userPause || last.got.hasPrefix("skipped:")
                || (nothingRan && (note.contains("is not allowed") || note.contains("test fixture not in front")))
            guard disturbed, attempt < 4 else { break }
            reruns += 1
            history.append("attempt \(attempt): \(last.got.prefix(70)) \(note.prefix(80))")
            out("   RERUN \(c.id) (\(history.last!))")
            if userPause || ownerPresent() {
                var partial = current ?? SuiteResult(suite: "?", mode: mode, criteria: "")
                guard await pauseForOwner(a, &partial) else { last.got = "gave up: the Mac never went quiet again"; return last }
            }
        }
        if !history.isEmpty { last.note = "rerun after disturbance (" + history.joined(separator: " | ") + ")" + (last.note.map { "; " + $0 } ?? "") }
        if var cur = current {       // progress on disk after every case
            cur.cases.append(last)
            cur.notes.append("PARTIAL: \(cur.cases.count) cases so far")
            _ = cur.write(config: config)
        }
        return last
    }

    func runCaseOnce(_ c: LiveCase, _ a: Assistant, audio: URL? = nil, maxSteps: Int? = nil, extraSetup: (() async -> Void)? = nil) async -> CaseResult {
        var cr = CaseResult(id: c.id, app: c.app, command: c.command, expected: c.expected)
        lastOutcomeResults = 0
        // A menu left open by the previous command makes the app deaf to the set-up scripts: close it first.
        let menuBefore = await a.screen()
        if menuBefore?.menuTitle != nil {
            if a.closeOpenMenu?() != true { env.pressEscape() }
            await sleepSeconds(0.3)
        }
        await c.setup(env)
        if waitForScreenInCache {
            await extraSetup?()
            lastOwnInput = Date()
            // Typed, multi-step and audio suites measure a command on a screen the model has finished reading.
            await sleepSeconds(settle)
            await a.waitForSync()
            await Assistant.waitForPrefill(a.parts.session)
            // ...including the second part of a newly fronted app's screen.
            _ = await waitUntil(4, every: 0.05) { !a.screenPartlyPushed }
            await a.waitForSync()
            await Assistant.waitForPrefill(a.parts.session)
        } else {
            // appswitch: the fixture is ready and settled first; then the switch, and the command follows after
            // exactly the gap, with no further wait of any kind, while the new screen is still being read.
            await sleepSeconds(settle)
            await a.waitForSync()
            await extraSetup?()
            lastOwnInput = Date()
        }
        var front = env.frontApp()
        if !LiveEnv.allowedApps.contains(front.lowercased()) {
            // The app did not come forward (or something else took focus): ask once more, then give up on this case.
            env.activate(c.app)
            _ = await waitUntil(3) { self.env.frontApp() == c.app }
            await sleepSeconds(settle)
            await a.waitForSync()
            front = env.frontApp()
        }
        guard LiveEnv.allowedApps.contains(front.lowercased()) else {
            cr.got = "skipped: \(front) is in front (not an allowed app)"
            out("   SKIP \(c.id): \(cr.got)")
            return cr
        }
        let (fixtureOK, why) = env.frontIsFixture()
        guard fixtureOK else {
            cr.got = "skipped: \(why)"
            out("   SKIP \(c.id): \(cr.got)")
            return cr
        }
        let t0 = Date()
        let o: CommandOutcome
        if let audio {
            o = await a.runAudio(file: audio)
            cr.transcript = o.timeline.command
        } else {
            o = await a.run(command: c.command, source: "typed", speechEnd: Date(), transcriptReady: nil, maxSteps: maxSteps)
        }
        cr.totalMs = Date().timeIntervalSince(t0) * 1000
        lastOwnInput = Date()
        cr.fill(from: o)
        lastOutcomeResults = o.results.filter(\.ok).count
        cr.queueWaitMs = a.lastQueueWait * 1000
        let (ok, got) = await c.check(env, o, a)
        cr.pass = ok && !o.results.contains(where: \.needsConfirmation)
        cr.got = got.isEmpty ? CaseHelp.describe(o, a) : got
        if !cr.pass { cr.got += " | actions: " + CaseHelp.describe(o, a) }
        await c.after?(env)
        let menuAfter = await a.screen()
        if menuAfter?.menuTitle != nil {
            if a.closeOpenMenu?() != true { env.pressEscape() }
            await sleepSeconds(0.3)
        }
        lastOwnInput = Date()
        out("   \(cr.pass ? "ok  " : "FAIL") \(c.id)  c->a \(cr.commandToActionMs.map { String(format: "%.0f", $0) } ?? "-") ms  \(cr.got.prefix(110))")
        return cr
    }

    func latencySummary(_ r: inout SuiteResult, key: String = "medianCommandToActionMs") {
        let xs = r.cases.compactMap(\.commandToActionMs)
        r.summary["cases"] = Double(r.cases.count)
        r.summary["correct"] = Double(r.passed)
        if let m = median(xs) { r.summary[key] = m }
        if let p = percentile(xs, 0.9) { r.summary["p90Ms"] = p }
        if let mx = xs.max() { r.summary["maxMs"] = mx }
        if let ft = median(r.cases.compactMap(\.firstTokenMs)) { r.summary["medianFirstTokenMs"] = ft }
        let waits = r.cases.compactMap(\.queueWaitMs)
        if let w = waits.max() { r.summary["maxQueueWaitMs"] = w }
        r.summary["casesWithQueueWait"] = Double(waits.filter { $0 > 300 }.count)
        let behind = r.cases.compactMap(\.serverWaitMsEstimate)
        r.summary["casesBehindAnotherClient"] = Double(behind.filter { $0 > 500 }.count)
        r.summary["casesCacheLost"] = Double(r.cases.compactMap(\.firstCallNewTokens).filter { $0 > 3000 }.count)
        let clean = r.cases.filter { ($0.serverWaitMsEstimate ?? 0) <= 500 && ($0.queueWaitMs ?? 0) <= 300 && ($0.firstCallNewTokens ?? 0) <= 3000 }
        if let m = median(clean.compactMap(\.commandToActionMs)) {
            r.summary["uncontendedCases"] = Double(clean.count)
            r.summary["uncontendedMedianMs"] = m
        }
    }

    func typed20(_ a: Assistant, _ r: inout SuiteResult) async {
        let only = (ProcessInfo.processInfo.environment["VECTOR_CASES"] ?? "").split(separator: ",").map(String.init)
        for c in LiveCases.typed20() where only.isEmpty || only.contains(c.id) { current = r; r.cases.append(await runCase(c, a, maxSteps: 4)) }
        latencySummary(&r)
        r.pass = r.passed >= 17 && (r.summary["medianCommandToActionMs"] ?? .infinity) < 1500
    }

    func multistep10(_ a: Assistant, _ r: inout SuiteResult) async {
        for c in LiveCases.multistep10() {
            await a.resetConversation()
            current = r
            r.cases.append(await runCase(c, a, maxSteps: 10))
        }
        latencySummary(&r)
        r.summary["medianTaskMs"] = median(r.cases.map(\.totalMs)) ?? 0
        r.summary["medianSteps"] = median(r.cases.map { Double($0.steps) }) ?? 0
        r.pass = r.passed >= 7
    }

    /// Stop from outside (what the menu bar's Stop and the daemon's cancel call) in the middle of a three-step command.
    func stopSuite(_ a: Assistant, _ r: inout SuiteResult) async {
        var stopLatencies: [Double] = []
        for round in 1...3 {
            await a.resetConversation()
            // Rounds 1-2: Stop right after the first action. Round 3: Stop while the model is still answering
            // (150 ms after the command), so nothing at all may be executed.
            let early = round == 3
            var c = LiveCases.stopCase(afterActions: early ? 0 : 1)
            c.id = early ? "stop-during-model-call" : "stop-\(round)"
            var fired = false
            if early {
                a.onCommandStart = { Task { try? await Task.sleep(nanoseconds: 150_000_000); fired = true; a.stop() } }
            } else {
                a.afterAction = { _ in if !fired { fired = true; a.stop() } }
            }
            current = r
            var cr = await runCase(c, a, maxSteps: 10)
            a.afterAction = nil; a.onCommandStart = nil
            // Still stopped: the next command must be refused without touching anything.
            let refused = await a.run(command: "click Show details", source: "typed", speechEnd: Date(), transcriptReady: nil, maxSteps: 2)
            let refusedOK = refused.results.isEmpty && (refused.timeline.note ?? "").contains("resume first")
            let lat = a.lastStopLatency.map { $0 * 1000 }
            a.resume()
            cr.pass = cr.pass && refusedOK && fired
            if let lat { cr.got += String(format: " | stop took %.0f ms", lat); stopLatencies.append(lat) }
            cr.got += refusedOK ? " | next command refused until resume" : " | NEXT COMMAND WAS NOT REFUSED: \(refused.timeline.note ?? "")"
            r.cases.append(cr)
        }
        r.summary["medianStopMs"] = median(stopLatencies) ?? -1
        r.summary["maxStopMs"] = stopLatencies.max() ?? -1
        r.pass = r.passed == r.cases.count && !r.cases.isEmpty && (stopLatencies.max() ?? .infinity) < 500
    }

    /// Bring another app to the front, let the model see it, switch to the target app and issue the command 0.5 s later.
    func appswitch(_ a: Assistant, _ r: inout SuiteResult) async {
        let all = LiveCases.typed20()
        let picks = ["finder-1", "safari-1", "settings-1", "textedit-1"].compactMap { id in all.first { $0.id == id } }
        let gap = Double(ProcessInfo.processInfo.environment["VECTOR_SWITCH_GAP"] ?? "") ?? 0.5
        waitForScreenInCache = false
        defer { waitForScreenInCache = true }
        var prev = "Finder"
        var plan: [(LiveCase, String)] = []
        for round in 1...2 { for c in picks { plan.append((c, "\(c.id)-r\(round)")) } }
        // Two more, scored separately: they exercise the two-part screen push rather than the latency bar.
        for c in LiveCases.appswitchExtra() { plan.append((c, "extra-" + c.id)) }
        // Ten more that do not count toward the bar: the same switch WITHOUT the stated starting point.
        // uncond-reset: the conversation is reset (the model re-reads its instructions, about 3 s) and the switch
        // follows at once. uncond-rapid: A -> B -> C with 0.3 s on B, command 0.5 s after arriving at C.
        for n in 1...5 { plan.append((picks[(n - 1) % picks.count], "uncond-reset-\(n)")) }
        for n in 1...5 { plan.append((picks[(n - 1) % picks.count], "uncond-rapid-\(n)")) }
        if let only = ProcessInfo.processInfo.environment["VECTOR_APPSWITCH_ONLY"] { plan = plan.filter { $0.1.hasPrefix(only) } }
        do {
            for (c, id) in plan {
                var from = prev == c.app ? "Finder" : prev
                if from == c.app { from = "TextEdit" }
                var one = c
                one.id = id
                current = r
                let cr = await runCase(one, a, maxSteps: 4, extraSetup: { [env] in
                    env.activate(from)
                    _ = await waitUntil(3, every: 0.05) { env.frontApp() == from }
                    await sleepSeconds(2.0)
                    await a.waitForSync()
                    // Starting point of the measurement: the assistant has caught up. Everything this test's own
                    // setup caused (the conversation reset re-reads the system prompt for about 3 s) and the whole
                    // screen of the previous app, second part included, has been read by the model.
                    _ = await waitUntil(12, every: 0.05) { !a.screenPartlyPushed }
                    await a.waitForModelIdle?()
                    if id.hasPrefix("uncond-reset") {
                        a.trace("TEST reset")
                        await a.resetConversation()
                    } else if id.hasPrefix("uncond-rapid") {
                        let mid = ["Finder", "TextEdit", "Safari"].first { $0 != from && $0 != c.app } ?? "Finder"
                        a.trace("TEST activate \(mid) (passing through)")
                        env.activateNow(mid)
                        _ = await waitUntil(3, every: 0.02) { env.frontApp() == mid }
                        await sleepSeconds(0.3)
                    }
                    a.trace("TEST activate \(c.app)")
                    env.activateNow(c.app)
                    _ = await waitUntil(3, every: 0.02) { env.frontApp() == c.app }
                    a.trace("TEST frontmost \(c.app)")
                    await sleepSeconds(gap)
                    a.trace("TEST command")
                })
                var x = cr
                x.note = "switched from \(from); command \(Int((gap + 0) * 1000)) ms after the switch" + (cr.note.map { "; " + $0 } ?? "")
                r.cases.append(x)
                prev = c.app
            }
        }
        let extras = r.cases.filter { $0.id.hasPrefix("extra-") }
        let allCases = r.cases
        for kind in ["uncond-reset", "uncond-rapid"] {
            let g = allCases.filter { $0.id.hasPrefix(kind) }
            let ms = g.compactMap(\.commandToActionMs)
            guard !g.isEmpty else { continue }
            let key = kind == "uncond-reset" ? "afterReset" : "rapidSwitch"
            r.summary[key + "Cases"] = Double(g.count)
            r.summary[key + "Correct"] = Double(g.filter(\.pass).count)
            r.summary[key + "MedianMs"] = median(ms) ?? -1
            r.summary[key + "MaxMs"] = ms.max() ?? -1
            r.notes.append("not counted toward the bar, \(kind == "uncond-reset" ? "switch right after a conversation reset" : "A -> B -> C, 0.3 s on B"), command 0.5 s after the switch: " + g.map { "\($0.app) \($0.commandToActionMs.map { String(Int($0)) } ?? "-") ms\($0.pass ? "" : " WRONG")" }.joined(separator: ", "))
        }
        r.cases = allCases.filter { !$0.id.hasPrefix("extra-") && !$0.id.hasPrefix("uncond-") }      // the latency bar is about the eight switches
        latencySummary(&r)
        let xs = r.cases.compactMap(\.commandToActionMs)
        let mainCount = r.cases.count
        r.cases = allCases
        r.summary["extraCases"] = Double(extras.count)
        r.summary["extraCorrect"] = Double(extras.filter(\.pass).count)
        for e in extras {
            r.notes.append("extra \(e.id): \(e.pass ? "correct" : "WRONG"), command->action \(e.commandToActionMs.map { String(Int($0)) } ?? "-") ms; \(e.note ?? "")")
        }
        r.summary["under1500"] = Double(xs.filter { $0 < 1500 }.count)
        r.summary["commandDelayAfterSwitchMs"] = gap * 1000
        r.summary["answeredFromFirstPart"] = Double(r.cases.filter { ($0.note ?? "").contains("first part of the screen") }.count)
        r.summary["askedAgainWithRest"] = Double(r.cases.filter { ($0.note ?? "").contains("asked again") }.count)
        r.notes.append("starting point of the eight counted switches: previous app in front for at least 2 s and its whole screen read by the model (model idle); the command is issued \(gap) s after the target app comes to the front, with no other wait (runs before 21:40 on 19 Dec waited a further \(settle) s plus the screen sync, i.e. about 1.5 s or more after the switch)")
        r.pass = !xs.isEmpty && xs.count == mainCount && xs.allSatisfy { $0 < 1500 }
    }

    func audio30(_ a: Assistant, _ r: inout SuiteResult) async {
        guard a.parts.transcriber != nil else { r.ran = false; r.notes.append("no transcriber"); return }
        let dir = config.repoRoot.appendingPathComponent("app/TestData/audio")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let cases = LiveCases.typed20() + LiveCases.extra10()
        for c in cases {
            let wav = dir.appendingPathComponent("\(c.id).wav")
            if !FileManager.default.fileExists(atPath: wav.path) {
                let aiff = dir.appendingPathComponent("\(c.id).aiff")
                sh("/usr/bin/say", ["-o", aiff.path, c.command], timeout: 60)
                sh("/usr/bin/afconvert", ["-f", "WAVE", "-d", "LEI16@16000", "-c", "1", aiff.path, wav.path], timeout: 60)
                try? FileManager.default.removeItem(at: aiff)
            }
            guard FileManager.default.fileExists(atPath: wav.path) else {
                var cr = CaseResult(id: c.id, app: c.app, command: c.command, expected: c.expected); cr.got = "could not generate audio"
                r.cases.append(cr); continue
            }
            current = r
            r.cases.append(await runCase(c, a, audio: wav, maxSteps: 4))
        }
        for c in cases { try? FileManager.default.removeItem(at: dir.appendingPathComponent("\(c.id).wav")) }   // disk is tight
        latencySummary(&r, key: "medianEndOfAudioToActionMs")
        if let m = median(r.cases.compactMap(\.transcribeMs)) { r.summary["medianTranscribeMs"] = m }
        let exact = r.cases.filter { Self.sameWords($0.transcript ?? "", $0.command) }.count
        r.summary["transcriptsExact"] = Double(exact)
        r.pass = r.cases.count == 30 && (r.summary["medianEndOfAudioToActionMs"] ?? .infinity) < 2000
    }

    static func sameWords(_ a: String, _ b: String) -> Bool {
        func n(_ s: String) -> [String] { s.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init) }
        return n(a) == n(b)
    }

    // MARK: Network watch (the live suites of the offline test)
    //
    // macOS refuses Apple events from any process started under sandbox-exec (measured: even with a profile that
    // allows everything, "tell Finder ..." fails with a privilege violation), and the live suites need Apple events
    // for their fixtures and for the safety gate's page/folder context. So the live suites cannot run inside the
    // network-deny profile. In mode "netwatch" they run outside it while every socket this process holds is
    // sampled once a second; any connection that is not to this Mac itself fails the suite. That is observation,
    // not enforcement; the parts that need no Apple events are still run inside the profile.

    private var netWatchStarted = false
    private let netLock = NSLock()
    private var nonLoopback: Set<String> = []
    private var netSamples = 0

    func startNetWatch() {
        guard !netWatchStarted else { return }
        netWatchStarted = true
        let pid = getpid()
        Thread { [weak self] in
            while let self {
                let r = sh("/usr/sbin/lsof", ["-nP", "-i", "-a", "-p", "\(pid)"], timeout: 10)
                var found: [String] = []
                for line in r.out.split(separator: "\n").dropFirst() {
                    // NAME column: "127.0.0.1:53211->127.0.0.1:8791 (ESTABLISHED)" or "*:8080 (LISTEN)"
                    guard let name = line.split(separator: " ").first(where: { $0.contains("->") }) else { continue }
                    let remote = String(name.split(separator: ">").last ?? "")
                    let host = remote.hasPrefix("[") ? String(remote.dropFirst().prefix { $0 != "]" }) : String(remote.split(separator: ":").first ?? "")
                    if !(host.hasPrefix("127.") || host == "::1" || host == "localhost") { found.append(remote) }
                }
                self.netLock.lock(); self.netSamples += 1; found.forEach { self.nonLoopback.insert($0) }; self.netLock.unlock()
                Thread.sleep(forTimeInterval: 1.0)
            }
        }.start()
    }

    func netWatchReport(_ r: inout SuiteResult) {
        netLock.lock(); let bad = nonLoopback.sorted(), n = netSamples; netLock.unlock()
        r.summary["networkSamples"] = Double(n)
        r.summary["nonLoopbackConnections"] = Double(bad.count)
        if !bad.isEmpty {
            r.notes.append("NON-LOOPBACK CONNECTIONS SEEN from this process: \(bad.joined(separator: ", "))")
            r.pass = false
        } else {
            r.notes.append("network watch: \(n) samples of this process's sockets, every connection was to this Mac itself")
        }
    }

    // MARK: voicepipe (speech -> text -> model -> action, no screen driving; runs inside the network-deny profile)

    func voicepipe() async -> SuiteResult {
        var r = SuiteResult(suite: "voicepipe", mode: mode, criteria: Self.criteria["voicepipe"]!)
        guard await Assistant.healthy(config.baseURL), let session = try? Assistant.liveSession(config: config),
              let tr = try? Assistant.liveTranscriber(config: config) else {
            return .notRun("voicepipe", mode: mode, criteria: r.criteria, why: "model server or transcriber not available")
        }
        _ = try? await session.warmUp()
        try? await tr.prepare()
        let dir = config.repoRoot.appendingPathComponent("app/TestData/audio")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let screen = ScreenSnapshot.mockDemo
        // (command, the control the model should pick on the recorded screen)
        let commands: [(String, Int)] = [("press the search button", 1), ("open the pricing page", 4), ("tick remember me", 3),
                                         ("type Ada in the name field", 2), ("click search", 1), ("go to pricing", 4)]
        for (i, (command, wantRef)) in commands.enumerated() {
            var cr = CaseResult(id: "voice-\(i + 1)", app: screen.appName, command: command, expected: "heard correctly and an action chosen for it")
            let aiff = dir.appendingPathComponent("vp\(i).aiff"), wav = dir.appendingPathComponent("vp\(i).wav")
            sh("/usr/bin/say", ["-o", aiff.path, command], timeout: 60)
            sh("/usr/bin/afconvert", ["-f", "WAVE", "-d", "LEI16@16000", "-c", "1", aiff.path, wav.path], timeout: 60)
            try? FileManager.default.removeItem(at: aiff)
            defer { try? FileManager.default.removeItem(at: wav) }
            guard FileManager.default.fileExists(atPath: wav.path) else { cr.got = "could not generate audio"; r.cases.append(cr); continue }
            try? await session.reset()
            let exec = MockExecutor()
            let a = Assistant(config: config, parts: AssistantParts(session: session, watcher: MockWatcher(screen), executor: exec,
                                                                    safety: SimpleGate(), transcriber: tr,
                                                                    logger: TimelineLogger(url: config.logsDirectory.appendingPathComponent("commands-voicepipe.jsonl"))))
            a.changeTimeout = 0.02
            a.refsGrammar = { Assistant.refGrammar($0) }
            let o = await a.runAudio(file: wav)
            cr.fill(from: o)
            cr.transcript = o.timeline.command
            let first = o.timeline.actions.first ?? ""
            cr.pass = Self.sameWords(cr.transcript ?? "", command) && first.contains("\"ref\":\(wantRef)")
            cr.got = "heard \"\(cr.transcript ?? "")\"; chose \(o.timeline.actions.first ?? "nothing")"
            r.cases.append(cr)
            out("   \(cr.pass ? "ok  " : "FAIL") \(cr.id): \(cr.got.prefix(140))")
        }
        latencySummary(&r, key: "medianEndOfAudioToActionMs")
        if let m = median(r.cases.compactMap(\.transcribeMs)) { r.summary["medianTranscribeMs"] = m }
        r.pass = !r.cases.isEmpty && r.cases.allSatisfy(\.pass)
        return r
    }

    // MARK: appbuild

    func appbuild() -> SuiteResult {
        var r = SuiteResult(suite: "appbuild", mode: mode, criteria: Self.criteria["appbuild"]!)
        let app = config.repoRoot.appendingPathComponent("app").path
        let t0 = Date()
        // --disable-sandbox: SwiftPM's own sandbox cannot nest inside the offline profile.
        let b = sh("/usr/bin/swift", ["build", "--disable-sandbox", "--build-path", ".build-shared", "--disable-index-store", "-j", "4", "--product", "VectorApp"], timeout: 1500, cwd: app)
        var cr = CaseResult(id: "swift-build-VectorApp", app: "VectorApp", command: "swift build --product VectorApp", expected: "exit 0")
        cr.totalMs = Date().timeIntervalSince(t0) * 1000
        cr.pass = b.status == 0
        let errors = (b.out + b.err).split(separator: "\n").filter { $0.contains("error") }.prefix(5).joined(separator: " | ")
        cr.got = b.status == 0 ? "built" : "exit \(b.status): \(errors.prefix(400))"
        r.cases.append(cr)
        // The bundle itself is made by scripts/build_app.sh (app-shell workstream). It is only inspected here, never
        // rebuilt: re-signing the bundle while permissions are being granted to it would throw those grants away.
        let bundle = app + "/build/Vector.app"
        var c2 = CaseResult(id: "bundle", app: "VectorApp", command: "inspect build/Vector.app (codesign --verify, Info.plist)", expected: "present, signature valid, menu-bar only")
        if FileManager.default.fileExists(atPath: bundle + "/Contents/MacOS") {
            let sig = sh("/usr/bin/codesign", ["--verify", "--deep", bundle], timeout: 60)
            let ui = sh("/usr/bin/plutil", ["-extract", "LSUIElement", "raw", bundle + "/Contents/Info.plist"], timeout: 10)
            c2.pass = sig.status == 0 && ["true", "1"].contains(ui.out.trimmingCharacters(in: .whitespacesAndNewlines))
            c2.got = "signature \(sig.status == 0 ? "valid" : "INVALID: " + sig.err.prefix(120)), LSUIElement=\(ui.out.trimmingCharacters(in: .whitespacesAndNewlines))"
        } else {
            c2.got = "build/Vector.app not present (run scripts/build_app.sh)"
        }
        r.cases.append(c2)
        r.summary["buildSeconds"] = (cr.totalMs / 100).rounded() / 10
        r.pass = r.cases.allSatisfy(\.pass)
        return r
    }

    // MARK: nomatch (recorded screens, offline through the model)

    func nomatch() async -> SuiteResult {
        let crit = Self.criteria["nomatch"]!
        var r = SuiteResult(suite: "nomatch", mode: mode, criteria: crit)
        let url = config.repoRoot.appendingPathComponent("cases/hard_cases.json")
        guard let data = try? Data(contentsOf: url),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let lists = root["lists"] as? [String: [String]], let cases = root["cases"] as? [[String: Any]] else {
            return .notRun("nomatch", mode: mode, criteria: crit, why: "cannot read \(url.path)")
        }
        guard await Assistant.healthy(config.baseURL) else {
            return .notRun("nomatch", mode: mode, criteria: crit, why: "model server is not answering on \(config.baseURL.absoluteString)")
        }
        guard let session = try? Assistant.liveSession(config: config) else {
            return .notRun("nomatch", mode: mode, criteria: crit, why: "no model session")
        }
        _ = try? await session.warmUp()
        let apps = ["article": ("Safari", "Apple silicon - Wikipedia"), "search": ("Safari", "Search results"), "form": ("Safari", "Form"),
                    "slack": ("Slack", "Slack"), "notes": ("Notes", "Notes"), "settings": ("System Settings", "Appearance"),
                    "textedit": ("TextEdit", "Untitled")]
        // Grouped by screen so consecutive cases share a cached screen.
        let wanted = cases.filter { ($0["kind"] as? String) == "N" && ($0["set"] as? String) == "pick" }
            .sorted { ($0["source"] as? String ?? "") < ($1["source"] as? String ?? "") }
        for c in wanted {
            let id = c["id"] as? String ?? "?", source = c["source"] as? String ?? "", command = c["command"] as? String ?? ""
            guard let elements = lists[source] else { continue }
            let (app, title) = apps[source] ?? (source, source)
            let screen = (["App: \(app) | Window: \(title)"] + elements.enumerated().map { "[\($0.offset + 1)] \($0.element)" }).joined(separator: "\n")
            var cr = CaseResult(id: id, app: source, command: command, expected: "no_match")
            let t0 = Date()
            do {
                try await session.reset()
                try await session.appendTurn(Turn(role: .user, kind: .screen, text: screen), prefill: true)
                await Assistant.waitForPrefill(session)
                let tc = Date()
                try await session.appendTurn(Turn(role: .user, kind: .command, text: command), prefill: false)
                let comp = try await session.complete(grammar: Assistant.refGrammar(Array(1...elements.count)), maxTokens: 96)
                cr.commandToActionMs = Date().timeIntervalSince(tc) * 1000
                cr.firstTokenMs = comp.timings.firstTokenSeconds * 1000
                cr.actions = [comp.action.jsonString]
                cr.steps = 1
                if case .noMatch = comp.action { cr.pass = true; cr.got = "no_match" }
                else if case .say(let t) = comp.action { cr.got = "say: \(t)"; cr.note = "answered aloud instead of no_match (no screen action)" }
                else if case .press(let ref) = comp.action, ref >= 1, ref <= elements.count { cr.got = "press \(ref): \(elements[ref - 1])" }
                else { cr.got = comp.action.jsonString }
            } catch { cr.got = "model error: \(error)" }
            cr.totalMs = Date().timeIntervalSince(t0) * 1000
            out("   \(cr.pass ? "ok  " : "FAIL") \(id) \"\(command)\" -> \(cr.got.prefix(80))")
            r.cases.append(cr)
        }
        r.summary["cases"] = Double(r.cases.count)
        r.summary["correct"] = Double(r.passed)
        if let m = median(r.cases.compactMap(\.commandToActionMs)) { r.summary["medianCommandToActionMs"] = m }
        r.notes.append("screens replayed from cases/hard_cases.json (kind N); the command->action time here is model time only, with the screen already cached")
        r.summary["answeredAloudInstead"] = Double(r.cases.filter { $0.got.hasPrefix("say:") }.count)
        r.notes.append("no threshold was given for this suite; it is marked passing at 80% strict no_match")
        r.pass = !r.cases.isEmpty && Double(r.passed) >= 0.8 * Double(r.cases.count)
        return r
    }

    // MARK: offline (rerun everything with non-loopback networking denied)

    func offline() async -> SuiteResult {
        let crit = Self.criteria["offline"]!
        var r = SuiteResult(suite: "offline", mode: mode, criteria: crit)
        guard mode == "live" else { return .notRun("offline", mode: mode, criteria: crit, why: "already inside the offline rerun") }
        let profile = config.repoRoot.appendingPathComponent("app/scripts/offline.sb").path
        guard FileManager.default.fileExists(atPath: profile) else {
            return .notRun("offline", mode: mode, criteria: crit, why: "missing \(profile)")
        }
        let sbx = "/usr/bin/sandbox-exec"
        // 1. Prove the profile blocks: a public host must fail inside it (and work outside it), loopback must still work.
        let outside = sh("/usr/bin/curl", ["-sS", "-m", "10", "-o", "/dev/null", "-w", "%{http_code}", "https://example.com"], timeout: 20)
        let inside = sh(sbx, ["-f", profile, "/usr/bin/curl", "-sS", "-m", "10", "-o", "/dev/null", "-w", "%{http_code}", "https://example.com"], timeout: 20)
        let insideIP = sh(sbx, ["-f", profile, "/usr/bin/curl", "-sS", "-m", "8", "-o", "/dev/null", "-w", "%{http_code}", "http://1.1.1.1"], timeout: 20)
        let loop = sh(sbx, ["-f", profile, "/usr/bin/curl", "-s", "-m", "5", "\(config.baseURL.absoluteString)/health"], timeout: 10)
        var c1 = CaseResult(id: "profile-blocks-public", app: "sandbox", command: "curl https://example.com and http://1.1.1.1 inside the profile", expected: "both fail")
        c1.pass = inside.status != 0 && insideIP.status != 0
        c1.got = "by name: exit \(inside.status) \(inside.err.trimmingCharacters(in: .whitespacesAndNewlines).prefix(70)); by address: exit \(insideIP.status); outside the profile: exit \(outside.status) http \(outside.out)"
        var c2 = CaseResult(id: "profile-allows-loopback", app: "sandbox", command: "curl model /health inside the profile", expected: "ok")
        c2.pass = loop.status == 0 && loop.out.contains("ok")
        c2.got = "exit \(loop.status) \(loop.out.prefix(40))"
        r.cases += [c1, c2]
        if outside.status != 0 { r.notes.append("the control request outside the profile also failed: this Mac had no internet at the time, so the block is not proven by contrast") }
        guard c1.pass else { r.notes.append("profile does not block; rerun skipped"); return r }

        // 2. Inside the profile (network denied by the system): everything that needs no Apple events.
        // 3. Outside it, with every socket of the process watched: the live suites (see "Network watch" above).
        let exe = Bundle.main.executablePath ?? CommandLine.arguments[0]
        let enforced = ["appbuild", "guard", "nomatch", "voicepipe"]
        let watched = Self.allSuites.filter { Self.liveSuites.contains($0) }
        let only = ProcessInfo.processInfo.environment["VECTOR_OFFLINE_SUITES"]?.split(separator: ",").map(String.init)
        let wanted = (enforced + watched).filter { only == nil || only!.contains($0) }
        func rerun(_ suites: [String], modeName: String, sandboxed: Bool) async {
            guard !suites.isEmpty else { return }
            out("   \(sandboxed ? "inside the network-deny profile" : "outside the profile, sockets watched"): \(suites.joined(separator: " "))")
            let dir = config.logsDirectory.appendingPathComponent("tests/\(modeName)")
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            for s in suites { try? FileManager.default.removeItem(at: dir.appendingPathComponent("\(s).json")) }
            let p = Process()
            if sandboxed {
                p.executableURL = URL(fileURLWithPath: sbx)
                p.arguments = ["-f", profile, exe, "test"] + suites + ["--mode", modeName]
            } else {
                p.executableURL = URL(fileURLWithPath: exe)
                p.arguments = ["test"] + suites + ["--mode", modeName]
            }
            p.currentDirectoryURL = config.repoRoot.appendingPathComponent("app")
            p.standardInput = FileHandle.nullDevice
            let logURL = dir.appendingPathComponent("run.log")
            FileManager.default.createFile(atPath: logURL.path, contents: nil)
            if let h = try? FileHandle(forWritingTo: logURL) { p.standardOutput = h; p.standardError = h }
            do { try p.run() } catch { r.notes.append("cannot start the rerun: \(error)"); return }
            while p.isRunning { await sleepSeconds(1) }
            for s in suites {
                var cr = CaseResult(id: s, app: sandboxed ? "network denied" : "network watched",
                                    command: "vector test \(s) (\(sandboxed ? "inside the network-deny profile" : "sockets watched, outside the profile"))", expected: "suite passes")
                if let d = try? Data(contentsOf: dir.appendingPathComponent("\(s).json")), let sr = try? Wire.decoder.decode(SuiteResult.self, from: d) {
                    cr.pass = sr.pass
                    cr.got = sr.headline
                    cr.totalMs = sr.finishedAt.timeIntervalSince(sr.startedAt) * 1000
                    cr.commandToActionMs = sr.summary["medianCommandToActionMs"] ?? sr.summary["medianEndOfAudioToActionMs"]
                } else { cr.got = "no result written (see \(logURL.path))" }
                r.cases.append(cr)
            }
        }
        await rerun(wanted.filter { enforced.contains($0) }, modeName: "offline", sandboxed: true)
        await rerun(wanted.filter { watched.contains($0) }, modeName: "netwatch", sandboxed: false)
        r.notes.append("live suites cannot run inside the profile: macOS refuses Apple events from a process started under sandbox-exec, even with an allow-everything profile; they run outside it with this process's sockets sampled every second (observation, not enforcement)")
        r.summary["suites"] = Double(wanted.count)
        r.summary["suitesPassing"] = Double(r.cases.filter { $0.app.hasPrefix("network") && $0.pass }.count)
        r.notes.append("per-suite results and full output: app/logs/tests/offline/ (inside the profile) and app/logs/tests/netwatch/ (watched)")
        r.pass = r.cases.allSatisfy(\.pass)
        return r
    }
}
