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
        case .openApp(let name):
            try gateCheck(action, fresh(given))
            let r = await launcher.open(name: name, timeout: openAppTimeout)
            guard r.ok else { throw Refusal(message: r.message) }
            return r.message

        case .quitApp(let name):
            try gateCheck(action, fresh(given))
            let r = await launcher.quit(name: name, timeout: quitTimeout)
            guard r.ok else { throw Refusal(message: r.message) }
            return r.message

        case .press(let ref):
            let (el, frame, what) = try locate(ref, given)
            try gateCheck(action, withTarget(ref, el, fresh(given)))
            if await highlight(frame) { try gateCheck(action, withTarget(ref, el, fresh(given))) }
            let finderItem = isFinderItem(ref, el, given)
            if finderItem, wantsOpen(el, label: fresh(given)?.target(ref: ref)?.label ?? el.flatMap { ax.label($0) } ?? "") {
                return try await openItem(action, ref: ref, el: el, frame: frame, what: what, given: given)
            }
            if let el, isSettingsSidebar(el, ref, given) {
                return try await pressSidebar(action, ref: ref, el: el, frame: frame, what: what, given: given)
            }
            // Finder sidebar: the press counts only when the window really goes there (its title becomes the item).
            if let el, isFinderSidebar(el, given) {
                let name = fresh(given)?.target(ref: ref)?.label ?? ax.label(el) ?? ""
                let pid = fresh(given)?.pid ?? launcher.frontmostPID
                func there() -> Bool { pid.flatMap { ax.windowTitle(pid: $0) }.map { !name.isEmpty && $0.caseInsensitiveCompare(name) == .orderedSame } ?? false }
                if there() { return "Finder already shows \(what)" }
                if ax.press(el), await waitFor(there) { return "pressed \(what) in Finder's sidebar; the window now shows it" }
                try gateCheck(action, withTarget(ref, el, fresh(given)))
                if ax.select(el), await waitFor(there) { return "selected \(what) in Finder's sidebar; the window now shows it" }
                let shows = pid.flatMap { ax.windowTitle(pid: $0) } ?? "?"
                throw Refusal(message: "I selected \(what) in the sidebar but Finder didn't open it (the window still shows \"\(shows)\"); use open_file with the folder instead")
            }
            // A Finder item is selected, not pressed: AXPress on a list-view name field "succeeds" and selects nothing.
            if !finderItem, let el, ax.press(el) { return "pressed \(what) (accessibility press)" }
            // Rows, cells and icon-view items have no AXPress: select them the accessible way, then read the
            // selection back (Finder icon view accepts the write and keeps nothing selected).
            var triedSelect = false
            if let el, ax.select(el) {
                triedSelect = true
                if await waitFor({ self.ax.isSelected(el) != false }) { return "selected \(what) (accessibility selection)" }
            }
            let p = try await gatedClick(action, ref: ref, el: el, frame: frame, what: what, given: given)
            let clicked = "clicked \(what) at (\(Int(p.x)), \(Int(p.y)))"
            if let el, triedSelect || finderItem, ax.isSelected(el) != nil {
                guard await waitFor({ self.ax.isSelected(el) == true }) else {
                    throw Refusal(message: "\(clicked), but it is not selected")
                }
                return clicked + "; it is selected" + (triedSelect ? " (accessibility selection did not take)" : "")
            }
            return clicked + (el == nil ? "" : " after accessibility press failed")

        case .setValue(let ref, let value):
            let (el, frame, what) = try locate(ref, given)
            try gateCheck(action, withTarget(ref, el, fresh(given)))
            if await highlight(frame) { try gateCheck(action, withTarget(ref, el, fresh(given))) }
            // Other text fields on screen, whose values must not change: Safari writes AXValue into whichever
            // field has focus, not the element it is sent to.
            let others = bystanders(ref, given)
            if let el {
                // Focus first (best effort), so a write that follows focus lands here too.
                if ax.isFocused(el) == false, ax.focus(el) { _ = await waitFor({ self.ax.isFocused(el) == true }) }
                try gateCheck(action, withTarget(ref, el, fresh(given)))     // the wait above may have seen a stop
                if ax.setValue(el, value) {
                    let hurt = await repair(others)
                    let target = try intended(ref, el, given, what)
                    let now = ax.value(target)
                    if hurt.isEmpty, now == nil || now == value { return "set \(what) to \"\(value)\" (accessibility value)" }
                }
            }
            // Fallback: focus it (and check focus really moved there), select all, type, check it landed there.
            var focused = false
            let pid = try await ensureFront(given)
            if let el, ax.focus(el) {
                focused = await waitFor({ self.ax.isFocused(el) != false })
            }
            if !focused, frame.width > 0, frame.height > 0 {
                let p = CGPoint(x: frame.midX, y: frame.midY)
                try gateCheck(action, withTarget(ref, el, fresh(given)))
                try gateHit(action, ref: ref, el: el, frame: frame, at: p, given: given, expectedPID: pid)
                gate?.agentWillPostInput()
                focused = input.click(at: p)
                if focused, let el { focused = await waitFor({ self.ax.isFocused(el) != false }) }
            }
            guard focused else {
                throw Refusal(message: "could not set \(what): focus did not move to it, so nothing was typed")
            }
            try frontStill(pid)
            try gateCheck(action, withTarget(ref, el, fresh(given)))
            // Focus is checked again right before the keys go out: it must still be this field, not the last one.
            if let el, ax.isFocused(el) == false {
                throw Refusal(message: "could not set \(what): focus moved away from it before typing")
            }
            gate?.agentWillPostInput()
            guard input.key(code: 0, flags: .maskCommand) else { throw Refusal(message: "could not select the text in \(what)") }
            try typeChunks(value, action: action, given: given, pid: pid)
            let hurt = await repair(others)
            guard let el else {
                guard hurt.isEmpty else {
                    throw Refusal(message: "typed \"\(value)\" for \(what), but it also went into \(hurt.joined(separator: ", ")) (put back)")
                }
                return "focused \(what), selected all and typed \"\(value)\""
            }
            // Read the value back from the intended field itself, found again by ref, never from the focused one.
            let target = try intended(ref, el, given, what)
            let readable = ax.value(target) != nil
            if readable {
                guard await waitFor({ self.ax.value(target) == value }) else {
                    throw Refusal(message: "typed \"\(value)\" for \(what), but it shows \"\(ax.value(target) ?? "")\"")
                }
            }
            guard hurt.isEmpty else {
                throw Refusal(message: "typed \"\(value)\" for \(what), but it also went into \(hurt.joined(separator: ", ")) (put back)")
            }
            return "focused \(what), selected all and typed \"\(value)\"" + (readable ? "; it now shows it" : "")

        case .typeText(let text):
            // Judged before anything moves: a blocked, stopped or paused type_text neither raises the app nor focuses a field.
            try gateCheck(action, fresh(given))
            let pid = try await ensureFront(given)
            let into = ActionContext.saysTypeHere ? nil : await focusTextIfNeeded(pid, given)
            // A trailing newline is the submit: sent as its own Return once the text is seen to have arrived.
            var body = Substring(text), submit = false
            while let l = body.last, l == "\n" || l == "\r" || l == "\r\n" { body = body.dropLast(); submit = true }
            let typed = String(body)
            var restoreClipboard: (() -> Void)?
            defer { restoreClipboard?() }
            var seen = true
            if !typed.isEmpty {
                let before = await typedCount(typed, pid: pid, ocr: nil)
                try gateCheck(action, fresh(given))
                try frontStill(pid)
                gate?.agentWillPostInput()
                if typed.count > pasteOver {
                    guard let r = input.paste(typed) else { throw Refusal(message: "could not paste the text") }
                    restoreClipboard = r
                } else {
                    guard input.type(typed) else { throw Refusal(message: "could not post the keystrokes") }
                }
                seen = false
                for _ in 0..<3 where !seen {
                    try? await Task.sleep(nanoseconds: 250_000_000)
                    let now = await typedCount(typed, pid: pid, ocr: before.ocr != nil)
                    seen = (now.ax ?? 0) > (before.ax ?? 0) || (now.ocr ?? 0) > (before.ocr ?? 0)
                }
            }
            let shown = "\"\(typed)\"" + (into.map { " into \($0), focused first" } ?? "")
            guard seen else {
                // Return is held back: text that may not be there (or not yet) is never submitted.
                return "\(Self.unconfirmedTyping) \(shown) but couldn't confirm it appeared" + (submit ? ", so I didn't press Return." : ".")
            }
            if submit {
                try gateCheck(action, fresh(given))
                try frontStill(pid)
                gate?.agentWillPostInput()
                guard input.key(code: 36, flags: []) else { throw Refusal(message: "typed \(shown) but could not press Return") }
            }
            return typed.isEmpty ? "pressed Return" : "typed \(shown) (\(typed.count) characters)" + (submit ? " and pressed Return" : "") + "; it shows on screen"

        case .keyCombo(let keys):
            guard let strokes = KeyCombo.parse(keys) else { throw Refusal(message: "cannot read the key combo \"\(keys)\"") }
            let pid = try await ensureFront(given)
            let front = pid.flatMap { launcher.appInfo(pid: $0) }
            var posted: [String] = []
            for var s in strokes {
                // VS Code's terminal is ctrl+` (cmd+` only cycles windows).
                if s == KeyStroke(code: 50, flags: .maskCommand), let b = front?.bundleID?.lowercased(),
                   ["com.microsoft.vscode", "com.vscodium", "com.todesktop.230313mzl4w4u92"].contains(where: b.hasPrefix) {
                    s = KeyStroke(code: 50, flags: .maskControl)
                }
                // Each stroke is judged as the canonical combo that is really posted (same parser as the guard).
                try gateCheck(.keyCombo(keys: KeyCombo.canonical(s)), fresh(given))
                try frontStill(pid)
                // cmd+q is the app's own checked Quit: Chrome ignores a tapped cmd+q ("hold to quit").
                if strokes.count == 1, s == KeyStroke(code: 12, flags: .maskCommand), let name = front?.name {
                    let r = await launcher.quit(name: name, timeout: quitTimeout)
                    guard r.ok else { throw Refusal(message: r.message) }
                    return r.message
                }
                gate?.agentWillPostInput()
                guard input.key(code: s.code, flags: s.flags) else { throw Refusal(message: "could not post \(keys)") }
                posted.append(KeyCombo.canonical(s))
            }
            return "pressed \(posted.joined(separator: ", "))"

        case .scroll(let dir, let amount, let ref):
            var point: CGPoint?
            var what = "the window"
            if let ref {
                let (_, frame, w) = try locate(ref, given)
                what = w
                if frame.width > 0 { point = CGPoint(x: frame.midX, y: frame.midY); _ = await highlight(frame) }
            } else if let b = fresh(given)?.targets.map(\.frame).filter({ $0.width > 0 })
                        .reduce(nil as CGRect?, { $0?.union($1) ?? $1 }) {
                point = CGPoint(x: b.midX, y: b.midY)
            }
            let pid = try await ensureFront(given)
            try gateCheck(action, fresh(given))
            if let point, let pid, let top = ax.hitTest(point, ancestors: 0, intended: nil).first, top.pid != pid {
                throw Refusal(message: "\(ActionResult.blockedPrefix) the point to scroll is over another app")
            }
            let lines = Int32(max(1, amount) * linesPerScrollUnit)
            let (v, h): (Int32, Int32)
            switch dir {
            case .down: (v, h) = (-lines, 0)
            case .up: (v, h) = (lines, 0)
            case .left: (v, h) = (0, lines)
            case .right: (v, h) = (0, -lines)
            }
            gate?.agentWillPostInput()
            guard input.scroll(vertical: v, horizontal: h, at: point) else { throw Refusal(message: "could not post the scroll") }
            return "scrolled \(what) \(dir.rawValue) by \(lines) lines"

        case .circle(let ref):
            let (_, frame, what) = try locate(ref, given)
            try gateCheck(action, fresh(given))
            guard frame.width > 0 || frame.height > 0 else { throw Refusal(message: "\(what) has no frame to point at") }
            willAct?(frame)
            return "pointed at \(what)"

        default:
            throw Refusal(message: "the UI executor does not handle \(action.name)")
        }
    }

    // MARK: safety

    /// The freshest snapshot; when none is known, a bare one naming the frontmost app.
    private func fresh(_ given: ScreenSnapshot?) -> ScreenSnapshot? {
        if let s = screenProvider?() ?? given { return s }
        guard let pid = launcher.frontmostPID, let info = launcher.appInfo(pid: pid) else { return nil }
        return ScreenSnapshot(appName: info.name, bundleID: info.bundleID, pid: pid, windowTitle: "", targets: [])
    }

    /// Text fields other than `ref` in the snapshot, with their current values (secure ones are never read).
    private func bystanders(_ ref: Int, _ given: ScreenSnapshot?) -> [(label: String, el: AXUIElement, value: String)] {
        let kinds = ["textfield", "textarea", "combobox", "searchfield", "textview"]
        let targets = (screenProvider?() ?? given)?.targets ?? []
        return targets.prefix(40).compactMap { t in
            guard t.ref != ref, !t.isSecure, kinds.contains(where: t.role.lowercased().contains),
                  let el = resolver?.resolve(ref: t.ref)?.element, let v = ax.value(el) else { return nil }
            return (t.label.isEmpty ? "\(t.role) [\(t.ref)]" : "\(t.role) \"\(t.label)\" [\(t.ref)]", el, v)
        }
    }

    /// Put back any bystander whose value changed; returns the ones that had changed.
    private func repair(_ others: [(label: String, el: AXUIElement, value: String)]) async -> [String] {
        guard !others.isEmpty else { return [] }
        try? await Task.sleep(nanoseconds: 50_000_000)
        var hurt: [String] = []
        for o in others where ax.value(o.el) != o.value {
            hurt.append(o.label)
            if ax.isFocused(o.el) == false, ax.focus(o.el) { _ = await waitFor({ self.ax.isFocused(o.el) == true }) }
            _ = ax.setValue(o.el, o.value)
        }
        return hurt
    }

    /// The intended element found again by ref, checked against the snapshot target's frame, so a value is read
    /// from that field itself.
    private func intended(_ ref: Int, _ el: AXUIElement, _ given: ScreenSnapshot?, _ what: String) throws -> AXUIElement {
        let again = resolver?.resolve(ref: ref)?.element ?? el
        let want = (screenProvider?() ?? given)?.target(ref: ref)?.frame ?? given?.target(ref: ref)?.frame ?? .zero
        // Same element as at the start: identity holds. A different one must sit where the target is.
        if !CFEqual(again, el), !want.isEmpty, let got = ax.frame(again), !got.isEmpty,
           abs(got.midX - want.midX) > 12 || abs(got.midY - want.midY) > 12 {
            throw Refusal(message: "could not check \(what): ref \(ref) is now at a different place on screen")
        }
        return again
    }

    /// Make sure the snapshot names the target, so label-based rules can fire even on a stale list.
    private func withTarget(_ ref: Int, _ el: AXUIElement?, _ s: ScreenSnapshot?) -> ScreenSnapshot? {
        guard var s, let el else { return s }
        let role = ax.role(el) ?? "", label = ax.label(el) ?? ""
        if let i = s.targets.firstIndex(where: { $0.ref == ref }) {
            // Judge what the element says NOW, not what the snapshot saw (a "Next" button may have become "Submit").
            if !role.isEmpty { s.targets[i].role = role }
            if !label.isEmpty { s.targets[i].label = label }
        } else {
            s.targets.append(Target(ref: ref, role: role, label: label, frame: ax.frame(el) ?? .zero))
        }
        return s
    }

    private func gateCheck(_ action: Action, _ screen: ScreenSnapshot?) throws {
        let b = ActionResult.blockedPrefix
        guard let gate else { throw Refusal(message: "\(b) no safety gate is attached") }
        if gate.isStopped { throw Refusal(message: "\(b) the user stopped the assistant") }
        if gate.isPaused { throw Refusal(message: "\(b) the user is using the mouse or keyboard") }
        // Own last line of defence: never type into or set a secure field, whatever the gate says.
        if let t = secureTarget(for: action, screen: screen) {
            throw Refusal(message: "\(b) \"\(t.label.isEmpty ? t.role : t.label)\" is a secure text field")
        }
        switch gate.check(action, screen: screen) {
        case .allow: return
        case .block(let reason): throw Refusal(message: "\(b) \(reason)")
        case .confirm(let prompt):
            if ActionApproval.isApproved(action) { return }
            throw Refusal(message: "needs confirmation: \(prompt)", confirm: true)
        }
    }

    /// The secure text field an action would type into or set, if any (by ref, else the focused field).
    private func secureTarget(for action: Action, screen: ScreenSnapshot?) -> Target? {
        guard let screen else { return nil }
        switch action {
        case .setValue(let ref, _):
            if let t = screen.target(ref: ref), t.isSecure || t.role.contains("SecureTextField") { return t }
        case .typeText:
            if let t = screen.targets.first(where: { $0.isFocused && ($0.isSecure || $0.role.contains("SecureTextField")) }) { return t }
        default: break
        }
        return nil
    }

    /// Click the centre of `frame` after re-gating what is really under the point.
    static let textRoles = ["TextArea", "TextField", "SearchField", "ComboBox", "TextView"]

    /// Typing goes to the focused element. When nothing text-like has focus (a fresh Notes note before a click,
    /// a list or sidebar in front), focus the one text area on screen (else the one text field) first.
    /// Returns what was focused, nil when focus was already on text or there was no single candidate.
    private func focusTextIfNeeded(_ pid: pid_t?, _ given: ScreenSnapshot?) async -> String? {
        guard let pid else { return nil }
        if let r = ax.focusedRole(pid: pid), Self.textRoles.contains(where: r.contains) || r == "WebArea" { return nil }
        guard let s = fresh(given) else { return nil }
        let usable = s.targets.filter { !$0.isSecure && !$0.role.contains("Secure") }
        let areas = usable.filter { $0.role.contains("TextArea") || $0.role.contains("TextView") }
        let fields = usable.filter { $0.role.contains("TextField") || $0.role.contains("SearchField") }
        guard let t = areas.count == 1 ? areas[0] : (areas.isEmpty && fields.count == 1 ? fields[0] : nil),
              let el = resolver?.resolve(ref: t.ref)?.element else { return nil }
        guard ax.focus(el) else { return nil }
        _ = await waitFor({ self.ax.isFocused(el) != false })
        return t.label.isEmpty ? "the \(t.role) [\(t.ref)]" : "\(t.role) \"\(t.label)\""
    }

    /// How often the typed text shows: in the focused element's value (a text field, Terminal's buffer) and, when `ocr`
    /// (nil: only when that value is empty or unreadable), in the front window's recognised text. Compared before and
    /// after typing, so the same text already on screen does not count. Letters and digits only, folded for text
    /// recognition's usual mix-ups; the last 40 of them, the part next to the cursor.
    private func typedCount(_ text: String, pid: pid_t?, ocr: Bool?) async -> (ax: Int?, ocr: Int?) {
        func fold(_ s: Substring) -> String {
            String(String.UnicodeScalarView(s.lowercased().unicodeScalars.filter(CharacterSet.alphanumerics.contains)))
                .replacingOccurrences(of: "0", with: "o").replacingOccurrences(of: "1", with: "l").replacingOccurrences(of: "i", with: "l")
        }
        let needle = String(fold(Substring(text)).suffix(40))
        func count(_ hay: String) -> Int {
            let h = fold(hay.suffix(200_000))
            guard !needle.isEmpty else { return 0 }
            var n = 0, from = h.startIndex
            while let r = h.range(of: needle, range: from..<h.endIndex) { n += 1; from = r.upperBound }
            return n
        }
        guard let pid else { return (nil, nil) }
        let value = ax.focusedValue(pid: pid)
        let useOCR = ocr ?? (value?.isEmpty ?? true)
        let read = useOCR ? await readWindowText?(pid) : nil
        return (value.map { count($0) }, read.map { count($0) })
    }

    /// Bring an element that is scrolled out of its view (or off every screen) into view, and return its frame now.
    private func intoView(_ el: AXUIElement?, _ frame: CGRect) async -> CGRect {
        guard let el else { return frame }
        let c = CGPoint(x: frame.midX, y: frame.midY)
        var ids = [CGDirectDisplayID](repeating: 0, count: 16), n: UInt32 = 0
        CGGetActiveDisplayList(16, &ids, &n)
        let onScreen = frame.width > 0 && ids.prefix(Int(n)).contains { CGDisplayBounds($0).contains(c) }
        if onScreen, ax.hitTest(c, ancestors: 6, intended: el).contains(where: \.isIntended) { return frame }
        guard ax.scrollToVisible(el) else { return frame }
        try? await Task.sleep(nanoseconds: 200_000_000)
        return ax.frame(el) ?? frame
    }

    private func gatedClick(_ action: Action, ref: Int, el: AXUIElement?, frame: CGRect, what: String,
                            given: ScreenSnapshot?, double: Bool = false) async throws -> CGPoint {
        let frame = await intoView(el, frame)
        guard frame.width > 0, frame.height > 0 else {
            throw Refusal(message: "could not press \(what): accessibility press failed and it has no frame to click")
        }
        let p = CGPoint(x: frame.midX, y: frame.midY)
        let pid = try await ensureFront(given)
        try gateCheck(action, withTarget(ref, el, fresh(given)))
        try gateHit(action, ref: ref, el: el, frame: frame, at: p, given: given, expectedPID: pid, exact: double)
        gate?.agentWillPostInput()
        guard double ? input.doubleClick(at: p) : input.click(at: p) else {
            throw Refusal(message: "could not post a click on \(what)")
        }
        return p
    }

    /// Before a synthetic click: read what is really under the point and gate the right element, so a layout
    /// shift cannot turn a harmless click into a Send or Delete click.
    /// - Hit is the intended element, or lies inside its frame in the same window: judge the intended target
    ///   (plus any labelled toggle/button nested in it, judged on its own).
    /// - Otherwise: judge the hit element, or its nearest labelled ancestor; nothing readable means no click.
    /// Unlabelled wrappers (Group, Cell) are never judged on their own.
    private func gateHit(_ action: Action, ref: Int, el: AXUIElement?, frame: CGRect, at p: CGPoint,
                         given: ScreenSnapshot?, expectedPID: pid_t?, exact: Bool = false) throws {
        let b = ActionResult.blockedPrefix
        let hits = ax.hitTest(p, ancestors: 6, intended: el)
        guard let top = hits.first else {
            if el != nil { throw Refusal(message: "\(b) cannot read what is under the click point") }
            // Vision / text-recognition target: nothing to read by design, but the click must still land in the app
            // that was in front when the action was gated.
            if let pid = expectedPID, launcher.frontmostPID != pid {
                throw Refusal(message: "\(b) the expected app is no longer frontmost and nothing readable is under the click point")
            }
            return
        }
        if let pid = expectedPID, top.pid != pid { throw Refusal(message: "\(b) the click point is over another app") }
        guard let base = withTarget(ref, el, fresh(given)) else { throw Refusal(message: "\(b) no screen to check the click against") }
        func judge(_ h: HitInfo) throws {
            var s = base
            s.targets = s.targets.filter { $0.ref != ref }
                + [Target(ref: ref, role: h.role, label: h.label, frame: h.frame ?? CGRect(x: p.x, y: p.y, width: 1, height: 1))]
            try gateCheck(action, s)
        }
        let intendedAt = hits.firstIndex { $0.isIntended }
        // A double-click opens whatever is there: only when the point is still on the very element meant.
        if exact, el != nil, intendedAt == nil {
            throw Refusal(message: "\(b) the item is no longer under the point; not double-clicking")
        }
        let insideFrame = top.frame.map { frame.insetBy(dx: -2, dy: -2).contains($0) } ?? false
        if intendedAt != nil || (insideFrame && top.sameWindow != false) {
            try gateCheck(action, base)      // the intended target, as the snapshot (or live AX) names it
            let intendedLabel = base.target(ref: ref)?.label ?? ""
            for h in hits[..<(intendedAt ?? 1)] where h.hasReadableLabel && h.label != intendedLabel
                && Self.isControlRole(h.role) {
                try judge(h)
            }
            return
        }
        guard let labelled = hits.first(where: \.hasReadableLabel) else {
            throw Refusal(message: "\(b) nothing readable under the click point, and it is outside the intended control")
        }
        try judge(labelled)
    }

    static func isControlRole(_ role: String) -> Bool {
        let r = role.lowercased()
        return ["button", "checkbox", "switch", "toggle", "link", "menuitem", "slider", "popup", "disclosure", "stepper",
                "incrementor", "radio", "textfield", "searchfield"].contains(where: r.contains)
    }

    // MARK: Finder items

    private func isFinderSidebar(_ el: AXUIElement, _ given: ScreenSnapshot?) -> Bool {
        let s = fresh(given)
        guard s?.bundleID == "com.apple.finder" || s?.appName == "Finder" else { return false }
        return ax.ancestorLabels(el, depth: 6).contains { $0.lowercased().contains("sidebar") }
    }

    /// A file or folder icon / row in Finder (not a toolbar button or a menu).
    /// A file or folder in Finder's file area, in any view: icon view reports Image or Item, list view a
    /// TextField in a Cell/Row, column view a TextField in a List/Browser. Toolbar and menu controls and the
    /// sidebar are not items.
    private func isFinderItem(_ ref: Int, _ el: AXUIElement?, _ given: ScreenSnapshot?) -> Bool {
        let s = fresh(given)
        guard s?.bundleID == "com.apple.finder" || s?.appName == "Finder" else { return false }
        let role = (s?.target(ref: ref)?.role ?? el.flatMap { ax.role($0) } ?? "").lowercased()
        let controls = ["button", "menu", "toolbar", "checkbox", "popup", "radio", "slider", "tab", "splitter",
                        "scrollbar", "window", "sheet", "link", "searchfield", "segment", "disclosure"]
        if controls.contains(where: role.contains) { return false }
        let ancestors = el.map { ax.ancestorRoles($0, depth: 6) } ?? []
        let labels = el.map { ax.ancestorLabels($0, depth: 6).map { $0.lowercased() } } ?? []
        if labels.contains(where: { $0.contains("sidebar") }) || ancestors.contains("Toolbar") { return false }
        let fileArea = ["Browser", "Outline", "Table", "List", "ScrollArea", "Group"]
        if ancestors.contains(where: fileArea.contains) { return true }
        return ["item", "image", "icon", "row", "cell", "statictext", "textfield", "group"].contains(where: role.contains)
    }

    /// Open when the clause of the command naming this item says open / launch / go into (not select, click,
    /// highlight, choose); with no command known, a press on an already selected item opens it (the model's
    /// way of double-clicking).
    private func wantsOpen(_ el: AXUIElement?, label: String) -> Bool {
        if let says = ActionContext.wantsOpen(label) { return says }
        guard let el else { return false }
        return ax.isSelected(el) == true
    }

    /// Open a Finder item and check that it opened (window title changed, or another app came forward).
    /// Measured live (icon, list, column view): AXOpen opens in icon and column view although it returns an
    /// error, and does nothing on a list-view name field; AXSelected is read-only on items so select + cmd+O
    /// fails; a double-click at the centre opens in all three views. So: AXOpen, verify, else a gated
    /// double-click on the exact element, verify, else report failure. The gate also judges key_combo cmd+o,
    /// so the guard decides where opening is allowed (e.g. only inside the fixture path).
    private func openItem(_ action: Action, ref: Int, el: AXUIElement?, frame: CGRect, what: String,
                          given: ScreenSnapshot?) async throws -> String {
        let cmdO = Action.keyCombo(keys: "cmd+o")
        try gateCheck(cmdO, fresh(given))
        let pid = fresh(given)?.pid ?? launcher.frontmostPID
        let before = pid.flatMap { ax.windowTitle(pid: $0) }
        func now() -> String { pid.flatMap { ax.windowTitle(pid: $0) } ?? "?" }
        func opened() -> Bool {
            if let pid, let f = launcher.frontmostPID, f != pid { return true }
            guard let before, let pid, let t = ax.windowTitle(pid: pid) else { return false }
            return t != before
        }
        if let el, ax.open(el) {
            if await waitFor(opened) { return "opened \(what) (accessibility open); the window now shows \"\(now())\"" }
            if before == nil { return "sent open to \(what) (accessibility open); could not read the window to confirm" }
        }
        try frontStill(pid)
        try gateCheck(action, withTarget(ref, el, fresh(given)))
        try gateCheck(cmdO, fresh(given))
        _ = try await gatedClick(action, ref: ref, el: el, frame: frame, what: what, given: given, double: true)
        if await waitFor(opened) { return "opened \(what) (double-click); the window now shows \"\(now())\"" }
        if before == nil { return "double-clicked \(what); could not read the window to confirm it opened" }
        throw Refusal(message: "tried to open \(what) but it did not open: the window still shows \"\(before ?? "?")\"")
    }

    /// System Settings sidebar: press the row's labelled inner button, else the element itself, else scroll it
    /// into view and click its centre, else select the row; after each, check the pane really shows it (the
    /// window title or the content pane's heading names it). Live: selecting a row can leave the pane as it
    /// was, and the General pane's window title is empty, so the heading is read too.
    private func pressSidebar(_ action: Action, ref: Int, el: AXUIElement, frame: CGRect, what: String,
                              given: ScreenSnapshot?) async throws -> String {
        let pid = fresh(given)?.pid ?? launcher.frontmostPID
        let name = fresh(given)?.target(ref: ref)?.label ?? ax.label(el) ?? ""
        func title() -> String? { pid.flatMap { ax.windowTitle(pid: $0) } }
        func heading() -> String? { pid.flatMap { ax.paneHeading(pid: $0) } }
        func same(_ a: String?) -> Bool { a.map { !name.isEmpty && $0.caseInsensitiveCompare(name) == .orderedSame } ?? false }
        // The heading is trusted only on untitled panes (General): titled panes can hold other section labels.
        func shows() -> Bool { let t = title(); return same(t) || ((t ?? "").isEmpty && same(heading())) }
        func shown() -> String {
            let t = title() ?? "?", h = heading()
            return t.isEmpty ? (h.map { "the \"\($0)\" pane" } ?? "an untitled pane") : "\"\(t)\""
        }
        if shows() && ax.isSelected(el) != false { return "\(what) is already shown in System Settings" }
        if ax.pressInner(el, label: name), await waitFor(shows) {
            return "pressed \(what) in the sidebar (its button, accessibility press); the pane now shows it"
        }
        try gateCheck(action, withTarget(ref, el, fresh(given)))
        if ax.press(el), await waitFor(shows) {
            return "pressed \(what) in the sidebar (accessibility press); the pane now shows it"
        }
        _ = ax.scrollToVisible(el)
        let now = ax.frame(el) ?? frame
        if now.width > 0, now.height > 0 {
            try gateCheck(action, withTarget(ref, el, fresh(given)))
            let p = try await gatedClick(action, ref: ref, el: el, frame: now, what: what, given: given)
            if await waitFor(shows) { return "clicked \(what) in the sidebar at (\(Int(p.x)), \(Int(p.y))); the pane now shows it" }
        }
        try gateCheck(action, withTarget(ref, el, fresh(given)))
        if ax.select(el), await waitFor(shows) {
            return "selected \(what) in the sidebar (accessibility selection); the pane now shows it"
        }
        throw Refusal(message: "pressed \(what) but the pane did not change to it: System Settings shows \(shown())")
    }

    /// A row (or its button) in System Settings' sidebar outline.
    private func isSettingsSidebar(_ el: AXUIElement, _ ref: Int, _ given: ScreenSnapshot?) -> Bool {
        guard fresh(given)?.bundleID == "com.apple.systempreferences" || fresh(given)?.appName == "System Settings"
        else { return false }
        let role = fresh(given)?.target(ref: ref)?.role ?? ax.role(el) ?? ""
        return role.hasSuffix("Row") || ax.role(el) == "Row" || ax.ancestorRoles(el, depth: 5).contains("Outline")
    }

    /// Poll until `cond` holds or `verifyTimeout` passes.
    private func waitFor(_ cond: () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(verifyTimeout)
        while true {
            if cond() { return true }
            if Date() >= end { return false }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    // MARK: helpers

    /// Element, frame and a description for a ref. The resolver wins; the snapshot frame fills gaps.
    private func locate(_ ref: Int, _ given: ScreenSnapshot?) throws -> (AXUIElement?, CGRect, String) {
        let t = (screenProvider?() ?? given)?.target(ref: ref) ?? given?.target(ref: ref)
        let r = resolver?.resolve(ref: ref)
        guard r != nil || t != nil else { throw Refusal(message: "ref \(ref) is not on screen") }
        var frame = r?.frame ?? .zero
        if frame.isEmpty, let el = r?.element, let f = ax.frame(el) { frame = f }
        if frame.isEmpty, let f = t?.frame { frame = f }
        let what: String
        if let t { what = t.label.isEmpty ? "\(t.role) [\(ref)]" : "\(t.role) \"\(t.label)\" [\(ref)]" }
        else if let el = r?.element { what = "\(ax.role(el) ?? "element") \"\(ax.label(el) ?? "")\" [\(ref)]" }
        else { what = "ref \(ref)" }
        return (r?.element, frame, what)
    }

    /// Returns true if it waited (so the caller re-checks the gate).
    private func highlight(_ frame: CGRect) async -> Bool {
        guard let willAct, !frame.isEmpty else { return false }
        willAct(frame)
        guard highlightLead > 0 else { return false }
        try? await Task.sleep(nanoseconds: UInt64(highlightLead * 1_000_000_000))
        return true
    }

    /// Synthetic input goes to the frontmost app: make sure that is the app the snapshot describes.
    /// Returns the pid input will go to (nil when unknown).
    private func ensureFront(_ given: ScreenSnapshot?) async throws -> pid_t? {
        guard let pid = fresh(given)?.pid, pid > 0 else { return launcher.frontmostPID }
        if launcher.frontmostPID == pid { return pid }
        guard await launcher.activate(pid: pid, timeout: 1.5) else {
            throw Refusal(message: "\(ActionResult.blockedPrefix) \(fresh(given)?.appName ?? "the app") is not frontmost")
        }
        return pid
    }

    private func frontStill(_ pid: pid_t?) throws {
        guard let pid else { return }
        if let now = launcher.frontmostPID, now != pid {
            throw Refusal(message: "\(ActionResult.blockedPrefix) another app came to the front")
        }
    }

    private func typeChunks(_ text: String, action: Action, given: ScreenSnapshot?, pid: pid_t?) throws {
        var rest = Substring(text)
        repeat {
            let piece = String(rest.prefix(max(1, typeChunk)))
            rest = rest.dropFirst(piece.count)
            try gateCheck(action, fresh(given))
            try frontStill(pid)
            gate?.agentWillPostInput()
            guard input.type(piece) else { throw Refusal(message: "could not post the keystrokes") }
        } while !rest.isEmpty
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
