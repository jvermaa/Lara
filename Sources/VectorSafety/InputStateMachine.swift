import Foundation

/// A human-or-agent input event, reduced to what the safety logic needs.
public struct InputEvent: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case escapeDown          // Esc key down (not an auto-repeat)
        case keyDown             // any other key down
        case mouse               // click, drag, move or scroll
    }
    public var kind: Kind
    /// True when the event carries the agent's marker or was posted by this process.
    public var isMarkedSynthetic: Bool
    public init(_ kind: Kind, isMarkedSynthetic: Bool = false) {
        self.kind = kind; self.isMarkedSynthetic = isMarkedSynthetic
    }
}

/// Double-Esc stop, pause-on-human-input, and the ignore window for the agent's own input.
/// Pure: all times are passed in (seconds, any monotonic origin), so tests inject timestamps.
public struct InputStateMachine: Sendable {
    public struct Config: Sendable {
        /// Two Esc presses closer together than this stop everything.
        public var doubleEscWindow: TimeInterval = 0.6
        /// After the last human input, the agent stays paused this long, then continues by itself.
        public var quietPeriod: TimeInterval = 2.0
        /// How long `agentWillPostInput` makes unmarked events invisible.
        public var ignoreWindow: TimeInterval = 0.4
        public init() {}
    }

    public enum Outcome: Equatable, Sendable {
        case ignored            // synthetic or inside the ignore window
        case paused             // human input seen, agent paused
        case stopped            // second Esc inside the window
    }

    public var config: Config
    public private(set) var stopped = false
    private var lastHumanInput: TimeInterval?
    private var pausedFlag = false
    private var lastEsc: TimeInterval?
    private var ignoreUntil: TimeInterval = -.infinity

    public init(config: Config = Config()) { self.config = config }

    /// Feed one event seen at time `t`.
    @discardableResult
    public mutating func ingest(_ event: InputEvent, at t: TimeInterval) -> Outcome {
        if event.isMarkedSynthetic || t < ignoreUntil { return .ignored }
        lastHumanInput = t
        pausedFlag = true
        switch event.kind {
        case .escapeDown:
            if let prev = lastEsc, t - prev <= config.doubleEscWindow, t >= prev {
                lastEsc = nil
                stopped = true
                return .stopped
            }
            lastEsc = t
        case .keyDown:
            lastEsc = nil          // Esc, something else, Esc is not a double Esc
        case .mouse:
            break
        }
        return .paused
    }

    /// The agent is about to post input without a marker: ignore everything for the next `window` seconds.
    public mutating func agentWillPostInput(at t: TimeInterval, window: TimeInterval? = nil) {
        ignoreUntil = max(ignoreUntil, t + (window ?? config.ignoreWindow))
    }

    /// Paused until `resume()` or `quietPeriod` seconds after the last human input.
    public func isPaused(at t: TimeInterval) -> Bool {
        guard pausedFlag, let last = lastHumanInput else { return false }
        return t - last < config.quietPeriod
    }

    /// Clear the pause only (used after the user answers a confirmation: the click was meant).
    public mutating func clearPause() { pausedFlag = false }

    /// Clear stop and pause.
    public mutating func resume() {
        stopped = false; pausedFlag = false; lastEsc = nil
    }

    /// Seconds until the pause lifts by itself (0 when not paused).
    public func pauseRemaining(at t: TimeInterval) -> TimeInterval {
        guard isPaused(at: t), let last = lastHumanInput else { return 0 }
        return max(0, config.quietPeriod - (t - last))
    }
}
