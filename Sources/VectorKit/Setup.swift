import Foundation
import ApplicationServices
import CoreGraphics
import EventKit
import AVFoundation
import VectorCore

/// `vector setup`: ask for every permission in one go, so no command stalls later on a first-time prompt.
public enum Setup {
    public struct Row: Sendable { public var name: String; public var ok: Bool; public var detail: String }

    /// Apps the assistant scripts. Each gets one harmless read-only Apple event, which is what raises the Automation prompt.
    public static let automationApps = ["System Events", "Finder", "Safari", "Google Chrome", "Mail", "Music",
                                        "TextEdit", "System Settings", "Notes", "Calendar"]

    public static func run(config: VectorConfig, log: @escaping (String) -> Void) async -> [Row] {
        var rows: [Row] = []

        // Accessibility (reading and pressing controls).
        let prompt = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        rows.append(Row(name: "Accessibility", ok: AXIsProcessTrustedWithOptions(prompt),
                        detail: "System Settings > Privacy & Security > Accessibility"))

        // Screen recording (screenshots, recordings, text recognition).
        var screenOK = CGPreflightScreenCaptureAccess()
        if !screenOK { screenOK = CGRequestScreenCaptureAccess() }
        rows.append(Row(name: "Screen Recording", ok: screenOK, detail: "Privacy & Security > Screen & System Audio Recording"))

        // Microphone (push-to-talk).
        let mic = await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
            AVCaptureDevice.requestAccess(for: .audio) { c.resume(returning: $0) }
        }
        rows.append(Row(name: "Microphone", ok: mic, detail: "Privacy & Security > Microphone"))

        // Calendar.
        let store = EKEventStore()
        let cal = (try? await store.requestFullAccessToEvents()) ?? false
        rows.append(Row(name: "Calendar (full access)", ok: cal, detail: "Privacy & Security > Calendars"))

        // Automation: one prompt per app. Only installed apps are asked; nothing is launched that is not already
        // running except through the event itself (reading the app's name).
        for app in automationApps {
            if app == "Google Chrome", !FileManager.default.fileExists(atPath: "/Applications/Google Chrome.app") {
                rows.append(Row(name: "Automation: \(app)", ok: true, detail: "not installed, skipped")); continue
            }
            log("asking for Automation consent: \(app)")
            let r = sh("/usr/bin/osascript", ["-e", "tell application \"\(app)\" to get name"], timeout: 60)
            let denied = r.err.contains("-1743") || r.err.contains("Not authorized")
            rows.append(Row(name: "Automation: \(app)", ok: r.status == 0,
                            detail: r.status == 0 ? "" : denied ? "denied: Privacy & Security > Automation" : String(r.err.prefix(120))))
        }

        // Browser script bridges (a setting inside each browser, not a system permission).
        for (app, script) in [("Safari", "tell application \"Safari\" to if (count of documents) > 0 then do JavaScript \"1+1\" in document 1"),
                              ("Google Chrome", "tell application \"Google Chrome\" to if (count of windows) > 0 then execute active tab of front window javascript \"1+1\"")] {
            guard sh("/usr/bin/pgrep", ["-x", app]).status == 0 else {
                rows.append(Row(name: "JavaScript from Apple Events: \(app)", ok: true, detail: "app not running, not checked")); continue
            }
            let r = sh("/usr/bin/osascript", ["-e", script], timeout: 20)
            rows.append(Row(name: "JavaScript from Apple Events: \(app)", ok: r.status == 0,
                            detail: r.status == 0 ? "" : "enable in the browser's Developer settings"))
        }

        rows.append(Row(name: "Model server \(config.baseURL.absoluteString)", ok: await Assistant.healthy(config.baseURL),
                        detail: "start with `vector serve`"))
        return rows
    }
}
