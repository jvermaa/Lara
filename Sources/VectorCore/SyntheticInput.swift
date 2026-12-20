import Foundation
import CoreGraphics

/// Marks input the agent posts itself, so the safety monitor can tell it from the human's.
/// Every module that posts CGEvents should call `SyntheticInput.mark(event)` before posting
/// (and the integrator calls `SafetyGate.agentWillPostInput()` as a fallback ignore window).
public enum SyntheticInput {
    /// Value stored in the event's `eventSourceUserData` field ("VECT").
    public static let marker: Int64 = 0x5645_4354

    public static func mark(_ event: CGEvent) {
        event.setIntegerValueField(.eventSourceUserData, value: marker)
    }
    public static func isMarked(_ event: CGEvent) -> Bool {
        event.getIntegerValueField(.eventSourceUserData) == marker
    }
}
