import Foundation
import VectorActions
import VectorCore

/// The special cases of the command loop, as decisions only: nothing here calls the model, the screen, the gate or
/// the executor. `Assistant` asks before it runs the model's choice and after it, and does what the answer says.
/// The order of the rules is the order `Assistant` calls them in, and the order inside each function.
struct StepRules {
    /// The command ends here.
    struct Ending {
        /// Added to the command's notes.
        var note: String? = nil
        /// The reply from now on (a rule that keeps the reply passes on the one it was given).
        var spoken: String?
        var completed = false
        /// Record the model's action as not done, with this message.
        var refusal: String? = nil
        /// The reply stands in for an action: it counts as the moment the command was acted on.
        var answers = false
        /// Ended on typed text not seen arriving.
        var unconfirmedTyping = false
    }

    /// Nothing is run; the model is asked again.
    struct Retry {
        var note: String
        /// What the model is told (nil: nothing).
        var tell: String? = nil
        /// Send the held-back part of the screen first.
        var readRest = false
        /// The model's reply does not count as a step.
        var uncounted = false
    }

    enum Before {
        case proceed
        case finish(Ending)
        case askAgain(Retry)
    }

    let command: String
    private var last: (action: Action, ok: Bool, moved: Bool)?
    private var pressedNew: [(ref: Int, label: String)] = []     // "New Terminal" and the like pressed in this command
    private var firstStepAsked = false
    private var failures = 0

    init(command: String) { self.command = command }

    // MARK: Before the action runs

    /// `steps` counts this reply; `partlyRead` is true while part of the screen has not been sent to the model.
    mutating func beforeRunning(_ action: Action, screen: ScreenSnapshot?, steps: Int, partlyRead: Bool,
                                results: [ActionResult], spoken: String?) -> Before {
        switch action {
        case .done(let s):
            // After a key or press the reply says what was pressed, not what the model guesses it led to.
            let reply = spoken ?? results.last.flatMap(PlainReply.pressedReply) ?? (s.isEmpty ? nil : s)
            return .finish(Ending(spoken: reply, completed: results.isEmpty || results.contains(where: \.ok), answers: true))
        case .noMatch(let reason):
            if partlyRead, results.isEmpty {
                // Nothing fitting in the first part of the screen: give the model the rest and ask again.
                return .askAgain(Retry(note: "asked again after the rest of the screen was read", readRest: true, uncounted: true))
            }
            // After a failed file action its own plain reply ("I couldn't find a folder called X in Downloads") stands.
            var reply = reason.isEmpty ? "I can't find that on this screen." : reason
            if let r = results.last, !r.ok, case .file = r.action, let s = r.spoken { reply = s }
            return .finish(Ending(note: "no_match", spoken: reply, answers: true))
        case .say(let text):
            return .finish(Ending(spoken: text, completed: true, answers: true))
        default: break
        }

        // The model repeating an action that just worked, when the screen did not move on, means it has nothing more
        // to do (or would loop).
        if let l = last, l.ok, l.action == action, !l.moved {
            var reply = spoken
            if reply == nil, let m = results.last?.message, m.hasPrefix("pressed ") {
                reply = "I \(m) once. I didn't do it again: nothing on screen changed after the first time."
            }
            return .finish(Ending(note: "repeat of the previous action; stopping", spoken: reply, completed: true))
        }
        // "Open a new terminal" is one press of New Terminal, even when the screen changed after it.
        if case .press(let ref) = action, let done = pressedNew.first(where: {
            $0.ref == ref || $0.label.caseInsensitiveCompare(screen?.target(ref: ref)?.label ?? "") == .orderedSame
        }), !CommandText.asksForSeveral(command) {
            let reply = spoken ?? "Pressed \(done.label.components(separatedBy: " (").first ?? done.label)."
            return .finish(Ending(note: "repeat of a \"new\" press; stopping", spoken: reply, completed: true))
        }
        // "Open the terminal and then type ls": the first step is done first, unless the screen shows it done.
        if steps == 1, results.isEmpty, !firstStepAsked, case .typeText = action,
           let first = CommandText.stepBeforeTyping(command) {
            firstStepAsked = true
            return .askAgain(Retry(note: "asked for the first step (\(first)) before typing",
                                   tell: "not done: the command asks to \(first) first. "
                                       + "Do that step now, unless the screen already shows it done; type after it."))
        }
        // Only the first part of the screen is read and the press is on a control the command does not name: read
        // the rest before pressing ("click the disabled button" pressed Chrome's "Move" from the toolbar).
        if partlyRead, results.isEmpty, let label = CommandText.clickLabel(action, screen),
           !CommandText.names(command, label) {
            return .askAgain(Retry(note: "read the rest of the screen before pressing \"\(label)\"",
                                   tell: "not done: the rest of the screen is above. Choose again from the whole screen.",
                                   readRest: true))
        }
        return .proceed
    }

    /// A toggle already off is not pressed to turn it off: that press would turn it on ("remove my like" on a
    /// like button that reads =0).
    func alreadyOff(_ action: Action, screen: ScreenSnapshot?) -> Ending? {
        guard case .press(let ref) = action, let t = screen?.target(ref: ref), t.value == "0",
              CommandText.asksOff(command) else { return nil }
        let what = t.label.isEmpty ? t.role : "\"\(t.label)\""
        return Ending(note: "toggle already off", spoken: "\(what.prefix(1).uppercased() + what.dropFirst()) is already off.",
                      refusal: "not pressed: \(what) is already off")
    }

    // MARK: After the action ran

    /// "Open Helix and VS Code": Helix is a project folder, not an app. The ways to open the folder instead, to be
    /// tried in order: in the app the command names when it names one, then without one.
    func folderAttempts(after r: ActionResult, of action: Action) -> (name: String, actions: [Action])? {
        guard !r.ok, case .openApp(let name) = action, r.message.hasPrefix("no app called") else { return nil }
        let rest = CommandText.otherWords(command, without: name)
        let apps: [String?] = rest.isEmpty ? [nil] : [rest, nil]
        return (name, apps.map { app in
            var args: [String: JSONValue] = ["path": .string(name)]
            if let app { args["app"] = .string(app) }
            return .file(op: "open_file", arguments: args)
        })
    }

    mutating func ran(_ action: Action, ok: Bool, screen: ScreenSnapshot?) {
        if ok, case .press(let ref) = action, let l = screen?.target(ref: ref)?.label,
           l.lowercased().hasPrefix("new ") || l.lowercased() == "new" {
            pressedNew.append((ref, l))
        }
    }

    /// Results after which nothing more is tried.
    static func ending(after r: ActionResult, of action: Action, spoken: String?) -> Ending? {
        // A quit that did not finish ends the command as it is: an unsaved-changes question is the owner's.
        if !r.ok, r.message.contains("to quit, but it is still open") { return Ending(spoken: "I " + r.message + ".") }
        // Typed text not seen arriving ends the command: never reported as done, never typed a second time.
        if isUnconfirmedTyping(r) { return Ending(note: r.message, spoken: r.message, unconfirmedTyping: true) }
        // A file change the limits refused ends the command, like a gate block: the next try was the same edit on
        // another file of that name (a blocked edit of the project open in VS Code went to ~/Desktop's copy).
        if r.isBlocked, case .file = action {
            let why = r.message.dropFirst(ActionResult.blockedPrefix.count).trimmingCharacters(in: .whitespaces)
            return Ending(note: r.message, spoken: "I can't do that: " + why)
        }
        return nil
    }

    /// The executor posted the text but did not see it on screen (its result is still `ok`).
    static func isUnconfirmedTyping(_ r: ActionResult) -> Bool {
        if case .typeText = r.action { return r.message.hasPrefix(UIActionExecutor.unconfirmedTyping) }
        return false
    }

    /// Fast finish: a first action the model marked final, whose executor checked its own outcome, ends the
    /// command on its Result: no wait for the screen, no second call just to say done.
    func finishesOnOwnCheck(_ action: Action, result r: ActionResult, steps: Int, reply rawText: String) -> Bool {
        guard steps == 1, r.ok, rawText.contains("\"final\":true"), Action.selfChecking.contains(action.name) else { return false }
        if case .web = action, !r.message.contains("; now on ") { return false }
        return !CommandText.asksForMore(command)
    }

    /// A key, press or scroll after which the same app moved on (another window or tab, controls came or went: a
    /// tab closed) may be done again ("close both tabs"). Typing, quitting and anything that left the app never is.
    static func moved(_ action: Action, from before: ScreenSnapshot?, to after: ScreenSnapshot?) -> Bool {
        guard let b = before, let a = after, a.appName == b.appName,
              a.windowTitle != b.windowTitle || a.targets.count != b.targets.count else { return false }
        switch action {
        case .keyCombo(let k): return KeyCombo.parse(k) != [KeyStroke(code: 12, flags: .maskCommand)]
        case .press, .scroll: return true
        case .web(let op, _): return op != "web_type"
        default: return false
        }
    }

    /// The step is over: remember it, and give up after too many failures.
    mutating func finished(_ action: Action, ok: Bool, moved: Bool, results: [ActionResult], maxRetries: Int) -> Ending? {
        last = (action, ok, moved)
        guard !ok else { return nil }
        failures += 1
        guard failures > maxRetries else { return nil }
        return Ending(note: "gave up after \(failures) failed actions",
                      spoken: PlainReply.stuckReply("after \(failures) failed tries", results: results))
    }
}
