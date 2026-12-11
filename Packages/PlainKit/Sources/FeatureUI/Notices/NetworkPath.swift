import Foundation
import Network

/// The phone's network path, for what waits on a connection coming back.
enum NetworkPath {
    /// Returns true once the phone's network comes back: a usable path after an unusable one,
    /// both seen after this call. False when cancelled. A path that stays usable never returns:
    /// a server that can't be reached is asked again at the next activation instead.
    static func returns() async -> Bool {
        let updates = AsyncStream<NWPath.Status> { continuation in
            let monitor = NWPathMonitor()
            monitor.pathUpdateHandler = { continuation.yield($0.status) }
            continuation.onTermination = { _ in monitor.cancel() }
            monitor.start(queue: DispatchQueue(label: "Plain.Notices.path", qos: .utility))
        }
        var wasDown = false
        for await status in updates {
            if status != .satisfied {
                wasDown = true
            } else if wasDown {
                return true
            }
        }
        return false
    }
}
