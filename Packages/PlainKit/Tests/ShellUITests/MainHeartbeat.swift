#if canImport(UIKit)
import Foundation

/// Test-only: the main thread writes the time to a file once a second while `PLAIN_HEARTBEAT`
/// names one (`TEST_RUNNER_PLAIN_HEARTBEAT` through xcodebuild). A watcher outside the process
/// samples it when the file stops moving: a main thread held for a minute in a parallel run
/// (SwitchToOpenTabTests' time limit, 2026-12-16) shows what held it. Without the variable it
/// does nothing.
enum MainHeartbeat {
    @MainActor private static var timer: DispatchSourceTimer?

    @MainActor static func start() {
        guard timer == nil, let path = ProcessInfo.processInfo.environment["PLAIN_HEARTBEAT"], !path.isEmpty else { return }
        let url = URL(fileURLWithPath: path)
        // The main thread only takes the time; the write is a background queue's, so a slow disk
        // never holds the thread being measured. The watcher reads the time in the file.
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
