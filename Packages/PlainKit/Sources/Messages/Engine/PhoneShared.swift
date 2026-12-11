import BrowserCore
import Foundation
import MessagesCore

/// What one phone's engines share across sessions (`OwnedMessagesEngine` makes one per phone):
/// the app's listeners, which hear one engine at a time; the root files' stand-ins when there is
/// no folder (tests); and the sessions that were left and whose engine is still letting its work
/// go (docs/decisions.md, "Messages engine: one owner for every task; Sign Out: one engine per
/// session").
final class PhoneShared: @unchecked Sendable {
    let events = SessionOutlet<MessagesBackendEvent>()
    let scans = SessionOutlet<CodeScan>()
    let accepts = SessionOutlet<String>()
    /// Without a folder (tests), what the root files hold.
    let memory = PhoneMemory()

    /// The listeners hear `engine` from now on, on every stream.
    func listenTo(_ engine: MessagesEngine) {
        let id = ObjectIdentifier(engine)
        events.listen(to: id)
        scans.listen(to: id)
        accepts.listen(to: id)
    }

    /// A left session whose store folder may still be on disk.
    struct Detached: Sendable {
        let engine: ObjectIdentifier
        let folder: URL?
        let store: MessagesStore?
    }

    private let lock = NSLock()
    /// Oldest first (`FixedChoices.messagesDetachedStoresMax`).
    private var detached: [Detached] = []
    /// Pending sign-outs whose old engine still sends what the account lacks: the current
    /// engine's pass over pending sign-outs leaves them until that flush let them go.
    private var flushing: Set<ID16> = []

    /// A session was left: its folder stays while its engine's work ends. Returns the left
    /// sessions over `messagesDetachedStoresMax`, oldest first, which the caller removes now.
    func detach(_ left: Detached, flushing id: ID16?) -> [Detached] {
        lock.withLock {
            if let id { flushing.insert(id) }
            detached.append(left)
            let over = max(0, detached.count - FixedChoices.messagesDetachedStoresMax)
            defer { detached.removeFirst(over) }
            return Array(detached.prefix(over))
        }
    }

    /// The left session's store was closed and its folder removed.
    func released(_ engine: ObjectIdentifier) {
        lock.withLock { detached.removeAll { $0.engine == engine } }
    }

    /// The old engine's flush let go of this pending sign-out.
    func flushEnded(_ id: ID16) {
        _ = lock.withLock { flushing.remove(id) }
    }

    func isFlushing(_ id: ID16) -> Bool { lock.withLock { flushing.contains(id) } }

    /// A store folder a left session's engine may still write into: a start's sweep leaves it.
    func isDetached(folder name: String) -> Bool {
        lock.withLock { detached.contains { $0.folder?.lastPathComponent == name } }
    }

    /// Left sessions whose folder may still be on disk (tests).
    var detachedCount: Int { lock.withLock { detached.count } }
}

/// The wrapper an engine was made by, for the leave that starts inside it (an account deleted
/// elsewhere, `MessagesEngine.leaveNow`). Weak: the wrapper holds its engines.
final class HostLink: @unchecked Sendable {
    private let lock = NSLock()
    private weak var held: OwnedMessagesEngine?

    var owner: OwnedMessagesEngine? {
        get { lock.withLock { held } }
        set { lock.withLock { held = newValue } }
    }
}

/// The root files' stand-ins without a folder (tests): one phone's, shared by its engines, as
/// the files are.
final class PhoneMemory: @unchecked Sendable {
    private let lock = NSLock()
    private var session: Data?
    private var signOuts: [String] = []
    private var leftovers: [String: Data] = [:]

    var sessionData: Data? {
        get { lock.withLock { session } }
        set { lock.withLock { session = newValue } }
    }

    var signOutIDs: [String] {
        get { lock.withLock { signOuts } }
        set { lock.withLock { signOuts = newValue } }
    }

    func leftovers(_ id: String) -> Data? { lock.withLock { leftovers[id] } }
    func setLeftovers(_ data: Data?, for id: String) { lock.withLock { leftovers[id] = data } }
}

/// The app's listeners of one of the engines' streams. They hear one engine at a time
/// (`listen(to:)`): from the step that switches to a new engine on, nothing the old one sends
/// reaches them. A listener comes and goes without a task.
final class SessionOutlet<Element: Sendable>: @unchecked Sendable {
    /// Recursive: a stream's termination handler removes its listener, and it may run inside a
    /// yield (a stream already gone).
    private let lock = NSRecursiveLock()
    private var listeners: [UUID: AsyncStream<Element>.Continuation] = [:]
    private var source: ObjectIdentifier?

    func add(_ continuation: AsyncStream<Element>.Continuation) -> UUID {
        let key = UUID()
        lock.withLock { listeners[key] = continuation }
        return key
    }

    func remove(_ key: UUID) { lock.withLock { listeners[key] = nil } }

    /// The engine the listeners hear from now on.
    func listen(to engine: ObjectIdentifier) { lock.withLock { source = engine } }

    /// `element` to every listener (or to `key` alone), if `engine` is the one they hear. Under
    /// the lock, so a switch never lets an older engine's event through after it.
    func yield(_ element: Element, from engine: ObjectIdentifier, to key: UUID? = nil) {
        lock.withLock {
            guard source == engine else { return }
            if let key {
                listeners[key]?.yield(element)
            } else {
                for c in listeners.values { c.yield(element) }
            }
        }
    }
}

/// Shut at the tap of Sign Out (and at every other leave of a session): from that step on, the
/// engine that held the session writes nothing outside its own store folder. Its Keychain
/// writes and deletes are refused and its reads find nothing (`FencedSecrets`; the next
/// session reuses the same items), and its root files (`session.json`, the profile photo, the
/// pending sign-outs, the accept latch) and App Group files are left alone. One exception, until
/// the Sign Out's flush ends: the leftovers file of its own pending sign-out.
final class EngineFence: @unchecked Sendable {
    private let lock = NSLock()
    private var shut = false
    private var leftovers: ID16?

    var isShut: Bool { lock.withLock { shut } }

    /// From now on nothing shared is written. `leftovers`: the pending sign-out whose leftovers
    /// the flush still writes (`endLeftovers`).
    func shut(keepingLeftoversOf leftovers: ID16?) {
        lock.withLock {
            shut = true
            self.leftovers = leftovers
        }
    }

    func endLeftovers() { lock.withLock { leftovers = nil } }

    /// `body` while the fence is open, under its lock (a write that began ends before the fence
    /// shuts); nil once shut.
    func whileOpen<T>(_ body: () throws -> T) rethrows -> T? {
        try lock.withLock {
            if shut { return nil }
            return try body()
        }
    }

    /// `body` for a pending sign-out's leftovers: while open, or for the one the flush writes.
    func forLeftovers<T>(of id: ID16, _ body: () throws -> T) rethrows -> T? {
        try lock.withLock {
            guard !shut || leftovers == id else { return nil }
            return try body()
        }
    }
}

/// The engine's Keychain, through its fence (`EngineFence`). Once shut, only the account key is
/// read (the Sign Out's flush seals what it sends with it); every other read finds nothing, and
/// every write and delete is refused.
struct FencedSecrets: SecretStore {
    let inner: any SecretStore
    let fence: EngineFence

    struct Shut: Error {}

    func read(_ item: SecretItem) throws -> Data? {
        if case .accountKey = item { return try inner.read(item) }
        return try fence.whileOpen { try inner.read(item) } ?? nil
    }

    func write(_ item: SecretItem, _ value: Data) throws {
        guard try fence.whileOpen({ try inner.write(item, value) }) != nil else { throw Shut() }
    }

    func delete(_ item: SecretItem) throws {
        guard try fence.whileOpen({ try inner.delete(item) }) != nil else { throw Shut() }
    }

    func prekeyIDs() throws -> [ID16] {
        try fence.whileOpen { try inner.prekeyIDs() } ?? []
    }

    func deleteDeviceItems() throws {
        guard try fence.whileOpen({ try inner.deleteDeviceItems() }) != nil else { throw Shut() }
    }
}
