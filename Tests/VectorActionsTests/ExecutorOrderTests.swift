import XCTest
import ApplicationServices
import CoreGraphics
import VectorCore
@testable import VectorActions

/// Every gate check and everything that touches the screen, written to one log, so the order between them is pinned.
/// Reads are not logged (polling repeats them).
private final class Rig: InputPoster, AXDriver, AppLauncher, SafetyGate {
    var log: [String] = []

    // Gate. Each entry carries the label the gate was shown for the single target.
    var isStopped = false
    var isPaused = false
    func check(_ action: Action, screen: ScreenSnapshot?) -> SafetyVerdict {
        var what = action.name
        if case .keyCombo(let k) = action { what += " \(k)" }
        log.append("check \(what) [\(screen?.targets.first?.label ?? "-")]")
        return .allow
    }
    func confirm(_ prompt: String) async -> Bool { true }
    func startMonitoring(onStop: @escaping () -> Void) {}
    func stopMonitoring() {}
    func agentWillPostInput() { log.append("agentInput") }
    func resume() {}

    // Input.
    var onClick: () -> Void = {}
    var onDoubleClick: () -> Void = {}
    var pasteOK = true
    var typingArrives = true
    var focusedText = ""
    func click(at point: CGPoint) -> Bool { log.append("click"); onClick(); return true }
    func doubleClick(at point: CGPoint) -> Bool { log.append("doubleClick"); onDoubleClick(); return true }
    func key(code: CGKeyCode, flags: CGEventFlags) -> Bool {
        log.append("key \(code)" + (flags.contains(.maskCommand) ? " cmd" : "") + (flags.contains(.maskControl) ? " ctrl" : ""))
        return true
    }
    func type(_ text: String) -> Bool { log.append("type \(text)"); if typingArrives { focusedText += text }; return true }
    func scroll(vertical: Int32, horizontal: Int32, at point: CGPoint?) -> Bool { log.append("scrollWheel"); return true }
    func paste(_ text: String) -> (() -> Void)? {
        log.append("paste \(text)")
        guard pasteOK else { return nil }
        if typingArrives { focusedText += text }
        return { [unowned self] in log.append("restoreClipboard") }
    }

    // Accessibility. The live label differs from the snapshot's, so a check shows whether it judged the live one.
    var pressOK = false, selectOK = false, openOK = false, setOK = false, innerOK = false, focusTakes = true
    var selected: Bool?
    var focused: Bool?
    var stored: String?
    var title: String?
    var ancestorRoleList: [String] = []
    var ancestorLabelList: [String] = []
    var hitPID: pid_t = 100
    var focusRole: String? = "TextArea"
    var onPress: () -> Void = {}
    var onOpen: () -> Void = {}
    /// Off every display, so the scroll-into-view step does not depend on the machine's screens.
    var rect = CGRect(x: -90_000, y: -90_000, width: 40, height: 20)
    func press(_ e: AXUIElement) -> Bool { log.append("press"); if pressOK { onPress() }; return pressOK }
    func select(_ e: AXUIElement) -> Bool { log.append("select"); if selectOK { selected = true }; return selectOK }
    func isSelected(_ e: AXUIElement) -> Bool? { selected }
    func open(_ e: AXUIElement) -> Bool { log.append("axOpen"); onOpen(); return openOK }
    func setValue(_ e: AXUIElement, _ v: String) -> Bool { log.append("set \(v)"); if setOK { stored = v }; return setOK }
    func value(_ e: AXUIElement) -> String? { stored }
    func focus(_ e: AXUIElement) -> Bool { log.append("focus"); if focusTakes { focused = true }; return focusTakes }
    func isFocused(_ e: AXUIElement) -> Bool? { focused }
    func frame(_ e: AXUIElement) -> CGRect? { rect }
    func role(_ e: AXUIElement) -> String? { nil }
    func label(_ e: AXUIElement) -> String? { "Live" }
    func hitTest(_ point: CGPoint, ancestors: Int, intended: AXUIElement?) -> [HitInfo] {
        log.append("hitTest")
        if intended == nil, hitPID == 100 { return [] }
        return [HitInfo(role: "Button", label: "Live", pid: hitPID, isIntended: intended != nil)]
    }
    func windowTitle(pid: pid_t) -> String? { title }
    func ancestorRoles(_ e: AXUIElement, depth: Int) -> [String] { ancestorRoleList }
    func ancestorLabels(_ e: AXUIElement, depth: Int) -> [String] { ancestorLabelList }
    func pressInner(_ e: AXUIElement, label: String) -> Bool { log.append("pressInner"); return innerOK }
    func scrollToVisible(_ e: AXUIElement) -> Bool { log.append("scrollToVisible"); return true }
    func paneHeading(pid: pid_t) -> String? { nil }
    func focusedRole(pid: pid_t) -> String? { focusRole }
    func focusedValue(pid: pid_t) -> String? { focusedText }

    // Apps.
    var frontmostPID: pid_t? = 100
    var appBundleID: String?
    func open(name: String, timeout: TimeInterval) async -> (ok: Bool, message: String, pid: pid_t?) {
        log.append("launch \(name)"); return (true, "opened \(name)", 200)
    }
    func quit(name: String, timeout: TimeInterval) async -> (ok: Bool, message: String) {
        log.append("quit \(name)"); return (true, "quit \(name)")
    }
    func activate(pid: pid_t, timeout: TimeInterval) async -> Bool { log.append("raise"); frontmostPID = pid; return true }
    func appInfo(pid: pid_t) -> (name: String, bundleID: String?)? { ("Code", appBundleID) }
}

/// Characterization of `UIActionExecutor`: what is checked, raised, focused and posted, and in what order.
final class ExecutorOrderTests: XCTestCase {
    private var rig: Rig!
    private var exec: UIActionExecutor!

    override func setUp() {
        rig = Rig()
        exec = UIActionExecutor(resolver: ClosureRefResolver { ref in ref == 1 ? (Fixtures.element, .zero) : nil },
                                gate: rig, input: rig, ax: rig, launcher: rig)
        exec.verifyTimeout = 0.02
        exec.willAct = { [unowned self] _ in rig.log.append("highlight") }
    }

    private func screen(_ app: String = "TextEdit", ref: Int = 1, role: String = "Button", label: String = "Snap")
        -> ScreenSnapshot {
        ScreenSnapshot(appName: app, pid: 100, windowTitle: "W",
                       targets: [Target(ref: ref, role: role, label: label,
                                        frame: CGRect(x: -90_000, y: -90_000, width: 40, height: 20))])
    }

    private func run(_ action: Action, _ s: ScreenSnapshot? = nil, command: String? = nil) async -> ActionResult {
        let shown = s ?? screen()
        return await ActionContext.$command.withValue(command) { await exec.execute(action, screen: shown) }
    }

    // MARK: apps

    func testOpenAndQuitAppAreCheckedFirst() async {
        _ = await run(.openApp(name: "Notes"))
        XCTAssertEqual(rig.log, ["check open_app [Snap]", "launch Notes"])
        rig.log = []
        _ = await run(.quitApp(name: "Notes"))
        XCTAssertEqual(rig.log, ["check quit_app [Snap]", "quit Notes"])
    }

    // MARK: press

    func testPressRechecksAfterTheHighlightLead() async {
        exec.highlightLead = 0.01
        rig.pressOK = true
        let r = await run(.press(ref: 1))
        XCTAssertEqual(r.message,
                               "pressed Button \"Snap\" [1] (accessibility press)")
        XCTAssertEqual(rig.log, ["check press [Live]", "highlight", "check press [Live]", "press"])
    }

    func testPressClickFallbackRaisesThenChecksThenClicks() async {
        rig.frontmostPID = 5
        let r = await run(.press(ref: 1))
        XCTAssertEqual(r.message,
                               "clicked Button \"Snap\" [1] at (-89980, -89990) after accessibility press failed")
        XCTAssertEqual(rig.log, ["check press [Live]", "highlight", "press", "select", "scrollToVisible", "raise",
                                 "check press [Live]", "hitTest", "check press [Live]", "agentInput", "click"])
    }

    func testPressWithoutElement() async {
        let r = await run(.press(ref: 7), screen(ref: 7))
        XCTAssertEqual(r.message,
                               "clicked Button \"Snap\" [7] at (-89980, -89990)")
        XCTAssertEqual(rig.log, ["check press [Snap]", "highlight", "check press [Snap]", "hitTest", "agentInput",
                                 "click"])
    }

    func testFinderSidebarAlreadyShown() async {
        rig.ancestorLabelList = ["Sidebar"]; rig.title = "Snap"; rig.ancestorRoleList = ["Toolbar"]
        let r = await run(.press(ref: 1), screen("Finder"))
        XCTAssertEqual(r.message,
                               "Finder already shows Button \"Snap\" [1]")
        XCTAssertEqual(rig.log, ["check press [Live]", "highlight"])
    }

    func testFinderSidebarPress() async {
        rig.ancestorLabelList = ["Sidebar"]; rig.title = "Other"; rig.pressOK = true
        rig.onPress = { [unowned self] in rig.title = "Snap" }
        let r = await run(.press(ref: 1), screen("Finder"))
        XCTAssertEqual(r.message,
                               "pressed Button \"Snap\" [1] in Finder's sidebar; the window now shows it")
        XCTAssertEqual(rig.log, ["check press [Live]", "highlight", "press"])
    }

    func testFinderSidebarRechecksBetweenPressAndSelectThenFails() async {
        rig.ancestorLabelList = ["Sidebar"]; rig.title = "Other"; rig.pressOK = true; rig.selectOK = true
        let r = await run(.press(ref: 1), screen("Finder"))
        XCTAssertEqual(r.message,
                               "I selected Button \"Snap\" [1] in the sidebar but Finder didn't open it (the window still shows \"Other\"); use open_file with the folder instead")
        XCTAssertEqual(rig.log, ["check press [Live]", "highlight", "press", "check press [Live]", "select"])
    }

    func testFinderItemAccessibilityOpen() async {
        rig.openOK = true; rig.title = "Before"
        rig.onOpen = { [unowned self] in rig.title = "After" }
        let r = await run(.press(ref: 1), screen("Finder", role: "Image"), command: "open it")
        XCTAssertEqual(r.message,
                       "opened Image \"Snap\" [1] (accessibility open); the window now shows \"After\"")
        XCTAssertEqual(rig.log, ["check press [Live]", "highlight", "check key_combo cmd+o [Snap]", "axOpen"])
    }

    func testFinderItemDoubleClickIsRechecked() async {
        rig.title = "Before"; rig.openOK = true
        rig.onDoubleClick = { [unowned self] in rig.title = "After" }
        let r = await run(.press(ref: 1), screen("Finder", role: "Image"), command: "open it")
        XCTAssertEqual(r.message,
                               "opened Image \"Snap\" [1] (double-click); the window now shows \"After\"")
        XCTAssertEqual(rig.log, ["check press [Live]", "highlight", "check key_combo cmd+o [Snap]", "axOpen",
                                 "check press [Live]", "check key_combo cmd+o [Snap]", "scrollToVisible",
                                 "check press [Live]", "hitTest", "check press [Live]", "agentInput", "doubleClick"])
    }

    func testSettingsSidebarEveryStepIsRechecked() async {
        rig.title = "Other"; rig.pressOK = true; rig.selectOK = true
        let r = await run(.press(ref: 1), screen("System Settings", role: "Row"))
        XCTAssertEqual(r.message,
                               "pressed Row \"Snap\" [1] but the pane did not change to it: System Settings shows \"Other\"")
        XCTAssertEqual(rig.log, ["check press [Live]", "highlight", "pressInner", "check press [Live]", "press",
                                 "scrollToVisible", "check press [Live]", "scrollToVisible", "check press [Live]",
                                 "hitTest", "check press [Live]", "agentInput", "click", "check press [Live]",
                                 "select"])
    }

    // MARK: set_value

    func testSetValueByAccessibility() async {
        exec.highlightLead = 0.01
        rig.setOK = true; rig.focused = false
        let r = await run(.setValue(ref: 1, value: "abc"))
        XCTAssertEqual(r.message,
                               "set Button \"Snap\" [1] to \"abc\" (accessibility value)")
        XCTAssertEqual(rig.log, ["check set_value [Live]", "highlight", "check set_value [Live]", "focus",
                                 "check set_value [Live]", "set abc"])
    }

    func testSetValueTypingFallbackWithClick() async {
        exec.typeChunk = 2
        rig.frontmostPID = 5; rig.focusTakes = false; rig.focused = false
        rig.onClick = { [unowned self] in rig.focused = true }
        let r = await run(.setValue(ref: 1, value: "abc"))
        XCTAssertEqual(r.message,
                               "focused Button \"Snap\" [1], selected all and typed \"abc\"")
        XCTAssertEqual(rig.log, ["check set_value [Live]", "highlight", "focus", "check set_value [Live]", "set abc",
                                 "raise", "focus", "check set_value [Live]", "hitTest", "check set_value [Live]",
                                 "agentInput", "click", "check set_value [Live]", "agentInput", "key 0 cmd",
                                 "check set_value [Snap]", "agentInput", "type ab", "check set_value [Snap]",
                                 "agentInput", "type c"])
    }

    // MARK: type_text

    func testTypeShortTextThenReturn() async {
        rig.frontmostPID = 5
        let r = await run(.typeText(text: "ab\n"))
        XCTAssertEqual(r.message,
                               "typed \"ab\" (2 characters) and pressed Return; it shows on screen")
        XCTAssertEqual(rig.log, ["check type_text [Snap]", "raise", "check type_text [Snap]", "agentInput", "type ab",
                                 "check type_text [Snap]", "agentInput", "key 36"])
    }

    func testTypeFocusesTheOneTextAreaAndPastes() async {
        rig.focusRole = nil
        let r = await run(.typeText(text: "abcdef"), screen(role: "TextArea"))
        XCTAssertEqual(r.message,
                               "typed \"abcdef\" into TextArea \"Snap\", focused first (6 characters); it shows on screen")
        XCTAssertEqual(rig.log, ["check type_text [Snap]", "focus", "check type_text [Snap]", "agentInput",
                                 "paste abcdef", "restoreClipboard"])
    }

    func testTypeNotSeenHoldsReturnBack() async {
        rig.typingArrives = false
        let r = await run(.typeText(text: "abcdef\n"))
        XCTAssertEqual(r.message,
                               "I typed \"abcdef\" but couldn't confirm it appeared, so I didn't press Return.")
        XCTAssertEqual(rig.log, ["check type_text [Snap]", "check type_text [Snap]", "agentInput", "paste abcdef",
                                 "restoreClipboard"])
    }

    func testTypePasteFailure() async {
        rig.pasteOK = false
        let r = await run(.typeText(text: "abcdef"))
        XCTAssertEqual(r.message,
                               "could not paste the text")
        XCTAssertEqual(rig.log, ["check type_text [Snap]", "check type_text [Snap]", "agentInput", "paste abcdef"])
    }

    func testTypeReturnOnly() async {
        let r = await run(.typeText(text: "\n"))
        XCTAssertEqual(r.message,
                               "pressed Return")
        XCTAssertEqual(rig.log, ["check type_text [Snap]", "check type_text [Snap]", "agentInput", "key 36"])
    }

    // MARK: key_combo, scroll, circle

    func testEveryStrokeIsCheckedBeforeItIsPosted() async {
        rig.frontmostPID = 5
        let r = await run(.keyCombo(keys: "cmd+n, escape"))
        XCTAssertEqual(r.message,
                               "pressed cmd+n, escape")
        XCTAssertEqual(rig.log, ["raise", "check key_combo cmd+n [Snap]", "agentInput", "key 45 cmd",
                                 "check key_combo escape [Snap]", "agentInput", "key 53"])
    }

    func testCmdQQuitsTheAppAfterTheCheck() async {
        let r = await run(.keyCombo(keys: "cmd+q"))
        XCTAssertEqual(r.message,
                               "quit Code")
        XCTAssertEqual(rig.log, ["check key_combo cmd+q [Snap]", "quit Code"])
    }

    func testVSCodeTerminalUsesControlBacktick() async {
        rig.appBundleID = "com.microsoft.VSCode"
        let r = await run(.keyCombo(keys: "cmd+`"))
        XCTAssertEqual(r.message,
                               "pressed ctrl+`")
        XCTAssertEqual(rig.log, ["check key_combo ctrl+` [Snap]", "agentInput", "key 50 ctrl"])
    }

    func testScrollAtARef() async {
        let r = await run(.scroll(direction: .down, amount: 1, ref: 1))
        XCTAssertEqual(r.message,
                               "scrolled Button \"Snap\" [1] down by 3 lines")
        XCTAssertEqual(rig.log, ["highlight", "check scroll [Snap]", "hitTest", "agentInput", "scrollWheel"])
    }

    func testScrollOverAnotherAppIsRefused() async {
        rig.hitPID = 7
        let r = await run(.scroll(direction: .down, amount: 1, ref: 1))
        XCTAssertEqual(r.message, "blocked: the point to scroll is over another app")
        XCTAssertEqual(rig.log, ["highlight", "check scroll [Snap]", "hitTest"])
    }

    func testCircleWithoutFrame() async {
        rig.rect = .zero
        var s = screen()
        s.targets[0].frame = .zero
        let r = await run(.circle(ref: 1), s)
        XCTAssertEqual(r.message,
                               "Button \"Snap\" [1] has no frame to point at")
        XCTAssertEqual(rig.log, ["check circle [Snap]"])
    }

    // MARK: no gate

    func testWithNoGateEveryActionIsRefusedAndNothingIsTouched() async {
        exec.gate = nil
        rig.frontmostPID = 5
        let actions: [Action] = [.openApp(name: "Notes"), .quitApp(name: "Notes"), .press(ref: 1),
                                 .setValue(ref: 1, value: "a"), .typeText(text: "a"), .keyCombo(keys: "cmd+n"),
                                 .circle(ref: 1)]
        for a in actions {
            let r = await run(a)
            XCTAssertEqual(r.message, "blocked: no safety gate is attached", a.name)
        }
        // key_combo raises the snapshot's app before its gate check.
        XCTAssertEqual(rig.log, ["raise"])
        rig.log = []
        rig.frontmostPID = 5
        // Scroll finds its point (highlighting it) and raises the app before it reaches the gate.
        let r = await run(.scroll(direction: .down, amount: 1, ref: 1))
        XCTAssertEqual(r.message, "blocked: no safety gate is attached")
        XCTAssertEqual(rig.log, ["highlight", "raise"])
    }
}
