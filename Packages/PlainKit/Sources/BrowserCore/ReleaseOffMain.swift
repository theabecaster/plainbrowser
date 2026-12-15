import Foundation

#if DEBUG
/// Diagnostics-only counts of values handed off to `releaseOffMain` (and its
/// `ConversationViewController` wrappers, `retire` and `swap`).
public enum ReleaseOffMainStats {
    public struct Snapshot: Equatable, Sendable {
        public var total = 0
        public var fromMain = 0
        public var retire = 0
        public var swap = 0
    }

    private final class Store: @unchecked Sendable {
        private let lock = NSLock()
        private var snapshot = Snapshot()

        func recordRelease(onMain: Bool) {
            lock.lock()
            snapshot.total += 1
            if onMain { snapshot.fromMain += 1 }
            lock.unlock()
        }

        func recordRetire() {
            lock.lock()
            snapshot.retire += 1
            lock.unlock()
        }

        func recordSwap() {
            lock.lock()
            snapshot.swap += 1
            lock.unlock()
        }

        func read() -> Snapshot {
            lock.lock()
            let value = snapshot
            lock.unlock()
            return value
        }

        func reset() {
            lock.lock()
            snapshot = Snapshot()
            lock.unlock()
        }
    }

    private static let store = Store()

    public static var snapshot: Snapshot { store.read() }
    public static func reset() { store.reset() }
    public static func recordRetire() { store.recordRetire() }
    public static func recordSwap() { store.recordSwap() }
    fileprivate static func recordRelease(onMain: Bool) { store.recordRelease(onMain: onMain) }
}
#endif

/// A long history let go of: its last reference goes on a background thread, a moment later (so
/// the caller's own reference, still in use, goes first), and freeing thousands of messages or
/// rows never costs the main thread a frame (chat-send-scroll lane).
public func releaseOffMain<T: Sendable>(_ value: T) {
    #if DEBUG
    ReleaseOffMainStats.recordRelease(onMain: Thread.isMainThread)
    #endif
    Task.detached(priority: .background) {
        try? await Task.sleep(for: FixedChoices.messagesRetireDelay)
        withExtendedLifetime(value) {}
    }
}
