import Foundation
import VectorCore

// Stand-ins for every module, used by the unit tests and by `VECTOR_MOCK=1` runs
// (daemon and CLI plumbing can be exercised with no model server and no screen access).

public final class MockSession: ModelSession, @unchecked Sendable {
    public let prefix = "mock prefix"
    public private(set) var turns: [Turn] = []
    public private(set) var prefilled = 0
    public private(set) var resets = 0
    public var contextLimit = 16384
    public var tokensUsed: Int { 500 + turns.reduce(0) { $0 + $1.text.count / 4 } }
    public var needsReset: Bool { tokensUsed > 15000 }
    public var delay: TimeInterval = 0
    /// Decides the next action from the log so far.
    public var responder: ([Turn]) -> Action

    public init(responder: @escaping ([Turn]) -> Action = MockSession.labelMatcher) { self.responder = responder }
    public convenience init(script: [Action]) {
        var rest = script
        self.init { _ in rest.isEmpty ? .done(summary: "") : rest.removeFirst() }
    }

    public func warmUp() async throws -> StageTimings { StageTimings() }
    public func appendTurn(_ turn: Turn, prefill: Bool) async throws {
        turns.append(turn)
        if prefill { prefilled += 1 }
    }
    public func complete(grammar: String?, maxTokens: Int) async throws -> Completion {
        if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay * 1e9)) }
        let a = responder(turns)
        turns.append(Turn(role: .assistant, kind: .action, text: a.jsonString))
        return Completion(action: a, rawText: a.jsonString,
                          timings: StageTimings(promptTokens: tokensUsed, cachedTokens: tokensUsed - 10, newTokens: 10,
                                                outputTokens: 12, firstTokenSeconds: delay / 2, totalSeconds: delay))
    }
    public func reset() async throws { turns = []; resets += 1 }

    /// Crude picker: after a result say done; otherwise press the control whose label shares most words with the command.
    public static let labelMatcher: ([Turn]) -> Action = { turns in
        guard let cmdIndex = turns.lastIndex(where: { $0.kind == .command }) else { return .noMatch(reason: "no command") }
        if turns[cmdIndex...].contains(where: { $0.kind == .result }) { return .done(summary: "") }
        let words = Set(turns[cmdIndex].text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init))
        var best: (ref: Int, score: Int)?
        for t in turns[..<cmdIndex] where t.kind == .screen || t.kind == .delta {
            for line in t.text.split(separator: "\n") {
                var l = Substring(line)
                if l.hasPrefix("+ ") || l.hasPrefix("~ ") { l = l.dropFirst(2) }
                guard l.hasPrefix("["), let close = l.firstIndex(of: "]"),
                      let ref = Int(l[l.index(after: l.startIndex)..<close]) else { continue }
                let lw = Set(l[close...].lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init))
                let score = words.intersection(lw).count
                if score > 0, score >= (best?.score ?? 0) { best = (ref, score) }
            }
        }
        if let b = best { return .press(ref: b.ref) }
        return .noMatch(reason: "nothing on screen matches")
    }
}

public final class MockWatcher: ScreenWatcher, @unchecked Sendable {
    private let lock = NSLock()
    private var snap: ScreenSnapshot?
    private var onChange: ((ScreenDelta) -> Void)?
    private var waiting: [CheckedContinuation<ScreenDelta?, Never>] = []
    public private(set) var refreshes = 0

    public init(_ snapshot: ScreenSnapshot? = nil) { snap = snapshot }
    public var current: ScreenSnapshot? { lock.lock(); defer { lock.unlock() }; return snap }
    public func start(onChange: @escaping (ScreenDelta) -> Void) throws { self.onChange = onChange }
    public func stop() { onChange = nil }
    public func refresh() async throws -> ScreenDelta {
        refreshes += 1
        let s = current
        return ScreenDelta(appName: s?.appName ?? "", windowTitle: s?.windowTitle ?? "")
    }
    public func waitForChange(timeout: TimeInterval) async -> ScreenDelta? {
        await withCheckedContinuation { (c: CheckedContinuation<ScreenDelta?, Never>) in
            lock.lock(); waiting.append(c); lock.unlock()
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak self] in self?.resume(nil) }
        }
    }
    private func resume(_ d: ScreenDelta?) {
        lock.lock(); let w = waiting; waiting = []; lock.unlock()
        for c in w { c.resume(returning: d) }
    }

    /// Simulate the screen changing: replaces the snapshot and reports the delta.
    public func simulate(_ new: ScreenSnapshot) {
        lock.lock()
        let old = snap; snap = new
        lock.unlock()
        let isNew = old == nil || old!.appName != new.appName || old!.windowTitle != new.windowTitle
        let oldRefs = Dictionary(uniqueKeysWithValues: (old?.targets ?? []).map { ($0.ref, $0) })
        let newRefs = Set(new.targets.map(\.ref))
        let d = ScreenDelta(appName: new.appName, windowTitle: new.windowTitle, menuTitle: new.menuTitle,
                            added: isNew ? new.targets : new.targets.filter { oldRefs[$0.ref] == nil },
                            removed: isNew ? [] : (old?.targets ?? []).filter { !newRefs.contains($0.ref) },
                            changed: isNew ? [] : new.targets.filter { oldRefs[$0.ref] != nil && oldRefs[$0.ref] != $0 },
                            isNewScreen: isNew)
        onChange?(d)
        resume(d)
    }
}

public final class MockExecutor: ActionExecutor, @unchecked Sendable {
    public private(set) var executed: [Action] = []
    public var failing: Set<String> = []
    public var onExecute: ((Action) -> Void)?
    public init() {}
    public func canExecute(_ action: Action) -> Bool { true }
    public func execute(_ action: Action, screen: ScreenSnapshot?) async -> ActionResult {
        executed.append(action)
        onExecute?(action)
        let label: String
        switch action {
        case .press(let r), .circle(let r), .setValue(let r, _): label = screen?.target(ref: r)?.label ?? "ref \(r)"
        default: label = action.name
        }
        let ok = !failing.contains(action.name)
        return ActionResult(action: action, ok: ok, message: ok ? "did \(action.name) on \(label)" : "\(action.name) failed")
    }
}

/// Tries each executor in turn. (VectorActions' own composite replaces this when it is wired in.)
public final class ChainExecutor: ActionExecutor {
    public let executors: [ActionExecutor]
    public init(_ executors: [ActionExecutor]) { self.executors = executors }
    public func canExecute(_ action: Action) -> Bool { executors.contains { $0.canExecute(action) } }
    public func execute(_ action: Action, screen: ScreenSnapshot?) async -> ActionResult {
        for e in executors where e.canExecute(action) { return await e.execute(action, screen: screen) }
        return ActionResult(action: action, ok: false, message: "no executor handles \(action.name)")
    }
}

/// Minimal gate: asks for confirmation on send, blocks secure fields, answers prompts from a fixed value.
public final class SimpleGate: SafetyGate, @unchecked Sendable {
    public var isStopped = false
    public var isPaused = false
    public var answer: Bool
    public private(set) var prompts: [String] = []
    public init(answer: Bool = false) { self.answer = answer }
    public func check(_ action: Action, screen: ScreenSnapshot?) -> SafetyVerdict {
        if action.alwaysNeedsConfirmation { return .confirm(prompt: "Send this email?") }
        switch action {
        case .press(let r), .setValue(let r, _):
            guard let t = screen?.target(ref: r) else { return .allow }
            if t.isSecure { return .block(reason: "secure field") }
            let l = t.label.lowercased()
            if ["send", "delete", "submit", "pay", "buy", "erase"].contains(where: { l.contains($0) }) {
                return .confirm(prompt: "Press \"\(t.label)\"?")
            }
        default: break
        }
        return .allow
    }
    public func confirm(_ prompt: String) async -> Bool { prompts.append(prompt); return answer }
    public func startMonitoring(onStop: @escaping () -> Void) {}
    public func stopMonitoring() {}
    public func agentWillPostInput() {}
    public func resume() { isStopped = false; isPaused = false }
}

public extension ScreenSnapshot {
    /// A small fixed screen for mock runs.
    static var mockDemo: ScreenSnapshot {
        ScreenSnapshot(appName: "MockApp", windowTitle: "Mock Window", targets: [
            Target(ref: 1, role: "Button", label: "Search"),
            Target(ref: 2, role: "TextField", label: "Name"),
            Target(ref: 3, role: "CheckBox", label: "Remember me", value: "0"),
            Target(ref: 4, role: "Link", label: "Pricing"),
            Target(ref: 5, role: "Button", label: "Send"),
            Target(ref: 6, role: "SecureTextField", label: "Password", isSecure: true),
        ])
    }
}

public extension Assistant {
    /// An assistant made only of mocks.
    static func mock(config: VectorConfig = .fromEnvironment(), screen: ScreenSnapshot = .mockDemo,
                     session: MockSession = MockSession(), executor: MockExecutor = MockExecutor(),
                     gate: SimpleGate = SimpleGate(), logURL: URL? = nil) -> Assistant {
        let log = TimelineLogger(url: logURL ?? config.logsDirectory.appendingPathComponent("commands-mock.jsonl"))
        return Assistant(config: config, parts: AssistantParts(session: session, watcher: MockWatcher(screen),
                                                               executor: executor, safety: gate, logger: log))
    }
}
