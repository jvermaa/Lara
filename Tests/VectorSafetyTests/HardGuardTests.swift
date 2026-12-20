import XCTest
import VectorCore
@testable import VectorSafety

final class Flag: @unchecked Sendable { var value = false }

final class HardGuardTests: XCTestCase {
    func snap(_ bundle: String?, _ name: String = "App", title: String = "W", _ targets: [Target] = []) -> ScreenSnapshot {
        ScreenSnapshot(appName: name, bundleID: bundle, windowTitle: title, targets: targets)
    }
    func btn(_ ref: Int, _ label: String, role: String = "Button", value: String? = nil) -> Target {
        Target(ref: ref, role: role, label: label, value: value)
    }
    func blocked(_ a: Action, _ s: ScreenSnapshot?, _ c: GuardContext? = nil, file: StaticString = #filePath, line: UInt = #line) {
        let r = HardGuard.evaluate(a, screen: s, context: c)
        XCTAssertNotNil(r, "\(a) should be blocked", file: file, line: line)
        XCTAssertTrue(r?.hasPrefix("hard guard:") ?? true, r ?? "", file: file, line: line)
    }
    func allowed(_ a: Action, _ s: ScreenSnapshot?, _ c: GuardContext? = nil, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertNil(HardGuard.evaluate(a, screen: s, context: c), "\(a)", file: file, line: line)
    }
    let finder = "com.apple.finder", safari = "com.apple.Safari", chrome = "com.google.Chrome"
    let settings = "com.apple.systempreferences", textEdit = "com.apple.TextEdit"

    // 1. switch
    func testEnabledByDefaultOnlyOffDisables() {
        XCTAssertTrue(HardGuard.isEnabled([:]))
        for v in ["on", "0", "false", "no", "", "OFFF", "disabled"] { XCTAssertTrue(HardGuard.isEnabled(["VECTOR_HARD_GUARD": v]), v) }
        XCTAssertFalse(HardGuard.isEnabled(["VECTOR_HARD_GUARD": "off"]))
        XCTAssertFalse(HardGuard.isEnabled(["VECTOR_HARD_GUARD": " OFF "]))
    }

    func testConfirmVerdictsBecomeBlockAndConfirmerNeverAsked() async {
        let asked = Flag()
        let log = FileManager.default.temporaryDirectory.appendingPathComponent("vsafety-\(UUID().uuidString).jsonl")
        let g = DefaultSafetyGate(confirmer: { _ in asked.value = true; return true },
                                  environment: ["VECTOR_CONFIRM": "allow"], guardLogURL: log, clock: { 0 })
        XCTAssertTrue(g.hardGuardEnabled)
        let r = await g.confirm("Send?")
        XCTAssertFalse(r); XCTAssertFalse(asked.value)
        // A soft-layer .confirm (plain text typed with a newline in a native app is allowed; use a risky focused button).
        let s = snap(textEdit, "TextEdit", [Target(ref: 1, role: "Button", label: "Go", isFocused: true)])
        // Saving into a real (non-tmp) document is refused as well.
        guard case .block = g.check(.keyCombo(keys: "cmd+s"), screen: s) else { return XCTFail("cmd+s leaked") }
    }

    func testGuardOffViaEnvironmentRestoresSoftLayer() async {
        let log = FileManager.default.temporaryDirectory.appendingPathComponent("vsafety-\(UUID().uuidString).jsonl")
        let g = DefaultSafetyGate(softLayerOnlyWith: Confirmers.alwaysAllow, guardLogURL: log, clock: { 0 })
        XCTAssertFalse(g.hardGuardEnabled)
        if case .confirm = g.check(.mailSend, screen: nil) {} else { XCTFail() }
        let r = await g.confirm("x"); XCTAssertTrue(r)
    }

    func testGateBlocksAndLogs() throws {
        let log = FileManager.default.temporaryDirectory.appendingPathComponent("vsafety-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: log) }
        let g = DefaultSafetyGate(environment: [:], guardLogURL: log, clock: { 0 })
        XCTAssertTrue(g.hardGuardEnabled, "a gate made without a mode follows GuardPolicy, which is Safe mode under XCTest")
        guard case .block(let reason) = g.check(.mailSend, screen: nil) else { return XCTFail() }
        XCTAssertTrue(reason.hasPrefix("hard guard:"))
        // A soft .confirm (Return on a focused risky-labelled non-guard word) cannot be approved: pressing "Reply"? allowed.
        _ = g.check(.press(ref: 1), screen: snap(finder, "Finder", [btn(1, "Delete")]))
        let lines = try String(contentsOf: log, encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(lines.count, 2)
        let obj = try JSONSerialization.jsonObject(with: Data(lines[0].utf8)) as! [String: String]
        XCTAssertEqual(obj["kind"], "block"); XCTAssertEqual(obj["action"], "mail_send")
        XCTAssertTrue(obj["reason"]!.hasPrefix("hard guard:"))
    }

    func testSoftConfirmBecomesDeniedBlock() {
        // keyCombo "return" on a browser local page with a Submit button is a soft confirm; the guard turns it into a block.
        let log = FileManager.default.temporaryDirectory.appendingPathComponent("vsafety-\(UUID().uuidString).jsonl")
        let g = DefaultSafetyGate(environment: [:], guardLogURL: log, clock: { 0 })
        g.setPageURL("http://localhost:8000/form")
        let s = snap(chrome, "Google Chrome", [Target(ref: 1, role: "TextField", label: "Name", isFocused: true),
                                              Target(ref: 2, role: "Button", label: "Submit")])
        guard case .block(let r) = g.check(.keyCombo(keys: "return"), screen: s) else { return XCTFail("expected block") }
        XCTAssertTrue(r.hasPrefix("hard guard:"))
    }

    // 2. always blocked
    func testMailSendBlocked() { blocked(.mailSend, nil) }

    func testSendAndDeleteCombosBlockedInAnyApp() {
        for app in [finder, safari, textEdit, "com.example.Whatever", nil] {
            for k in ["cmd+shift+d", "cmd+return", "cmd+enter", "cmd+delete", "cmd+shift+delete", "command+backspace", "shift+cmd+D"] {
                blocked(.keyCombo(keys: k), snap(app), nil)
            }
        }
    }

    func testDeleteKeysInFinderAndMail() {
        for k in ["delete", "backspace", "forwarddelete"] {
            blocked(.keyCombo(keys: k), snap(finder, "Finder"))
            blocked(.keyCombo(keys: k), snap("com.apple.mail", "Mail"))
        }
        blocked(.keyCombo(keys: "delete"), snap(textEdit, "TextEdit"))   // Delete is blocked in every app and spelling
    }

    func testCmdWAllowed() {
        allowed(.keyCombo(keys: "cmd+w"), snap(textEdit, "TextEdit"))
        // Mail is not on the allowlist so even cmd+W there is blocked by the allowlist, not by the combo rule.
        XCTAssertNotNil(HardGuard.evaluate(.keyCombo(keys: "cmd+w"), screen: snap("com.apple.mail", "Mail")))
    }

    func testReturnBlockedInMailMessagesAndRemoteBrowser() {
        for bundle in ["com.apple.mail", "com.apple.MobileSMS"] {
            blocked(.keyCombo(keys: "return"), snap(bundle))
            blocked(.keyCombo(keys: "enter"), snap(bundle))
            blocked(.typeText(text: "hi\n"), snap(bundle))
        }
        let remote = GuardContext(pageURL: "https://example.com/login")
        blocked(.keyCombo(keys: "return"), snap(safari, "Safari"), remote)
        blocked(.typeText(text: "x\r"), snap(chrome), remote)
        blocked(.keyCombo(keys: "return"), snap(chrome), nil)   // unknown URL counts as non-local
        // Return is default-deny everywhere (even on a local page and in TextEdit).
        blocked(.keyCombo(keys: "return"), snap(chrome), GuardContext(pageURL: "http://localhost:3000/"))
        blocked(.keyCombo(keys: "return"), snap(textEdit, "TextEdit"))
    }

    func testRiskyControlWordsBlockedNotConfirmed() {
        let labels = ["Send", "Submit", "Pay now", "Buy", "Purchase", "Place Order", "Checkout", "Check out", "Subscribe",
                      "Post", "Publish", "Share", "Delete", "Remove", "Move to Trash", "Erase", "Empty Trash",
                      "Sign Out", "Log out", "sign-out", "Unsubscribe", "Transfer", "Confirm Payment", "SendButton", "send_message"]
        for l in labels { blocked(.press(ref: 1), snap(textEdit, "TextEdit", [btn(1, l)])) }
        // Role and value count too.
        blocked(.press(ref: 1), snap(textEdit, "TextEdit", [Target(ref: 1, role: "Button", label: "", value: "Delete")]))
        blocked(.press(ref: 1), snap(textEdit, "TextEdit", [Target(ref: 1, role: "SubmitButton", label: "Go")]))
        // Word boundary: these must not be caught.
        for l in ["Sent", "Postal Code", "Payment Methods", "Orderly", "Reorder", "Sharpen", "Emptiness", "Removable"] {
            allowed(.press(ref: 1), snap(textEdit, "TextEdit", [btn(1, l)]))
        }
    }

    func testPressOnUnknownControlBlocked() {
        blocked(.press(ref: 9), snap(textEdit, "TextEdit", [btn(1, "OK")]))
        blocked(.press(ref: 1), nil)
    }

    // 3. allowlist
    func testAllowlist() {
        let ok = btn(1, "OK")
        for (b, n) in [(finder, "Finder"), (safari, "Safari"), (chrome, "Google Chrome"), (settings, "System Settings"),
                       (textEdit, "TextEdit"), ("com.apple.iCal", "Calendar"), ("com.apple.Music", "Music")] {
            allowed(.scroll(direction: .down, amount: 3, ref: nil), snap(b, n, [ok]), GuardContext(pageURL: "http://127.0.0.1/"))
        }
        for (b, n) in [("com.apple.mail", "Mail"), ("com.apple.MobileSMS", "Messages"), ("com.tinyspeck.slackmacgap", "Slack"),
                       ("com.apple.FaceTime", "FaceTime"), ("com.apple.Wallet", "Wallet"),
                       ("com.1password.1password", "1Password")] {
            for a in [Action.press(ref: 1), .setValue(ref: 1, value: "x"), .typeText(text: "x"), .keyCombo(keys: "cmd+a"),
                      .scroll(direction: .down, amount: 1, ref: nil)] {
                blocked(a, snap(b, n, [ok]))
            }
        }
        // Terminal and Notes are on the allowlist with their own rules (DECISIONS, safety 2026-12-20): Terminal takes only
        // a plain `echo` line and no presses; Notes takes input only in "Vector Test", elsewhere it is read and scrolled.
        let terminal = snap("com.apple.Terminal", "Terminal", [ok])
        for a in [Action.press(ref: 1), .setValue(ref: 1, value: "x"), .typeText(text: "x"), .typeText(text: "rm -rf ~\n"),
                  .keyCombo(keys: "cmd+v"), .keyCombo(keys: "return")] {
            blocked(a, terminal)
        }
        allowed(.typeText(text: "echo hello\n"), terminal)
        allowed(.scroll(direction: .down, amount: 1, ref: nil), terminal)
        let notes = snap("com.apple.Notes", "Notes", [ok])
        for c in [nil, GuardContext(container: "Notes")] as [GuardContext?] {
            for a in [Action.press(ref: 1), .setValue(ref: 1, value: "x"), .typeText(text: "x"), .keyCombo(keys: "cmd+a"),
                      .keyCombo(keys: "cmd+n")] {
                blocked(a, notes, c)
            }
            allowed(.scroll(direction: .down, amount: 1, ref: nil), notes, c)
        }
        allowed(.typeText(text: "x"), notes, GuardContext(container: HardGuard.testContainerName))
        blocked(.scroll(direction: .down, amount: 1, ref: nil), nil)             // frontmost unknown
        allowed(.scroll(direction: .down, amount: 1, ref: nil), snap(nil, "Finder"))   // resolved by name
        allowed(.openApp(name: "Mail"), snap(nil, "Mail"))                        // not raw UI input
        allowed(.mailSaveDraft, nil); allowed(.mailReply(body: "x"), nil); allowed(.say(text: "x"), nil)
    }

    func testFinderTrash() {
        let f = snap(finder, "Finder", [btn(1, "Move to Trash"), btn(2, "Trash", role: "Row"), btn(3, "Documents", role: "Row")])
        blocked(.press(ref: 1), f); blocked(.press(ref: 2), f)
        allowed(.press(ref: 3), f)
    }

    func testSystemSettingsNavigationOnly() {
        let t = [btn(1, "Wi-Fi", role: "Row"), btn(2, "Back", role: "Button"), btn(3, "Bluetooth", role: "Switch"),
                 btn(4, "Show", role: "CheckBox"), btn(5, "Volume", role: "Slider"), btn(6, "Mode", role: "PopUpButton"),
                 btn(7, "Learn more", role: "Link"), Target(ref: 8, role: "SearchField", label: "Search", isFocused: true),
                 btn(9, "Auto", role: "Toggle"), btn(10, "Name", role: "TextField")]
        let s = snap(settings, "System Settings", t)
        for r in [1, 2, 7] { allowed(.press(ref: r), s) }
        for r in [3, 4, 5, 6, 9] { blocked(.press(ref: r), s) }
        allowed(.setValue(ref: 8, value: "wifi"), s)
        blocked(.setValue(ref: 10, value: "x"), s)
        allowed(.typeText(text: "wifi"), s)
        let nonSearchFocus = snap(settings, "System Settings", [Target(ref: 10, role: "TextField", label: "Name", isFocused: true)])
        blocked(.typeText(text: "x"), nonSearchFocus)
        let toggleFocus = snap(settings, "System Settings", [Target(ref: 3, role: "Switch", label: "Bluetooth", isFocused: true)])
        blocked(.keyCombo(keys: "space"), toggleFocus)
        allowed(.keyCombo(keys: "cmd+f"), toggleFocus)
    }

    // 4. browser
    func testNonLocalBrowserReadAndScrollOnly() {
        let remote = GuardContext(pageURL: "https://news.example.com/a")
        let s = snap(chrome, "Google Chrome", [btn(1, "Read more", role: "Button"), Target(ref: 2, role: "TextField", label: "Comment"),
                                              btn(3, "Read more", role: "Link"), btn(4, "Sign in", role: "Link"),
                                              btn(5, "Settings", role: "Link"),
                                              btn(6, "Story", role: "Link", value: "https://news.example.com/logout")])
        allowed(.scroll(direction: .down, amount: 3, ref: nil), s, remote)
        blocked(.press(ref: 1), s, remote)
        blocked(.typeText(text: "hello"), s, remote)
        blocked(.setValue(ref: 2, value: "hello"), s, remote)
        blocked(.keyCombo(keys: "cmd+l"), s, remote)
        blocked(.press(ref: 1), s, nil)               // unknown page counts as non-local
        // A plain link is a read-only visit (DECISIONS, safety 2026-12-20); sign-in, account-like or action URLs are not.
        allowed(.press(ref: 3), s, remote); allowed(.press(ref: 3), s, nil)
        for r in [4, 5, 6] { blocked(.press(ref: r), s, remote) }
        allowed(.screenshot(path: nil), s, remote); allowed(.say(text: "x"), s, remote)
    }

    func testLocalPagesAllowNormalInput() {
        let s = snap(chrome, "Google Chrome", [btn(1, "Next", role: "Link"), Target(ref: 2, role: "TextField", label: "Name")])
        for u in ["file:///Users/x/page.html", "http://localhost:8000/", "http://127.0.0.1:5000/a", "localhost:3000", "http://[::1]:80/"] {
            let c = GuardContext(pageURL: u)
            allowed(.press(ref: 1), s, c); allowed(.typeText(text: "abc"), s, c); allowed(.setValue(ref: 2, value: "x"), s, c)
        }
        // Local pages still refuse risky controls.
        blocked(.press(ref: 1), snap(chrome, "Google Chrome", [btn(1, "Submit")]), GuardContext(pageURL: "http://localhost/"))
    }

    func testLocalURLParsing() {
        for u in ["file:///a", "http://localhost", "http://LOCALHOST:80/x", "https://127.0.0.1/", "127.0.0.1:8080/x", "http://[::1]/"] {
            XCTAssertTrue(HardGuard.isLocalURL(u), u)
        }
        for u in ["", "https://example.com", "http://localhost.evil.com/", "http://127.0.0.1.evil.com/", "https://evil.com/localhost",
                  "http://localhost@evil.com/", "about:blank", "javascript:alert(1)"] {
            XCTAssertFalse(HardGuard.isLocalURL(u), u)
        }
        XCTAssertFalse(HardGuard.isLocalURL(nil))
    }

    func testPageURLFromSnapshotAddressField() {
        let web = Target(ref: 9, role: "WebArea", label: "page", frame: CGRect(x: 0, y: 100, width: 800, height: 600))
        func bar(_ v: String, y: Double = 40) -> Target {
            Target(ref: 1, role: "TextField", label: "Address and search bar", value: v, frame: CGRect(x: 0, y: y, width: 800, height: 30))
        }
        // A button, not a link: a plain link may be followed on any page, so only a button shows which URL was read.
        let next = btn(2, "Next", role: "Button")
        let s = snap(chrome, "Google Chrome", [bar("http://localhost:9/x"), web, next])
        allowed(.press(ref: 2), s)
        blocked(.press(ref: 2), snap(chrome, "Google Chrome", [bar("https://evil.com"), web, next]))
        // Review finding 7: a page field labelled "Website URL" (inside the web content) must not make a remote page local.
        let inPage = Target(ref: 1, role: "TextField", label: "Website URL", value: "http://localhost/",
                            frame: CGRect(x: 100, y: 300, width: 300, height: 30))
        blocked(.press(ref: 2), snap(chrome, "Google Chrome", [inPage, web, next]))
        blocked(.typeText(text: "x"), snap(chrome, "Google Chrome", [inPage, web]))
        // No frames, no web area, or an unparseable value: not local.
        blocked(.press(ref: 2), snap(chrome, "Google Chrome", [Target(ref: 1, role: "TextField", label: "Address", value: "http://localhost/"), next]))
        blocked(.press(ref: 2), snap(chrome, "Google Chrome", [bar("not a url at all ::"), web, next]))
        // Explicit context beats the snapshot.
        blocked(.press(ref: 2), s, GuardContext(pageURL: "https://evil.com"))
    }

    func testSpotifyPressLimited() {
        let c = GuardContext(pageURL: "https://open.spotify.com/playlist/abc")
        let t = [btn(1, "Play"), btn(2, "Pause"), btn(3, "Your Library", role: "Link"), btn(4, "Playlist: Chill", role: "Link"),
                 btn(5, "Add to Liked Songs"), btn(6, "Follow"), btn(7, "Create playlist"), btn(8, "Share"), btn(9, "Settings"),
                 btn(10, "Remove from playlist"), btn(11, "Save to Your Library")]
        let s = snap(chrome, "Google Chrome", t)
        // Only the play controls (DECISIONS, safety 2026-12-20: play/pause/next/previous/shuffle); links such as
        // "Your Library" or a playlist are not pressed in safe mode.
        for r in [1, 2] { allowed(.press(ref: r), s, c) }
        for r in [3, 4, 5, 6, 7, 8, 9, 10, 11] { blocked(.press(ref: r), s, c) }
        blocked(.typeText(text: "song"), s, c)
        // Same label on another site is blocked.
        blocked(.press(ref: 1), s, GuardContext(pageURL: "https://open.spotify.com.evil.com/"))
    }

    // 5. recipients
    func testMailRecipients() {
        XCTAssertTrue(HardGuard.mailRecipientsAllowed(["a@example.invalid", "B.C+x@EXAMPLE.INVALID", "Test <t@example.invalid>"]))
        XCTAssertTrue(HardGuard.mailRecipientsAllowed([]))
        for bad in [["a@example.com"], ["a@example.invalid", "x@gmail.com"], ["a@example.invalid, x@gmail.com"],
                    ["x@gmail.com,a@example.invalid"], ["a@example.invalid;x@y.com"], ["@example.invalid"], [""],
                    ["a@b@example.invalid"], ["a@evil.example.invalid"], ["a@example.invalid.com"], ["a example@example.invalid"],
                    ["x@gmail.com <a@example.invalid>x"], ["<a@example.invalid>, <b@y.com>"]] {
            XCTAssertFalse(HardGuard.mailRecipientsAllowed(bad), "\(bad)")
        }
    }

    // 6. reasons
    func testEveryBlockReasonStartsWithPrefix() {
        let actions: [Action] = [.mailSend, .keyCombo(keys: "cmd+delete"), .press(ref: 1), .typeText(text: "x"), .scroll(direction: .up, amount: 1, ref: nil)]
        for a in actions { blocked(a, snap("com.tinyspeck.slackmacgap", "Slack", [btn(1, "OK")])) }
    }

    // Review safety-actions.md, findings 1 and 2: the guard judges the canonical strokes of the shared parser.
    func testEverySpellingOfDeleteReturnAndSpaceIsBlocked() {
        let finderSel = snap(finder, "Finder", [Target(ref: 1, role: "Row", label: "doc.pdf", isSelected: true)])
        for k in ["⌘⌫", "Command-Delete", "cmd delete", "cmd+back", "cmd+backspace", "cmd+delete, escape", "cmd+delete then escape",
                  "cmd+a, cmd+delete", "⌘+⌫", "command+del", "cmd+forwarddelete", "⌘⇧⌫", "delete", "back", "⌫", "backspace", "fwddelete"] {
            blocked(.keyCombo(keys: k), finderSel); blocked(.keyCombo(keys: k), snap(textEdit, "TextEdit", title: "Untitled"))
        }
        for k in ["⌘↩", "cmd+ret", "⌘⇧d", "cmd+shift+D", "Command-Return", "cmd enter", "ret", "return", "Enter", "↩", "keypadenter"] {
            for b in ["com.apple.mail", "com.apple.MobileSMS", textEdit, safari, finder] { blocked(.keyCombo(keys: k), snap(b, "App")) }
        }
        let toggle = snap(settings, "System Settings", [Target(ref: 3, role: "Switch", label: "Bluetooth", isFocused: true)])
        for k in ["spacebar", "space", "tab, space", "tab", "return", "⇥"] { blocked(.keyCombo(keys: k), toggle) }
    }

    func testKeyCombosThatDoNotParseCleanlyOrHoldSeveralChordsAreBlocked() {
        let s = snap(textEdit, "TextEdit", title: "Untitled")
        for k in ["", " ", "gibberish", "cmd+", "cmd+nokey", "cmd+a, cmd+c", "cmd+a then cmd+c", "a b c d", "cmd+shift"] {
            blocked(.keyCombo(keys: k), s)
        }
        allowed(.keyCombo(keys: "cmd+a"), s); allowed(.keyCombo(keys: "⌘A"), s); allowed(.keyCombo(keys: "Command-C"), s)
    }

    func testFinderCombosAreAllowlistedNotDenylisted() {
        let s = snap(finder, "Finder", [Target(ref: 1, role: "Row", label: "doc.pdf", isSelected: true)])
        for k in ["cmd+v", "ctrl+cmd+a", "cmd+z", "cmd+shift+z", "cmd+opt+v", "cmd+x", "cmd+d", "cmd+s", "cmd+shift+n", "cmd+o",
                  "cmd+down", "return", "tab", "space", "cmd+l", "cmd+e", "cmd+k", "ctrl+cmd+n", "cmd+i", "cmd+y", "cmd+shift+delete"] {
            blocked(.keyCombo(keys: k), s)
            blocked(.keyCombo(keys: k), s, GuardContext(path: "/Users/x/Documents/doc.pdf"))
        }
        for k in ["left", "up", "shift+down", "alt+right", "escape", "cmd+c", "cmd+f", "cmd+a", "cmd+[", "cmd+]", "cmd+up", "cmd+1", "cmd+4",
                  "cmd+n", "cmd+w", "pagedown"] { allowed(.keyCombo(keys: k), s) }
        // Inside the fixture path: open, new folder and Return for renaming; still never paste, undo, move, duplicate or trash.
        let scratch = GuardContext(path: "/Users/x/development/vector/app/tmp/fx/doc.pdf")
        for k in ["cmd+o", "cmd+down", "return", "cmd+shift+n"] { allowed(.keyCombo(keys: k), s, scratch) }
        for k in ["cmd+v", "cmd+opt+v", "cmd+z", "cmd+d", "ctrl+cmd+a", "cmd+x", "cmd+delete", "tab", "space"] { blocked(.keyCombo(keys: k), s, scratch) }
    }

    func testTypedNewlineIsAReturnPress() {
        blocked(.typeText(text: "a\n"), snap(chrome, "Google Chrome"), GuardContext(pageURL: "http://localhost/"))
        blocked(.typeText(text: "a\n"), snap(finder, "Finder"))
        blocked(.typeText(text: "a\n"), snap(textEdit, "TextEdit", title: "Notes.txt"))
        allowed(.typeText(text: "a\nb"), snap(textEdit, "TextEdit", title: "Untitled"))
    }

    // Narrow allowances the test suites rely on.
    func testFinderGetInfoOnlyInsideFixturePath() {
        let s = snap(finder, "Finder", [Target(ref: 1, role: "Row", label: "doc.pdf", isSelected: true)])
        allowed(.keyCombo(keys: "cmd+i"), s, GuardContext(path: "/Users/x/development/vector/app/tmp/fx/doc.pdf"))
        allowed(.keyCombo(keys: "⌘I"), s, GuardContext(path: "/Users/x/development/vector/app/tmp/fx/doc.pdf"))
        blocked(.keyCombo(keys: "cmd+i"), s, GuardContext(path: "/Users/x/Documents/doc.pdf"))
        blocked(.keyCombo(keys: "cmd+i"), s)
        blocked(.keyCombo(keys: "cmd+opt+i"), s, GuardContext(path: "/Users/x/development/vector/app/tmp/fx/doc.pdf"))
    }

    func testTextEditReturnOnlyInEditableDocumentText() {
        let area = Target(ref: 1, role: "TextArea", label: "text", isFocused: true)
        let tmp = GuardContext(path: "/Users/x/development/vector/app/tmp/doc.txt")
        for k in ["return", "enter", "ret", "↩"] {
            allowed(.keyCombo(keys: k), snap(textEdit, "TextEdit", title: "Untitled", [area]))
            allowed(.keyCombo(keys: k), snap(textEdit, "TextEdit", title: "Notes.txt", [area]), tmp)
            // A titled real document: refused.
            blocked(.keyCombo(keys: k), snap(textEdit, "TextEdit", title: "Notes.txt", [area]))
            blocked(.keyCombo(keys: k), snap(textEdit, "TextEdit", title: "Notes.txt", [area]), GuardContext(path: "/Users/x/Documents/Notes.txt"))
            // Save sheet over an untitled document, or focus on a button / field: refused.
            blocked(.keyCombo(keys: k), snap(textEdit, "TextEdit", title: "Untitled",
                                             [area, Target(ref: 2, role: "Sheet", label: "Save")]))
            blocked(.keyCombo(keys: k), snap(textEdit, "TextEdit", title: "Untitled",
                                             [Target(ref: 3, role: "Button", label: "Save", isFocused: true)]))
            blocked(.keyCombo(keys: k), snap(textEdit, "TextEdit", title: "Untitled",
                                             [Target(ref: 4, role: "TextField", label: "Save As", isFocused: true)]))
            blocked(.keyCombo(keys: k), snap(textEdit, "TextEdit", title: "Untitled", [Target(ref: 5, role: "TextArea", label: "text")]))
        }
        blocked(.keyCombo(keys: "cmd+return"), snap(textEdit, "TextEdit", title: "Untitled", [area]))
    }
}
