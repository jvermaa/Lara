import Foundation
import VectorCore
import VectorKit
import VectorHarness
import VectorModel

// Hand-rolled argument parsing: no external dependencies, builds offline.
let startedAt = Date()
let args = Array(CommandLine.arguments.dropFirst())
let usage = """
usage:
  vector run "<command>" [--json] [--no-daemon] [--steps N]
                               run one command against the live screen (through the daemon when one is up)
  vector listen <audio file> [--json] [--no-daemon]
                               transcribe a recording and run what was said
  vector screen [--no-daemon]  print the compact list of controls on screen
  vector screen --browser      the front browser page as the script bridge reads it
  vector daemon                stay running: model session loaded, screen kept in sync (unix socket)
  vector status                is the daemon up, and what it holds
  vector cancel | pause | resume   stop the command the daemon is running now / hold it / accept commands again
  vector stop [--server]       stop the daemon (with --server also the model server this tool started)
  vector serve                 start the model server and wait until it answers
  vector setup                 trigger every permission prompt in one go (Automation, Calendar, Accessibility, ...)
  vector mode [owner|safe]     show / set Full access (owner) or Safe mode (the persisted setting)
  vector test [suite ...]      run exit-test suites: \(TestRunner.allSuites.joined(separator: " ")) | all
                               results: app/logs/tests/<suite>.json
  vector sim [file|folder ...] [--only <name>]
                               spoken-command dialogues through the real loop and model on scripted screens
                               (default folder app/sim); nothing on the Mac is touched; results: app/logs/sim/

Confirmation prompts (send, delete, submit) are always answered no from the command line.
"""

func flag(_ name: String) -> Bool { args.contains(name) }
func option(_ name: String) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    return args[i + 1]
}
let positional: [String] = {
    var out: [String] = []
    var skip = false
    for a in args.dropFirst() {
        if skip { skip = false; continue }
        if a == "--steps" || a == "--mode" || a == "--only" { skip = true; continue }
        if a.hasPrefix("--") { continue }
        out.append(a)
    }
    return out
}()

func eprint(_ s: String) { FileHandle.standardError.write(Data((s + "\n").utf8)) }

/// Run async work while the main thread services the run loop (accessibility observers need it).
func runMain(_ body: @escaping @Sendable () async -> Int32) -> Never {
    Task.detached {
        let code = await body()
        fflush(stdout)
        exit(code)
    }
    RunLoop.main.run()
    exit(0)
}

func ms(_ s: Double?) -> String { s.map { String(format: "%.0f ms", $0 * 1000) } ?? "-" }

func printOutcome(_ o: CommandOutcome, transcript: Transcript?, json: Bool, via: String) {
    if json {
        struct Out: Encodable {
            var via: String; var outcome: CommandOutcome; var transcript: Transcript?
            var commandToActionMs: Double?; var firstTokenMs: Double?; var transcribeMs: Double?; var actionToChangeMs: Double?
        }
        let t = o.timeline
        let out = Out(via: via, outcome: o, transcript: transcript,
                      commandToActionMs: t.commandToActionSeconds.map { $0 * 1000 },
                      firstTokenMs: t.firstTokenSeconds.map { $0 * 1000 },
                      transcribeMs: t.transcribeSeconds.map { $0 * 1000 },
                      actionToChangeMs: t.actionToChangeSeconds.map { $0 * 1000 })
        if let d = try? Wire.pretty.encode(out), let s = String(data: d, encoding: .utf8) { print(s) }
        return
    }
    let t = o.timeline
    if let tr = transcript { print("heard:    \"\(tr.text)\" (\(ms(tr.transcribeSeconds)) for \(String(format: "%.1f", tr.audioSeconds)) s of audio, \(tr.engine))") }
    for (i, a) in t.actions.enumerated() {
        let r = i < o.results.count ? o.results[i] : nil
        print("action \(i + 1): \(a)" + (r.map { "  ->  \($0.ok ? "ok" : "FAILED"): \($0.message)" } ?? ""))
    }
    print("timeline: command->action \(ms(t.commandToActionSeconds)) | transcribe \(ms(t.transcribeSeconds)) | first token \(ms(t.firstTokenSeconds)) | action->change \(ms(t.actionToChangeSeconds)) | via \(via)")
    if let m = t.modelTimings.first { print("model:    prompt \(m.promptTokens) tok, cached \(m.cachedTokens), new \(m.newTokens), out \(m.outputTokens)") }
    print("outcome:  \(o.completed ? "completed" : "not completed") in \(o.steps) step(s)" + (t.note.map { " (\($0))" } ?? ""))
    if let s = o.spoken, !s.isEmpty { print("says:     \(s)") }
}

let config = VectorConfig.fromEnvironment()
let socketPath = DaemonPaths.socket(config)

func makeAssistant(voice: Bool) async -> Assistant? {
    do {
        let a = try Assistant.live(config: config, voice: voice)
        a.confirmHandler = { _ in false }
        let times = try await a.start(prepareVoice: voice)
        if !times.isEmpty {
            eprint("started in-process: " + times.sorted { $0.key < $1.key }.map { "\($0.key) \(String(format: "%.2f", $0.value)) s" }.joined(separator: ", "))
        }
        return a
    } catch {
        eprint("cannot start the assistant: \(error)")
        return nil
    }
}

guard let sub = args.first else { print(usage); exit(64) }
switch sub {
case "run":
    guard let command = positional.first else { print(usage); exit(64) }
    let steps = option("--steps").flatMap(Int.init)
    if !flag("--no-daemon"),
       let r = DaemonClient.send(DaemonRequest(op: "run", command: command, confirm: false,
                                               submittedAt: startedAt.timeIntervalSince1970, maxSteps: steps), socketPath: socketPath) {
        guard let o = r.outcome else { eprint("daemon: \(r.error ?? "no outcome")"); exit(1) }
        printOutcome(o, transcript: nil, json: flag("--json"), via: "daemon")
        exit(o.completed ? 0 : 2)
    }
    runMain {
        guard let a = await makeAssistant(voice: false) else { return 1 }
        let o = await a.run(command: command, source: "typed", speechEnd: Date(), transcriptReady: nil, maxSteps: steps)
        printOutcome(o, transcript: nil, json: flag("--json"), via: "in-process (no daemon; start one with `vector daemon` for warm timings)")
        a.shutdown()
        return o.completed ? 0 : 2
    }

case "listen":
    guard let file = positional.first else { print(usage); exit(64) }
    let path = URL(fileURLWithPath: file).standardizedFileURL.path
    guard FileManager.default.fileExists(atPath: path) else { eprint("no such file: \(path)"); exit(66) }
    if !flag("--no-daemon"), let r = DaemonClient.send(DaemonRequest(op: "listen", file: path, confirm: false), socketPath: socketPath) {
        guard let o = r.outcome else { eprint("daemon: \(r.error ?? "no outcome")"); exit(1) }
        printOutcome(o, transcript: r.transcript, json: flag("--json"), via: "daemon")
        exit(o.completed ? 0 : 2)
    }
    runMain {
        guard let a = await makeAssistant(voice: true) else { return 1 }
        let o = await a.runAudio(file: URL(fileURLWithPath: path))
        printOutcome(o, transcript: a.lastTranscript, json: flag("--json"), via: "in-process")
        a.shutdown()
        return o.completed ? 0 : 2
    }

case "screen" where flag("--browser"):
    runMain {
        do {
            let t0 = Date()
            let s = try await Assistant.browserScreen()
            print(s.compactText)
            eprint("\(s.targets.count) page controls through the browser bridge, read in \(ms(Date().timeIntervalSince(t0)))")
            return 0
        } catch { eprint("\(error)"); return 1 }
    }

case "screen":
    if !flag("--no-daemon"), let r = DaemonClient.send(DaemonRequest(op: "screen"), socketPath: socketPath) {
        print(r.text ?? r.error ?? ""); exit(r.ok ? 0 : 1)
    }
    runMain {
        do {
            let a = try Assistant.live(config: config, voice: false)
            let t0 = Date()
            guard let s = await a.screen() else { eprint("could not read the screen (is Accessibility allowed for this terminal?)"); return 1 }
            print(s.compactText)
            eprint("\(s.targets.count) controls, read in \(ms(Date().timeIntervalSince(t0)))" + (s.truncated ? ", truncated" : ""))
            return 0
        } catch { eprint("\(error)"); return 1 }
    }

case "daemon":
    if DaemonClient.isUp(socketPath: socketPath) { eprint("a daemon is already listening on \(socketPath)"); exit(1) }
    runMain {
        guard let a = await makeAssistant(voice: !flag("--no-voice")) else { return 1 }
        let d = DaemonServer(assistant: a, socketPath: socketPath)
        d.onStop = { try? FileManager.default.removeItem(atPath: DaemonPaths.pidFile(config)); exit(0) }
        do { try d.start() } catch { eprint("\(error)"); return 1 }
        try? "\(getpid())".write(toFile: DaemonPaths.pidFile(config), atomically: true, encoding: .utf8)
        signal(SIGINT) { _ in unlink(DaemonPaths.socket(VectorConfig.fromEnvironment())); exit(0) }
        signal(SIGTERM) { _ in unlink(DaemonPaths.socket(VectorConfig.fromEnvironment())); exit(0) }
        eprint("vector daemon ready on \(socketPath) (pid \(getpid()))")
        while true { try? await Task.sleep(nanoseconds: 3_600_000_000_000) }
    }

case "status":
    if let r = DaemonClient.send(DaemonRequest(op: "status"), socketPath: socketPath) { print("daemon: \(r.text ?? "up")") }
    else { print("daemon: not running") }
    runMain {
        print("model server \(config.baseURL.absoluteString): \(await Assistant.healthy(config.baseURL) ? "ok" : "not answering")")
        let missing = Assistant.missingModules
        if !missing.isEmpty { print("not wired in yet: \(missing.joined(separator: ", "))") }
        return 0
    }

case "cancel", "pause", "resume":
    // The same calls the menu bar makes: stop the running command / hold it / accept commands again.
    if let r = DaemonClient.send(DaemonRequest(op: sub), socketPath: socketPath) { print("daemon: \(r.text ?? sub)"); exit(r.ok ? 0 : 1) }
    print("daemon: not running"); exit(1)

case "stop":
    if let r = DaemonClient.send(DaemonRequest(op: "stop"), socketPath: socketPath) { print("daemon: \(r.text ?? "stopped")") }
    else { print("daemon: not running") }
    if flag("--server") {
        // Only a server this tool started (pid file written by the model module); never a blind kill.
        do {
            let s = try Assistant.liveServer(config: config)
            // A fresh object has no child process of its own: stop the one recorded in the pid file (the model
            // module checks that it really is the llama-server this tool started).
            if let l = s as? LlamaServer { l.stopIncludingAdopted() } else { s.stop() }
            print("model server: stop requested")
        }
        catch { eprint("\(error)") }
    }
    exit(0)

case "serve":
    runMain {
        if await Assistant.healthy(config.baseURL) { print("model server already answering on \(config.baseURL.absoluteString)"); return 0 }
        do {
            let s = try Assistant.liveServer(config: config)
            let t = try await s.start()
            print("model server ready on \(config.baseURL.absoluteString) after \(String(format: "%.1f", t)) s")
            return 0
        } catch { eprint("\(error)"); return 1 }
    }

case "setup":
    runMain {
        let rows = await Setup.run(config: config) { eprint($0) }
        for r in rows { print("\(r.ok ? "ok     " : "MISSING") \(r.name)\(r.detail.isEmpty ? "" : "  (\(r.detail))")") }
        return rows.allSatisfy(\.ok) ? 0 : 2
    }

case "mode":
    // vector mode            show the setting and what is in force
    // vector mode owner|safe set the persisted setting (the menu-bar app's toggle writes the same file)
    if let want = positional.first {
        guard let m = GuardMode(rawValue: want.lowercased()) else { eprint("mode: owner | safe"); exit(64) }
        GuardPolicy.setting = m
    }
    print("setting: \(GuardPolicy.setting.displayName)  in force here: \(GuardPolicy.effective.displayName)"
          + (GuardPolicy.isTestRun ? "  (test run: always Safe mode)" : ""))
    exit(0)

case "test":
    GuardPolicy.engageTestRun()          // tests always run under the hard guard, whatever the setting or environment says
    var suites = positional
    if suites.isEmpty || suites == ["all"] { suites = TestRunner.allSuites }
    let unknown = suites.filter { !TestRunner.allSuites.contains($0) }
    guard unknown.isEmpty else { eprint("unknown suite: \(unknown.joined(separator: ", "))\n\(usage)"); exit(64) }
    let mode = option("--mode") ?? (ProcessInfo.processInfo.environment["VECTOR_TEST_MODE"] ?? "live")
    let chosen = suites
    runMain {
        let runner = TestRunner(config: config, mode: mode) { print($0); fflush(stdout) }
        var allPass = true
        var results: [SuiteResult] = []
        for s in chosen {
            let r = await runner.run(suite: s)
            results.append(r)
            print(r.table)
            print("   written: \(r.write(config: config).path)\n")
            allPass = allPass && r.pass
        }
        await runner.finish()
        print("== summary")
        for r in results { print("   " + r.headline) }
        return allPass ? 0 : 2
    }

case "sim":
    let paths = positional.isEmpty ? [config.repoRoot.appendingPathComponent("app/sim").path] : positional
    let only = option("--only")
    runMain { await Sim.run(paths: paths, only: only, config: config) { print($0); fflush(stdout) } }

case "-h", "--help", "help":
    print(usage)
default:
    print("unknown subcommand: \(sub)\n\(usage)"); exit(64)
}
