import XCTest
import ApplicationServices
import CoreGraphics
import VectorCore
@testable import VectorActions

/// UIActionExecutor, CompositeExecutor, KeyCombo: all offline with mocks.
final class UIActionExecutorTests: XCTestCase {
    var input: MockInput!
    var ax: MockAX!
    var launcher: MockLauncher!
    var gate: MockGate!
    var exec: UIActionExecutor!
    var frames: [CGRect] = []
    let screen = Fixtures.screen()

    override func setUp() {
        input = MockInput(); ax = MockAX(); launcher = MockLauncher(); gate = MockGate()
        exec = UIActionExecutor(resolver: ClosureRefResolver { ref in
            ref == 1 || ref == 2 || ref == 4 ? (Fixtures.element, .zero) : nil   // 3: no live element (vision-style)
        }, gate: gate, input: input, ax: ax, launcher: launcher)
        frames = []
        exec.willAct = { [unowned self] f in self.frames.append(f) }
    }

    func testPressUsesAccessibilityAndHighlights() async {
        let r = await exec.execute(.press(ref: 1), screen: screen)
        XCTAssertTrue(r.ok, r.message)
        XCTAssertTrue(r.message.contains("accessibility press"))
        XCTAssertEqual(ax.calls, ["press"])
        XCTAssertEqual(input.events, [])
        XCTAssertEqual(frames, [CGRect(x: 100, y: 100, width: 40, height: 20)])
        XCTAssertGreaterThanOrEqual(gate.checks, 1)
    }

    func testPressFallsBackToClickAtCentre() async {
        ax.pressOK = false
        let r = await exec.execute(.press(ref: 1), screen: screen)
        XCTAssertTrue(r.ok, r.message)
        XCTAssertEqual(input.events, [.click(CGPoint(x: 120, y: 110))])
        // The point is read before the click (the gate judges what is under it); the scroll-into-view check may read
        // it once more first when the point is on a display.
        XCTAssertEqual(ax.hitPoints.last, CGPoint(x: 120, y: 110))
        XCTAssertTrue(ax.hitPoints.allSatisfy { $0 == CGPoint(x: 120, y: 110) }, "\(ax.hitPoints)")
        XCTAssertEqual(gate.postInputs, 1)
    }

    func testPressWithoutElementClicksSnapshotFrame() async {
        let s = Fixtures.screen([Target(ref: 7, role: "Button", label: "OK", frame: CGRect(x: 0, y: 0, width: 10, height: 10),
                                        origin: .vision)])
        ax.hits = []          // vision target: nothing readable under the point, allowed
        let r = await exec.execute(.press(ref: 7), screen: s)
        XCTAssertTrue(r.ok, r.message)
        XCTAssertEqual(input.events, [.click(CGPoint(x: 5, y: 5))])
    }

    func testPressUnknownRefFails() async {
        let r = await exec.execute(.press(ref: 99), screen: screen)
        XCTAssertFalse(r.ok)
        XCTAssertTrue(r.message.contains("not on screen"))
        XCTAssertEqual(input.events, [])
    }

    // Layout shift: the snapshot says "Save" but the element under the point now reads "Send".
    func testClickFallbackGatesElementUnderPoint() async {
        ax.pressOK = false
        ax.hits = [HitInfo(role: "Button", label: "Send", pid: 100)]
        gate.verdict = { _, s in
            s?.targets.contains { $0.label == "Send" } == true ? .block(reason: "Send is never pressed unattended") : .allow
        }
        let r = await exec.execute(.press(ref: 1), screen: screen)
        XCTAssertFalse(r.ok)
        XCTAssertTrue(r.isBlocked, r.message)
        XCTAssertEqual(input.events, [], "no click may be posted")
    }

    func testClickFallbackRefusesPointOverAnotherApp() async {
        ax.pressOK = false
        ax.hits = [HitInfo(role: "Button", label: "Save", pid: 555)]
        let r = await exec.execute(.press(ref: 1), screen: screen)
        XCTAssertTrue(r.isBlocked, r.message)
        XCTAssertEqual(input.events, [])
    }

    func testClickFallbackRefusesWhenNothingReadableButAXExpected() async {
        ax.pressOK = false
        ax.hits = []
        let r = await exec.execute(.press(ref: 1), screen: screen)
        XCTAssertTrue(r.isBlocked, r.message)
        XCTAssertEqual(input.events, [])
    }

    // A stale snapshot without the target: the gate still sees the element's live label.
    func testGateSeesLiveLabelWhenSnapshotLacksTarget() async {
        ax.elementLabel = "Delete"
        var seen: [String] = []
        gate.verdict = { _, s in seen += s?.targets.map(\.label) ?? []; return .allow }
        let s = Fixtures.screen([])
        _ = await exec.execute(.press(ref: 1), screen: s)
        XCTAssertTrue(seen.contains("Delete"))
    }

    func testSetValueViaAccessibility() async {
        let r = await exec.execute(.setValue(ref: 2, value: "hello"), screen: screen)
        XCTAssertTrue(r.ok, r.message)
        XCTAssertEqual(ax.calls, ["set:hello", "value"])
        XCTAssertEqual(input.events, [])
    }

    func testSetValueFallsBackToFocusAndTyping() async {
        ax.setOK = false
        let r = await exec.execute(.setValue(ref: 2, value: "hi"), screen: screen)
        XCTAssertTrue(r.ok, r.message)
        XCTAssertEqual(ax.calls, ["set:hi", "focus", "value"])
        XCTAssertEqual(input.events, [.key(0, CGEventFlags.maskCommand.rawValue), .type("hi")])
    }

    func testSetValueClicksWhenFocusDoesNotMoveAndChecksTheValue() async {
        // Safari form: AXFocused "succeeds" but focus stays in the first field.
        ax.setOK = false; ax.focusTakes = false; ax.focused = false; ax.elementLabel = "Email"; ax.elementRole = "TextField"
        exec.verifyTimeout = 0.1
        input.onClick = { [unowned self] in ax.focused = true }
        input.onType = { [unowned self] t in if ax.focused == true { ax.storedValue = (ax.storedValue ?? "") + t } }
        ax.storedValue = ""
        let r = await exec.execute(.setValue(ref: 2, value: "ada@example.invalid"), screen: screen)
        XCTAssertTrue(r.ok, r.message)
        XCTAssertTrue(r.message.contains("it now shows it"), r.message)
        XCTAssertEqual(input.events.first, .click(CGPoint(x: 110, y: 61)))
    }

    func testSetValueRefusesToTypeWhenFocusCannotBeMoved() async {
        ax.setOK = false; ax.focusTakes = false; ax.focused = false; ax.elementLabel = "Email"; ax.elementRole = "TextField"
        exec.verifyTimeout = 0.1
        let r = await exec.execute(.setValue(ref: 2, value: "x"), screen: screen)
        XCTAssertFalse(r.ok, r.message)
        XCTAssertTrue(r.message.contains("focus did not move"), r.message)
        XCTAssertFalse(input.events.contains { if case .type = $0 { return true }; return false }, "nothing typed")
    }

    func testSetValueReportsWhenTheTextLandedElsewhere() async {
        ax.setOK = false; ax.storedValue = "old"; ax.elementLabel = "Email"; ax.elementRole = "TextField"
        exec.verifyTimeout = 0.1
        let r = await exec.execute(.setValue(ref: 2, value: "new"), screen: screen)
        XCTAssertFalse(r.ok, r.message)
        XCTAssertTrue(r.message.contains("but it shows \"old\""), r.message)
    }

    func testSetValueFallbackClicksWhenFocusFails() async {
        ax.setOK = false; ax.focusOK = false; ax.elementLabel = "Name"; ax.elementRole = "TextField"
        let r = await exec.execute(.setValue(ref: 2, value: "x"), screen: screen)
        XCTAssertTrue(r.ok, r.message)
        XCTAssertEqual(input.events.first, .click(CGPoint(x: 110, y: 61)))
    }

    func testSecureFieldNeverSetOrTyped() async {
        // Even a gate that allows everything cannot get text into a secure field.
        let r = await exec.execute(.setValue(ref: 3, value: "hunter2"), screen: screen)
        XCTAssertTrue(r.isBlocked, r.message)
        XCTAssertEqual(ax.calls, [])
        var s = screen
        s.targets[2].isFocused = true
        let t = await exec.execute(.typeText(text: "hunter2"), screen: s)
        XCTAssertTrue(t.isBlocked, t.message)
        XCTAssertEqual(input.events, [])
    }

    func testTypeTextIsGatedBeforeFocusAndBeforeTheKeys() async {
        // type_text goes out in one post (one character per key event, or a paste over pasteOver characters), so it is
        // judged once before the app is raised or a field focused, and once more right before the keys.
        let r = await exec.execute(.typeText(text: "abcdefghij"), screen: screen)
        XCTAssertTrue(r.ok, r.message)
        XCTAssertEqual(input.events, [.type("abcdefghij")])
        XCTAssertEqual(gate.checks, 2)
        XCTAssertEqual(gate.postInputs, 1)
    }

    func testTypeStopsWhenAnotherAppComesForward() async {
        var n = 0
        gate.verdict = { [unowned self] _, _ in n += 1; if n == 2 { self.launcher.frontmostPID = 999 }; return .allow }
        let r = await exec.execute(.typeText(text: "abcdef"), screen: screen)
        XCTAssertTrue(r.isBlocked, r.message)
        XCTAssertEqual(input.events, [], "nothing typed after the frontmost app changed")
    }

    func testTypeActivatesSnapshotAppFirst() async {
        launcher.frontmostPID = 5
        let r = await exec.execute(.typeText(text: "x"), screen: screen)
        XCTAssertTrue(r.ok, r.message)
        XCTAssertEqual(launcher.activations, [100])
    }

    func testTypeRefusesWhenAppCannotBeActivated() async {
        launcher.frontmostPID = 5; launcher.activateOK = false
        let r = await exec.execute(.typeText(text: "x"), screen: screen)
        XCTAssertTrue(r.isBlocked)
        XCTAssertEqual(input.events, [])
    }

    func testGateRecheckedAfterActivationWait() async {
        launcher.frontmostPID = 5
        launcher.onActivate = { [unowned self] in self.gate.verdict = { _, _ in .block(reason: "app not allowlisted") } }
        let r = await exec.execute(.keyCombo(keys: "cmd+n"), screen: screen)
        XCTAssertTrue(r.isBlocked, r.message)
        XCTAssertEqual(input.events, [])
    }

    func testGateRecheckedAfterHighlightLead() async {
        exec.highlightLead = 0.01
        exec.willAct = { [unowned self] _ in self.gate.isStopped = true }
        let r = await exec.execute(.press(ref: 1), screen: screen)
        XCTAssertTrue(r.isBlocked, r.message)
        XCTAssertEqual(ax.calls, [])
    }

    func testFreshestScreenIsUsed() async {
        let fresh = Fixtures.screen(window: "Compose")
        exec.screenProvider = { fresh }
        var windows: [String] = []
        gate.verdict = { _, s in windows.append(s?.windowTitle ?? "-"); return .allow }
        _ = await exec.execute(.keyCombo(keys: "escape"), screen: screen)
        XCTAssertEqual(windows, ["Compose"])
    }

    func testNoScreenGivesGateTheFrontmostApp() async {
        var apps: [String] = []
        gate.verdict = { _, s in apps.append(s?.appName ?? "-"); return .allow }
        _ = await exec.execute(.keyCombo(keys: "escape"), screen: nil)
        XCTAssertEqual(apps, ["TextEdit"])
    }

    func testKeyComboPosts() async {
        let r = await exec.execute(.keyCombo(keys: "cmd+shift+n"), screen: screen)
        XCTAssertTrue(r.ok)
        XCTAssertEqual(input.events, [.key(45, CGEventFlags([.maskCommand, .maskShift]).rawValue)])
        let bad = await exec.execute(.keyCombo(keys: "cmd+banana"), screen: screen)
        XCTAssertFalse(bad.ok)
    }

    func testScrollDirections() async {
        _ = await exec.execute(.scroll(direction: .down, amount: 2, ref: 1), screen: screen)
        _ = await exec.execute(.scroll(direction: .up, amount: 1, ref: nil), screen: screen)
        _ = await exec.execute(.scroll(direction: .right, amount: 1, ref: nil), screen: screen)
        guard case .scroll(-6, 0, CGPoint(x: 120, y: 110))? = input.events.first else { return XCTFail("\(input.events)") }
        guard case .scroll(3, 0, _) = input.events[1], case .scroll(0, -3, _) = input.events[2] else { return XCTFail() }
    }

    func testOpenApp() async {
        let r = await exec.execute(.openApp(name: "TextEdit"), screen: screen)
        XCTAssertTrue(r.ok); XCTAssertEqual(launcher.opened, ["TextEdit"])
        let n = await exec.execute(.openApp(name: "Nope"), screen: screen)
        XCTAssertFalse(n.ok); XCTAssertTrue(n.message.contains("no app"))
    }

    func testGateBlockAndStopAndPause() async {
        gate.verdict = { _, _ in .block(reason: "secure field") }
        var r = await exec.execute(.typeText(text: "x"), screen: screen)
        XCTAssertTrue(r.isBlocked)
        gate.verdict = { _, _ in .allow }; gate.isStopped = true
        r = await exec.execute(.press(ref: 1), screen: screen)
        XCTAssertTrue(r.isBlocked)
        gate.isStopped = false; gate.isPaused = true
        r = await exec.execute(.keyCombo(keys: "a"), screen: screen)
        XCTAssertTrue(r.isBlocked)
        XCTAssertEqual(input.events, []); XCTAssertEqual(ax.calls, [])
    }

    func testNoGateMeansNothingPosted() async {
        exec.gate = nil
        let r = await exec.execute(.typeText(text: "x"), screen: screen)
        XCTAssertTrue(r.isBlocked)
        XCTAssertEqual(input.events, [])
    }

    func testConfirmNeedsApproval() async {
        gate.verdict = { a, _ in a == .press(ref: 4) ? .confirm(prompt: "Press Send?") : .allow }
        let r = await exec.execute(.press(ref: 4), screen: screen)
        XCTAssertFalse(r.ok); XCTAssertTrue(r.needsConfirmation); XCTAssertEqual(ax.calls, [])
        let ok = await ActionApproval.$approved.withValue(.press(ref: 4)) { await exec.execute(.press(ref: 4), screen: screen) }
        XCTAssertTrue(ok.ok, ok.message)
        // Approval for one action does not carry over to another.
        gate.verdict = { _, _ in .confirm(prompt: "?") }
        let other = await ActionApproval.$approved.withValue(.press(ref: 4)) { await exec.execute(.press(ref: 1), screen: screen) }
        XCTAssertTrue(other.needsConfirmation)
    }

    func testControlFlowActions() async {
        let d = await exec.execute(.done(summary: "Saved"), screen: nil)
        XCTAssertTrue(d.ok); XCTAssertEqual(d.spoken, "Saved")
        let s = await exec.execute(.say(text: "It is 5 pm"), screen: nil)
        XCTAssertEqual(s.spoken, "It is 5 pm")
        let n = await exec.execute(.noMatch(reason: ""), screen: nil)
        XCTAssertTrue(n.ok); XCTAssertNotNil(n.spoken)
        XCTAssertFalse(exec.canExecute(.mailSend))
        XCTAssertEqual(gate.checks, 0)
    }

    func testCircleHighlightsOnly() async {
        let r = await exec.execute(.circle(ref: 1), screen: screen)
        XCTAssertTrue(r.ok)
        XCTAssertEqual(frames.count, 1); XCTAssertEqual(input.events, []); XCTAssertEqual(ax.calls, [])
    }

    func testCompositeRoutesToFirstCapable() async {
        let app = MockExecutor(); app.handled = { if case .mailSaveDraft = $0 { return true }; return false }
        let comp = CompositeExecutor([app, exec])
        let r1 = await comp.execute(.mailSaveDraft, screen: nil)
        XCTAssertTrue(r1.ok); XCTAssertEqual(app.executed, [.mailSaveDraft])
        let r2 = await comp.execute(.say(text: "hi"), screen: nil)
        XCTAssertEqual(r2.spoken, "hi"); XCTAssertEqual(app.executed.count, 1)
        let r3 = await comp.execute(.screenshot(path: nil), screen: nil)
        XCTAssertFalse(r3.ok); XCTAssertTrue(r3.message.contains("no executor"))
        XCTAssertTrue(comp.canExecute(.press(ref: 1))); XCTAssertFalse(comp.canExecute(.mailSend))
    }
}

final class KeyComboTests: XCTestCase {
    func k(_ s: String) -> [KeyStroke]? { KeyCombo.parse(s) }
    let cmd = CGEventFlags.maskCommand, shift = CGEventFlags.maskShift, alt = CGEventFlags.maskAlternate,
        ctrl = CGEventFlags.maskControl

    func testParses() {
        XCTAssertEqual(k("cmd+shift+n"), [KeyStroke(code: 45, flags: [cmd, shift])])
        XCTAssertEqual(k("Command-S"), [KeyStroke(code: 1, flags: cmd)])
        XCTAssertEqual(k("⌘⇧4"), [KeyStroke(code: 21, flags: [cmd, shift])])
        XCTAssertEqual(k("escape"), [KeyStroke(code: 53, flags: [])])
        XCTAssertEqual(k("esc"), [KeyStroke(code: 53, flags: [])])
        XCTAssertEqual(k("enter"), [KeyStroke(code: 36, flags: [])])
        XCTAssertEqual(k("cmd s"), [KeyStroke(code: 1, flags: cmd)])
        XCTAssertEqual(k("ctrl+alt+delete"), [KeyStroke(code: 51, flags: [ctrl, alt])])
        XCTAssertEqual(k("cmd+-"), [KeyStroke(code: 27, flags: cmd)])
        XCTAssertEqual(k("cmd++"), [KeyStroke(code: 24, flags: [cmd, shift])])
        XCTAssertEqual(k("cmd+="), [KeyStroke(code: 24, flags: cmd)])
        XCTAssertEqual(k("page down"), [KeyStroke(code: 121, flags: [])])
        XCTAssertEqual(k("cmd+page down"), [KeyStroke(code: 121, flags: cmd)])
        XCTAssertEqual(k("option+left"), [KeyStroke(code: 123, flags: alt)])
        XCTAssertEqual(k("F5"), [KeyStroke(code: 96, flags: [])])
        XCTAssertEqual(k("cmd+a, delete"), [KeyStroke(code: 0, flags: cmd), KeyStroke(code: 51, flags: [])])
        XCTAssertEqual(k("cmd+?"), [KeyStroke(code: 44, flags: [cmd, shift])])
        XCTAssertEqual(k("cmd+,"), [KeyStroke(code: 43, flags: cmd)])
        XCTAssertEqual(k("cmd+comma"), [KeyStroke(code: 43, flags: cmd)])
        XCTAssertEqual(k("cmd+a then delete"), [KeyStroke(code: 0, flags: cmd), KeyStroke(code: 51, flags: [])])
    }

    func testRejects() {
        XCTAssertNil(k(""))
        XCTAssertNil(k("cmd"))
        XCTAssertNil(k("cmd+banana"))
        XCTAssertNil(k("a+b"))
    }
}

final class ExecutorEndToEndTests: XCTestCase {
    func testSecureFieldIsRefusedEvenWhenTheGateAllows() async {
        let exec = UIActionExecutor(gate: MockGate(), input: MockInput(), ax: MockAX(), launcher: MockLauncher())
        let r = await exec.execute(.setValue(ref: 3, value: "x"), screen: Fixtures.screen())
        XCTAssertTrue(r.isBlocked, r.message)
    }

    func testPressThenTypeThroughMockInput() async {
        let gate = MockGate(), input = MockInput(), ax = MockAX()
        ax.pressOK = false
        // Typed text shows in the focused field, so the executor sees it arrive.
        ax.focusedText = ""
        input.onType = { ax.focusedText = (ax.focusedText ?? "") + $0 }
        let exec = UIActionExecutor(gate: gate, input: input, ax: ax, launcher: MockLauncher())
        let pressed = await exec.execute(.press(ref: 1), screen: Fixtures.screen())
        let typed = await exec.execute(.typeText(text: "hi"), screen: Fixtures.screen())
        XCTAssertTrue(pressed.ok, pressed.message)
        XCTAssertTrue(typed.ok, typed.message)
        XCTAssertEqual(input.events, [.click(CGPoint(x: 120, y: 110)), .type("hi")])
        XCTAssertGreaterThanOrEqual(gate.postInputs, 2)
    }

    func testFindAppOffline() {
        XCTAssertEqual(WorkspaceLauncher.findApp(named: "TextEdit")?.lastPathComponent, "TextEdit.app")
        XCTAssertEqual(WorkspaceLauncher.findApp(named: "settings")?.lastPathComponent, "System Settings.app")
        XCTAssertEqual(WorkspaceLauncher.findApp(named: "textedit.app")?.lastPathComponent, "TextEdit.app")
        XCTAssertNil(WorkspaceLauncher.findApp(named: "No Such App Zzz"))
    }
}
