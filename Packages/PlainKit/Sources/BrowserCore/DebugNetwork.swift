#if DEBUG
import Foundation
import Synchronization

/// Debug's offline switch for end-to-end runs (build/plain-team-e2e/plan.md, the airplane-mode
/// step): under `-PlainOfflineSwitch` a test flips it with the app's `debug.offline` button, and
/// Messages' network calls fail as with no network (`DebugOfflineTransport`) until it flips back.
/// Airplane mode through Control Center is too fragile for a test; the rest of the phone keeps its
/// network.
public enum DebugNetwork {
    public static let isSwitchOn = ProcessInfo.processInfo.arguments.contains("-PlainOfflineSwitch")
    public static let offline = Atomic<Bool>(false)
    public static var isOffline: Bool { offline.load(ordering: .relaxed) }
}
#endif
