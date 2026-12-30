#if canImport(UIKit)
import BrowserCore
import Foundation
import Intelligence

/// The on-device model's availability for a screen that needs it outside a summary run, such as the
/// first-run intro, which shows before `SummaryService` exists (docs/decisions.md, "Apple Intelligence
/// availability, shared").
public enum OnDeviceAI {
    /// A check that reads the system's answer each time it is called (off the main thread).
    ///
    /// Isolated runs get a fixed answer, so nothing depends on the Mac a simulator runs on: the Debug
    /// override `-PlainAIAvailability` (`AIAvailability.scripted`: one state per call, the last one kept), or
    /// else an ineligible phone. Each call of this function makes its own script.
    public static func availabilityCheck(
        arguments: [String] = ProcessInfo.processInfo.arguments
    ) -> @MainActor () async -> AIAvailability {
        if TestIsolation.mode(for: arguments) != .off {
            #if DEBUG
            if let states = AIAvailability.scripted(arguments: arguments) {
                let script = ScriptedAvailability(states)
                return { script.next() }
            }
            #endif
            return { .deviceNotEligible }
        }
        return { await FoundationSummaryModel.currentAvailability() }
    }
}

#if DEBUG
@MainActor private final class ScriptedAvailability {
    private var states: [AIAvailability]

    init(_ states: [AIAvailability]) { self.states = states }

    func next() -> AIAvailability {
        states.count > 1 ? states.removeFirst() : states[0]
    }
}
#endif
#endif
