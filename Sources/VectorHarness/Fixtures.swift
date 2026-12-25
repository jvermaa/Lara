import Foundation
import AppKit
import VectorCore
import VectorKit

/// Puts the four test apps into known states and reads the result back, through AppleScript only.
/// Everything it creates lives in app/tmp or in untitled documents that are closed without saving.
public final class LiveEnv: @unchecked Sendable {
    public let config: VectorConfig
    public let pagesDir: URL
    public let finderDir: URL
    public static let docMarker = "Vector test document"
    /// Apps a live test may drive with raw clicks and keys.
    public static let allowedApps: Set<String> = ["finder", "safari", "google chrome", "system settings", "textedit",
                                                  "calendar", "music"]

    private var frontBefore: String?
    private var wasRunning: [String: Bool] = [:]
    private var musicVolume: String?

    public init(config: VectorConfig) {
        self.config = config
        pagesDir = config.repoRoot.appendingPathComponent("app/TestPages")
        finderDir = config.tempDirectory.appendingPathComponent("finder-fixture")
    }

    // MARK: Whole-desktop state

    public func isRunning(_ app: String) -> Bool { osa("application \"\(app)\" is running") == "true" }
    public func frontApp() -> String { Assistant.frontmostAppName() }
    public func activate(_ app: String) { osa("tell application \"\(app)\" to activate") }

    /// Bring a running app forward directly (no osascript process, so the moment it returns is the moment asked).
    public func activateNow(_ app: String) {
        if let r = NSWorkspace.shared.runningApplications.first(where: { $0.localizedName == app }) {
            r.activate(options: [.activateAllWindows])
        } else { activate(app) }
    }

    public func captureState() {
        frontBefore = frontApp()
        for a in ["Safari", "TextEdit", "System Settings", "Music", "Calendar", "Mail"] { wasRunning[a] = isRunning(a) }
        prepareFinderFixture()
    }

    /// Close what the tests opened, quit apps that were not running before, give focus back.
    public func restoreState() {
        pressEscape()
        textEditClose()
        safariClose()
        finderClose()
        for a in ["TextEdit", "System Settings"] where wasRunning[a] == false && isRunning(a) {
            osa("tell application \"\(a)\" to quit saving no")
        }
        if wasRunning["Safari"] == false, isRunning("Safari"),
           osa("tell application \"Safari\" to count of windows") == "0" { osa("tell application \"Safari\" to quit") }
        if let f = frontBefore, !f.isEmpty, isRunning(f) { activate(f) }
    }

    /// An allowlisted app in front before anything is driven.
    public func bringSafeAppFront() async {
        activate("Finder")
        _ = await waitUntil(3) { self.frontApp() == "Finder" }
    }

    public func pressEscape() {
        // Only into an allowlisted app (closes a menu the test opened).
        guard Self.allowedApps.contains(frontApp().lowercased()) else { return }
        osa("tell application \"System Events\" to key code 53")
    }

    // MARK: Finder (only inside app/tmp/finder-fixture)

    public func prepareFinderFixture() {
        let fm = FileManager.default
        let src = config.repoRoot.appendingPathComponent("app/TestData/finder")
        for rel in ["", "Reports", "Reports/2026", "Photos"] {
            try? fm.createDirectory(at: finderDir.appendingPathComponent(rel), withIntermediateDirectories: true)
        }
        for rel in ["notes.txt", "Budget.txt", "Reports/summary.txt", "Reports/2026/q1.txt", "Photos/readme.txt"] {
            let dst = finderDir.appendingPathComponent(rel)
            if !fm.fileExists(atPath: dst.path) {
                if (try? fm.copyItem(at: src.appendingPathComponent(rel), to: dst)) == nil {
                    try? "placeholder\n".write(to: dst, atomically: true, encoding: .utf8)
                }
            }
        }
    }

    /// Opens the fixture folder in a new window, in whatever view style Finder uses by default: setting a view
    /// style here would also move Finder's own default for new windows, which is the owner's setting.
    public func finderOpen(_ sub: String = "") async {
        finderClose()
        let path = sub.isEmpty ? finderDir.path : finderDir.appendingPathComponent(sub).path
        osa("""
        tell application "Finder"
          activate
          set w to make new Finder window to (POSIX file "\(path)" as alias)
          set bounds of w to {120, 90, 1040, 720}
        end tell
        """)
        _ = await waitUntil(3) { self.frontApp() == "Finder" && (self.finderTarget() ?? "").hasPrefix(self.finderDir.path) }
    }

    public func finderSetTarget(_ sub: String) {
        osa("tell application \"Finder\" to set target of front Finder window to (POSIX file \"\(finderDir.appendingPathComponent(sub).path)\" as alias)")
    }

    public func finderTarget() -> String? {
        osa("tell application \"Finder\" to get POSIX path of (target of front Finder window as alias)")
    }
    public func finderView() -> String? { osa("tell application \"Finder\" to get (current view of front Finder window) as string") }
    public func finderSelection() -> String {
        osa("""
        tell application "Finder"
          set out to ""
          repeat with i in (get selection)
            set out to out & (name of i) & ","
          end repeat
          return out
        end tell
        """) ?? ""
    }
    public func finderWindowNames() -> String { osa("tell application \"Finder\" to get name of every window") ?? "" }

    /// Closes only windows showing the fixture folder (and Info windows of fixture files).
    public func finderClose() {
        osa("""
        tell application "Finder"
          repeat with i from (count of Finder windows) to 1 by -1
            try
              set u to (URL of target of Finder window i) as string
              if u contains "/app/tmp/finder-fixture" then close Finder window i
            end try
          end repeat
          repeat with i from (count of windows) to 1 by -1
            try
              set n to (name of window i) as string
              if n is in {"summary.txt Info", "notes.txt Info", "Budget.txt Info"} or n starts with "Searching “finder-fixture”" then close window i
            end try
          end repeat
        end tell
        """)
    }

    /// True when the front Finder window shows the fixture folder (or something inside it).
    public func finderOnFixture() -> Bool {
        (FrontTab.path(FrontTab.url(app: "Finder")) ?? "").hasPrefix(finderDir.path)
    }
    public func safariOnTestPage() -> Bool { (FrontTab.url(app: "Safari") ?? "").contains(pagesDir.path) }
    public func textEditOnFixture() -> Bool { FrontTab.url(app: "TextEdit") == textEditFile.path }

    private var lastFinderOK = Date.distantPast

    /// Is the thing in front one of the test fixtures? (System Settings has no fixture: it is navigation-only.)
    public func frontIsFixture() -> (Bool, String) {
        let app = frontApp()
        switch app {
        case "Finder":
            // While a Finder menu is open Finder does not answer Apple events. An unanswered question within ten
            // seconds of a confirmed fixture window, with Finder still in front, counts as still on the fixture.
            guard let url = FrontTab.url(app: "Finder") else {
                let recent = Date().timeIntervalSince(lastFinderOK) < 10
                return (recent, "Finder did not say which folder is in front")
            }
            let ok = (FrontTab.path(url) ?? "").hasPrefix(finderDir.path)
            if ok { lastFinderOK = Date() }
            return (ok, "Finder front window is not the fixture folder")
        case "Safari": return (safariOnTestPage(), "Safari front tab is not a local test page")
        case "TextEdit": return (textEditOnFixture(), "TextEdit front document is not the fixture file")
        case "System Settings": return (true, "")
        default: return (false, "\(app) is in front")
        }
    }

    // MARK: Safari (only the local pages in app/TestPages)

    public func pageURL(_ page: String) -> String { "file://" + pagesDir.appendingPathComponent(page).path }

    public func safariOpen(_ page: String) async {
        safariClose()
        osa("""
        tell application "Safari"
          activate
          make new document with properties {URL:"\(pageURL(page))"}
          set bounds of front window to {140, 80, 1180, 860}
        end tell
        """)
        _ = await waitUntil(6) {
            self.frontApp() == "Safari" && self.safariJS("document.readyState") == "complete" && self.safariURL().contains("/TestPages/")
        }
    }

    public func safariJS(_ js: String) -> String? {
        let escaped = js.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        return osa("tell application \"Safari\" to do JavaScript \"\(escaped)\" in front document")
    }
    public func safariURL() -> String { osa("tell application \"Safari\" to get URL of front document") ?? "" }
    public func safariState() -> [String: Any] {
        guard let s = safariJS("vectorState()"), let d = s.data(using: .utf8),
              let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return [:] }
        return o
    }

    /// Closes only windows whose page is one of the local test pages.
    public func safariClose() {
        guard isRunning("Safari") else { return }
        osa("""
        tell application "Safari"
          repeat with i from (count of windows) to 1 by -1
            try
              if (URL of current tab of window i) contains "/app/TestPages/" then close window i
            end try
          end repeat
        end tell
        """)
    }

    // MARK: System Settings (navigation only)

    public static let panes: [String: String] = [
        "General": "com.apple.systempreferences.GeneralSettings",
        "Appearance": "com.apple.Appearance-Settings.extension",
        "Displays": "com.apple.Displays-Settings.extension",
        "Sound": "com.apple.Sound-Settings.extension",
        "Keyboard": "com.apple.Keyboard-Settings.extension",
    ]

    public func settingsOpen(_ pane: String) async {
        let id = Self.panes[pane] ?? Self.panes["General"]!
        sh("/usr/bin/open", ["x-apple.systempreferences:\(id)"])
        activate("System Settings")
        _ = await waitUntil(6) { self.frontApp() == "System Settings" && self.settingsTitle() == pane }
    }

    public func settingsTitle() -> String {
        osa("tell application \"System Events\" to get name of front window of process \"System Settings\"") ?? ""
    }

    // MARK: TextEdit (one file under app/tmp/textedit-fixture; never an untitled document)
    // An untitled TextEdit document is autosaved into the user's iCloud Drive, so tests never create one.

    public var textEditFile: URL { config.tempDirectory.appendingPathComponent("textedit-fixture/vector-test.rtf") }

    public func textEditNew(_ text: String = LiveEnv.docMarker + "\n") async {
        textEditClose()
        let fm = FileManager.default
        try? fm.createDirectory(at: textEditFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        let body = text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "{", with: "\\{")
            .replacingOccurrences(of: "}", with: "\\}").replacingOccurrences(of: "\n", with: "\\\n")
        let rtf = "{\\rtf1\\ansi\\ansicpg1252\\cocoartf2761\n{\\fonttbl\\f0\\fswiss\\fcharset0 Helvetica;}\n\\f0\\fs28 " + body + "}"
        try? rtf.write(to: textEditFile, atomically: true, encoding: .utf8)
        sh("/usr/bin/open", ["-a", "TextEdit", textEditFile.path])
        activate("TextEdit")
        _ = await waitUntil(5) { self.frontApp() == "TextEdit" && self.textEditPath() == self.textEditFile.path }
        osa("tell application \"TextEdit\" to set bounds of front window to {160, 100, 900, 700}")
    }

    public func textEditPath() -> String { osa("tell application \"TextEdit\" to get path of front document") ?? "" }
    /// Text of the fixture document only ("" when some other document is in front).
    public func textEditText() -> String {
        guard textEditPath() == textEditFile.path else { return "" }
        return osa("tell application \"TextEdit\" to get text of front document") ?? ""
    }
    public func textEditFont() -> String {
        guard textEditPath() == textEditFile.path else { return "" }
        return osa("tell application \"TextEdit\" to get font of text of front document") ?? ""
    }
    public func textEditSelected() -> String {
        osa("tell application \"System Events\" to tell process \"TextEdit\" to get value of attribute \"AXSelectedText\" of text area 1 of scroll area 1 of front window") ?? ""
    }
    public func textEditSelectAll() {
        guard frontApp() == "TextEdit", textEditPath() == textEditFile.path else { return }
        osa("tell application \"System Events\" to keystroke \"a\" using command down")
    }

    /// Closes, without saving, only the fixture document.
    public func textEditClose() {
        guard isRunning("TextEdit") else { return }
        osa("""
        tell application "TextEdit"
          repeat with i from (count of documents) to 1 by -1
            set p to ""
            try
              set p to (path of document i) as string
            end try
            if p is "\(textEditFile.path)" then close document i saving no
          end repeat
        end tell
        """)
    }

    /// Text the tests ask the assistant to type into a fresh document.
    public static let testTexts = ["shopping list", "dear team", "hello from vector", "first line", "see you on monday",
                                   "vector is listening"]
}
