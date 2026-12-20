import AppKit
import ApplicationServices
import AVFoundation
import CoreGraphics
import EventKit
import Speech

/// The privacy permissions Vector needs, how to check each without prompting, and where to grant it.
enum PermissionKind: String, CaseIterable {
    case accessibility, screenRecording, microphone, automation, calendars, inputMonitoring, speechRecognition

    var title: String {
        switch self {
        case .accessibility: return "Accessibility"
        case .screenRecording: return "Screen & System Audio Recording"
        case .microphone: return "Microphone"
        case .automation: return "Automation (System Events, Mail, Music, …)"
        case .calendars: return "Calendars (full access)"
        case .inputMonitoring: return "Input Monitoring (push-to-talk key)"
        case .speechRecognition: return "Speech Recognition (fallback recognizer)"
        }
    }

    var why: String {
        switch self {
        case .accessibility: return "read and press on-screen controls"
        case .screenRecording: return "screenshots, recordings, text recognition"
        case .microphone: return "hear push-to-talk commands"
        case .automation: return "drive Mail, Music, Finder, browsers by script"
        case .calendars: return "read and move events"
        case .inputMonitoring: return "notice the hold-to-talk key in every app"
        case .speechRecognition: return "only if the on-device Parakeet model is missing"
        }
    }

    /// Required for the assistant to start; the rest degrade one feature each.
    /// Needed for push-to-talk to work at all: reading the screen, the microphone and the hotkey's event tap.
    var isRequired: Bool { self == .accessibility || self == .microphone || self == .inputMonitoring }

    /// System Settings > Privacy & Security pane.
    var settingsURL: URL {
        let anchor: String
        switch self {
        case .accessibility: anchor = "Privacy_Accessibility"
        case .screenRecording: anchor = "Privacy_ScreenCapture"
        case .microphone: anchor = "Privacy_Microphone"
        case .automation: anchor = "Privacy_Automation"
        case .calendars: anchor = "Privacy_Calendars"
        case .inputMonitoring: anchor = "Privacy_ListenEvent"
        case .speechRecognition: anchor = "Privacy_SpeechRecognition"
        }
        return URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)")!
    }
}

enum PermissionState: String { case granted, denied, notAsked = "not asked", unknown }

struct PermissionRow { var kind: PermissionKind; var state: PermissionState; var detail: String = "" }

enum Permissions {
    /// Apps whose Automation consent is checked (bundle ids); only running apps can be checked without asking.
    static let automationTargets: [(name: String, bundleID: String)] = [
        ("System Events", "com.apple.systemevents"), ("Finder", "com.apple.finder"), ("Safari", "com.apple.Safari"),
        ("Google Chrome", "com.google.Chrome"), ("Mail", "com.apple.mail"), ("Music", "com.apple.Music"),
        ("TextEdit", "com.apple.TextEdit"), ("System Settings", "com.apple.systempreferences"),
        ("Notes", "com.apple.Notes"), ("Calendar", "com.apple.iCal"),
    ]

    /// Never prompts. Automation is checked only for running apps (AEDeterminePermission without asking).
    static func status(_ k: PermissionKind) -> PermissionRow {
        switch k {
        case .accessibility:
            return PermissionRow(kind: k, state: AXIsProcessTrusted() ? .granted : .notAsked)
        case .screenRecording:
            return PermissionRow(kind: k, state: CGPreflightScreenCaptureAccess() ? .granted : .notAsked)
        case .inputMonitoring:
            return PermissionRow(kind: k, state: CGPreflightListenEventAccess() ? .granted : .notAsked)
        case .microphone:
            return PermissionRow(kind: k, state: map(AVCaptureDevice.authorizationStatus(for: .audio)))
        case .calendars:
            switch EKEventStore.authorizationStatus(for: .event) {
            case .fullAccess: return PermissionRow(kind: k, state: .granted)
            case .notDetermined: return PermissionRow(kind: k, state: .notAsked)
            case .writeOnly: return PermissionRow(kind: k, state: .denied, detail: "write-only; needs full access")
            default: return PermissionRow(kind: k, state: .denied)
            }
        case .speechRecognition:
            switch SFSpeechRecognizer.authorizationStatus() {
            case .authorized: return PermissionRow(kind: k, state: .granted)
            case .notDetermined: return PermissionRow(kind: k, state: .notAsked)
            default: return PermissionRow(kind: k, state: .denied)
            }
        case .automation:
            var granted: [String] = [], missing: [String] = [], denied: [String] = [], silent: [String] = []
            let running = Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
            let targets = automationTargets.filter { running.contains($0.bundleID) }
            let answers = automationStatusesBounded(targets.map(\.bundleID))
            for t in targets {
                switch answers[t.bundleID] ?? nil {
                case noErr: granted.append(t.name)
                case OSStatus(errAEEventNotPermitted): denied.append(t.name)
                case nil: silent.append(t.name)
                default: missing.append(t.name)
                }
            }
            if !silent.isEmpty { missing += silent.map { "\($0) (no answer)" } }
            let state: PermissionState = !denied.isEmpty ? .denied
                : !missing.isEmpty ? .notAsked : granted.isEmpty ? .unknown : .granted
            var parts: [String] = []
            if !granted.isEmpty { parts.append("ok: " + granted.joined(separator: ", ")) }
            if !missing.isEmpty { parts.append("not asked: " + missing.joined(separator: ", ")) }
            if !denied.isEmpty { parts.append("denied: " + denied.joined(separator: ", ")) }
            if parts.isEmpty { parts.append("no target app running; Run setup asks each one") }
            if let p = locationProblem { parts = ["cannot be asked: " + p] }
            return PermissionRow(kind: k, state: state, detail: parts.joined(separator: "; "))
        }
    }

    static func statusAll() -> [PermissionRow] { PermissionKind.allCases.map(status) }

    static var missingRequired: [PermissionKind] {
        PermissionKind.allCases.filter { $0.isRequired && status($0).state != .granted }
    }

    static func openSettings(_ k: PermissionKind) { NSWorkspace.shared.open(k.settingsURL) }

    private static func map(_ s: AVAuthorizationStatus) -> PermissionState {
        switch s {
        case .authorized: return .granted
        case .notDetermined: return .notAsked
        default: return .denied
        }
    }

    private static let aeLock = NSLock()
    nonisolated(unsafe) private static var aeCache: [String: OSStatus] = [:]
    nonisolated(unsafe) private static var aeInFlight: Set<String> = []

    /// AEDeterminePermissionToAutomateTarget can block for a long time (seen: 30 s+) even with ask=false,
    /// so the checks run in parallel off the caller's thread with one shared 0.4 s budget, and answers are
    /// cached when they arrive. A nil value means no answer yet. At most one check per app is in flight.
    static func automationStatusesBounded(_ ids: [String], budget: TimeInterval = 0.4) -> [String: OSStatus?] {
        let group = DispatchGroup()
        aeLock.lock()
        for id in ids {
            if let c = aeCache[id], c == noErr || c == OSStatus(errAEEventNotPermitted) { continue }
            if aeInFlight.contains(id) { continue }
            aeInFlight.insert(id)
            group.enter()
            DispatchQueue.global(qos: .utility).async {
                let r = automationStatus(bundleID: id)
                aeLock.lock(); aeCache[id] = r; aeInFlight.remove(id); aeLock.unlock()
                group.leave()
            }
        }
        aeLock.unlock()
        _ = group.wait(timeout: .now() + budget)
        aeLock.lock(); defer { aeLock.unlock() }
        return Dictionary(uniqueKeysWithValues: ids.map { ($0, aeCache[$0]) })
    }

    /// Per-app Automation state for the command-line flags: every target checked in parallel, each with up to
    /// `timeout` seconds (no prompt). Values: granted, denied, not asked, not running, no answer.
    static func automationPerApp(timeout: TimeInterval = 5) -> [(name: String, state: String)] {
        let group = DispatchGroup()
        let lock = NSLock()
        var got: [String: OSStatus] = [:]
        for t in automationTargets {
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                let r = automationStatus(bundleID: t.bundleID)
                lock.lock(); got[t.bundleID] = r; lock.unlock()
                group.leave()
            }
        }
        _ = group.wait(timeout: .now() + timeout)
        lock.lock(); defer { lock.unlock() }
        return automationTargets.map { t in
            let state: String
            switch got[t.bundleID] {
            case .some(noErr): state = "granted"
            case .some(OSStatus(errAEEventNotPermitted)): state = "denied"
            case .some(OSStatus(errAEEventWouldRequireUserConsent)): state = "not asked"
            case .some(OSStatus(procNotFound)): state = "not running"
            case .some(let e): state = "error \(e)"
            case .none: state = "no answer"
            }
            return (t.name, state)
        }
    }

    /// JSON for --check-permissions / --run-setup. "automation" is the summary over running apps;
    /// "automationApps" has one entry per app.
    static func reportJSON(automationTimeout: TimeInterval = 5) -> String {
        let apps = automationPerApp(timeout: automationTimeout)
        var obj: [String: Any] = [:]
        for k in PermissionKind.allCases where k != .automation { obj[k.rawValue] = status(k).state.rawValue }
        let checked = apps.filter { $0.state != "not running" }.map(\.state)
        obj["automation"] = checked.isEmpty ? "unknown"
            : checked.contains("denied") ? "denied"
            : checked.allSatisfy { $0 == "granted" } ? "granted" : "not asked"
        obj["automationApps"] = Dictionary(uniqueKeysWithValues: apps.map { ($0.name, $0.state) })
        var warnings: [String] = []
        if let p = locationProblem { warnings.append(p) }
        if launchedFromShell {
            warnings.append("started from a shell: Automation states are the terminal's, not Lara's; use "
                + "`open -n -W --stdout /tmp/p.json build/Vector.app --args --check-permissions`")
        }
        if !warnings.isEmpty { obj["warnings"] = warnings }
        let data = try! JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys, .prettyPrinted])
        return String(data: data, encoding: .utf8)!
    }

    /// Why macOS can never show an Automation consent dialog for this copy of the app, or nil.
    /// tccd looks for NSAppleEventsUsageDescription in the OUTERMOST directory of the executable's path whose name ends
    /// in ".app". If the app sits below such a directory (a home folder such as /Users/name.app), tccd reads
    /// that directory as the client bundle, finds no usage string and denies at once, without a dialog:
    /// "Refusing TCCAccessRequestIndirect for service kTCCServiceAppleEvents and client /Users/name.app[0]
    /// without NSAppleEventsUsageDescription key". build_app.sh therefore installs the bundle outside such a path.
    static let locationProblem: String? = {
        let exe = URL(fileURLWithPath: Bundle.main.executablePath ?? CommandLine.arguments[0]).resolvingSymlinksInPath()
        let own = Bundle.main.bundleURL.resolvingSymlinksInPath().standardizedFileURL.path
        var dir = exe.deletingLastPathComponent(), outer: String?
        while dir.path != "/" {
            if dir.pathExtension == "app" { outer = dir.standardizedFileURL.path }
            dir = dir.deletingLastPathComponent()
        }
        guard let o = outer, o != own || !own.hasSuffix(".app") else {
            return outer == nil ? "not running from an app bundle; Automation consent belongs to the launching program" : nil
        }
        return "this copy is inside \(o), which macOS takes for the app bundle, so Automation is refused without a dialog; "
            + "run scripts/build_app.sh and open build/Vector.app (installed outside that folder)"
    }()

    /// Set when the process was started by a shell instead of LaunchServices: TCC then answers for the terminal.
    static var launchedFromShell: Bool { getppid() != 1 }

    /// noErr granted, errAEEventNotPermitted denied, errAEEventWouldRequireUserConsent not asked, procNotFound not running.
    static func automationStatus(bundleID: String, ask: Bool = false) -> OSStatus {
        var desc = AEAddressDesc()
        let bytes = Array(bundleID.utf8)
        let made = bytes.withUnsafeBufferPointer { AECreateDesc(DescType(typeApplicationBundleID), $0.baseAddress, $0.count, &desc) }
        guard made == noErr else { return OSStatus(made) }
        defer { AEDisposeDesc(&desc) }
        // Wildcard class/ID: consent on macOS is per target app. With ask = true this BLOCKS until the person answers
        // the consent dialog, so never call it with ask = true on the main thread.
        let cls = AEEventClass(typeWildCard)
        let id = AEEventID(typeWildCard)
        return AEDeterminePermissionToAutomateTarget(&desc, cls, id, ask)
    }
}

/// First-launch checklist: one row per permission with its state and a button to the right Settings pane.
@MainActor
final class PermissionsWindow: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    private var rows: [PermissionKind: (state: NSTextField, detail: NSTextField)] = [:]
    private var timer: Timer?
    var onRunSetup: (() -> Void)?
    private let activity = NSTextField(wrappingLabelWithString: "")

    /// What setup is doing right now ("Asking for Automation: Finder…"), shown in bold under the button.
    func setActivity(_ text: String) {
        activity.stringValue = text
        refresh()
        window?.orderFrontRegardless()
    }

    func show() {
        if window == nil { build() }
        refresh()
        NSApp.activate(ignoringOtherApps: true)
        window?.center()
        window?.level = .floating                   // the menu-bar icon may be hidden behind the notch
        window?.makeKeyAndOrderFront(nil)
        window?.orderFrontRegardless()
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
    }

    var isVisible: Bool { window?.isVisible ?? false }

    func close() { timer?.invalidate(); timer = nil; window?.close() }

    func refresh() {
        for row in Permissions.statusAll() {
            guard let r = rows[row.kind] else { continue }
            switch row.state {
            case .granted: r.state.stringValue = "✓ granted"; r.state.textColor = .systemGreen
            case .denied: r.state.stringValue = "✗ denied"; r.state.textColor = .systemRed
            case .notAsked: r.state.stringValue = "– not granted"; r.state.textColor = .systemOrange
            case .unknown: r.state.stringValue = "? unknown"; r.state.textColor = .secondaryLabelColor
            }
            r.detail.stringValue = row.detail.isEmpty ? row.kind.why : row.detail
        }
    }

    func windowWillClose(_ notification: Notification) { timer?.invalidate(); timer = nil }

    private func build() {
        let w = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 700, height: 470),
                         styleMask: [.titled, .closable], backing: .buffered, defer: false)
        w.title = "Lara — permissions"
        w.isReleasedWhenClosed = false
        w.delegate = self
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 16, left: 20, bottom: 16, right: 20)

        let intro = NSTextField(wrappingLabelWithString:
            "Lara runs entirely on this Mac. Grant these in System Settings > Privacy & Security. "
            + "\"Run setup\" asks for each one in turn; nothing is changed without your click.")
        intro.preferredMaxLayoutWidth = 660
        stack.addArrangedSubview(intro)
        let big = NSButton(title: "Run setup — ask for every permission now", target: self, action: #selector(runSetup))
        big.bezelStyle = .push
        big.controlSize = .large
        big.font = .systemFont(ofSize: 15, weight: .semibold)
        big.bezelColor = .controlAccentColor
        big.keyEquivalent = "\r"
        stack.addArrangedSubview(big)
        activity.font = .systemFont(ofSize: 13, weight: .bold)
        activity.textColor = .systemBlue
        activity.preferredMaxLayoutWidth = 660
        stack.addArrangedSubview(activity)

        for k in PermissionKind.allCases {
            let name = NSTextField(labelWithString: k.title + (k.isRequired ? " *" : ""))
            name.font = .systemFont(ofSize: 13, weight: .semibold)
            name.widthAnchor.constraint(equalToConstant: 300).isActive = true
            let state = NSTextField(labelWithString: "")
            state.widthAnchor.constraint(equalToConstant: 110).isActive = true
            let open = NSButton(title: "Open Settings", target: self, action: #selector(openPane(_:)))
            open.tag = PermissionKind.allCases.firstIndex(of: k)!
            let line = NSStackView(views: [name, state, open])
            line.spacing = 8
            let detail = NSTextField(labelWithString: "")
            detail.textColor = .secondaryLabelColor
            detail.font = .systemFont(ofSize: 11)
            detail.lineBreakMode = .byTruncatingTail
            detail.widthAnchor.constraint(lessThanOrEqualToConstant: 660).isActive = true
            let block = NSStackView(views: [line, detail])
            block.orientation = .vertical; block.alignment = .leading; block.spacing = 2
            stack.addArrangedSubview(block)
            rows[k] = (state, detail)
        }

        let setup = NSButton(title: "Run setup (ask for all)", target: self, action: #selector(runSetup))
        let recheck = NSButton(title: "Re-check", target: self, action: #selector(recheck))
        let close = NSButton(title: "Close", target: self, action: #selector(closeWindow))
        let foot = NSStackView(views: [setup, recheck, close])
        foot.spacing = 8
        stack.addArrangedSubview(foot)
        let note = NSTextField(labelWithString: "* required. After granting Accessibility or Screen Recording, quit and reopen Lara.")
        note.textColor = .secondaryLabelColor; note.font = .systemFont(ofSize: 11)
        stack.addArrangedSubview(note)

        w.contentView = stack
        window = w
    }

    @objc private func openPane(_ sender: NSButton) { Permissions.openSettings(PermissionKind.allCases[sender.tag]) }
    @objc private func runSetup() { onRunSetup?() }
    @objc private func recheck() { refresh() }
    @objc private func closeWindow() { window?.close() }
}
