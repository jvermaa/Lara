import Foundation

public enum SafetyVerdict: Equatable, Sendable {
    case allow
    case confirm(prompt: String)     // ask the user first (send, delete, submit)
    case block(reason: String)       // never (secure field, stopped, paused)
}

/// Decides whether an action may run, and carries the stop / pause signals.
public protocol SafetyGate: AnyObject {
    /// Esc pressed twice: everything stops until `resume()`.
    var isStopped: Bool { get }
    /// The user touched mouse or keyboard: the agent holds until input goes quiet.
    var isPaused: Bool { get }

    func check(_ action: Action, screen: ScreenSnapshot?) -> SafetyVerdict
    /// Ask the user to confirm; returns true for yes. The CLI answers from a flag, the app from voice or a click.
    func confirm(_ prompt: String) async -> Bool
    /// Start watching for Esc-Esc and user input. `onStop` fires when the user stops everything.
    func startMonitoring(onStop: @escaping () -> Void)
    func stopMonitoring()
    /// Tell the gate the agent is about to post synthetic input, so it is not mistaken for the user.
    func agentWillPostInput()
    func resume()

    /// A new owner command starts: the gate's intent check ties risky actions (send, pay, delete) to these words.
    func beginCommand(_ text: String)
}

public extension SafetyGate {
    func beginCommand(_ text: String) {}
}
