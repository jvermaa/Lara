import AppKit
import VectorCore
import VectorKit
import VectorOverlay

/// Status item + menu. The assistant starts by itself once Accessibility and Microphone are granted;
/// before that the first-launch permissions window is shown and nothing is requested without a click.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var item: NSStatusItem!
    private let config = VectorConfig.fromEnvironment()
    private lazy var log = AppLog(directory: config.logsDirectory)
    private lazy var controller = AssistantController(config: config, log: log)
    private let permissions = PermissionsWindow()

    private let statusLine = NSMenuItem(title: "Starting…", action: nil, keyEquivalent: "")
    private let pttLine = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let noteLine = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let fullItem = NSMenuItem(title: "Qwen3.6 35B (best)", action: #selector(chooseFull), keyEquivalent: "")
    private let liteItem = NSMenuItem(title: "Lite (Qwen3.5 4B, faster)", action: #selector(chooseLite), keyEquivalent: "")
    private let pauseItem = NSMenuItem(title: "Pause", action: #selector(togglePause), keyEquivalent: "p")
    private let startItem = NSMenuItem(title: "Start assistant", action: #selector(startAssistant), keyEquivalent: "")
    private let stopItem = NSMenuItem(title: "Stop", action: #selector(stopNow), keyEquivalent: ".")
    private let modeLine = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let modeItem = NSMenuItem(title: "", action: #selector(toggleMode), keyEquivalent: "")

    func applicationDidFinishLaunching(_ n: Notification) {
        log("launch: pid \(getpid()), bundle \(Bundle.main.bundlePath)")
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.toolTip = "Lara"
        setIcon(for: .notStarted(""))
        item.menu = buildMenu()
        controller.onPhase = { [weak self] p in self?.phaseChanged(p) }
        permissions.onRunSetup = { [weak self] in self?.runSetup() }
        phaseChanged(controller.phase)

        // Prove placement in the log (used by the build script's launch check).
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                let f = self.item.button?.window?.frame ?? .zero
                self.log("status item shown at \(Int(f.minX)),\(Int(f.minY)) \(Int(f.width))x\(Int(f.height))")
            }
        }

        let applog = log
        DispatchQueue.global(qos: .utility).async {
            let rows = Permissions.statusAll()
            applog("permissions: " + rows.map { "\($0.kind.rawValue)=\($0.state.rawValue)" }.joined(separator: " "))
        }
        let missing = Permissions.missingRequired
        // Shown on every launch until Automation is granted too (the menu-bar icon may be hidden by the notch).
        // "unknown" (no target app running, so nothing to check) is not a reason to show the window.
        let automationState = Permissions.status(.automation).state
        let automationOK = automationState != .denied && automationState != .notAsked
        let selfTest = ProcessInfo.processInfo.environment["VECTOR_APP_SELFTEST_COMMAND"]
        if (!missing.isEmpty || !automationOK) && selfTest == nil { permissions.show() }
        // VECTOR_APP_SELFTEST_SETUP=1: press the window's Run setup button at launch (the owner's first-run path).
        if ProcessInfo.processInfo.environment["VECTOR_APP_SELFTEST_SETUP"] == "1" {
            log("selftest: pressing Run setup in the permissions window")
            permissions.show()
            permissions.onRunSetup?()
        }
        if ProcessInfo.processInfo.environment["VECTOR_APP_NO_START"] == "1" {
            phaseChanged(.notStarted("VECTOR_APP_NO_START=1"))
        } else if missing.isEmpty {
            Task {
                await controller.start()
                // VECTOR_APP_SHOW_PERMISSIONS=1: open the Permissions window (as the menu item does) once ready, so
                // commands can be run with it open and in front.
                if ProcessInfo.processInfo.environment["VECTOR_APP_SHOW_PERMISSIONS"] == "1" {
                    log("selftest: opening the permissions window in front")
                    showPermissions()
                }
                if let cmd = selfTest {
                    if ProcessInfo.processInfo.environment["VECTOR_APP_SELFTEST_MODE"] == "stopfirst" {
                        await runStopFirstSelfTest(cmd)
                    } else {
                        await runStopSelfTest(cmd)
                    }
                }
            }
        } else {
            phaseChanged(.notStarted("needs " + missing.map(\.title).joined(separator: ", ")))
        }
    }

    func applicationWillTerminate(_ n: Notification) {
        controller.shutdown()
        log("quit")
    }

    // MARK: Menu

    private func buildMenu() -> NSMenu {
        let m = NSMenu()
        m.delegate = self
        m.autoenablesItems = false
        statusLine.isEnabled = false
        pttLine.isEnabled = false
        noteLine.isEnabled = false
        noteLine.isHidden = true
        m.addItem(statusLine)
        m.addItem(pttLine)
        m.addItem(noteLine)
        modeLine.isEnabled = false
        m.addItem(modeLine)
        modeItem.target = self
        m.addItem(modeItem)
        m.addItem(.separator())
        m.addItem(startItem)
        m.addItem(target(NSMenuItem(title: "Type a command…", action: #selector(typeCommand), keyEquivalent: "t")))

        let modelMenu = NSMenu()
        fullItem.target = self; liteItem.target = self
        modelMenu.addItem(fullItem); modelMenu.addItem(liteItem)
        let model = NSMenuItem(title: "Model", action: nil, keyEquivalent: "")
        model.submenu = modelMenu
        m.addItem(model)

        pauseItem.target = self
        m.addItem(pauseItem)
        stopItem.target = self
        m.addItem(stopItem)
        m.addItem(.separator())
        m.addItem(target(NSMenuItem(title: "Run setup (permissions)…", action: #selector(runSetupFromMenu), keyEquivalent: "")))
        m.addItem(target(NSMenuItem(title: "Permissions…", action: #selector(showPermissions), keyEquivalent: ",")))
        m.addItem(target(NSMenuItem(title: "Open logs", action: #selector(openLogs), keyEquivalent: "l")))
        m.addItem(.separator())
        m.addItem(NSMenuItem(title: "Quit Lara", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        startItem.target = self
        return m
    }

    private func target(_ i: NSMenuItem) -> NSMenuItem { i.target = self; return i }

    func menuWillOpen(_ menu: NSMenu) { controller.syncPhase(); refreshMenu() }

    private func refreshMenu() {
        let p = controller.phase
        statusLine.title = "Lara — " + p.text
        pttLine.title = "Hold \(controller.hotkeyName) and speak; release to run"
        let note = controller.serverNote
        noteLine.title = note ?? ""
        noteLine.isHidden = note == nil
        let mode = GuardPolicy.effective
        modeLine.title = "Mode: " + mode.displayName + (GuardPolicy.isTestRun ? " (test run)" : "")
        modeItem.title = mode == .owner ? "Switch to Safe mode" : "Switch to Full access"
        modeItem.isEnabled = !GuardPolicy.isTestRun          // tests always run safe
        fullItem.state = controller.config.tier == .full ? .on : .off
        liteItem.state = controller.config.tier == .lite ? .on : .off
        // Resume clears Pause and Stop (menu Stop, `vector stop` or Esc-Esc), read from the assistant itself.
        let held = controller.paused || controller.stopped
        pauseItem.title = held ? "Resume" : "Pause"
        let started = controller.assistant != nil
        stopItem.isEnabled = started && !controller.stopped
        startItem.isHidden = started
        if case .starting = p { startItem.isEnabled = false } else { startItem.isEnabled = true }
    }

    private func phaseChanged(_ p: AppPhase) {
        setIcon(for: p)
        refreshMenu()
    }

    /// Template images from scripts/make_icons.swift: the logo's hexagon mark when ready; otherwise a smaller mark
    /// with the phase symbol upper-right. Outside a bundle (no images) the phase symbol alone.
    private func setIcon(for p: AppPhase) {
        guard let b = item?.button else { return }
        let symbol = p.symbol.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 9, weight: .heavy)) }
        var img: NSImage?
        if let base = Bundle.main.image(forResource: "StatusIconL"), let s = symbol {
            img = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { r in
                base.draw(in: r)
                let k = min(1, 8.5 / s.size.width, 8.5 / s.size.height)
                let w = s.size.width * k, h = s.size.height * k
                s.draw(in: NSRect(x: 13.4 - w / 2, y: 12.2 - h / 2, width: w, height: h))
                return true
            }
        } else {
            img = p.symbol == nil ? Bundle.main.image(forResource: "StatusIcon") : symbol
        }
        img?.isTemplate = true
        img?.accessibilityDescription = "Lara: " + p.text
        b.image = img
        b.title = img == nil ? "Lara" : ""
    }

    // MARK: Actions

    @objc private func startAssistant() {
        let missing = Permissions.missingRequired
        if !missing.isEmpty {
            permissions.show()
            Dialogs.info("Permissions needed", "Grant " + missing.map(\.title).joined(separator: " and ")
                         + " to Lara first (Open Settings buttons in the permissions window).")
            return
        }
        Task { await controller.start() }
    }

    @objc private func typeCommand() {
        guard controller.assistant != nil else {
            Dialogs.info("Lara is not running", controller.phase.text); return
        }
        if let s = Dialogs.askText(title: "Command", message: "What should Lara do?", placeholder: "open Safari") {
            controller.runTyped(s)
        }
    }

    @objc private func chooseFull() { Task { await controller.setTier(.full); refreshMenu() } }
    @objc private func chooseLite() { Task { await controller.setTier(.lite); refreshMenu() } }
    /// Full access <-> Safe mode, persisted (read by the CLI and the daemon too). Takes effect on the next action.
    @objc private func toggleMode() {
        GuardPolicy.setting = GuardPolicy.setting == .owner ? .safe : .owner
        refreshMenu()
    }
    @objc private func togglePause() {
        controller.setPaused(!(controller.paused || controller.stopped))
        refreshMenu()
    }
    @objc private func stopNow() { controller.stopCurrent(); refreshMenu() }
    @objc private func showPermissions() { permissions.show() }
    @objc private func runSetupFromMenu() { runSetup() }

    @objc private func openLogs() {
        try? FileManager.default.createDirectory(at: config.logsDirectory, withIntermediateDirectories: true)
        NSWorkspace.shared.open(config.logsDirectory)
    }

    /// Ask for every permission in turn from this process (AppSetup: Accessibility, Screen Recording, Microphone,
    /// Calendar, one Apple event per scripted app), then show what is still missing.
    private func runSetup() {
        log("setup started")
        permissions.show()
        let log = self.log
        Task.detached {
            let window = await MainActor.run { self.permissions }
            let lines = await AppSetup.run { line in
                log("setup: \(line)")
                Task { @MainActor in window.setActivity(line) }
            }
            let text = AppSetup.summary(lines)
            let allOK = AppSetup.allRequiredOK(lines)
            log("setup done (\(allOK ? "all required granted" : "something missing")):\n" + text)
            await MainActor.run { self.setupFinished(lines, allOK: allOK) }
        }
    }

    /// After Run setup the app stays up as the menu-bar assistant. Everything granted: the window closes and the HUD
    /// says what to do (the menu-bar icon can be hidden behind the notch). Something missing: the window stays with
    /// the missing items named.
    private func setupFinished(_ lines: [AppSetup.Line], allOK: Bool) {
        permissions.refresh()
        if allOK {
            permissions.close()
            log("setup: everything required granted; permissions window closed, staying up as the menu-bar assistant")
            if controller.assistant == nil {
                Task { await controller.start() }                 // shows "starting…" then "ready" in the HUD
            } else if controller.isReady {
                Overlay.shared.hudShow(stage: "ready", note: "Lara ready: hold \(controller.hotkeyName) to talk")
                DispatchQueue.main.asyncAfter(deadline: .now() + 6) {
                    if Overlay.shared.hudState.stage == "ready" { Overlay.shared.hudHide() }
                }
            } else {
                Overlay.shared.hudShow(stage: "starting", note: "setup done; Lara is still loading")
            }
        } else {
            log("setup: something is missing; permissions window kept open")
            let miss = lines.filter { !$0.ok }.map { "\($0.name): \($0.state)" }
            permissions.setActivity("Still missing: " + miss.joined(separator: "; ")
                                    + ". Use Open Settings for each, then Re-check.")
        }
    }
}

// MARK: Stop / Pause self-test (VECTOR_APP_SELFTEST_COMMAND)

extension AppDelegate {
    /// Runs one typed command, then picks Pause, Resume and Stop through the status menu itself
    /// (`performActionForItem`, the same path as a click) and checks from the outcome that no action started while
    /// paused or after Stop. Writes one JSON object to VECTOR_APP_SELFTEST_OUT (or the log) and quits.
    /// Times: VECTOR_APP_SELFTEST_PAUSE (s after the command, default 5), _HOLD (default 4), _STOP (s after Resume, 3).
    fileprivate func runStopSelfTest(_ command: String) async {
        let env = ProcessInfo.processInfo.environment
        func secs(_ k: String, _ d: Double) -> Double { env[k].flatMap(Double.init) ?? d }
        let pauseAfter = secs("VECTOR_APP_SELFTEST_PAUSE", 5), hold = secs("VECTOR_APP_SELFTEST_HOLD", 4)
        let stopAfter = secs("VECTOR_APP_SELFTEST_STOP", 3)
        var report: [String: Any] = ["command": command]
        func sleep(_ s: Double) async { try? await Task.sleep(nanoseconds: UInt64(s * 1e9)) }
        func pick(_ i: NSMenuItem) {
            guard let m = item.menu, let idx = m.items.firstIndex(of: i) else { return }
            menuWillOpen(m)
            m.performActionForItem(at: idx)
        }
        func menuState() -> [String: Any] {
            if let m = item.menu { menuWillOpen(m) }
            return ["phase": controller.phase.text, "pauseItem": pauseItem.title, "stopEnabled": stopItem.isEnabled]
        }
        guard controller.assistant != nil else {
            report["error"] = "assistant did not start: \(controller.phase.text)"
            return finishSelfTest(report)
        }
        var outcome: CommandOutcome?
        controller.onOutcome = { outcome = $0 }
        let t0 = Date()
        controller.runTyped(command)
        await sleep(pauseAfter)
        if outcome != nil { report["error"] = "command finished before Pause; raise its length or lower _PAUSE" }
        let pauseT = Date()
        pick(pauseItem)
        report["afterPause"] = menuState()
        await sleep(hold)
        let resumeT = Date()
        pick(pauseItem)
        report["afterResume"] = menuState()
        await sleep(stopAfter)
        let stopT = Date()
        pick(stopItem)
        report["afterStop"] = menuState()
        var waited = 0.0
        while outcome == nil && waited < 30 { await sleep(0.05); waited += 0.05 }
        let endT = Date()
        report["stopToCommandEnd"] = endT.timeIntervalSince(stopT)
        let afterEnd = menuState()
        report["afterCommandEnd"] = afterEnd
        if let o = outcome {
            let starts = o.results.map { $0.startedAt.timeIntervalSince(t0) }
            let p = pauseT.timeIntervalSince(t0), r = resumeT.timeIntervalSince(t0), s = stopT.timeIntervalSince(t0)
            // 0.2 s grace: an action whose execution had already begun when the item was picked.
            let duringPause = starts.filter { $0 > p + 0.2 && $0 < r }.count
            let afterStop = starts.filter { $0 > s + 0.2 }.count
            report["actionStartsSeconds"] = starts.map { (($0 * 100).rounded()) / 100 }
            report["pauseAt"] = p; report["resumeAt"] = r; report["stopAt"] = s
            report["actionsBeforePause"] = starts.filter { $0 <= p }.count
            report["actionsWhilePaused"] = duringPause
            report["actionsAfterResumeBeforeStop"] = starts.filter { $0 >= r && $0 <= s }.count
            report["actionsAfterStop"] = afterStop
            report["steps"] = o.steps; report["completed"] = o.completed; report["note"] = o.timeline.note ?? ""
            let stoppedNote = (o.timeline.note ?? "").contains("stopped by the user")
            let menuOK = (afterEnd["pauseItem"] as? String) == "Resume" && (afterEnd["stopEnabled"] as? Bool) == false
                && controller.phase == .stopped
            report["pass"] = report["error"] == nil && duringPause == 0 && afterStop == 0 && stoppedNote && menuOK
        } else {
            report["error"] = "command did not end within 30 s of Stop"
            report["pass"] = false
        }
        pick(pauseItem)                                  // Resume: leave the assistant usable
        report["afterFinalResume"] = menuState()
        finishSelfTest(report)
    }

    /// VECTOR_APP_SELFTEST_MODE=stopfirst: runs a three-step command on the local test page, picks Stop in the menu
    /// as soon as the first action has happened, then checks that nothing further ran and that the next command is
    /// refused until Resume. On the app's own session the first action is seen through `afterAction`; in hand-off
    /// mode (the daemon runs the command) through the test page's state, read every 0.1 s.
    fileprivate func runStopFirstSelfTest(_ command: String) async {
        var report: [String: Any] = ["command": command, "mode": "stopfirst", "viaDaemon": controller.viaDaemon]
        func sleep(_ s: Double) async { try? await Task.sleep(nanoseconds: UInt64(s * 1e9)) }
        func pick(_ i: NSMenuItem) {
            guard let m = item.menu, let idx = m.items.firstIndex(of: i) else { return }
            menuWillOpen(m)
            m.performActionForItem(at: idx)
        }
        guard let a = controller.assistant else {
            report["error"] = "assistant did not start: \(controller.phase.text)"
            return finishSelfTest(report)
        }
        let seen = SeenAt()
        let local = !controller.viaDaemon
        if local { a.afterAction = { _ in seen.mark() } }
        var outcome: CommandOutcome?
        controller.onOutcome = { outcome = $0 }
        let t0 = Date()
        controller.runTyped(command)
        var lastPoll = Date.distantPast
        var pageAtFirst = ""
        while seen.at == nil && outcome == nil && Date().timeIntervalSince(t0) < 60 {
            if !local, Date().timeIntervalSince(lastPoll) >= 0.1 {
                lastPoll = Date()
                let s = await Self.pageState()
                if s.contains("\"name\":\"G") || s.contains("\"remember\":true") || s.contains("\"details\":true") {
                    seen.mark(); pageAtFirst = s
                }
            }
            await sleep(0.01)
        }
        guard let firstAt = seen.at else {
            report["error"] = outcome == nil ? "no action within 60 s" : "command ended before any action was seen"
            report["note"] = outcome?.timeline.note ?? ""
            report["pass"] = false
            a.afterAction = nil
            return finishSelfTest(report)
        }
        let stopT = Date()
        pick(stopItem)
        report["firstActionAt"] = firstAt.timeIntervalSince(t0)
        report["firstActionToStopPicked"] = stopT.timeIntervalSince(firstAt)
        if !pageAtFirst.isEmpty { report["pageAtFirstAction"] = pageAtFirst }
        var waited = 0.0
        while outcome == nil && waited < 30 { await sleep(0.01); waited += 0.01 }
        report["stopToCommandEnd"] = Date().timeIntervalSince(stopT)
        if local, let l = a.lastStopLatency { report["assistantStopLatency"] = l }
        a.afterAction = nil
        await sleep(1.5)                                   // anything still coming would have landed by now
        let page = await Self.pageState()
        report["pageAfter"] = page
        let later = page.contains("\"remember\":true") || page.contains("\"details\":true")
        guard let o = outcome else {
            report["error"] = "command did not end within 30 s of Stop"; report["pass"] = false
            return finishSelfTest(report)
        }
        let executed = o.results.filter(\.ok).count
        let starts = o.results.map { $0.startedAt.timeIntervalSince(stopT) }
        report["actionsExecuted"] = executed
        report["actionStartsAfterStop"] = starts.filter { $0 > 0.2 }.count
        report["note"] = o.timeline.note ?? ""
        report["completed"] = o.completed
        let stoppedNote = (o.timeline.note ?? "").contains("stopped by the user")
        // The next command, while stopped: the menu path refuses it (runTyped shows a dialog, so the check goes
        // one level down, to the session that would run it) and the session itself refuses it too.
        report["uiRefuses"] = controller.stopped
        let next = await controller.runForSelfTest("click Show details")
        let refused = next.steps == 0 && next.results.isEmpty && (next.timeline.note ?? "").contains("resume first")
        report["nextCommandNote"] = next.timeline.note ?? ""
        report["nextCommandRefused"] = refused
        await sleep(0.5)
        report["pageAfterRefused"] = await Self.pageState()
        pick(pauseItem)                                    // Resume
        report["afterResumePhase"] = controller.phase.text
        report["pass"] = executed == 1 && !later && stoppedNote && !o.completed && refused && controller.stopped == false
            && (report["actionStartsAfterStop"] as? Int) == 0
        finishSelfTest(report)
    }

    /// The local test page's state (TestPages/common.js vectorState()), read out of process.
    nonisolated private static func pageState() async -> String {
        await Task.detached {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            p.arguments = ["-e", "tell application \"Safari\" to do JavaScript \"vectorState()\" in front document"]
            let pipe = Pipe(); p.standardOutput = pipe; p.standardError = Pipe()
            guard (try? p.run()) != nil else { return "" }
            p.waitUntilExit()
            let d = pipe.fileHandleForReading.readDataToEndOfFile()
            return String(data: d, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        }.value
    }

    fileprivate func finishSelfTest(_ report: [String: Any]) {
        let data = (try? JSONSerialization.data(withJSONObject: report, options: [.sortedKeys, .prettyPrinted])) ?? Data()
        let text = String(data: data, encoding: .utf8) ?? "{}"
        log("selftest: " + text)
        if let out = ProcessInfo.processInfo.environment["VECTOR_APP_SELFTEST_OUT"] {
            try? data.write(to: URL(fileURLWithPath: out))
        }
        NSApp.terminate(nil)
    }
}

/// When the first action happened (set from the assistant's task, read on the main actor).
final class SeenAt: @unchecked Sendable {
    private let lock = NSLock()
    private var t: Date?
    func mark() { lock.lock(); if t == nil { t = Date() }; lock.unlock() }
    var at: Date? { lock.lock(); defer { lock.unlock() }; return t }
}
