import XCTest
import VectorCore
@testable import VectorSafety

final class SafetyPolicyTests: XCTestCase {
    let policy = SafetyPolicy.standard

    func screen(app: String = "TestApp", bundle: String? = nil, _ targets: [Target]) -> ScreenSnapshot {
        ScreenSnapshot(appName: app, bundleID: bundle, windowTitle: "W", targets: targets)
    }
    func button(_ ref: Int, _ label: String, focused: Bool = false, role: String = "Button") -> Target {
        Target(ref: ref, role: role, label: label, isFocused: focused)
    }
    func isConfirm(_ v: SafetyVerdict) -> Bool { if case .confirm = v { return true }; return false }
    func isBlock(_ v: SafetyVerdict) -> Bool { if case .block = v { return true }; return false }

    // MARK: press

    func testPressRiskyLabelsConfirm() {
        let labels = ["Send", "send", "SEND", "Delete", "Delete Message", "Remove", "Submit", "Pay now", "Buy", "Buy Now",
                      "Post", "Empty Trash", "Erase All Content", "Move to Trash", "Place Order", "Send Later",
                      "Purchase", "Check Out", "Publish"]
        for l in labels {
            let s = screen([button(1, l)])
            XCTAssertTrue(isConfirm(policy.evaluate(.press(ref: 1), screen: s)), l)
        }
    }

    func testPressCamelCaseAndRoleMatch() {
        XCTAssertTrue(isConfirm(policy.evaluate(.press(ref: 1), screen: screen([button(1, "SendButton")]))))
        XCTAssertTrue(isConfirm(policy.evaluate(.press(ref: 1), screen: screen([button(1, "", role: "DeleteButton")]))))
        XCTAssertTrue(isConfirm(policy.evaluate(.press(ref: 1), screen: screen([Target(ref: 1, role: "MenuItem", label: "Delete…")]))))
    }

    func testPressHarmlessLabelsAllow() {
        for l in ["Reply", "Sent", "Postal Code", "Payment Methods", "Inbox", "Drafts", "Save Draft", "OK", "Trash",
                  "Deleted Items", "Compose", "Posture", "Buyer Guide", "Search", ""] {
            let s = screen([button(1, l)])
            XCTAssertEqual(policy.evaluate(.press(ref: 1), screen: s), .allow, l)
        }
    }

    func testPressUnknownRefOrNoScreenAllows() {
        XCTAssertEqual(policy.evaluate(.press(ref: 9), screen: screen([button(1, "Send")])), .allow)
        XCTAssertEqual(policy.evaluate(.press(ref: 1), screen: nil), .allow)
    }

    func testPressSecureBlocks() {
        let flag = Target(ref: 1, role: "TextField", label: "Password", isSecure: true)
        let role = Target(ref: 2, role: "SecureTextField", label: "Pass")
        let s = screen([flag, role])
        XCTAssertTrue(isBlock(policy.evaluate(.press(ref: 1), screen: s)))
        XCTAssertTrue(isBlock(policy.evaluate(.press(ref: 2), screen: s)))
    }

    // MARK: setValue / typeText

    func testSetValueSecureBlocksOthersAllow() {
        let secure = Target(ref: 1, role: "TextField", label: "Password", isSecure: true)
        let plain = Target(ref: 2, role: "TextField", label: "Name")
        let sendish = Target(ref: 3, role: "TextField", label: "Send to")
        let s = screen([secure, plain, sendish])
        XCTAssertTrue(isBlock(policy.evaluate(.setValue(ref: 1, value: "x"), screen: s)))
        XCTAssertEqual(policy.evaluate(.setValue(ref: 2, value: "x"), screen: s), .allow)
        XCTAssertEqual(policy.evaluate(.setValue(ref: 3, value: "a@b.c"), screen: s), .allow)
    }

    func testTypeWhileSecureFocusedBlocks() {
        let s = screen([Target(ref: 1, role: "SecureTextField", label: "Password", isFocused: true)])
        XCTAssertTrue(isBlock(policy.evaluate(.typeText(text: "hunter2"), screen: s)))
        XCTAssertTrue(isBlock(policy.evaluate(.keyCombo(keys: "a"), screen: s)))
        XCTAssertTrue(isBlock(policy.evaluate(.keyCombo(keys: "shift+a"), screen: s)))
        // Non-character keys are not typing.
        XCTAssertEqual(policy.evaluate(.keyCombo(keys: "tab"), screen: s), .allow)
        XCTAssertEqual(policy.evaluate(.keyCombo(keys: "cmd+v"), screen: s), .allow)
    }

    func testTypeWhileSecureNotFocusedAllows() {
        let s = screen([Target(ref: 1, role: "TextField", label: "Password", isSecure: true),
                        Target(ref: 2, role: "TextField", label: "User", isFocused: true)])
        XCTAssertEqual(policy.evaluate(.typeText(text: "alice"), screen: s), .allow)
    }

    // MARK: mail / key combos

    func testMailSendAlwaysConfirms() {
        XCTAssertTrue(isConfirm(policy.evaluate(.mailSend, screen: nil)))
    }

    func testMailOtherActionsAllow() {
        for a: Action in [.mailSaveDraft, .mailReply(body: "hi"), .mailOpen(query: "x"), .mailAttach(path: "/tmp/a")] {
            XCTAssertEqual(policy.evaluate(a, screen: nil), .allow, a.name)
        }
    }

    func testDeleteCombos() {
        let s = screen([Target(ref: 1, role: "Row", label: "Message", isSelected: true)])
        XCTAssertTrue(isConfirm(policy.evaluate(.keyCombo(keys: "cmd+delete"), screen: s)))
        XCTAssertTrue(isConfirm(policy.evaluate(.keyCombo(keys: "command+backspace"), screen: nil)))
        XCTAssertTrue(isConfirm(policy.evaluate(.keyCombo(keys: "cmd+shift+delete"), screen: nil)))
        XCTAssertTrue(isConfirm(policy.evaluate(.keyCombo(keys: "delete"), screen: s)))   // selected row: not a text field
        let text = screen([Target(ref: 1, role: "TextField", label: "Name", isFocused: true)])
        XCTAssertEqual(policy.evaluate(.keyCombo(keys: "delete"), screen: text), .allow)
        XCTAssertEqual(policy.evaluate(.keyCombo(keys: "opt+delete"), screen: text), .allow)
        XCTAssertEqual(policy.evaluate(.keyCombo(keys: "delete"), screen: nil), .allow)
    }

    func testCmdReturnAndMailShortcutConfirm() {
        XCTAssertTrue(isConfirm(policy.evaluate(.keyCombo(keys: "cmd+return"), screen: nil)))
        XCTAssertTrue(isConfirm(policy.evaluate(.keyCombo(keys: "cmd+enter"), screen: nil)))
        let mail = screen(app: "Mail", bundle: "com.apple.mail", [])
        XCTAssertTrue(isConfirm(policy.evaluate(.keyCombo(keys: "cmd+shift+d"), screen: mail)))
        let other = screen(app: "Notes", [])
        XCTAssertEqual(policy.evaluate(.keyCombo(keys: "cmd+shift+d"), screen: other), .allow)
    }

    func testReturnInWebFormContext() {
        let web = screen(app: "Google Chrome", bundle: "com.google.Chrome", [
            Target(ref: 1, role: "TextField", label: "Email", isFocused: true),
            Target(ref: 2, role: "Button", label: "Submit order"),
        ])
        XCTAssertTrue(isConfirm(policy.evaluate(.keyCombo(keys: "return"), screen: web)))
        XCTAssertTrue(isConfirm(policy.evaluate(.keyCombo(keys: "enter"), screen: web)))
        XCTAssertTrue(isConfirm(policy.evaluate(.typeText(text: "a@b.c\n"), screen: web)))
        XCTAssertEqual(policy.evaluate(.typeText(text: "a@b.c"), screen: web), .allow)
        // Same page, no submit-like control: a search box.
        let search = screen(app: "Safari", bundle: "com.apple.Safari", [
            Target(ref: 1, role: "TextField", label: "Search", isFocused: true),
            Target(ref: 2, role: "Button", label: "Google Search"),
        ])
        XCTAssertEqual(policy.evaluate(.keyCombo(keys: "return"), screen: search), .allow)
        // Same controls outside a browser: Return in a text field of a native app is allowed.
        let native = screen(app: "TestApp", web.targets)
        XCTAssertEqual(policy.evaluate(.keyCombo(keys: "return"), screen: native), .allow)
        // Browser detected from target origin.
        let origin = screen(app: "Unknown", [Target(ref: 1, role: "TextField", label: "x", origin: .browser, isFocused: true),
                                             Target(ref: 2, role: "Button", label: "Pay", origin: .browser)])
        XCTAssertTrue(isConfirm(policy.evaluate(.keyCombo(keys: "return"), screen: origin)))
    }

    func testReturnOnFocusedRiskyButtonAndSecure() {
        let s = screen([button(1, "Delete", focused: true)])
        XCTAssertTrue(isConfirm(policy.evaluate(.keyCombo(keys: "return"), screen: s)))
        let login = screen([Target(ref: 1, role: "SecureTextField", label: "Password", isFocused: true)])
        XCTAssertTrue(isConfirm(policy.evaluate(.keyCombo(keys: "return"), screen: login)))
        let ok = screen([button(1, "Cancel", focused: true)])
        XCTAssertEqual(policy.evaluate(.keyCombo(keys: "return"), screen: ok), .allow)
    }

    func testHarmlessActionsAllow() {
        let s = screen([button(1, "Send")])
        let actions: [Action] = [.openApp(name: "Mail"), .circle(ref: 1), .scroll(direction: .down, amount: 3, ref: nil),
                                 .say(text: "hi"), .done(summary: ""), .noMatch(reason: ""), .calendarShowDay(date: "today"),
                                 .musicPlayPlaylist(name: "x"), .screenshot(path: nil), .keyCombo(keys: "cmd+s"),
                                 .keyCombo(keys: "escape"), .keyCombo(keys: "return")]
        for a in actions { XCTAssertEqual(policy.evaluate(a, screen: s), .allow, a.name) }
    }

    func testComboParsing() {
        let c = SafetyPolicy.parseCombo("Command+Shift+Backspace")
        XCTAssertEqual(c.mods, ["cmd", "shift"]); XCTAssertEqual(c.key, "delete")
        XCTAssertEqual(SafetyPolicy.parseCombo("Enter").key, "return")
        XCTAssertEqual(SafetyPolicy.tokens("EmptyTrash…"), ["empty", "trash"])
    }

    func testRecordedScreensFromRealDumpsDoNotCrash() {
        // Smoke: policy on a big synthetic screen stays fast.
        let many = (0..<2000).map { Target(ref: $0, role: "Button", label: "Item \($0)") }
        let s = screen(many)
        measure { for i in stride(from: 0, to: 2000, by: 50) { _ = policy.evaluate(.press(ref: i), screen: s) } }
    }
}
