import Foundation
import Synchronization

/// The one owner of every task `MessagesEngine` starts: its loops, its timers, its transfers, its
/// publish pump and every piece of one-shot work. A task is registered in the same step that
/// creates it (`MessagesEngine.spawn`), and ends its registration as its last act; nothing in
/// the engine starts a task any other way.
///
/// `close()` works in a fixed order: (1) closed, under the lock registration takes, so a task
/// asked for after that is refused and never starts; (2) every registered task cancelled; (3) a
/// wait until none is left. So when it returns, nothing the engine started still runs, and
/// nothing can touch its store. Sign Out needs that before it closes the store and removes its
/// files; tests need it before they remove a folder a store lives in, and before they change a
/// store under a phone that must not see the change happen (review rounds 1 to 10 found, one
/// round at a time, a task that an older per-task barrier missed).
///
/// A close can be lifted again (`open`): Sign Out goes on with the next session in the same
/// engine, and a test opens Plain again after it changed the store. Each close holds the owner
/// closed until its own `open`; it admits tasks again only when no close holds it.
final class EngineTasks: @unchecked Sendable {
    /// What a task is, for a test that checks every kind ended and for the settled check (which
    /// waits for work, transfers and the pump, never for a loop or a wake that waits for its time).
    enum Kind: String, Sendable, CaseIterable {
        /// Runs while Plain is in front: the stream, the outbox, the visible signal, typing's
        /// expiry, the account key's watch.
        case loop
        /// Waits for its time, then starts work: a retry after a rest, the transfers' next try.
        case wake
        /// One-shot work started off a caller's path (a sync, a recheck, a queue batch, a boot).
        case work
        /// An upload or a download.
        case transfer
        /// `publishAll`'s rounds.
        case pump
    }

    /// A registered task: its owner and its number.
    struct Mark: Sendable {
        let owner: ObjectIdentifier
        let id: Int
    }

    /// The registered task running now, as `spawn` marks it.
    @TaskLocal static var current: Mark?

    private struct Entry {
        let kind: Kind
        var cancel: (@Sendable () -> Void)?
    }

    private let lock = NSLock()
    /// `close` calls not yet lifted by `open`. Tasks are admitted only with none, and no
    /// `closeThen` waiting for its tasks (`afterIdle`).
    private var closes = 0
    private var next = 0
    private var entries: [Int: Entry] = [:]
    /// Waits for no task to be left and no erase owed or running (`close`).
    private var idleWaiters: [CheckedContinuation<Void, Never>] = []
    /// Work owed once every task now registered has ended (`closeThen`), in order.
    private var afterIdle: [@Sendable () -> Void] = []
    /// Owed work taken out of `afterIdle` and running now: the owner stays closed until it ran.
    private var releasing = 0
    /// Waits for `afterIdle` to have run (`whenReleased`).
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    /// Registers a task about to start. Nil once closed: the task must not start.
    func register(_ kind: Kind) -> Int? {
        lock.withLock {
            guard !closed else { return nil }
            next += 1
            entries[next] = Entry(kind: kind)
            return next
        }
    }

    /// The handle of a registered task, to cancel it. One that a close reached between its
    /// registration and this call is cancelled here; one that already ended is left alone.
    func attach(_ id: Int, cancel: @escaping @Sendable () -> Void) {
        let cancelNow = lock.withLock { () -> Bool in
            guard entries[id] != nil else { return false }
            entries[id]?.cancel = cancel
            return closed
        }
        if cancelNow { cancel() }
    }

    /// A registered task's last act.
    func end(_ id: Int) {
        var resume: [CheckedContinuation<Void, Never>] = []
        var owed: [@Sendable () -> Void] = []
        lock.withLock {
            entries[id] = nil
            if entries.isEmpty, !afterIdle.isEmpty {
                owed = afterIdle
                afterIdle = []
                releasing += owed.count
            }
            resume = takeIdleWaiters()
        }
        for c in resume { c.resume() }
        if !owed.isEmpty { runOwed(owed) }
    }

    /// Steps (1) to (3): closed, every task cancelled, then a wait until none is left and no
    /// erase waits to let its store go or is letting it go (`closeThen`). Returns with the owner
    /// still closed: `open` lifts this close. Never from one of this owner's tasks: it would
    /// wait for itself (`closeThen` is the way there).
    func close() async {
        precondition(!isRunningInOwnTask, "EngineTasks.close() from one of its own tasks would wait for itself")
        let cancels = lock.withLock { () -> [@Sendable () -> Void] in
            closes += 1
            return entries.values.compactMap(\.cancel)
        }
        for cancel in cancels { cancel() }
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            let now = lock.withLock { () -> Bool in
                if isIdle { return true }
                idleWaiters.append(done)
                return false
            }
            if now { done.resume() }
        }
    }

    /// The caller is one of this owner's tasks.
    var isRunningInOwnTask: Bool {
        guard let me = Self.current, me.owner == ObjectIdentifier(self) else { return false }
        return lock.withLock { entries[me.id] != nil }
    }

    /// Steps (1) and (2) now, without waiting: `work` runs once every task registered now has
    /// ended (at once when none runs), then this close is lifted. For a caller that must not
    /// suspend (an erase in the middle of a step) and may itself be one of the tasks.
    func closeThen(_ work: @escaping @Sendable () -> Void) {
        let (cancels, idle) = lock.withLock { () -> ([@Sendable () -> Void], Bool) in
            let idle = entries.isEmpty
            if idle { releasing += 1 } else { afterIdle.append(work) }
            return (entries.values.compactMap(\.cancel), idle)
        }
        for cancel in cancels { cancel() }
        if idle { runOwed([work]) }
    }

    /// Lifts one close (`close`). Tasks are admitted again when no close holds the owner.
    func open() {
        lock.withLock { closes = max(0, closes - 1) }
    }

    /// Returns once no `closeThen` waits for its tasks. Throws when the caller is one of the
    /// tasks it waits for: it would wait for itself; it is cancelled work of a session that ended.
    func whenReleased() async throws {
        let pending = lock.withLock { !afterIdle.isEmpty || releasing > 0 }
        guard pending else { return }
        if isRunningInOwnTask { throw CancellationError() }
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            let now = lock.withLock { () -> Bool in
                if afterIdle.isEmpty, releasing == 0 { return true }
                releaseWaiters.append(done)
                return false
            }
            if now { done.resume() }
        }
    }

    /// Registered tasks, by kind.
    var running: [Kind: Int] {
        lock.withLock { entries.values.reduce(into: [:]) { $0[$1.kind, default: 0] += 1 } }
    }

    /// No registered task of these kinds runs.
    func none(of kinds: Set<Kind>) -> Bool {
        lock.withLock { !entries.values.contains { kinds.contains($0.kind) } }
    }

    /// A close holds the owner: a task asked for now is refused.
    var isClosed: Bool { lock.withLock { closed } }

    /// Under the lock.
    private var closed: Bool { closes > 0 || !afterIdle.isEmpty || releasing > 0 }

    /// Under the lock: no task, and no erase owed or running.
    private var isIdle: Bool { entries.isEmpty && afterIdle.isEmpty && releasing == 0 }

    /// Under the lock: the close waiters to resume, when idle.
    private func takeIdleWaiters() -> [CheckedContinuation<Void, Never>] {
        guard isIdle else { return [] }
        defer { idleWaiters = [] }
        return idleWaiters
    }

    /// The owed work of `closeThen` (counted in `releasing`, which keeps the owner closed until
    /// it ran), then the waiters told.
    private func runOwed(_ owed: [@Sendable () -> Void]) {
        for work in owed { work() }
        let waiters = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            releasing -= owed.count
            guard afterIdle.isEmpty, releasing == 0 else { return [] }
            defer { releaseWaiters = [] }
            return releaseWaiters + takeIdleWaiters()
        }
        for c in waiters { c.resume() }
    }
}

/// One wait for a pass or a round run by another task: it ends when that pass resumes it, or
/// when the waiting task is cancelled (a close), whichever comes first. A cancelled caller never
/// holds a close up on work that is not its own.
final class Waiter: Sendable {
    private let state = Mutex<(done: Bool, waiting: CheckedContinuation<Void, Never>?)>((false, nil))

    func resume() {
        let waiting = state.withLock { state -> CheckedContinuation<Void, Never>? in
            state.done = true
            defer { state.waiting = nil }
            return state.waiting
        }
        waiting?.resume()
    }

    func wait() async {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                let done = state.withLock { state -> Bool in
                    if !state.done { state.waiting = c }
                    return state.done
                }
                if done { c.resume() }
            }
        } onCancel: { resume() }
    }
}
