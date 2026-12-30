#if DEBUG
import Foundation
import Messages
import PlainShared
import UIKit

/// Debug-only device proof for 0xdead10cc (`-PlainSuspendLockProbe assert|raw|bench`,
/// docs/decisions.md, "No file lock across a suspension"). In the background it holds the App Group's
/// countdown locks for 8 s each, longer than iOS's grace for an app with no background time.
/// `assert`: through `SharedFileLock` (the app stays awake until the last lock is let go: no kill).
/// `raw`: with no assertion (iOS kills the app, 0xdead10cc in its crash logs). `bench`: lock and
/// unlock timings to `tmp/suspend-bench.txt`, cold (after the linger) and warm, in front and in the
/// background.
@MainActor
enum SuspendLockProbe {
    static let argument = "-PlainSuspendLockProbe"
    private static var installed = false

    static func installIfRequested() {
        guard !installed else { return }
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: argument), arguments.indices.contains(index + 1) else { return }
        let raw = arguments[index + 1] == "raw"
        installed = true
        if arguments[index + 1] == "bench" {
            DispatchQueue.global(qos: .userInitiated).async { bench(label: "foreground", rounds: 300) }
            NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
                // Without a background task iOS suspends the bench at the first wait between cold rounds.
                let task = UIApplication.shared.beginBackgroundTask(withName: "Plain lock bench")
                DispatchQueue.global(qos: .userInitiated).async {
                    bench(label: "background", rounds: 20)
                    DispatchQueue.main.async { UIApplication.shared.endBackgroundTask(task) }
                }
            }
            return
        }
        NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
            DispatchQueue.global(qos: .utility).async { hold(raw: raw) }
        }
    }

    nonisolated private static func bench(label: String, rounds: Int) {
        guard let dir = AppGroup.realContainerURLForProbe?.appending(path: "countdowns", directoryHint: .isDirectory).appending(path: "locks", directoryHint: .isDirectory)
        else { return }
        // The app's own tmp folder: devicectl may copy from it, not from the App Group.
        let out = FileManager.default.temporaryDirectory.appending(path: "suspend-bench.txt")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let fd = open(dir.appending(path: "bench-probe.lock").path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return }
        defer { close(fd) }
        func once() -> Double {
            let start = ContinuousClock.now
            _ = SharedFileLock.withLock(fd: fd, reason: "Plain lock bench", wait: .seconds(2)) { 0 }
            let d = ContinuousClock.now - start
            return Double(d.components.seconds) * 1e6 + Double(d.components.attoseconds) / 1e12
        }
        func line(_ kind: String, _ samples: [Double]) -> String {
            let sorted = samples.sorted()
            return String(format: "%@ %@ n=%d median=%.0fus p95=%.0fus worst=%.0fus\n", label, kind, sorted.count,
                          sorted[sorted.count / 2], sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.95))], sorted.last ?? 0)
        }
        let lingerUs = UInt32((CountdownChoices.sharedLockLingerMs + 100) * 1000)
        var cold: [Double] = []
        for _ in 0..<rounds {
            usleep(lingerUs)  // past the linger: the next lock starts a fresh assertion
            cold.append(once())
        }
        var warm: [Double] = []
        for _ in 0..<rounds { warm.append(once()) }
        let text = line("cold", cold) + line("warm", warm)
        if let handle = try? FileHandle(forWritingTo: out) {
            handle.seekToEndOfFile()
            handle.write(Data(text.utf8))
            try? handle.close()
        } else {
            try? Data(text.utf8).write(to: out)
        }
        NSLog("SuspendLockProbe bench: %@", text)
    }

    nonisolated private static func hold(raw: Bool) {
        guard let countdowns = AppGroup.realContainerURLForProbe?.appending(path: "countdowns", directoryHint: .isDirectory) else { return }
        let locks = [
            countdowns.appending(path: "journal.lock"),
            countdowns.appending(path: "record.lock"),
            countdowns.appending(path: "locks", directoryHint: .isDirectory).appending(path: "suspend-probe.lock"),
        ]
        for url in raw ? Array(locks.prefix(1)) : locks {
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let fd = open(url.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
            guard fd >= 0 else { continue }
            defer { close(fd) }
            NSLog("SuspendLockProbe: holding %@ (%@)", url.lastPathComponent, raw ? "raw" : "assert")
            if raw {
                SharedFileLock.debugHoldWithoutAssertion(fd: fd, seconds: 8)
            } else {
                _ = SharedFileLock.withLock(fd: fd, reason: "Plain suspend probe", wait: .seconds(2)) { sleep(8) }
            }
            NSLog("SuspendLockProbe: let go of %@", url.lastPathComponent)
        }
    }
}
#endif
