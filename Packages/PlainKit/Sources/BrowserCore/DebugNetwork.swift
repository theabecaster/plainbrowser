#if DEBUG
import Foundation
import Synchronization

/// Under `-PlainOfflineSwitch` a test flips this with the app's `debug.offline` button, and
/// Messages' network calls fail as with no network (`DebugOfflineTransport`). Airplane mode through
/// Control Center is too fragile for a test.
public enum DebugNetwork {
    public static let isSwitchOn = ProcessInfo.processInfo.arguments.contains("-PlainOfflineSwitch")
    public static let offline = Atomic<Bool>(false)
    public static var isOffline: Bool { offline.load(ordering: .relaxed) }
}
#endif
