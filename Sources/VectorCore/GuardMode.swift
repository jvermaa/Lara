import Foundation

/// Owner mode: Vector does whatever the owner asks (no app allowlist, no navigation-only rules, mail may be sent, calendar
/// may be edited). Safe mode: the hard guard (what protects this Mac during tests and unattended runs).
public enum GuardMode: String, Sendable, Equatable {
    case owner
    case safe
    public var displayName: String { self == .owner ? "Full access" : "Safe mode" }
}

/// Which mode is in force. ONE place decides; every guard layer (gate, browser bridge, mail, calendar) asks here.
///
/// - Tests always run safe: `isTestRun` is true for `vector test`, XCTest, any VECTOR_APP_SELFTEST*, VECTOR_TEST=1,
///   VECTOR_LIVE=1, and any process started by Claude Code (CLAUDECODE set). It latches (cannot be undone in-process) and
///   neither the persisted setting nor VECTOR_MODE / VECTOR_HARD_GUARD can change the answer while it is true.
/// - Otherwise the persisted setting decides (default: owner). VECTOR_MODE=owner|safe overrides it for one process.
public enum GuardPolicy {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var latched = false
    nonisolated(unsafe) private static var cache: (at: Date, mode: GuardMode)?

    /// Called first thing by `vector test ...` and by anything else that must run under the strict rules.
    public static func engageTestRun() { lock.lock(); latched = true; lock.unlock() }

    public static var isTestRun: Bool {
        lock.lock(); defer { lock.unlock() }
        if latched { return true }
        let env = ProcessInfo.processInfo.environment
        if NSClassFromString("XCTestCase") != nil || env["VECTOR_TEST"] == "1" || env["VECTOR_LIVE"] == "1"
            || env["CLAUDECODE"] != nil || env.keys.contains(where: { $0.hasPrefix("VECTOR_APP_SELFTEST") }) {
            latched = true
        }
        return latched
    }

    /// The persisted setting (the menu toggle writes it). Default owner.
    public static var settingURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Vector/guard-mode")
    }
    public static var setting: GuardMode {
        get {
            lock.lock(); defer { lock.unlock() }
            if let c = cache, Date().timeIntervalSince(c.at) < 0.5 { return c.mode }
            let text = (try? String(contentsOf: settingURL, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
            let m = GuardMode(rawValue: text ?? "") ?? .owner
            cache = (Date(), m)
            return m
        }
        set {
            lock.lock(); defer { lock.unlock() }
            try? FileManager.default.createDirectory(at: settingURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? newValue.rawValue.write(to: settingURL, atomically: true, encoding: .utf8)
            cache = (Date(), newValue)
        }
    }

    /// What is actually in force right now.
    public static var effective: GuardMode {
        if isTestRun { return .safe }
        let env = ProcessInfo.processInfo.environment
        if let m = env["VECTOR_MODE"].flatMap({ GuardMode(rawValue: $0.lowercased()) }) { return m }
        if env["VECTOR_HARD_GUARD"]?.lowercased() == "off" { return .owner }
        return setting
    }
    public static var ownerMode: Bool { effective == .owner }
    /// True when the hard guard rules apply (safe mode, and always during tests).
    public static var hardGuardOn: Bool { !ownerMode }
}
