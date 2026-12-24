import Foundation

/// Frees the databases' memory when the system asks for memory or the app leaves the screen
/// (docs/research/grdb-removal.md, "Memory"). Storage never sees UIKit, so the app wires the
/// events here: `AppStores` passes the memory-warning and background notifications, and the
/// release covers the main database and every open profile database (`ProfileDatabases`).
///
/// Events that arrive while a release runs fold into one more release after it.
@MainActor
final class DatabaseMemoryRelease {
    private let center: NotificationCenter
    private let release: @MainActor () async -> Void
    private var observers: [any NSObjectProtocol] = []
    private var running: Task<Void, Never>?
    private var again = false

    init(center: NotificationCenter = .default, events: [Notification.Name], release: @escaping @MainActor () async -> Void) {
        self.center = center
        self.release = release
        observers = events.map { name in
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.requested() }
            }
        }
    }

    isolated deinit {
        for observer in observers { center.removeObserver(observer) }
    }

    /// The release under way, if any, for tests.
    var current: Task<Void, Never>? { running }

    private func requested() {
        guard running == nil else {
            again = true
            return
        }
        running = Task { [weak self] in
            while let self {
                await self.release()
                guard self.again else { break }
                self.again = false
            }
            self?.running = nil
        }
    }
}
