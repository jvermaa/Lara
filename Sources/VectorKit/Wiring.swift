import Foundation
import AppKit
import ApplicationServices
import VectorCore
import VectorModel
import VectorScreen
import VectorActions
import VectorSafety
import VectorVoice
import VectorGrounding

// The one place that names concrete types from the workstream modules.

public extension Assistant {
    /// Modules that are not wired in yet (empty when the assistant is fully live).
    static var missingModules: [String] { LiveExtras.missing }

    /// The real assistant. `VECTOR_MOCK=1` gives the all-mock one instead.
    static func live(config: VectorConfig = .fromEnvironment(), voice: Bool = true) throws -> Assistant {
        if ProcessInfo.processInfo.environment["VECTOR_MOCK"] == "1" { return .mock(config: config) }
        let server = LlamaServer(config: config)
        let session = LlamaSession(config: config, server: server)
        let source = AXTargetSource()
        let watcher = AXScreenWatcher(source: source)
        source.thinFallback = Self.ocrFallback()
        let gate = LiveExtras.makeGate()
        let resolver = ClosureRefResolver { ref in
            guard let h = source.element(for: ref) else { return nil }
            return (h.element, h.frame)
        }
        let ui = UIActionExecutor(resolver: resolver, gate: gate)
        ui.readWindowText = { pid in
            guard let cap = try? await WindowCapture.frontmostWindow(pid: pid),
                  let lines = try? TextRecognizer.shared.recognize(cap.image) else { return nil }
            return lines.map(\.string).joined(separator: "\n")
        }
        // App actions first: they never need a ref; the UI executor takes everything else.
        let files = FileActionExecutor(config: config, gate: gate)
        let scratch = config.tempDirectory.standardizedFileURL.path
        files.writeRule = { p in
            GuardPolicy.hardGuardOn
                ? (HardGuard.fileWriteAllowed(path: p) ? nil : "hard guard: in safe mode files may only be changed inside vector/app/tmp, not \(p)")
                    ?? FileRules.write(p, scratch: scratch)
                : FileRules.ownerWrite(p)
        }
        files.readRule = { p in
            GuardPolicy.hardGuardOn
                ? (HardGuard.fileReadAllowed(path: p) ? nil : "hard guard: \(p) is outside the home folder or in a private or key folder")
                : nil
        }
        let menus = MenuActionExecutor(gate: gate)
        let chain = CompositeExecutor(LiveExtras.appExecutors(config: config, gate: gate) + [files, menus, ui])
        let parts = AssistantParts(server: server, session: session, watcher: watcher, executor: chain, safety: gate,
                                   transcriber: voice ? ParakeetTranscriber() : nil, speaker: SystemSpeaker(),
                                   grammar: nil, logger: TimelineLogger(config: config))
        let a = Assistant(config: config, parts: parts)
        a.refsGrammar = { refs in ActionGrammar.build(refs: refs) }
        a.frontPID = { NSWorkspace.shared.frontmostApplication?.processIdentifier }
        a.needsResetBefore = { session.needsReset(before: $0) }
        a.resetKeepingCommand = { try await session.reset(keepingCommand: true) }
        a.waitForModelIdle = { await session.waitForPrefill() }
        a.cancelBackgroundPush = { _ = await session.cancelBackgroundAppend() }
        a.closeOpenMenu = { source.cancelOpenMenu() }
        a.executeWithCommand = { command, body in
            await ActionContext.$command.withValue(command) { await body() }
        }
        a.prepareGate = LiveExtras.prepareGate(gate)
        if let b = LiveExtras.browser {
            // The browser's page scan talks to Safari/Chrome by Apple event. One such call was seen never to return
            // (23:13 on 19 Dec, VectorBrowser windowBounds), which held up every screen push behind it. So: give the
            // scan 3 s; past that the screen goes to the model without the page extras, and no new scan is started
            // until the stuck one has come back.
            let guardBox = ScanGuard()
            a.augmentScreen = { snap in
                guard guardBox.begin() else { return [] }
                let out = ScanResult()
                Task.detached { out.set(await b.augment(snap)); guardBox.end() }
                let deadline = Date().addingTimeInterval(3)
                while Date() < deadline {
                    if let v = out.value { return v }
                    try? await Task.sleep(nanoseconds: 10_000_000)
                }
                FileHandle.standardError.write("vector: the browser page scan did not answer in 3 s; screen sent without it\n".data(using: .utf8)!)
                return out.value ?? []
            }
        }
        return a
    }

    /// Text recognition of the front window for apps whose accessibility tree is thin. Runs on the screen read queue.
    /// The recognizer is made on first use, off the launch path: its warm-up can stall inside Vision and froze app launch.
    static func ocrFallback() -> (pid_t) -> [Target] {
        final class Shared: @unchecked Sendable {
            private let lock = NSLock()
            private var made: OCRTargetSource?
            var ocr: OCRTargetSource { lock.lock(); defer { lock.unlock() }; if made == nil { made = OCRTargetSource() }; return made! }
        }
        let shared = Shared()
        return { pid in
            final class Box: @unchecked Sendable { var targets: [Target] = [] }
            let box = Box(), done = DispatchSemaphore(value: 0)
            Task.detached {
                let ocr = shared.ocr
                if let cap = try? await WindowCapture.frontmostWindow(pid: pid), (try? ocr.read(cap)) != nil { box.targets = ocr.lastTargets }
                done.signal()
            }
            _ = done.wait(timeout: .now() + 4)
            return box.targets
        }
    }

    /// Model session only (no screen, no actions): replays recorded screens offline.
    static func liveSession(config: VectorConfig = .fromEnvironment()) throws -> ModelSession {
        LlamaSession(config: config, server: LlamaServer(config: config))
    }

    static func liveServer(config: VectorConfig = .fromEnvironment()) throws -> ModelServer { LlamaServer(config: config) }

    static func liveTranscriber(config: VectorConfig = .fromEnvironment()) throws -> Transcriber { ParakeetTranscriber() }

    /// Wait until background pushes to the model cache have finished.
    static func waitForPrefill(_ session: ModelSession) async { await (session as? LlamaSession)?.waitForPrefill() }

    /// The front browser page as the script bridge sees it (diagnostic: `vector screen --browser`).
    static func browserScreen() async throws -> ScreenSnapshot {
        let b = LiveExtras.browser ?? BrowserBridge(gate: LiveExtras.makeGate())
        return try await b.snapshotFront()
    }

    static func refGrammar(_ refs: [Int]?) -> String { ActionGrammar.build(refs: refs) }
}


/// One browser page scan at a time; while one is stuck, later screens skip the scan instead of queueing behind it.
final class ScanGuard: @unchecked Sendable {
    private let lock = NSLock(); private var busy = false
    func begin() -> Bool { lock.lock(); defer { lock.unlock() }; if busy { return false }; busy = true; return true }
    func end() { lock.lock(); busy = false; lock.unlock() }
}

final class ScanResult: @unchecked Sendable {
    private let lock = NSLock(); private var v: [Target]?
    func set(_ x: [Target]) { lock.lock(); v = x; lock.unlock() }
    var value: [Target]? { lock.lock(); defer { lock.unlock() }; return v }
}
