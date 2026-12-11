import BrowserCore
import Foundation
import Synchronization
import os

/// The one owner of every task `MessagesEngine` starts: its loops, its timers, its transfers, its
/// publish pump, every piece of one-shot work, the file and crypto work it sends off the engine,
/// and every request a caller makes of it (`OwnedMessagesEngine`). A task is registered in the
/// same step that creates it, and ends its registration as its last act. This file is the only
/// place in `Engine/` that creates a task (`scripts/lib/engine_tasks.py`, run by `check.sh`).
///
/// `close()` works in a fixed order: (1) closed, under the lock registration takes, so a task
/// asked for after that is refused and never starts; (2) every registered task cancelled; (3) a
/// wait until none is left. So when it returns, nothing the engine started still runs, and
/// nothing can touch its store. Sign Out needs that before it closes the store and removes its
/// files; tests need it before they remove a folder a store lives in, and before they change a
/// store under a phone that must not see the change happen (review rounds 1 to 10 found, one
/// round at a time, a task that an older per-task barrier missed).
///
/// Sign Out never waits longer than `messagesSignOutTaskWait` (`close(within:)`): a task still
/// running then is let go (`retired`): it no longer holds the owner, it can start nothing more,
/// and the store it may still hold is closed under it.
///
/// A close can be lifted again (`open`): Sign Out goes on with the next session in the same
/// engine, and a test opens Plain again after it changed the store. Each close holds the owner
/// closed until its own `open`; it admits tasks again only when no close holds it.
final class EngineTasks: @unchecked Sendable {
    /// What a task is, for a test that checks every kind ended, for the settled check (which
    /// waits for work, transfers, the pump and calls, never for a loop or a wake that waits for
    /// its time), and for the log line of a task Sign Out had to let go.
    enum Kind: String, Sendable, CaseIterable {
        /// Runs while Plain is in front: the stream, the outbox, the visible signal, typing's
        /// expiry, the account key's watch.
        case loop
        /// Waits for its time, then starts work: a retry after a rest, the transfers' next try.
        case wake
        /// One-shot work started off a caller's path (a sync, a recheck, a queue batch, a boot,
        /// a file copy or a seal off the engine).
        case work
        /// An upload or a download.
        case transfer
        /// `publishAll`'s rounds.
        case pump
        /// A request a caller made (`OwnedMessagesEngine`): a send, a read, a change.
        case call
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
    /// Callers' requests wait (a Sign Out under way: nothing of the account is shown or sendable
    /// from its tap on; what was asked meanwhile runs after the erase, on no account).
    private var callsHeld = false
    private var callWaiters: [Waiter] = []
    private var next = 0
    private var entries: [Int: Entry] = [:]
    /// Tasks a bounded close let go (`close(within:)`): they hold nothing up, and start nothing.
    private var retired: Set<Int> = []
    /// Waits for no task to be left and no erase owed or running (`close`).
    private var idleWaiters: [Waiter] = []
    /// Work owed once every task now registered has ended (`closeThen`), in order.
    private var afterIdle: [@Sendable () -> Void] = []
    /// Owed work taken out of `afterIdle` and running now: the owner stays closed until it ran.
    private var releasing = 0
    /// Waits for `afterIdle` to have run (`whenReleased`).
    private var releaseWaiters: [Waiter] = []

    private static let log = Logger(subsystem: "dev.abrahamgonzalez.plainbrowser", category: "messages.tasks")

    /// Registers a task about to start. Nil once closed, while callers' requests are held (for
    /// a call), and for a task asked for by one that was let go or has ended (`parent`: the task
    /// that asked, when the asking code runs outside it, as a transfer's progress callback does):
    /// the task must not start.
    func register(_ kind: Kind, parent: Mark? = nil) -> Int? {
        let me = (parent ?? Self.current).flatMap { $0.owner == ObjectIdentifier(self) ? $0.id : nil }
        return lock.withLock {
            guard !closed, !(kind == .call && callsHeld), !(me.map(retired.contains) ?? false) else { return nil }
            // Asked for from outside a task (a callback) on behalf of one that ended: nothing.
            if parent != nil, let me, entries[me] == nil { return nil }
            next += 1
            entries[next] = Entry(kind: kind)
            return next
        }
    }

    /// A call's admission, in one step with its registration: `.held` while a Sign Out holds
    /// callers' requests (wait and ask again), `.refused` once closed.
    enum Admission { case admitted(Int), held, refused }

    func admitCall() -> Admission {
        lock.withLock {
            if closed { return .refused }
            if callsHeld { return .held }
            next += 1
            entries[next] = Entry(kind: .call)
            return .admitted(next)
        }
    }

    /// The task running now, as `spawn` marks it, for code it hands to a callback.
    var currentMark: Mark? {
        Self.current.flatMap { $0.owner == ObjectIdentifier(self) ? $0 : nil }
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
        var owed: [@Sendable () -> Void] = []
        let resume = lock.withLock { () -> [Waiter] in
            entries[id] = nil
            retired.remove(id)
            if entries.isEmpty, !afterIdle.isEmpty {
                owed = afterIdle
                afterIdle = []
                releasing += owed.count
            }
            return takeIdleWaiters()
        }
        for w in resume { w.resume() }
        if !owed.isEmpty { runOwed(owed) }
    }

    /// Steps (1) to (3): closed, every task cancelled, then a wait until none is left and no
    /// erase waits to let its store go or is letting it go (`closeThen`). Returns with the owner
    /// still closed: `open` lifts this close. Never from one of this owner's tasks: it would
    /// wait for itself (`closeThen` is the way there).
    func close() async {
        precondition(!isRunningInOwnTask, "EngineTasks.close() from one of its own tasks would wait for itself")
        let waiter = closeAndCancel()
        // Not ended by a cancel of the caller: close returns only once every task ended.
        await waiter.wait(cancellable: false)
    }

    /// `close`, for at most `seconds`. Empty when every task ended. Otherwise the tasks still
    /// running, by kind: they are let go (`retired`), so the owner is idle; each ends on its own
    /// time, holds nothing up and starts nothing. Their kinds are logged, never what they hold.
    func close(within seconds: TimeInterval) async -> [Kind: Int] {
        precondition(!isRunningInOwnTask, "EngineTasks.close(within:) from one of its own tasks would wait for itself")
        let waiter = closeAndCancel()
        // The bound is the clock's alone: a cancel of the caller neither ends the wait early
        // nor lets tasks go before it.
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + seconds) { waiter.resume() }
        await waiter.wait(cancellable: false)
        if lock.withLock({ isIdle }) { return [:] }
        var owed: [@Sendable () -> Void] = []
        let (stuck, resume) = lock.withLock { () -> ([Kind: Int], [Waiter]) in
            let stuck = entries.values.reduce(into: [Kind: Int]()) { $0[$1.kind, default: 0] += 1 }
            retired.formUnion(entries.keys)
            entries = [:]
            if !afterIdle.isEmpty {
                owed = afterIdle
                afterIdle = []
                releasing += owed.count
            }
            return (stuck, takeIdleWaiters())
        }
        for w in resume { w.resume() }
        if !owed.isEmpty { runOwed(owed) }
        if !stuck.isEmpty {
            let kinds = stuck.sorted { $0.key.rawValue < $1.key.rawValue }.map { "\($0.key.rawValue)=\($0.value)" }.joined(separator: " ")
            Self.log.error("tasks still running after \(seconds, privacy: .public) s, let go: \(kinds, privacy: .public)")
        }
        return stuck
    }

    private func closeAndCancel() -> Waiter {
        let waiter = Waiter()
        let (cancels, idle) = lock.withLock { () -> ([@Sendable () -> Void], Bool) in
            closes += 1
            let idle = isIdle
            if !idle { idleWaiters.append(waiter) }
            return (entries.values.compactMap(\.cancel), idle)
        }
        for cancel in cancels { cancel() }
        if idle { waiter.resume() }
        return waiter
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

    /// Callers' requests held (`whenCallsAdmitted`), or let go.
    func holdCalls(_ hold: Bool) {
        let waiters = lock.withLock { () -> [Waiter] in
            callsHeld = hold
            guard !hold else { return [] }
            defer { callWaiters = [] }
            return callWaiters
        }
        for w in waiters { w.resume() }
    }

    /// Returns once callers' requests are not held (a cancel of the caller ends the wait too).
    func whenCallsAdmitted() async {
        let waiter = Waiter()
        let held = lock.withLock { () -> Bool in
            guard callsHeld else { return false }
            callWaiters.append(waiter)
            return true
        }
        if held { await waiter.wait() }
    }

    /// Returns once no `closeThen` waits for its tasks. Throws when the caller is one of the
    /// tasks it waits for: it would wait for itself; it is cancelled work of a session that ended.
    func whenReleased() async throws {
        if isRunningInOwnTask {
            if lock.withLock({ !afterIdle.isEmpty || releasing > 0 }) { throw CancellationError() }
            return
        }
        let waiter = Waiter()
        let pending = lock.withLock { () -> Bool in
            guard !afterIdle.isEmpty || releasing > 0 else { return false }
            releaseWaiters.append(waiter)
            return true
        }
        if pending { await waiter.wait() }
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
    private func takeIdleWaiters() -> [Waiter] {
        guard isIdle else { return [] }
        defer { idleWaiters = [] }
        return idleWaiters
    }

    /// The owed work of `closeThen` (counted in `releasing`, which keeps the owner closed until
    /// it ran), then the waiters told.
    private func runOwed(_ owed: [@Sendable () -> Void]) {
        for work in owed { work() }
        let waiters = lock.withLock { () -> [Waiter] in
            releasing -= owed.count
            guard afterIdle.isEmpty, releasing == 0 else { return [] }
            defer { releaseWaiters = [] }
            return releaseWaiters + takeIdleWaiters()
        }
        for w in waiters { w.resume() }
    }

    // MARK: Off the engine

    /// `body` off the engine (a file copy, a seal, a picture made smaller), as one of the
    /// owner's tasks: a close cancels it and waits for it; a cancel of the caller reaches it.
    /// Throws `CancellationError` when closed (it never starts).
    func detached<T: Sendable>(
        _ priority: TaskPriority = .utility, _ body: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        guard let id = register(.work) else { throw CancellationError() }
        let mark = Mark(owner: ObjectIdentifier(self), id: id)
        let task = Task.detached(priority: priority) {
            defer { self.end(id) }
            return try await Self.$current.withValue(mark) { try await body() }
        }
        attach(id) { task.cancel() }
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }
}

/// One wait for a pass, a round, an idle owner or a release run by another task: it ends when
/// resumed, or when the waiting task is cancelled, whichever comes first. A cancelled caller
/// never holds a close up on work that is not its own.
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

    func wait(cancellable: Bool = true) async {
        guard cancellable else {
            return await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                let done = state.withLock { state -> Bool in
                    if !state.done { state.waiting = c }
                    return state.done
                }
                if done { c.resume() }
            }
        }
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

// MARK: Starting tasks

extension MessagesEngine {
    /// Starts `work` as a task of this engine, registered with `tasks` in this step, so a close
    /// that comes later cancels it and waits for it. Nil when the engine is closed: nothing
    /// starts. `work` runs on the engine, as a `Task {}` started here would.
    @discardableResult
    func spawn<T: Sendable>(_ kind: EngineTasks.Kind = .work, _ work: @escaping @Sendable (isolated MessagesEngine) async -> T) -> Task<T, Never>? {
        guard let id = tasks.register(kind) else { return nil }
        let mark = EngineTasks.Mark(owner: ObjectIdentifier(tasks), id: id)
        let task = Task {
            defer { self.tasks.end(id) }
            return await EngineTasks.$current.withValue(mark) { await work(self) }
        }
        tasks.attach(id) { task.cancel() }
        return task
    }

    /// `spawn` for work that throws.
    func spawnThrowing<T: Sendable>(
        _ kind: EngineTasks.Kind = .work, _ work: @escaping @Sendable (isolated MessagesEngine) async throws -> T
    ) -> Task<T, any Error>? {
        guard let id = tasks.register(kind) else { return nil }
        let mark = EngineTasks.Mark(owner: ObjectIdentifier(tasks), id: id)
        let task = Task {
            defer { self.tasks.end(id) }
            return try await EngineTasks.$current.withValue(mark) { try await work(self) }
        }
        tasks.attach(id) { task.cancel() }
        return task
    }

    /// `spawn` for a caller off the engine (a database write, a transfer's progress, a new
    /// listener, a caller's request): registered in the caller's step, the work hops onto it.
    @discardableResult
    nonisolated func spawnOff<T: Sendable>(
        _ kind: EngineTasks.Kind = .work, parent: EngineTasks.Mark? = nil, _ work: @escaping @Sendable (isolated MessagesEngine) async -> T
    ) -> Task<T, Never>? {
        guard let id = tasks.register(kind, parent: parent) else { return nil }
        let mark = EngineTasks.Mark(owner: ObjectIdentifier(tasks), id: id)
        let task = Task {
            defer { self.tasks.end(id) }
            return await EngineTasks.$current.withValue(mark) { await work(self) }
        }
        tasks.attach(id) { task.cancel() }
        return task
    }

    // MARK: Callers' requests

    /// A caller's request (`OwnedMessagesEngine`), run as one of the engine's tasks: refused
    /// (`refused`) once the engine is closed, counted while it runs, cancelled and waited for by
    /// a close; the caller's own cancel reaches it. A Sign Out under way, and an erase that waits
    /// to let its store go, are waited for first, not refused: the request then runs on no
    /// account. From one of the engine's own tasks it runs in place: it is owned already.
    nonisolated func call<T: Sendable>(_ refused: T, _ work: @escaping @Sendable (isolated MessagesEngine) async -> T) async -> T {
        if tasks.isRunningInOwnTask { return await work(self) }
        guard let id = await admit() else { return refused }
        let mark = EngineTasks.Mark(owner: ObjectIdentifier(tasks), id: id)
        let task = Task {
            defer { self.tasks.end(id) }
            return await EngineTasks.$current.withValue(mark) { await work(self) }
        }
        tasks.attach(id) { task.cancel() }
        return await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }

    /// A call's registration: after a pending erase's release, admitted in the same step that
    /// checks no Sign Out holds requests (a held one waits and asks again). Nil when closed, or
    /// when the caller was cancelled meanwhile.
    private nonisolated func admit() async -> Int? {
        try? await tasks.whenReleased()
        while !Task.isCancelled {
            switch tasks.admitCall() {
            case .admitted(let id): return id
            case .refused: return nil
            case .held: await tasks.whenCallsAdmitted()
            }
        }
        return nil
    }

    /// `call` for a request that throws: refused, it throws `MessagesError.notSignedIn`.
    nonisolated func callThrowing<T: Sendable>(_ work: @escaping @Sendable (isolated MessagesEngine) async throws -> T) async throws -> T {
        if tasks.isRunningInOwnTask { return try await work(self) }
        guard let id = await admit() else {
            try Task.checkCancellation()
            throw MessagesError.notSignedIn
        }
        let mark = EngineTasks.Mark(owner: ObjectIdentifier(tasks), id: id)
        let task = Task {
            defer { self.tasks.end(id) }
            return try await EngineTasks.$current.withValue(mark) { try await work(self) }
        }
        tasks.attach(id) { task.cancel() }
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }
}
