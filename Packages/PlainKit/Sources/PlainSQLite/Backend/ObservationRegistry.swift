// The SQLite backend, private to Backend/. Design section 4.

import SQLite3
import Synchronization

/// Change tracking for one writer (or in-memory) connection. Touched only on that connection's
/// queue: by the SQLite hooks, by statement epilogues and by observer registration.
final class ObservationRegistry {
    /// A declared table name, kept in its declared case as a NUL-terminated C string, so the hooks
    /// compare it with `sqlite3_stricmp` without allocating.
    struct ObservedTable {
        let name: ContiguousArray<CChar>
        var observers: [ObjectIdentifier: ObserverBox]
    }

    private(set) var tables: [ObservedTable] = []
    /// Bit `i` set: `tables[i]` changed in the current transaction. Plain observes 2 tables.
    var dirty: UInt64 = 0
    /// How SQLite last ended a transaction, as its hooks report it. The last hook wins: a
    /// statement SQLite prepares again outside a transaction rolls its first attempt back and
    /// commits the second (GRDB's `transactionCompletion`).
    enum Completion { case none, commit, rollback }
    var completion = Completion.none
    /// The registration number of the next `afterNextTransaction` callback.
    var nextRegistration: UInt64 = 0
    /// `nextRegistration` when the last hook fired: a callback registered after a transaction
    /// ended (from another callback) waits for the next one, as on GRDB.
    var registrationsAtCompletion: UInt64 = 0
    typealias Callback = (
        registration: UInt64, onCommit: @Sendable (Database) -> Void, onRollback: @Sendable (Database) -> Void
    )
    var pending: [Callback] = []
    var delivering = false

    /// A transaction that ended, detached from the registry for delivery.
    struct TransactionEnd {
        var completion: Completion
        var outcome: NativeConnection.StatementOutcome
        var dirty: UInt64
        /// Callbacks registered before this number hear of this transaction.
        var registrationLimit: UInt64
    }

    /// Transactions that callbacks' own statements ended while callbacks ran.
    var deferredEnds: [TransactionEnd] = []

    static let maximumTableCount = 64

    /// The index of the observed table named `name` (any case), if any.
    @inline(__always)
    func index(of name: UnsafePointer<CChar>) -> Int? {
        for index in tables.indices {
            let matches = tables[index].name.withUnsafeBufferPointer { sqlite3_stricmp(name, $0.baseAddress) == 0 }
            if matches { return index }
        }
        return nil
    }

    /// Registers `box` for `names`. Returns whether the observed set changed.
    func add(_ box: ObserverBox, tracking names: Set<String>) -> Bool {
        var changed = false
        for name in names {
            let cName = ContiguousArray(name.utf8CString)
            let existing = cName.withUnsafeBufferPointer { index(of: $0.baseAddress!) }
            if let existing {
                tables[existing].observers[ObjectIdentifier(box)] = box
            } else {
                precondition(tables.count < Self.maximumTableCount, "too many observed tables")
                tables.append(ObservedTable(name: cName, observers: [ObjectIdentifier(box): box]))
                changed = true
            }
        }
        return changed
    }

    /// Unregisters `box`. Returns whether the observed set changed. Runs between operations.
    /// `dirty` may still hold changes a failed statement committed (they wait for the next
    /// delivery), so the bits of the tables that stay move with them.
    func remove(_ box: ObserverBox) -> Bool {
        let id = ObjectIdentifier(box)
        for index in tables.indices { tables[index].observers[id] = nil }
        guard tables.contains(where: { $0.observers.isEmpty }) else { return false }
        var kept: [ObservedTable] = []
        var keptDirty: UInt64 = 0
        for (index, table) in tables.enumerated() where !table.observers.isEmpty {
            if dirty & (1 << UInt64(index)) != 0 { keptDirty |= 1 << UInt64(kept.count) }
            kept.append(table)
        }
        tables = kept
        dirty = keptDirty
        return true
    }

    /// Bumps every observer of a table in `dirty`.
    func bump(_ dirty: UInt64) {
        guard dirty != 0 else { return }
        var bumped = Set<ObjectIdentifier>()
        for index in tables.indices where dirty & (1 << UInt64(index)) != 0 {
            for (id, box) in tables[index].observers where bumped.insert(id).inserted {
                box.bump()
            }
        }
    }

    // MARK: Hooks (installed once at open; context is this registry, unretained)

    func installHooks(on connection: OpaquePointer) {
        let context = Unmanaged.passUnretained(self).toOpaque()
        sqlite3_update_hook(connection, { context, _, _, table, _ in
            guard let context, let table else { return }
            let registry = Unmanaged<ObservationRegistry>.fromOpaque(context).takeUnretainedValue()
            guard !registry.tables.isEmpty, let index = registry.index(of: table) else { return }
            registry.dirty |= 1 << UInt64(index)
        }, context)
        sqlite3_commit_hook(connection, { context in
            let registry = Unmanaged<ObservationRegistry>.fromOpaque(context!).takeUnretainedValue()
            registry.completion = .commit
            registry.registrationsAtCompletion = registry.nextRegistration
            return 0
        }, context)
        sqlite3_rollback_hook(connection, { context in
            let registry = Unmanaged<ObservationRegistry>.fromOpaque(context!).takeUnretainedValue()
            registry.completion = .rollback
            registry.registrationsAtCompletion = registry.nextRegistration
        }, context)
    }
}

/// One observation's wake-up state. The generation check and the waiter registration are one
/// critical section, so a bump cannot fall between them; each continuation is taken out under the
/// lock and resumed outside it, exactly once.
final class ObserverBox: Sendable {
    private struct State {
        var generation: UInt64 = 0
        var waiter: CheckedContinuation<Void, any Error>?
        var cancelled = false
    }

    private let state = Mutex(State())

    func current() -> UInt64 {
        state.withLock { $0.generation }
    }

    /// Writer queue, after a commit that changed an observed table.
    func bump() {
        let waiter = state.withLock { state in
            state.generation &+= 1
            defer { state.waiter = nil }
            return state.waiter
        }
        waiter?.resume()
    }

    /// Returns once the generation is past `seen`; at once if it already is.
    func wait(after seen: UInt64) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                enum Now { case go, stop, park }
                let now: Now = state.withLock { state in
                    if state.cancelled { return .stop }
                    if state.generation != seen { return .go }
                    state.waiter = continuation
                    return .park
                }
                switch now {
                case .go: continuation.resume()
                case .stop: continuation.resume(throwing: CancellationError())
                case .park: break
                }
            }
        } onCancel: {
            let waiter = state.withLock { state in
                state.cancelled = true
                defer { state.waiter = nil }
                return state.waiter
            }
            waiter?.resume(throwing: CancellationError())
        }
    }
}
