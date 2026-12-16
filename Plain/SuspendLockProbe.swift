#if DEBUG
import Foundation
import Messages
import PlainShared
import UIKit

/// DEBUG-only device proof for 0xdead10cc (`-PlainSuspendLockProbe assert|raw`, docs/decisions.md,
/// "No file lock across a suspension"). When the app goes to the background it holds the App
/// Group's countdown locks (journal, records, one effect lock) for 8 s each, longer than iOS's
/// grace before it suspends an app with no background time. `assert`: through `SharedFileLock`
/// (the app stays awake until the last lock is let go, then suspends: no kill). `raw`: the journal
/// lock with no assertion, as before the fix (iOS kills the app, 0xdead10cc in its crash logs).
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
        NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
            DispatchQueue.global(qos: .utility).async { hold(raw: raw) }
        }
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
