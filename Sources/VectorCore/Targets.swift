import Foundation
import CoreGraphics

/// Which way of seeing the screen produced a target.
public enum TargetOrigin: String, Codable, Sendable {
    case accessibility, browser, textRecognition, vision
}

/// One thing on screen that can be acted on.
public struct Target: Codable, Equatable, Sendable {
    public var ref: Int
    public var role: String          // "Button", "TextField", "Link", "MenuItem", ... (no AX prefix)
    public var label: String
    public var value: String?
    public var frame: CGRect         // global screen coordinates, top-left origin
    public var origin: TargetOrigin
    public var isSecure: Bool        // secure text field: never read or typed into
    public var isFocused: Bool
    public var isSelected: Bool

    public init(ref: Int, role: String, label: String, value: String? = nil, frame: CGRect = .zero,
                origin: TargetOrigin = .accessibility, isSecure: Bool = false,
                isFocused: Bool = false, isSelected: Bool = false) {
        self.ref = ref; self.role = role; self.label = label; self.value = value; self.frame = frame
        self.origin = origin; self.isSecure = isSecure; self.isFocused = isFocused; self.isSelected = isSelected
    }

    /// The compact prompt line: `[ref] Role "label" =value (selected) *`
    public var compactLine: String {
        var s = "[\(ref)] \(role)"
        if !label.isEmpty { s += " \"\(label)\"" }
        if let v = value, !v.isEmpty, v != label { s += " =\(v)" }
        if isSelected { s += " (selected)" }
        if isFocused { s += " *" }
        return s
    }
}

/// Everything known about the screen at one moment.
public struct ScreenSnapshot: Codable, Equatable, Sendable {
    public var appName: String
    public var bundleID: String?
    public var pid: Int32?
    public var windowTitle: String
    public var menuTitle: String?    // title of the opened menu, if one is open
    public var targets: [Target]
    public var truncated: Bool       // the walk hit a cap; the list is incomplete
    public var capturedAt: Date
    /// How the list was read when not by plain accessibility, e.g. "ocr fallback: 3 labelled controls, 41 text lines".
    public var readNote: String?

    public init(appName: String, bundleID: String? = nil, pid: Int32? = nil, windowTitle: String,
                menuTitle: String? = nil, targets: [Target], truncated: Bool = false, capturedAt: Date = Date(),
                readNote: String? = nil) {
        self.appName = appName; self.bundleID = bundleID; self.pid = pid; self.windowTitle = windowTitle
        self.menuTitle = menuTitle; self.targets = targets; self.truncated = truncated; self.capturedAt = capturedAt
        self.readNote = readNote
    }

    public func target(ref: Int) -> Target? { targets.first { $0.ref == ref } }

    /// Header line plus one line per target, as sent to the model.
    public var compactText: String {
        var head = "App: \(appName) | Window: \(windowTitle)"
        if let m = menuTitle, !m.isEmpty { head += " | Menu open: \(m)" }
        if targets.contains(where: { $0.origin == .textRecognition }) { head += " | text read by screenshot (no controls exposed)" }
        return ([head] + targets.map(\.compactLine)).joined(separator: "\n")
    }
}

/// What changed between two snapshots. Always carries the window and menu titles.
public struct ScreenDelta: Codable, Equatable, Sendable {
    public var appName: String
    public var windowTitle: String
    public var menuTitle: String?
    public var added: [Target]
    public var removed: [Target]
    public var changed: [Target]     // same ref, new label/value/state
    public var isNewScreen: Bool     // app or window switched: treat `added` as the full screen

    public init(appName: String, windowTitle: String, menuTitle: String? = nil, added: [Target] = [],
                removed: [Target] = [], changed: [Target] = [], isNewScreen: Bool = false) {
        self.appName = appName; self.windowTitle = windowTitle; self.menuTitle = menuTitle
        self.added = added; self.removed = removed; self.changed = changed; self.isNewScreen = isNewScreen
    }

    public var isEmpty: Bool { added.isEmpty && removed.isEmpty && changed.isEmpty && !isNewScreen }

    /// `+` added, `-` removed, `~` changed, under a header with window and menu titles.
    public var compactText: String {
        var head = "App: \(appName) | Window: \(windowTitle)"
        if let m = menuTitle, !m.isEmpty { head += " | Menu open: \(m)" }
        if isNewScreen { head += " | new screen" }
        let lines = removed.map { "- " + $0.compactLine } + added.map { "+ " + $0.compactLine }
            + changed.map { "~ " + $0.compactLine }
        return ([head] + (lines.isEmpty && !isNewScreen ? ["(no changes)"] : lines)).joined(separator: "\n")
    }
}

/// Every way of seeing the screen implements this:
/// accessibility tree, browser script, text recognition, vision model.
public protocol TargetSource: AnyObject {
    var origin: TargetOrigin { get }
    /// Read the frontmost app's on-screen, enabled controls.
    func snapshot() async throws -> ScreenSnapshot
}

/// Watches the frontmost app and reports deltas as they happen.
public protocol ScreenWatcher: AnyObject {
    /// Latest known screen (kept current in the background).
    var current: ScreenSnapshot? { get }
    /// Begin observing focus, window and value changes. `onChange` gets each non-empty delta.
    func start(onChange: @escaping (ScreenDelta) -> Void) throws
    func stop()
    /// Force a re-read now and return the delta against the previous state.
    func refresh() async throws -> ScreenDelta
    /// Wait until a change is seen or the timeout passes; nil means nothing changed.
    func waitForChange(timeout: TimeInterval) async -> ScreenDelta?
}
