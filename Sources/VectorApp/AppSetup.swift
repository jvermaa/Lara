import AppKit
import ApplicationServices
import AVFoundation
import CoreGraphics
import EventKit

/// "Run setup": asks for every permission from inside the Vector.app process, so each prompt and each grant is
/// recorded for Vector.app. (VectorKit's Setup asks for Automation through a spawned osascript; TCC attributes
/// those events to another responsible process, so they printed "ok" while Vector itself was never asked.)
enum AppSetup {
    struct Line: Sendable { var name: String; var state: String; var ok: Bool }

    static func run(log: @escaping @Sendable (String) -> Void) async -> [Line] {
        var out: [Line] = []

        let axPrompt = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(axPrompt)
        if !CGPreflightScreenCaptureAccess() { _ = CGRequestScreenCaptureAccess() }
        if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
            log("asking for Microphone")
            _ = await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
                AVCaptureDevice.requestAccess(for: .audio) { c.resume(returning: $0) }
            }
        }
        if EKEventStore.authorizationStatus(for: .event) == .notDetermined {
            log("asking for Calendars (full access)")
            _ = try? await EKEventStore().requestFullAccessToEvents()
        }
        if !CGPreflightListenEventAccess() { _ = CGRequestListenEventAccess() }

        if let p = Permissions.locationProblem { log("Automation cannot be asked: \(p)") }
        var asked: [String: String] = [:]
        for t in Permissions.automationTargets where Permissions.locationProblem == nil {
            asked[t.name] = await requestAutomation(name: t.name, bundleID: t.bundleID, log: log)
        }

        // Report from the same no-prompt status checks as --check-permissions, so the lines cannot disagree with the JSON.
        for k in PermissionKind.allCases where k != .automation {
            let s = Permissions.status(k).state
            let optional = s != .granted && !k.isRequired
            out.append(Line(name: k.title, state: s.rawValue + (optional ? " (optional)" : ""), ok: s == .granted || optional))
        }
        for a in Permissions.automationPerApp(timeout: 5) {
            // An app that is not running cannot be checked without launching it: report what setup saw when it asked
            // (setup quits apps it launched), else count it as fine; macOS asks the first time Vector uses it.
            if a.state == "not running" {
                let seen = asked[a.name] ?? "not running (asked on first use)"
                out.append(Line(name: "Automation: \(a.name)", state: seen + (asked[a.name] == nil ? "" : " (app quit again)"),
                                ok: !seen.hasPrefix("denied")))
            } else {
                out.append(Line(name: "Automation: \(a.name)", state: a.state, ok: a.state == "granted"))
            }
        }
        return out
    }

    /// Launch the target if needed (hidden, not activated; a target that is not running cannot be asked), then send the
    /// consent request as an Apple event from this process with askUserIfNeeded = true. Quits apps it launched.
    static func requestAutomation(name: String, bundleID: String, answerTimeout: TimeInterval = 120,
                                  log: @escaping @Sendable (String) -> Void) async -> String? {
        let before = Permissions.automationStatus(bundleID: bundleID)
        if before == noErr { log("Automation \(name): already granted"); return "granted" }
        if before == OSStatus(errAEEventNotPermitted) {
            log("Automation \(name): denied earlier; switch it on in Privacy & Security > Automation > Lara")
            return "denied"
        }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
            log("Automation \(name): not installed, skipped"); return nil
        }
        var launched: NSRunningApplication?
        if NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty {
            let cfg = NSWorkspace.OpenConfiguration()
            cfg.activates = false
            cfg.hides = true
            cfg.addsToRecentItems = false
            launched = try? await NSWorkspace.shared.openApplication(at: url, configuration: cfg)
            for _ in 0..<40 where Permissions.automationStatus(bundleID: bundleID) == OSStatus(procNotFound) {
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
        }
        log("asking for Automation consent: \(name) — answer the macOS dialog (waiting up to \(Int(answerTimeout)) s)")
        // AEDeterminePermissionToAutomateTarget with askUserIfNeeded = true raises the consent dialog and blocks until
        // it is answered, so it runs on its own thread while this task waits for it (bounded by the timeout).
        await MainActor.run { NSApp.activate(ignoringOtherApps: true) }
        let box = AnswerBox()
        Thread.detachNewThread { box.set(Permissions.automationStatus(bundleID: bundleID, ask: true)) }
        let deadline = Date().addingTimeInterval(answerTimeout)
        while box.get() == nil, Date() < deadline { try? await Task.sleep(nanoseconds: 250_000_000) }
        let state: String
        switch box.get() {
        case .some(noErr): state = "granted"
        case .some(OSStatus(errAEEventNotPermitted)): state = "denied (or macOS refused to ask; see warnings)"
        case .some(let r): state = "status \(r)"
        case .none: state = "no answer after \(Int(answerTimeout)) s (the dialog may still be open)"
        }
        log("Automation \(name): \(state)")
        if let app = launched { app.terminate() }
        return state
    }

    private final class AnswerBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: OSStatus?
        func set(_ v: OSStatus) { lock.lock(); value = v; lock.unlock() }
        func get() -> OSStatus? { lock.lock(); defer { lock.unlock() }; return value }
    }

    /// True when everything push-to-talk needs is granted and no app's Automation was refused.
    static func allRequiredOK(_ lines: [Line]) -> Bool { lines.allSatisfy(\.ok) }

    static func summary(_ lines: [Line]) -> String {
        lines.map { "\($0.ok ? "ok  " : "MISS") \($0.name): \($0.state)" }.joined(separator: "\n")
    }
}
