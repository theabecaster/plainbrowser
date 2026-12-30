#if canImport(UIKit)
import Foundation

/// While `PLAIN_HEARTBEAT` names a file (`TEST_RUNNER_PLAIN_HEARTBEAT` through xcodebuild) the main
/// thread's time is written to it once a second. A watcher outside the process samples the process
/// when the file stops moving, to show what holds the main thread.
enum MainHeartbeat {
    @MainActor private static var timer: DispatchSourceTimer?

    @MainActor static func start() {
        guard timer == nil, let path = ProcessInfo.processInfo.environment["PLAIN_HEARTBEAT"], !path.isEmpty else { return }
        let url = URL(fileURLWithPath: path)
        // The write is a background queue's, so a slow disk never holds the thread being measured.
        let writes = DispatchQueue(label: "plain.test.heartbeat")
        let source = DispatchSource.makeTimerSource(queue: .main)
        source.schedule(deadline: .now(), repeating: .seconds(1))
        source.setEventHandler {
            let line = Data("\(Date().timeIntervalSince1970) \(getpid())\n".utf8)
            writes.async {
                do { try line.write(to: url, options: .atomic) } catch { print("MainHeartbeat: \(error)") }
            }
        }
        source.resume()
        timer = source
    }
}
#endif
