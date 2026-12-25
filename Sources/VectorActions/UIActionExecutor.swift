import Foundation
import ApplicationServices
import CoreGraphics
import VectorCore

/// The spoken command the current action serves (set by TaskLoop). Lets `press` on a Finder item open it
/// when the user said "open ...", and only select it otherwise.
public enum ActionContext {
    @TaskLocal public static var command: String?

    /// True when the command asks to open something ("open the Reports folder", "can you open Budget.txt").
    public static var saysOpen: Bool? {
        guard let c = command else { return nil }
        return verb(in: c.lowercased()) == true
    }

    /// Whether the command asks to open the item called `label`: the verb of the clause naming it decides
    /// ("open the Reports folder, select summary.txt" opens Reports, selects summary.txt). nil: no command.
    public static func wantsOpen(_ label: String) -> Bool? {
        guard let c = command?.lowercased() else { return nil }
        let name = label.lowercased()
        let stem = (name as NSString).deletingPathExtension
        var clauses = [c]
        for sep in [",", ";", " and then ", " then ", " and "] { clauses = clauses.flatMap { $0.components(separatedBy: sep) } }
        if !name.isEmpty, let hit = clauses.first(where: { $0.contains(name) || (!stem.isEmpty && $0.contains(stem)) }),
           let v = verb(in: hit) {
            return v
        }
        return verb(in: c) == true && verb(selectOnly: c) == false
    }

    static let openVerbs = ["open", "launch", "go into", "show contents", "show the contents", "look inside", "double-click", "double click"]
    static let selectVerbs = ["select", "click", "highlight", "choose", "pick", "mark"]

    /// true: an open verb, false: a select verb, nil: neither (the first one in the text wins).
    static func verb(in text: String) -> Bool? {
        func first(_ verbs: [String]) -> String.Index? {
            verbs.compactMap { v in wordRange(v, in: text)?.lowerBound }.min()
        }
        let o = first(openVerbs), s = first(selectVerbs)
        switch (o, s) {
        case (nil, nil): return nil
        case (.some, nil): return true
        case (nil, .some): return false
        case let (.some(a), .some(b)): return a <= b
        }
    }
    static func verb(selectOnly text: String) -> Bool { first(of: selectVerbs, in: text) }

    /// The command says to type where the owner's cursor already is ("type here", "where my cursor is",
    /// "in the selected terminal"): nothing is clicked or focused first.
    public static var saysTypeHere: Bool {
        guard let c = command?.lowercased() else { return false }
        return ["here", "my cursor", "the cursor", "selected", "focused", "this terminal", "just type", "start typing"]
            .contains { wordRange($0, in: c) != nil }
    }
    private static func first(of verbs: [String], in text: String) -> Bool { verbs.contains { wordRange($0, in: text) != nil } }
    private static func wordRange(_ v: String, in text: String) -> Range<String.Index>? {
        var from = text.startIndex
        while let r = text.range(of: v, range: from..<text.endIndex) {
            let before = r.lowerBound == text.startIndex || !text[text.index(before: r.lowerBound)].isLetter
            let after = r.upperBound == text.endIndex || !text[r.upperBound].isLetter
            if before && after && !(v == "click" && text[..<r.lowerBound].hasSuffix("double-")) { return r }
            from = r.upperBound
        }
        return nil
    }
}

extension ActionResult {
    /// Results refused by the safety gate start with this. The loop treats them as terminal.
    public static let blockedPrefix = "blocked:"
    public var isBlocked: Bool { message.hasPrefix(Self.blockedPrefix) }
}

/// Carries out the generic UI actions: open app, press, set value, type, key combo, scroll, circle,
/// and the control-flow actions (no_match, done, say). App-specific actions belong to other executors.
///
/// Safety: the gate is checked for every action immediately before anything is posted, and again after every
/// wait (highlight lead, app activation, between typed chunks), always with the freshest snapshot. With no gate
/// attached nothing is posted at all. A click fallback re-reads the element under the point and gates its label.
public final class UIActionExecutor: ActionExecutor {
    public var resolver: RefResolver?
    public var gate: SafetyGate?
    /// Freshest screen (wire to `ScreenWatcher.current`). Falls back to the snapshot passed to `execute`.
    public var screenProvider: (() -> ScreenSnapshot?)?
    public let input: InputPoster
    public let ax: AXDriver
    public let launcher: AppLauncher
    /// Called with the target's frame just before it is pressed, set, scrolled or circled (overlay highlight).
    /// Runs on the executor's thread; hop to the main queue yourself for AppKit work.
    public var willAct: ((CGRect) -> Void)?
    /// Time left for the highlight to show before acting (0 = act at once).
    public var highlightLead: TimeInterval = 0
    public var openAppTimeout: TimeInterval = 8
    /// How long an app asked to quit may take to be gone before the quit is reported as not done.
    public var quitTimeout: TimeInterval = 5
    /// Lines scrolled per unit of `amount` (one wheel notch is about 3 lines).
    public var linesPerScrollUnit: Int = 3
    /// Typed text is posted in pieces this long; the gate and the frontmost app are re-checked before each.
    public var typeChunk: Int = 24
    /// How long to wait for an expected effect (Finder item opened, System Settings sidebar moved) before failing.
    public var verifyTimeout: TimeInterval = 1.5
    /// Text read from the app's front window (screenshot + text recognition), to see typed text arrive where the
    /// accessibility tree cannot show it (terminals, Electron apps). nil: typing is checked by accessibility only.
    public var readWindowText: ((pid_t) async -> String?)?
    /// Typed text longer than this is pasted (clipboard put back afterwards); shorter goes as key events.
    public var pasteOver: Int = 3
    /// Starts the result of typing that could not be seen arriving (the loop ends the command with it as the reply).
    public static let unconfirmedTyping = "I typed"

    public init(resolver: RefResolver? = nil, gate: SafetyGate? = nil, input: InputPoster = SystemInput(),
                ax: AXDriver = SystemAX(), launcher: AppLauncher = WorkspaceLauncher()) {
        self.resolver = resolver; self.gate = gate; self.input = input; self.ax = ax; self.launcher = launcher
    }

    public func canExecute(_ action: Action) -> Bool {
        switch action {
        case .openApp, .quitApp, .press, .setValue, .typeText, .keyCombo, .scroll, .circle, .noMatch, .done, .say: return true
        default: return false
        }
    }

    struct Refusal: Error { var message: String; var confirm: Bool = false }

    public func execute(_ action: Action, screen: ScreenSnapshot?) async -> ActionResult {
        let start = Date()
        func result(_ ok: Bool, _ msg: String, spoken: String? = nil, confirm: Bool = false) -> ActionResult {
            ActionResult(action: action, ok: ok, message: msg, spoken: spoken, needsConfirmation: confirm,
                         startedAt: start, finishedAt: Date())
        }

        // Control flow: nothing to do on screen.
        switch action {
        case .done(let s): return result(true, "task finished" + (s.isEmpty ? "" : ": \(s)"), spoken: s.isEmpty ? nil : s)
        case .say(let t): return result(true, "answered aloud", spoken: t)
        case .noMatch(let r):
            return result(true, "nothing on screen matches" + (r.isEmpty ? "" : ": \(r)"),
                          spoken: r.isEmpty ? "I couldn't find that on the screen." : "I couldn't do that: \(r)")
        default: break
        }
        guard canExecute(action) else { return result(false, "the UI executor does not handle \(action.name)") }
        do {
            return result(true, try await perform(action, screen))
        } catch let r as Refusal {
            return result(false, r.message, confirm: r.confirm)
        } catch {
            return result(false, "\(error)")
        }
    }

    // MARK: the actions

    private func perform(_ action: Action, _ given: ScreenSnapshot?) async throws -> String {
        switch action {
        case .openApp(let name): return try await openApp(action, name: name, given: given)
        case .quitApp(let name): return try await quitApp(action, name: name, given: given)
        case .press(let ref): return try await press(action, ref: ref, given: given)
        case .setValue(let ref, let value): return try await setValue(action, ref: ref, value: value, given: given)
        case .typeText(let text): return try await typeText(action, text: text, given: given)
        case .keyCombo(let keys): return try await keyCombo(keys, given: given)
        case .scroll(let dir, let amount, let ref):
            return try await scroll(action, direction: dir, amount: amount, ref: ref, given: given)
        case .circle(let ref): return try circle(action, ref: ref, given: given)
        default:
            throw Refusal(message: "the UI executor does not handle \(action.name)")
        }
    }
}

/// Routes each action to the first executor that can run it.
public final class CompositeExecutor: ActionExecutor {
    public private(set) var executors: [ActionExecutor]
    public init(_ executors: [ActionExecutor]) { self.executors = executors }

    public func add(_ e: ActionExecutor) { executors.append(e) }

    public func canExecute(_ action: Action) -> Bool { executors.contains { $0.canExecute(action) } }

    public func execute(_ action: Action, screen: ScreenSnapshot?) async -> ActionResult {
        guard let e = executors.first(where: { $0.canExecute(action) }) else {
            return ActionResult(action: action, ok: false, message: "no executor handles \(action.name)")
        }
        return await e.execute(action, screen: screen)
    }
}
