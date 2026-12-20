import Foundation
import ApplicationServices
import CoreGraphics
import VectorCore
@testable import VectorActions

final class MockSession: ModelSession {
    var prefix = "PREFIX"
    var tokensUsed = 0
    var contextLimit = 16384
    var needsReset = false
    var turns: [Turn] = []
    var prefills: [Bool] = []
    var replies: [Result<Action, Error>] = []
    var resets = 0
    var completions = 0

    init(_ replies: [Action]) { self.replies = replies.map { .success($0) } }
    init(results: [Result<Action, Error>]) { self.replies = results }

    func warmUp() async throws -> StageTimings { StageTimings() }
    func appendTurn(_ turn: Turn, prefill: Bool) async throws { turns.append(turn); prefills.append(prefill) }
    func complete(grammar: String?, maxTokens: Int) async throws -> Completion {
        completions += 1
        let next = replies.isEmpty ? .success(.done(summary: "out of script")) : replies.removeFirst()
        switch next {
        case .success(let a):
            turns.append(Turn(role: .assistant, kind: .action, text: a.jsonString))
            return Completion(action: a, rawText: a.jsonString,
                              timings: StageTimings(newTokens: 20, outputTokens: 12, firstTokenSeconds: 0.01, totalSeconds: 0.05))
        case .failure(let e): throw e
        }
    }
    func reset() async throws { resets += 1; turns.removeAll(); needsReset = false }

    func texts(_ kind: Turn.Kind) -> [String] { turns.filter { $0.kind == kind }.map(\.text) }
}

final class MockWatcher: ScreenWatcher {
    var current: ScreenSnapshot?
    var pending: [ScreenDelta] = []
    var waits = 0
    init(_ s: ScreenSnapshot?) { current = s }
    func start(onChange: @escaping (ScreenDelta) -> Void) throws {}
    func stop() {}
    func refresh() async throws -> ScreenDelta { ScreenDelta(appName: current?.appName ?? "", windowTitle: current?.windowTitle ?? "") }
    func waitForChange(timeout: TimeInterval) async -> ScreenDelta? {
        waits += 1
        return pending.isEmpty ? nil : pending.removeFirst()
    }
    /// Simulate the screen reacting: new snapshot plus the delta the watcher would report.
    func react(to new: ScreenSnapshot) {
        if let old = current { pending.append(ScreenDiff.delta(from: old, to: new)) }
        current = new
    }
}

final class MockExecutor: ActionExecutor {
    var handled: (Action) -> Bool = { _ in true }
    var handler: (Action) -> ActionResult = { ActionResult(action: $0, ok: true, message: "did \($0.name)") }
    var executed: [Action] = []
    var approvals: [Action?] = []
    init() {}
    func canExecute(_ action: Action) -> Bool { handled(action) }
    func execute(_ action: Action, screen: ScreenSnapshot?) async -> ActionResult {
        executed.append(action); approvals.append(ActionApproval.approved)
        return handler(action)
    }
}

final class MockGate: SafetyGate {
    var isStopped = false
    var isPaused = false
    var verdict: (Action, ScreenSnapshot?) -> SafetyVerdict = { _, _ in .allow }
    var answer = true
    var prompts: [String] = []
    var postInputs = 0
    var checks = 0
    func check(_ action: Action, screen: ScreenSnapshot?) -> SafetyVerdict { checks += 1; return verdict(action, screen) }
    func confirm(_ prompt: String) async -> Bool { prompts.append(prompt); return answer }
    func startMonitoring(onStop: @escaping () -> Void) {}
    func stopMonitoring() {}
    func agentWillPostInput() { postInputs += 1 }
    func resume() { isStopped = false }
}

final class MockInput: InputPoster {
    enum Event: Equatable { case click(CGPoint), doubleClick(CGPoint), key(CGKeyCode, UInt64), type(String), scroll(Int32, Int32, CGPoint?) }
    var events: [Event] = []
    var ok = true
    func click(at point: CGPoint) -> Bool { events.append(.click(point)); onClick?(); return ok }
    var onClick: (() -> Void)?
    func doubleClick(at point: CGPoint) -> Bool { events.append(.doubleClick(point)); onDoubleClick?(); return ok }
    var onDoubleClick: (() -> Void)?
    func key(code: CGKeyCode, flags: CGEventFlags) -> Bool { events.append(.key(code, flags.rawValue)); return ok }
    func type(_ text: String) -> Bool { events.append(.type(text)); onType?(text); return ok }
    var onType: ((String) -> Void)?
    func scroll(vertical: Int32, horizontal: Int32, at point: CGPoint?) -> Bool {
        events.append(.scroll(vertical, horizontal, point)); return ok
    }
}

final class MockAX: AXDriver {
    var pressOK = true
    var setOK = true
    var focusOK = true
    var storedValue: String?
    var valueEchoes = true
    var calls: [String] = []
    var elementFrame: CGRect?
    func press(_ element: AXUIElement) -> Bool { calls.append("press"); if pressOK { onPress?() }; return pressOK }
    var onPress: (() -> Void)?
    var selectOK = false
    var openOK = false
    var selected: Bool?
    /// Whether a successful selection write really selects (Finder icon view keeps nothing selected).
    var selectTakes = true
    func select(_ element: AXUIElement) -> Bool { calls.append("select"); if selectOK && selectTakes { selected = true }; return selectOK }
    func isSelected(_ element: AXUIElement) -> Bool? { selected }
    func open(_ element: AXUIElement) -> Bool { calls.append("open"); return openOK }
    func setValue(_ element: AXUIElement, _ value: String) -> Bool {
        calls.append("set:\(value)"); if setOK, valueEchoes { storedValue = value }; return setOK
    }
    func value(_ element: AXUIElement) -> String? { calls.append("value"); return storedValue }
    func focus(_ element: AXUIElement) -> Bool { calls.append("focus"); if focusOK && focusTakes { focused = true }; return focusOK }
    /// Whether a successful AXFocused write really moves focus (web pages sometimes ignore it).
    var focusTakes = true
    var focused: Bool?
    func isFocused(_ element: AXUIElement) -> Bool? { focused }
    var innerPressOK = false
    var onInnerPress: (() -> Void)?
    func pressInner(_ element: AXUIElement, label: String) -> Bool {
        calls.append("pressInner"); if innerPressOK { onInnerPress?() }; return innerPressOK
    }
    func scrollToVisible(_ element: AXUIElement) -> Bool { calls.append("scroll"); return true }
    var heading: String?
    func paneHeading(pid: pid_t) -> String? { heading }
    var ancestorLabelList: [String] = []
    func ancestorLabels(_ element: AXUIElement, depth: Int) -> [String] { Array(ancestorLabelList.prefix(depth)) }
    func frame(_ element: AXUIElement) -> CGRect? { elementFrame }
    var elementRole = "Button"
    var elementLabel = "OK"
    /// What hit testing reports (nil: the intended element itself with `elementRole`/`elementLabel`, pid 100).
    var hits: [HitInfo]?
    var hitPoints: [CGPoint] = []
    /// The focused element's text, for the executor's check that typed text arrived (nil: unreadable).
    var focusedText: String?
    func focusedValue(pid: pid_t) -> String? { focusedText }
    /// Window titles read in turn (the last one repeats); empty: nil.
    var titles: [String] = []
    var titleReads = 0
    func windowTitle(pid: pid_t) -> String? {
        guard !titles.isEmpty else { return nil }
        defer { titleReads += 1 }
        return titles[min(titleReads, titles.count - 1)]
    }
    var ancestors: [String] = []
    func ancestorRoles(_ element: AXUIElement, depth: Int) -> [String] { Array(ancestors.prefix(depth)) }
    func role(_ element: AXUIElement) -> String? { elementRole }
    func label(_ element: AXUIElement) -> String? { elementLabel }
    func hitTest(_ point: CGPoint, ancestors: Int, intended: AXUIElement?) -> [HitInfo] {
        hitPoints.append(point)
        return hits ?? [HitInfo(role: elementRole, label: elementLabel, pid: 100, isIntended: intended != nil)]
    }
}

final class MockLauncher: AppLauncher {
    var frontmostPID: pid_t? = 100
    var activateOK = true
    var opened: [String] = []
    var activations: [pid_t] = []
    func open(name: String, timeout: TimeInterval) async -> (ok: Bool, message: String, pid: pid_t?) {
        opened.append(name)
        return name == "Nope" ? (false, "no app called \"Nope\" is installed", nil) : (true, "opened \(name); it is frontmost", 200)
    }
    var onActivate: (() -> Void)?
    var appName = "TextEdit"
    var bundleID: String?
    func appInfo(pid: pid_t) -> (name: String, bundleID: String?)? { (pid == 100 ? appName : "App \(pid)", pid == 100 ? bundleID : nil) }
    func activate(pid: pid_t, timeout: TimeInterval) async -> Bool {
        onActivate?()
        activations.append(pid); if activateOK { frontmostPID = pid }; return activateOK
    }
}

enum Fixtures {
    static let element = AXUIElementCreateApplication(getpid())

    static func screen(app: String = "TextEdit", window: String = "Untitled", pid: Int32? = 100,
                       _ targets: [Target]? = nil) -> ScreenSnapshot {
        ScreenSnapshot(appName: app, pid: pid, windowTitle: window, targets: targets ?? [
            Target(ref: 1, role: "Button", label: "Save", frame: CGRect(x: 100, y: 100, width: 40, height: 20)),
            Target(ref: 2, role: "TextField", label: "Name", value: "", frame: CGRect(x: 10, y: 50, width: 200, height: 22)),
            Target(ref: 3, role: "TextField", label: "Password", frame: CGRect(x: 10, y: 80, width: 200, height: 22),
                   isSecure: true),
            Target(ref: 4, role: "Button", label: "Send", frame: CGRect(x: 300, y: 10, width: 50, height: 20)),
        ])
    }
    static func with(_ s: ScreenSnapshot, window: String? = nil, adding t: [Target] = []) -> ScreenSnapshot {
        var n = s
        if let window { n.windowTitle = window }
        n.targets += t
        return n
    }
}
