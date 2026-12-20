import Foundation
import EventKit
import CoreGraphics
import VectorCore

public enum VectorAppsInfo {
    public static let name = "VectorApps"
}

/// All app actions behind one executor: calendar, music, mail, capture.
/// Chain it with the UI executor: `canExecute` is true only for the app-action cases.
public final class AppActions: ActionExecutor {
    public let calendar: CalendarActions
    public let music: MusicActions
    public let mail: MailActions
    public let capture: CaptureActions
    public var executors: [ActionExecutor] { [calendar, music, mail, capture] }

    public init(calendar: CalendarActions = CalendarActions(), music: MusicActions = MusicActions(),
                mail: MailActions = MailActions(), capture: CaptureActions = CaptureActions()) {
        self.calendar = calendar; self.music = music; self.mail = mail; self.capture = capture
    }

    /// Defaults for the app. Mail sends only in owner mode (`GuardPolicy.ownerMode`); safe mode saves a draft.
    public static func make(config: VectorConfig = .fromEnvironment(),
                            readableCalendars: Set<String>? = nil,
                            mailScopes: [MailActions.Scope] = [.inbox],
                            musicProvider: MusicActions.Provider = .auto) -> AppActions {
        AppActions(calendar: CalendarActions(readableCalendars: readableCalendars,
                                             createdLog: config.logsDirectory.appendingPathComponent("created_events.jsonl")),
                   music: MusicActions(provider: musicProvider),
                   mail: MailActions(scopes: mailScopes),
                   capture: CaptureActions(config: config))
    }

    public func canExecute(_ action: Action) -> Bool { executors.contains { $0.canExecute(action) } }

    public func execute(_ action: Action, screen: ScreenSnapshot?) async -> ActionResult {
        guard let e = executors.first(where: { $0.canExecute(action) }) else {
            return ActionResult(action: action, ok: false, message: "No app executor for \(action.name)")
        }
        return await e.execute(action, screen: screen)
    }
}

/// One step of `setupAutomation`.
public struct SetupStep: Codable, Equatable, Sendable {
    public var name: String
    public var ok: Bool
    public var seconds: Double
    public var detail: String
}

public enum AppSetup {
    /// Touch every app once so every consent prompt (Calendar, Automation for Calendar/Music/Mail/Chrome/System Events,
    /// Screen Recording) appears in one sitting. Each step waits up to `timeout` seconds for the user to click Allow.
    /// Read-only: lists, counts and volume reads only; launches the apps if they are not running.
    public static func setupAutomation(timeout: TimeInterval = 60) async -> [SetupStep] {
        var steps: [SetupStep] = []
        func step(_ name: String, _ body: () async throws -> String) async {
            let t0 = Date()
            do {
                let detail = try await body()
                steps.append(SetupStep(name: name, ok: true, seconds: Date().timeIntervalSince(t0), detail: detail))
            }
            catch { steps.append(SetupStep(name: name, ok: false, seconds: Date().timeIntervalSince(t0), detail: "\(error)")) }
        }
        let s = ScriptRunner(timeout: timeout)
        await step("Calendar data (EventKit)") {
            let store = EKEventStore()
            if EKEventStore.authorizationStatus(for: .event) != .fullAccess {
                guard try await store.requestFullAccessToEvents() else { throw VectorError.permission("Calendar full access") }
            }
            return "\(store.calendars(for: .event).count) calendars"
        }
        await step("Automation: Calendar") { "\(try s.run("tell application \"Calendar\" to count calendars")) calendars" }
        await step("Automation: Music") { "volume \(try s.run("tell application \"Music\" to get sound volume"))" }
        await step("Automation: Mail") { "\(try s.run("tell application \"Mail\" to count accounts")) accounts" }
        await step("Automation: Google Chrome") {
            "\(try s.run("tell application \"Google Chrome\" to count windows")) windows"
        }
        await step("Chrome: JavaScript from Apple Events") {
            let r = try s.run("""
            tell application "Google Chrome"
                if (count of windows) is 0 then return "no window (skipped)"
                return execute active tab of front window javascript "1+1"
            end tell
            """)
            guard r == "2" || r.hasPrefix("no window") else {
                throw VectorError.permission("Chrome > View > Developer > Allow JavaScript from Apple Events (\(r))")
            }
            return r
        }
        await step("Automation: System Events") { try s.run("tell application \"System Events\" to get name of first process") }
        await step("Screen Recording") {
            if CGPreflightScreenCaptureAccess() { return "granted" }
            _ = CGRequestScreenCaptureAccess()
            guard CGPreflightScreenCaptureAccess() else {
                throw VectorError.permission("System Settings > Privacy & Security > Screen Recording")
            }
            return "granted"
        }
        return steps
    }
}
