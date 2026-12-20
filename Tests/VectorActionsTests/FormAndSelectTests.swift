import XCTest
import ApplicationServices
import CoreGraphics
import VectorCore
@testable import VectorActions

/// Safari-like form: AXValue writes go into whichever field has focus; typing goes there too.
final class FormAX: AXDriver {
    let name = AXUIElementCreateApplication(9001), email = AXUIElementCreateApplication(9002)
    var values: [pid_t: String] = [9001: "", 9002: ""]
    var focusedPid: pid_t?
    var focusTakes = true
    var writesFollowFocus = true
    var frames: [pid_t: CGRect] = [9001: CGRect(x: 100, y: 100, width: 200, height: 22),
                                   9002: CGRect(x: 100, y: 140, width: 200, height: 22)]
    var log: [String] = []
    func pid(_ e: AXUIElement) -> pid_t { var p: pid_t = 0; AXUIElementGetPid(e, &p); return p }
    func setValue(_ element: AXUIElement, _ value: String) -> Bool {
        let into = writesFollowFocus ? focusedPid : pid(element)
        log.append("set \(pid(element)) -> \(into.map(String.init) ?? "none")")
        if let into { values[into] = value }
        return true
    }
    func value(_ element: AXUIElement) -> String? { values[pid(element)] }
    func focus(_ element: AXUIElement) -> Bool { if focusTakes { focusedPid = pid(element) }; return true }
    func isFocused(_ element: AXUIElement) -> Bool? { focusedPid == pid(element) }
    func frame(_ element: AXUIElement) -> CGRect? { frames[pid(element)] }
    func role(_ element: AXUIElement) -> String? { "TextField" }
    func label(_ element: AXUIElement) -> String? { pid(element) == 9001 ? "Name" : "Email" }
    func press(_ element: AXUIElement) -> Bool { false }
    func select(_ element: AXUIElement) -> Bool { false }
    func isSelected(_ element: AXUIElement) -> Bool? { nil }
    func open(_ element: AXUIElement) -> Bool { false }
    func hitTest(_ point: CGPoint, ancestors: Int, intended: AXUIElement?) -> [HitInfo] {
        [HitInfo(role: "TextField", label: "", pid: 100, isIntended: true)]
    }
    func windowTitle(pid: pid_t) -> String? { "Vector Test Form" }
    func ancestorRoles(_ element: AXUIElement, depth: Int) -> [String] { [] }
    func ancestorLabels(_ element: AXUIElement, depth: Int) -> [String] { [] }
    func pressInner(_ element: AXUIElement, label: String) -> Bool { false }
    func scrollToVisible(_ element: AXUIElement) -> Bool { false }
    func paneHeading(pid: pid_t) -> String? { nil }
}

final class FormAndSelectTests: XCTestCase {
    var ax: FormAX!
    var input: MockInput!
    var exec: UIActionExecutor!
    var screen: ScreenSnapshot!

    override func setUp() {
        ax = FormAX(); input = MockInput()
        let ax = self.ax!
        exec = UIActionExecutor(resolver: ClosureRefResolver { ref in
            ref == 23 ? (ax.name, ax.frames[9001]!) : ref == 24 ? (ax.email, ax.frames[9002]!) : nil
        }, gate: MockGate(), input: input, ax: ax, launcher: MockLauncher())
        exec.verifyTimeout = 0.1
        // Typing replaces the focused field's text (cmd+A went first).
        input.onType = { t in if let f = ax.focusedPid { ax.values[f] = t } }
        screen = ScreenSnapshot(appName: "Safari", bundleID: "com.apple.Safari", pid: 100, windowTitle: "Vector Test Form", targets: [
            Target(ref: 23, role: "TextField", label: "Name", frame: ax.frames[9001]!),
            Target(ref: 24, role: "TextField", label: "Email", frame: ax.frames[9002]!)])
    }

    // The live failure: the second set_value wrote the email into the still-focused name field.
    func testSecondSetValueDoesNotLandInThePreviouslyFocusedField() async {
        let a = await exec.execute(.setValue(ref: 23, value: "Ada Lovelace"), screen: screen)
        XCTAssertTrue(a.ok, a.message)
        XCTAssertEqual(ax.focusedPid, 9001)
        let b = await exec.execute(.setValue(ref: 24, value: "ada@example.invalid"), screen: screen)
        XCTAssertTrue(b.ok, b.message)
        XCTAssertEqual(ax.values[9001], "Ada Lovelace")
        XCTAssertEqual(ax.values[9002], "ada@example.invalid")
    }

    // Focus cannot be moved by accessibility: the write lands in the name field. It is put back, and the
    // email goes in by click and typing.
    func testWriteIntoTheWrongFieldIsPutBackAndRetriedByClick() async {
        ax.focusedPid = 9001; ax.values[9001] = "Ada Lovelace"; ax.focusTakes = false
        input.onClick = { [unowned self] in self.ax.focusedPid = 9002 }
        let r = await exec.execute(.setValue(ref: 24, value: "ada@example.invalid"), screen: screen)
        XCTAssertTrue(r.ok, r.message)
        XCTAssertEqual(ax.values[9001], "Ada Lovelace", "the name field is put back")
        XCTAssertEqual(ax.values[9002], "ada@example.invalid")
        XCTAssertEqual(input.events.first, .click(CGPoint(x: 200, y: 151)))
    }

    // Typing that went into another field is reported, never "it now shows it".
    func testTypingThatLandsElsewhereIsAFailure() async {
        ax.focusedPid = 9001; ax.values[9001] = "Ada Lovelace"; ax.focusTakes = false
        input.onClick = {}                                       // the click does not move focus either
        let probe = ax!
        // isFocused lies "unknown" for the email field, so the executor goes on to type.
        final class Lying: AXDriver {
            let base: FormAX
            init(_ b: FormAX) { base = b }
            func setValue(_ e: AXUIElement, _ v: String) -> Bool { base.setValue(e, v) }
            func value(_ e: AXUIElement) -> String? { base.value(e) }
            func focus(_ e: AXUIElement) -> Bool { base.focus(e) }
            func isFocused(_ e: AXUIElement) -> Bool? { base.pid(e) == 9002 ? nil : base.isFocused(e) }
            func frame(_ e: AXUIElement) -> CGRect? { base.frame(e) }
            func role(_ e: AXUIElement) -> String? { base.role(e) }
            func label(_ e: AXUIElement) -> String? { base.label(e) }
            func press(_ e: AXUIElement) -> Bool { false }
            func select(_ e: AXUIElement) -> Bool { false }
            func isSelected(_ e: AXUIElement) -> Bool? { nil }
            func open(_ e: AXUIElement) -> Bool { false }
            func hitTest(_ p: CGPoint, ancestors: Int, intended: AXUIElement?) -> [HitInfo] { base.hitTest(p, ancestors: ancestors, intended: intended) }
            func windowTitle(pid: pid_t) -> String? { nil }
            func ancestorRoles(_ e: AXUIElement, depth: Int) -> [String] { [] }
            func ancestorLabels(_ e: AXUIElement, depth: Int) -> [String] { [] }
            func pressInner(_ e: AXUIElement, label: String) -> Bool { false }
            func scrollToVisible(_ e: AXUIElement) -> Bool { false }
            func paneHeading(pid: pid_t) -> String? { nil }
        }
        let lying = Lying(probe)
        let exec = UIActionExecutor(resolver: ClosureRefResolver { ref in
            ref == 23 ? (probe.name, probe.frames[9001]!) : ref == 24 ? (probe.email, probe.frames[9002]!) : nil
        }, gate: MockGate(), input: input, ax: lying, launcher: MockLauncher())
        exec.verifyTimeout = 0.1
        let r = await exec.execute(.setValue(ref: 24, value: "ada@example.invalid"), screen: screen)
        XCTAssertFalse(r.ok, r.message)
        XCTAssertFalse(r.message.contains("now shows it"), r.message)
        XCTAssertEqual(probe.values[9001], "Ada Lovelace", "the name field is put back")
    }

    // A ref that now resolves to a different element somewhere else is not read as if it were the field.
    func testValueIsReadFromTheFieldFoundAgainByRef() async {
        var calls = 0
        let ax = self.ax!
        let exec = UIActionExecutor(resolver: ClosureRefResolver { ref in
            guard ref == 24 else { return ref == 23 ? (ax.name, ax.frames[9001]!) : nil }
            calls += 1
            return calls == 1 ? (ax.email, ax.frames[9002]!) : (ax.name, ax.frames[9001]!)   // stale mapping later
        }, gate: MockGate(), input: input, ax: ax, launcher: MockLauncher())
        exec.verifyTimeout = 0.1
        let r = await exec.execute(.setValue(ref: 24, value: "x@y"), screen: Fixtures.screen([screen.targets[1]]))
        XCTAssertFalse(r.ok, r.message)
        XCTAssertTrue(r.message.contains("different place"), r.message)
    }

    // Finder icon view: AXSelectedChildren accepts the write, nothing gets selected; the click selects it.
    func testSelectionIsReadBackAndFallsBackToClick() async {
        let m = MockAX(); let inp = MockInput()
        m.pressOK = false; m.selectOK = true; m.elementRole = "Image"; m.elementLabel = "Budget.txt"
        m.ancestors = ["ScrollArea"]
        let exec = finderExec(m, inp)
        m.selectTakes = false; m.selected = false
        inp.onClick = { m.selected = true }
        let r = await ActionContext.$command.withValue("select the file Budget.txt") {
            await exec.execute(.press(ref: 5), screen: finderScreen())
        }
        XCTAssertTrue(r.ok, r.message)
        XCTAssertTrue(r.message.contains("clicked"), r.message)
        XCTAssertTrue(r.message.contains("it is selected"), r.message)
    }

    func testSelectionThatNeverTakesIsAFailure() async {
        let m = NoSelectAX(); let inp = MockInput()
        m.pressOK = false; m.selectOK = true; m.elementRole = "Image"; m.elementLabel = "Budget.txt"
        m.ancestors = ["ScrollArea"]
        let exec = finderExec(m, inp)
        let r = await ActionContext.$command.withValue("select the file Budget.txt") {
            await exec.execute(.press(ref: 5), screen: finderScreen())
        }
        XCTAssertFalse(r.ok, r.message)
        XCTAssertTrue(r.message.contains("not selected"), r.message)
    }

    func testSelectionThatTakesIsReported() async {
        let m = MockAX(); let inp = MockInput()
        m.pressOK = false; m.selectOK = true; m.elementRole = "Row"; m.elementLabel = "Groceries"
        let exec = UIActionExecutor(resolver: ClosureRefResolver { _ in (Fixtures.element, CGRect(x: 0, y: 0, width: 50, height: 20)) },
                                    gate: MockGate(), input: inp, ax: m, launcher: MockLauncher())
        exec.verifyTimeout = 0.1
        let r = await exec.execute(.press(ref: 1), screen: Fixtures.screen())
        XCTAssertTrue(r.ok, r.message)
        XCTAssertTrue(r.message.contains("accessibility selection"), r.message)
        XCTAssertEqual(inp.events, [])
    }

    private func finderExec(_ m: AXDriver, _ inp: MockInput) -> UIActionExecutor {
        let launcher = MockLauncher()
        launcher.frontmostPID = 100
        let e = UIActionExecutor(resolver: ClosureRefResolver { _ in (Fixtures.element, CGRect(x: 10, y: 10, width: 64, height: 64)) },
                                 gate: MockGate(), input: inp, ax: m, launcher: launcher)
        e.verifyTimeout = 0.1
        return e
    }

    private func finderScreen() -> ScreenSnapshot {
        ScreenSnapshot(appName: "Finder", bundleID: "com.apple.finder", pid: 100, windowTitle: "actions-fixture",
                       targets: [Target(ref: 5, role: "Image", label: "Budget.txt", frame: CGRect(x: 10, y: 10, width: 64, height: 64))])
    }
}

/// Reports that the selection was written, and it never shows as selected (a click does not help either).
final class NoSelectAX: AXDriver {
    let base = MockAX()
    var pressOK: Bool { get { base.pressOK } set { base.pressOK = newValue } }
    var selectOK: Bool { get { base.selectOK } set { base.selectOK = newValue } }
    var elementRole: String { get { base.elementRole } set { base.elementRole = newValue } }
    var elementLabel: String { get { base.elementLabel } set { base.elementLabel = newValue } }
    var ancestors: [String] { get { base.ancestors } set { base.ancestors = newValue } }
    func press(_ e: AXUIElement) -> Bool { base.press(e) }
    func select(_ e: AXUIElement) -> Bool { base.select(e) }
    func isSelected(_ e: AXUIElement) -> Bool? { false }
    func open(_ e: AXUIElement) -> Bool { false }
    func setValue(_ e: AXUIElement, _ v: String) -> Bool { false }
    func value(_ e: AXUIElement) -> String? { nil }
    func focus(_ e: AXUIElement) -> Bool { false }
    func frame(_ e: AXUIElement) -> CGRect? { nil }
    func role(_ e: AXUIElement) -> String? { base.role(e) }
    func label(_ e: AXUIElement) -> String? { base.label(e) }
    func hitTest(_ p: CGPoint, ancestors: Int, intended: AXUIElement?) -> [HitInfo] { base.hitTest(p, ancestors: ancestors, intended: intended) }
    func windowTitle(pid: pid_t) -> String? { "actions-fixture" }
    func ancestorRoles(_ e: AXUIElement, depth: Int) -> [String] { base.ancestorRoles(e, depth: depth) }
    func ancestorLabels(_ e: AXUIElement, depth: Int) -> [String] { [] }
    func isFocused(_ e: AXUIElement) -> Bool? { nil }
    func pressInner(_ e: AXUIElement, label: String) -> Bool { false }
    func scrollToVisible(_ e: AXUIElement) -> Bool { false }
    func paneHeading(pid: pid_t) -> String? { nil }
}
