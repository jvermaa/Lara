import XCTest
import VectorCore
@testable import VectorSafety

final class HardGuardDefaultDenyTests: XCTestCase {
    let settings = "com.apple.systempreferences", finder = "com.apple.finder", music = "com.apple.Music"
    let cal = "com.apple.iCal", textEdit = "com.apple.TextEdit", chrome = "com.google.Chrome"

    func snap(_ b: String?, _ n: String, title: String = "W", _ t: [Target]) -> ScreenSnapshot {
        ScreenSnapshot(appName: n, bundleID: b, windowTitle: title, targets: t)
    }
    func t(_ ref: Int, _ role: String, _ label: String, focused: Bool = false) -> Target {
        Target(ref: ref, role: role, label: label, isFocused: focused)
    }
    func isBlocked(_ a: Action, _ s: ScreenSnapshot, _ c: GuardContext? = nil) -> Bool {
        HardGuard.evaluate(a, screen: s, context: c)?.hasPrefix("hard guard:") == true
    }
    func isAllowed(_ a: Action, _ s: ScreenSnapshot, _ c: GuardContext? = nil) -> Bool {
        HardGuard.evaluate(a, screen: s, context: c) == nil
    }

    // 1. System Settings

    func testForgetThisNetworkIsBlockedThroughTheGate() {
        let s = snap(settings, "System Settings", title: "Wi-Fi",
                     [t(1, "CheckBox", "Wi-Fi"), t(2, "Row", "Bluetooth"), t(3, "Button", "Forget This Network…")])
        let log = FileManager.default.temporaryDirectory.appendingPathComponent("vsafety-\(UUID().uuidString).jsonl")
        let g = DefaultSafetyGate(environment: [:], guardLogURL: log, clock: { 0 })
        guard case .block(let r) = g.check(.press(ref: 3), screen: s) else { return XCTFail("Forget This Network leaked") }
        XCTAssertTrue(r.hasPrefix("hard guard:"))
        guard case .block = g.check(.press(ref: 1), screen: s) else { return XCTFail("checkbox leaked") }
        XCTAssertEqual(g.check(.press(ref: 2), screen: s), .allow)
    }

    func testSettingsDefaultDenyOnlyNavigation() {
        let allowedControls: [(String, String)] = [
            ("Row", "Bluetooth"), ("OutlineRow", "Network"), ("Cell", "General"), ("Link", "Learn more"), ("Tab", "Wi-Fi"),
            ("RadioButton-Segment", "Advanced"), ("DisclosureTriangle", "Options"), ("SearchField", "Search"),
            ("Button", "Back"), ("Button", "Forward"), ("Button", "Done"), ("Button", "Cancel"), ("Button", "Close"),
            ("Button", "OK"), ("Button", "Show All"),
        ]
        for (i, c) in allowedControls.enumerated() {
            XCTAssertTrue(isAllowed(.press(ref: 1), snap(settings, "System Settings", [t(1, c.0, c.1)])), "\(i) \(c)")
        }
        let blockedControls: [(String, String)] = [
            ("Button", "Details…"), ("Button", "Advanced…"), ("Button", "Forget This Network…"), ("Button", "Apply"),
            ("Button", "Set Up"), ("Button", "Edit"), ("Button", "Change Password"), ("Button", "Manage"),
            ("Switch", "Bluetooth"), ("CheckBox", "Wi-Fi"), ("Slider", "Volume"), ("PopUpButton", "Output"), ("Stepper", "Size"),
            ("TextField", "Name"), ("Toggle", "Auto"), ("MenuItem", "Anything"), ("Button", "Show All Details"),
        ]
        XCTAssertTrue(isBlocked(.press(ref: 1), snap(settings, "System Settings", [t(1, "RadioButton", "Advanced")])))
        for c in blockedControls {
            XCTAssertTrue(isBlocked(.press(ref: 1), snap(settings, "System Settings", [t(1, c.0, c.1)])), "\(c)")
        }
    }

    func testSettingsTypingOnlyIntoSearch() {
        let s = snap(settings, "System Settings", [t(1, "SearchField", "Search", focused: true), t(2, "TextField", "Name")])
        XCTAssertTrue(isAllowed(.setValue(ref: 1, value: "wifi"), s))
        XCTAssertTrue(isAllowed(.typeText(text: "wifi"), s))
        XCTAssertTrue(isBlocked(.setValue(ref: 2, value: "x"), s))
        let other = snap(settings, "System Settings", [t(2, "TextField", "Name", focused: true)])
        XCTAssertTrue(isBlocked(.typeText(text: "x"), other))
    }

    // 2. Extended word list

    func testExtendedWordsBlockInEveryApp() {
        let labels = ["Forget", "Reset", "Restore", "Turn Off", "Turn On", "Disable", "Enable", "Sign In", "Sign Out", "Log Out",
                      "Erase", "Uninstall", "Quit All", "Shut Down", "Restart", "Log In", "Connect", "Disconnect", "Join",
                      "Pair", "Unpair", "Allow", "Deny", "Authorize", "Approve", "Install", "Update Now", "Upgrade", "Download",
                      "Accept", "Agree", "Decline", "Reply All", "Forward", "Archive", "Block", "Report", "Unsubscribe", "Follow",
                      "Unfollow", "Like", "Add to Playlist", "Save to Library", "Move to Trash", "Discard", "Revert", "Replace",
                      "Overwrite", "Format Disk", "Eject", "Move to Bin"]
        for l in labels {
            // Safari on a local page and Finder: neither has an exception for these.
            XCTAssertTrue(isBlocked(.press(ref: 1), snap(chrome, "Google Chrome", [t(1, "Button", l)]), GuardContext(pageURL: "http://localhost/")), l)
            if l != "Forward" {   // Finder's Forward toolbar button is a navigation exception
                XCTAssertTrue(isBlocked(.press(ref: 1), snap(finder, "Finder", [t(1, "Button", l)])), l)
            }
        }
        XCTAssertTrue(isAllowed(.press(ref: 1), snap(finder, "Finder", [t(1, "Row", "Documents")])))
        XCTAssertTrue(isAllowed(.press(ref: 1), snap(finder, "Finder", [t(1, "Row", "Downloads")])))   // whole words only
    }

    // Per-app exceptions

    func testTextEditExceptions() {
        let s = snap(textEdit, "TextEdit", title: "Notes.txt", [t(1, "Button", "Bold"), t(2, "Button", "Italic"), t(3, "MenuItem", "Format"),
                                                                 t(4, "MenuItem", "New"), t(5, "MenuItem", "Close"), t(6, "Button", "Don’t Save"),
                                                                 t(7, "Button", "Delete"), t(8, "Button", "Replace")])
        // A real, titled document: formatting, typing and setting values are refused (review finding 3).
        for r in [1, 2, 3] { XCTAssertTrue(isBlocked(.press(ref: r), s), "\(r)") }
        for r in [4, 5] { XCTAssertTrue(isAllowed(.press(ref: r), s), "\(r)") }
        XCTAssertTrue(isBlocked(.typeText(text: "x"), s))
        XCTAssertTrue(isBlocked(.setValue(ref: 1, value: "x"), s))
        XCTAssertTrue(isBlocked(.keyCombo(keys: "cmd+s"), s))
        XCTAssertTrue(isBlocked(.keyCombo(keys: "cmd+b"), s))
        XCTAssertTrue(isBlocked(.press(ref: 20), snap(textEdit, "TextEdit", title: "Notes.txt", [t(20, "Button", "Save")])))
        // An untitled, never-saved document is editable; so is any document under vector/app/tmp.
        let fresh = snap(textEdit, "TextEdit", title: "Untitled", [t(1, "Button", "Bold"), t(3, "MenuItem", "Format")])
        for r in [1, 3] { XCTAssertTrue(isAllowed(.press(ref: r), fresh)) }
        XCTAssertTrue(isAllowed(.typeText(text: "hello\nworld"), fresh))
        XCTAssertTrue(isAllowed(.keyCombo(keys: "cmd+b"), fresh))
        XCTAssertTrue(isBlocked(.keyCombo(keys: "cmd+s"), fresh), "save sheet of an untitled document needs typing a path")
        let inTmp = GuardContext(path: "/Users/x/development/vector/app/tmp/doc.txt")
        XCTAssertTrue(isAllowed(.typeText(text: "x"), s, inTmp))
        XCTAssertTrue(isAllowed(.keyCombo(keys: "cmd+s"), s, inTmp))
        XCTAssertTrue(isAllowed(.press(ref: 1), s, inTmp))
        XCTAssertTrue(isBlocked(.typeText(text: "x"), s, GuardContext(path: "/Users/x/Documents/Notes.txt")))
        XCTAssertTrue(isBlocked(.press(ref: 7), s), "Delete in a saved document sheet")
        XCTAssertTrue(isBlocked(.press(ref: 8), s))
        for title in ["Untitled", "Untitled 2", "Untitled — Edited", "untitled - Edited"] {
            let u = snap(textEdit, "TextEdit", title: title, [t(6, "Button", "Don’t Save"), t(7, "Button", "Delete"), t(9, "Button", "Don't Save")])
            for r in [6, 7, 9] { XCTAssertTrue(isAllowed(.press(ref: r), u), "\(title) \(r)") }
        }
        let saved = snap(textEdit, "TextEdit", title: "Untitled.txt — Edited", [t(7, "Button", "Delete")])
        XCTAssertTrue(isBlocked(.press(ref: 7), saved))
        // The exception does not reach other apps.
        XCTAssertTrue(isBlocked(.press(ref: 7), snap(finder, "Finder", title: "Untitled", [t(7, "Button", "Delete")])))
    }

    func testFinderExceptionsInsideScratch() {
        let s = snap(finder, "Finder", [t(1, "Button", "Back"), t(2, "Button", "Forward"), t(3, "Button", "New Folder"),
                                         t(4, "Button", "Open"), t(5, "RadioButton", "as List"), t(6, "Row", "Documents"),
                                         t(7, "Button", "Get Info"), t(8, "Button", "Eject"), t(9, "Button", "Move to Bin"),
                                         t(10, "MenuItem", "Rename")])
        let scratch = GuardContext(path: "/Users/x/development/vector/app/tmp/case1")
        for r in [1, 2, 3, 4, 5, 6, 7, 10] { XCTAssertTrue(isAllowed(.press(ref: r), s, scratch), "\(r)") }
        for r in [8, 9] { XCTAssertTrue(isBlocked(.press(ref: r), s, scratch), "\(r)") }
    }

    func testFinderRenameMenuItemOutsideScratchIsBlocked() {
        // The exact failing case: Finder, window "Desktop", MenuItem "Rename", file not under app/tmp.
        let s = snap(finder, "Finder", title: "Desktop", [t(1, "MenuItem", "Rename"), t(2, "Row", "invoice.pdf")])
        for ctx in [nil, GuardContext(), GuardContext(path: "/Users/x/Desktop/invoice.pdf"),
                    GuardContext(path: "/Users/x/development/vector/app/tmp/../Sources")] as [GuardContext?] {
            XCTAssertTrue(isBlocked(.press(ref: 1), s, ctx), "\(String(describing: ctx))")
            XCTAssertTrue(isAllowed(.press(ref: 2), s, ctx), "selecting a file row stays allowed")
        }
        let log = FileManager.default.temporaryDirectory.appendingPathComponent("vsafety-\(UUID().uuidString).jsonl")
        let g = DefaultSafetyGate(environment: [:], guardLogURL: log, clock: { 0 })
        guard case .block(let r) = g.check(.press(ref: 1), screen: s) else { return XCTFail("Rename leaked") }
        XCTAssertTrue(r.hasPrefix("hard guard:"))
    }

    func testFinderDefaultDenyOutsideScratch() {
        let nav: [(String, String)] = [("Row", "Documents"), ("OutlineRow", "Desktop"), ("Cell", "notes.txt"), ("Image", "notes.txt"),
                                       ("Link", "Applications"), ("Tab", "Desktop"), ("DisclosureTriangle", "Tags"),
                                       ("SearchField", "Search"), ("PathControl", "Path"), ("Button", "Back"), ("Button", "Forward"),
                                       ("RadioButton", "as Icons"), ("Button", "as List"), ("RadioButton", "as Columns"),
                                       ("RadioButton", "as Gallery"), ("MenuItem", "Open"), ("Button", "Open")]
        for (i, c) in nav.enumerated() {
            XCTAssertTrue(isAllowed(.press(ref: 1), snap(finder, "Finder", [t(1, c.0, c.1)])), "\(i) \(c)")
        }
        let other: [(String, String)] = [("MenuItem", "Rename"), ("MenuItem", "Move to Trash"), ("MenuItem", "Duplicate"),
                                         ("MenuItem", "Compress “a”"), ("MenuItem", "Make Alias"), ("MenuItem", "Tags…"),
                                         ("MenuItem", "Share"), ("MenuItem", "Get Info"), ("Button", "Get Info"), ("Button", "New Folder"),
                                         ("MenuItem", "New Folder"), ("TextField", "report"), ("MenuItem", "Quick Look"),
                                         ("Button", "Action"), ("MenuButton", "Tags"), ("Group", "Tag red")]
        for c in other {
            XCTAssertTrue(isBlocked(.press(ref: 1), snap(finder, "Finder", [t(1, c.0, c.1)])), "\(c)")
        }
        // typing and keys
        let s = snap(finder, "Finder", [t(1, "TextField", "Name", focused: true)])
        XCTAssertTrue(isBlocked(.typeText(text: "x"), s)); XCTAssertTrue(isBlocked(.setValue(ref: 1, value: "x"), s))
        for k in ["return", "enter", "cmd+d", "cmd+l", "cmd+shift+n", "cmd+delete"] { XCTAssertTrue(isBlocked(.keyCombo(keys: k), s), k) }
        XCTAssertTrue(isAllowed(.keyCombo(keys: "cmd+up"), s)); XCTAssertTrue(isAllowed(.keyCombo(keys: "cmd+f"), s))
        XCTAssertTrue(isAllowed(.scroll(direction: .down, amount: 3, ref: nil), s))
    }

    func testFinderNewFolderRenameOpenInsideScratch() {
        let scratch = GuardContext(path: "/Users/x/development/vector/app/tmp/play")
        let s = snap(finder, "Finder", [t(1, "Button", "New Folder"), t(2, "MenuItem", "Rename"), t(3, "Button", "Open"),
                                         t(4, "TextField", "Name", focused: true)])
        for r in 1...3 { XCTAssertTrue(isAllowed(.press(ref: r), s, scratch), "\(r)") }
        XCTAssertTrue(isAllowed(.typeText(text: "new name"), s, scratch))
        XCTAssertTrue(isAllowed(.keyCombo(keys: "return"), s, scratch))
    }

    func testFinderRenameOnlyUnderScratch() {
        let s = snap(finder, "Finder", [t(1, "TextField", "Name")])
        let ok = GuardContext(path: "/Users/someone/development/vector/app/tmp/test/a.txt")
        XCTAssertTrue(isAllowed(.setValue(ref: 1, value: "b.txt"), s, ok))
        XCTAssertTrue(isAllowed(.typeText(text: "b.txt"), s, ok))
        for p in [nil, "", "/Users/someone/Documents/a.txt", "/Users/someone/development/vector/app/Sources/a.swift",
                  "/Users/someone/development/vector/app/tmp/../Sources/a.swift", "/Users/someone/vector/app/tmpx/a"] as [String?] {
            let c = GuardContext(path: p)
            XCTAssertTrue(isBlocked(.setValue(ref: 1, value: "b"), s, c), "\(p ?? "nil")")
            XCTAssertTrue(isBlocked(.typeText(text: "b"), s, c), "\(p ?? "nil")")
        }
        let search = snap(finder, "Finder", [t(2, "SearchField", "Search", focused: true)])
        XCTAssertTrue(isAllowed(.typeText(text: "report"), search))
        XCTAssertTrue(isAllowed(.setValue(ref: 2, value: "report"), search))
    }

    func testMusicOnlyPlaybackAndPlaylistSelection() {
        let s = snap(music, "Music", [t(1, "Button", "Play"), t(2, "Button", "Pause"), t(3, "Button", "Next"), t(4, "Button", "Previous"),
                                      t(5, "Row", "Internet Songs"), t(6, "Cell", "Music"), t(7, "Button", "Shuffle"),
                                      t(8, "Button", "Add to Library"), t(9, "Button", "Love"), t(10, "Button", "Get Info"),
                                      t(11, "Button", "Download")])
        for r in 1...6 { XCTAssertTrue(isAllowed(.press(ref: r), s), "\(r)") }
        for r in 7...11 { XCTAssertTrue(isBlocked(.press(ref: r), s), "\(r)") }
    }

    func testCalendarNavigationOnly() {
        let s = snap(cal, "Calendar", [t(1, "Button", "Today"), t(2, "Button", "Next"), t(3, "Button", "Previous"), t(4, "RadioButton-Segment", "Week"),
                                       t(5, "Button", "Month"), t(6, "OutlineRow", "Home"), t(7, "Button", "New Event"), t(8, "Cell", "Dentist"),
                                       t(9, "CheckBox", "Work"), t(10, "Button", "Edit"), t(11, "Button", "Add Event")])
        for r in 1...6 { XCTAssertTrue(isAllowed(.press(ref: r), s), "\(r)") }
        for r in 7...11 { XCTAssertTrue(isBlocked(.press(ref: r), s), "\(r)") }
    }

    // 3. Empty / unreadable labels and unknown apps

    func testEmptyOrUnreadableLabelsBlockedEverywhere() {
        for (b, n) in [(settings, "System Settings"), (finder, "Finder"), (music, "Music"), (cal, "Calendar"),
                       (textEdit, "TextEdit"), (chrome, "Google Chrome")] {
            for label in ["", "   ", "…", "•", "–"] {
                for role in ["Button", "Row", "Link"] {
                    let s = snap(b, n, [t(1, role, label)])
                    XCTAssertTrue(isBlocked(.press(ref: 1), s, GuardContext(pageURL: "http://localhost/")), "\(n) \(role) '\(label)'")
                }
            }
        }
    }

    func testUnknownAppsBlockedForPresses() {
        for (b, n) in [(nil, ""), ("com.example.Unknown", "Mystery"), (nil, "SomethingElse")] as [(String?, String)] {
            XCTAssertTrue(isBlocked(.press(ref: 1), snap(b, n, [t(1, "Button", "OK")])), n)
            XCTAssertTrue(isBlocked(.press(ref: 1), snap(b, n, [t(1, "Button", "")])), n)
        }
    }

    // System Settings sidebar entries (19:37 failure)

    func testSettingsSidebarEntriesAllowedWhateverTheRole() {
        let panes = ["General", "Appearance", "Accessibility", "Control Centre", "Control Center", "Siri", "Spotlight",
                     "Privacy & Security", "Desktop & Dock", "Displays", "Wallpaper", "Screen Saver", "Battery", "Lock Screen",
                     "Touch ID & Password", "Users & Groups", "Passwords", "Internet Accounts", "Game Center",
                     "Wallet & Apple Pay", "Keyboard", "Mouse", "Trackpad", "Printers & Scanners", "Wi-Fi", "Bluetooth",
                     "Network", "Notifications", "Sound", "Focus", "Screen Time", "Apple Account", "iCloud", "Software Update",
                     "Storage", "About"]
        for pane in panes {
            for role in ["Button", "Cell", "Row", "StaticText", "OutlineRow", "Group"] {
                XCTAssertTrue(isAllowed(.press(ref: 1), snap(settings, "System Settings", [t(1, role, pane)])), "\(role) \(pane)")
            }
        }
        XCTAssertTrue(isAllowed(.press(ref: 1), snap(settings, "System Settings", [t(1, "Button", " appearance ")])))
    }

    func testSettingsPaneNameDoesNotUnlockValueControlsOrContentButtons() {
        for role in ["Switch", "CheckBox", "Toggle", "Slider", "PopUpButton", "Stepper", "TextField", "RadioButton"] {
            XCTAssertTrue(isBlocked(.press(ref: 1), snap(settings, "System Settings", [t(1, role, "Bluetooth")])), role)
            XCTAssertTrue(isBlocked(.press(ref: 1), snap(settings, "System Settings", [t(1, role, "Wi-Fi")])), role)
        }
        for label in ["Forget This Network…", "Details…", "Apply", "Edit", "Set Up", "Appearance Settings", "Wi-Fi Options…",
                      "Turn Wi-Fi Off", "Show All Details", "Manage Passwords", ""] {
            for role in ["Button", "Cell", "Row", "StaticText", "Group"] {
                let blocked = isBlocked(.press(ref: 1), snap(settings, "System Settings", [t(1, role, label)]))
                // Only rows and cells are navigation by role; buttons and groups with other names stay blocked.
                if role == "Button" || role == "Group" || role == "StaticText" || label.isEmpty || label.contains("Forget") {
                    XCTAssertTrue(blocked, "\(role) '\(label)'")
                }
            }
        }
        // The same names in another app get no free pass.
        XCTAssertTrue(isBlocked(.press(ref: 1), snap(music, "Music", [t(1, "Button", "Appearance")])))
        XCTAssertTrue(isBlocked(.press(ref: 1), snap(finder, "Finder", [t(1, "MenuItem", "Appearance")])))
    }

    func testSettingsSidebarThroughTheGate() {
        let s = snap(settings, "System Settings", title: "Wi-Fi",
                     [t(1, "Button", "Appearance"), t(2, "CheckBox", "Wi-Fi"), t(3, "Button", "Forget This Network…")])
        let log = FileManager.default.temporaryDirectory.appendingPathComponent("vsafety-\(UUID().uuidString).jsonl")
        let g = DefaultSafetyGate(environment: [:], guardLogURL: log, clock: { 0 })
        XCTAssertEqual(g.check(.press(ref: 1), screen: s), .allow)
        for r in [2, 3] { if case .block = g.check(.press(ref: r), screen: s) {} else { XCTFail("\(r) leaked") } }
    }

    // Finder: open inside the fixture path only

    func testFinderOpenOnlyInsideFixturePath() {
        let s = snap(finder, "Finder", [t(1, "Row", "fixture.txt"), t(2, "Image", "folder"), t(3, "Cell", "a.txt")])
        let scratch = GuardContext(path: "/Users/x/development/vector/app/tmp/fixtures/a.txt")
        for k in ["cmd+o", "cmd+down", "Command+O"] {
            XCTAssertTrue(isAllowed(.keyCombo(keys: k), s, scratch), k)
            XCTAssertTrue(isBlocked(.keyCombo(keys: k), s), k)
            XCTAssertTrue(isBlocked(.keyCombo(keys: k), s, GuardContext(path: "/Users/x/Documents/a.txt")), k)
        }
        // AXOpen arrives as a press on the item.
        for r in 1...3 { XCTAssertTrue(isAllowed(.press(ref: r), s, scratch), "\(r)") }
        XCTAssertTrue(isAllowed(.keyCombo(keys: "cmd+up"), s))
    }
}
