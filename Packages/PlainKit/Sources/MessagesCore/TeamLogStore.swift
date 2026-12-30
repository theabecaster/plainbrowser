import Foundation
import Synchronization

/// Whether this phone's help log is owed an erase after a delete. `unknown`: the engine cannot say
/// now.
public enum TeamHelpEraseState: Sendable, Equatable {
    case none
    case owed(String)
    case unknown
}

/// "<serial>.<id>", the serial one past the last delete's, so the log's owner tells a newer delete
/// from an older one whatever the clock says. A token without one is serial 0.
public enum TeamEraseToken {
    public static func make(serial: UInt64, id: String) -> String { "\(serial).\(id)" }

    public static func serial(_ token: String) -> UInt64 {
        guard let dot = token.firstIndex(of: ".") else { return 0 }
        return UInt64(token[..<dot]) ?? 0
    }
}

/// Who may open the help log: the account's turn, and whether an account is signed in. The engine
/// closes it before it removes a signed-out account's files, and the log's folder is made only
/// under its lock: so an open under way never makes a removed account's folder again, and a chat
/// made before a sign-out or a delete never opens after it.
public final class TeamLogGate: Sendable {
    private struct State {
        var turn = 0
        var open: Bool
    }

    private let state: Mutex<State>

    /// - Parameter open: an account is signed in (a store with no engine: fixtures, tests).
    public init(open: Bool = true) {
        state = Mutex(State(open: open))
    }

    /// A chat takes it when it is made and opens with it. A sign-out and a delete of the help chat
    /// move it.
    public var turn: Int { state.withLock { $0.turn } }

    /// The account is leaving: every chat made before now opens nothing. `close`: nothing opens
    /// until `admit` (the engine, before it removes the files).
    public func leave(close: Bool = false) {
        state.withLock {
            $0.turn += 1
            if close { $0.open = false }
        }
    }

    /// Called in the delete's transaction, before the erase it owes can be read: a chat made before
    /// now opens nothing, however late its open comes. Its open would otherwise wait on this
    /// delete's erase like a chat made after it, and save what it was asked before the delete.
    public func chatDeleted() {
        state.withLock { $0.turn += 1 }
    }

    /// An account is ready: chats made from now on may open.
    public func admit() {
        state.withLock { $0.open = true }
    }

    /// Runs `body` under the lock while a chat that took `turn` may open; false when it may not.
    func whileOpen(_ turn: Int, _ body: () -> Void) -> Bool {
        state.withLock { now in
            guard now.open, now.turn == turn else { return false }
            body()
            return true
        }
    }
}

/// The one owner of the help log's files on this device: every read, write, delete and erase goes
/// through it, off the main thread. A step that waited on the engine or the screen goes on only
/// when no delete or sign-out came meanwhile.
///
/// - Only a valid lease writes, and only while the engine positively says no erase is owed: unknown
///   is never "none".
/// - A delete ends every valid lease and closes its chats, so nothing written before it comes back.
///   A chat opened while the erase is owed reads nothing and gets a lease that becomes valid once
///   that erase is done (`settle`); its latest write meanwhile is held and saved then.
/// - An open waits while the engine cannot say: a chat never starts on a log it may not read, nor
///   with a lease that cannot save.
/// - The engine's answer is read again when a delete or settle ran while it was being read.
public actor TeamLogStore {
    private struct Leases {
        var valid: Set<Int> = []
        /// Leases of chats opened while an erase was owed, by that erase's token.
        var pending: [Int: String] = [:]
        /// The latest write of a pending lease, by token: saved when that erase settles.
        var held: [String: Data] = [:]
        /// By lease: an older revision never lands after a newer one.
        var revisions: [Int: Int] = [:]
    }

    private struct Erase {
        /// The token whose removal the engine was told of, and the one still to settle: a later
        /// "none" settles it, also after reads that failed.
        var acknowledged: String?
        var unsettled: String?
    }

    /// Where one erase step left the erase: finished, go on now, or try again later.
    private enum Step { case done, next, later }

    private var files: [URL: Leases] = [:]
    private var nextLease = 1
    /// Moves on every delete, settle, erase and sign-out: an engine answer asked for before one is
    /// read again.
    private var changes = 0
    /// Moves on every delete event and sign-out: an erase step that waited across one stops, so it
    /// never undoes a newer delete's bookkeeping.
    private var generation = 0
    /// Who may open (`TeamLogGate`): the engine's when there is one.
    public nonisolated let gate: TeamLogGate
    /// Moves on every lease an open makes valid: an "owed" read before one is from before that
    /// erase was done, and is read again.
    private var grants = 0
    private var erase = Erase()
    /// The newest delete whose file this store removed: a late event for it, or an older one, ends
    /// nothing.
    private var erasedSerial: UInt64 = 0
    /// The log the erase runs for (the signed-in account's), and how its chats close.
    private var target: URL?
    private var close: (@MainActor @Sendable (Set<Int>) -> Void)?
    private var eraseTask: Task<Void, Never>?
    private var eraseAgain = false

    private let eraseState: @Sendable () async -> TeamHelpEraseState
    private let acknowledge: @Sendable (String) async -> Void
    private let remover: @Sendable (URL) -> Bool
    private let openRetries: [Duration]
    private var eraseRetries: [Duration]

    /// - Parameters:
    /// - eraseState: the engine's record of an erase owed (`teamHelpEraseState`).
    /// - acknowledge: tells the engine the file is gone for a token (`teamHelpErased`).
    /// - remover: true when the file is gone.
    /// - openRetries: the waits before an open asks again while the engine cannot say; the last
    ///   repeats.
    /// - eraseRetries: the waits between erase steps that cannot finish yet; the last repeats while
    ///   the account stays.
    public init(
        gate: TeamLogGate = TeamLogGate(),
        eraseState: @escaping @Sendable () async -> TeamHelpEraseState = { .none },
        acknowledge: @escaping @Sendable (String) async -> Void = { _ in },
        remover: @escaping @Sendable (URL) -> Bool = { TeamLogStore.remove($0) },
        openRetries: [Duration] = [.milliseconds(250), .milliseconds(500), .seconds(1), .seconds(2), .seconds(5)],
        eraseRetries: [Duration] = [.seconds(2), .seconds(4), .seconds(8), .seconds(16), .seconds(30), .seconds(60), .seconds(120)]
    ) {
        self.gate = gate
        self.eraseState = eraseState
        self.acknowledge = acknowledge
        self.remover = remover
        self.openRetries = openRetries
        self.eraseRetries = eraseRetries
    }

    /// Read again while a delete or settle ran during the read; unknown after a few tries.
    private func current() async -> TeamHelpEraseState {
        for _ in 0..<5 {
            let seen = changes
            let state = await eraseState()
            if seen == changes { return state }
        }
        return .unknown
    }

    /// `TeamLogGate.turn`, taken when a chat is made, so an open that reaches the store after a
    /// sign-out never opens as the next account.
    public nonisolated var account: Int { gate.turn }

    /// Called on the caller's thread before `retire(left: true)` is queued.
    public nonisolated func leave() {
        gate.leave()
    }

    /// The log's bytes and the lease its writes carry. No bytes while an erase is owed: a deleted
    /// log never comes back. While the engine cannot say, it waits. A cancelled open, or one made
    /// before a sign-out or a delete, gets lease 0, which never writes and makes no folder.
    public func open(_ url: URL, account taken: Int? = nil) async -> (data: Data?, lease: Int) {
        let account = taken ?? self.account
        guard account == self.account else { return (nil, 0) }
        var state = await current()
        var waits = openRetries[...]
        while state == .unknown {
            if Task.isCancelled || account != self.account { return (nil, 0) }
            try? await Task.sleep(for: waits.popFirst() ?? openRetries.last ?? .seconds(5))
            state = await current()
        }
        guard account == self.account else { return (nil, 0) }
        // Under the gate's lock: the engine closes the gate before it removes a signed-out
        // account's files, so an open under way never makes them again.
        guard gate.whileOpen(account, { Self.makeFolder(for: url) }) else { return (nil, 0) }
        let lease = nextLease
        nextLease += 1
        switch state {
        case .none:
            files[url, default: Leases()].valid.insert(lease)
            grants += 1
            return (try? Data(contentsOf: url), lease)
        case .owed(let token):
            files[url, default: Leases()].pending[lease] = token
            return (nil, lease)
        case .unknown:
            return (nil, 0)
        }
    }

    /// For the Messages list's row: no lease, no folder made, nothing waited for. Nil while an
    /// erase is owed or unknown, or for an account that left.
    public func peek(_ url: URL, account taken: Int) async -> Data? {
        guard taken == account, await current() == .none, taken == account else { return nil }
        return try? Data(contentsOf: url)
    }

    /// Drops the answers' signed envelopes older than 30 days (`TeamLogEvidence`) from a log no
    /// chat has open; an open chat drops its own as it saves.
    public func expireEvidence(_ url: URL, account taken: Int, now: Date = Date()) async {
        guard taken == account, await current() == .none, taken == account,
              files[url]?.valid.isEmpty ?? true, files[url]?.pending.isEmpty ?? true,
              let log = try? Data(contentsOf: url), let left = TeamLogEvidence.expired(in: log, now: now)
        else { return }
        Self.save(left, to: url)
    }

    /// Writes the log for a valid lease while no erase is owed; anything else is dropped. A
    /// `revision` older than one already taken is dropped, also after a wait for the engine; 0 is
    /// unordered.
    public func write<Value: Encodable & Sendable>(_ value: Value, to url: URL, lease: Int, revision: Int = 0) async {
        guard let data = try? JSONEncoder().encode(value) else { return }
        if revision > 0 {
            if let newest = files[url]?.revisions[lease], newest >= revision { return }
            files[url, default: Leases()].revisions[lease] = revision
        }
        let isNewest = { [revision] (leases: Leases?) in revision == 0 || leases?.revisions[lease] == revision }
        if files[url]?.valid.contains(lease) != true {
            // The latest write is held until the owed erase settles, and dropped if another delete
            // comes first.
            if let token = files[url]?.pending[lease] { files[url]?.held[token] = data }
            return
        }
        // While the engine cannot say, the write waits, unless a delete ends its lease or a newer
        // save replaces it.
        var waits = openRetries[...]
        while true {
            let state = await current()
            guard files[url]?.valid.contains(lease) == true, isNewest(files[url]) else { return }
            switch state {
            case .none:
                Self.save(data, to: url)
                return
            case .owed:
                return
            case .unknown:
                if Task.isCancelled { return }
                try? await Task.sleep(for: waits.popFirst() ?? openRetries.last ?? .seconds(5))
            }
        }
    }

    /// Kept out of backups: the log is this phone's only.
    private static func makeFolder(for url: URL) {
        var folder = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? folder.setResourceValues(values)
    }

    /// Never makes the folder (`open` does), so a write that comes after a sign-out removed the
    /// files brings nothing back.
    private static func save(_ data: Data, to url: URL) {
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        #if os(iOS)
        try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try? data.write(to: url, options: .atomic)
        #endif
        var file = url
        try? file.setResourceValues(values)
    }

    public func release(_ url: URL, lease: Int) {
        files[url]?.valid.remove(lease)
        // A closed chat's held write goes with it, unless another chat waits on the same erase: a
        // later settle never saves what no open chat holds.
        if let token = files[url]?.pending.removeValue(forKey: lease), files[url]?.pending.values.contains(token) != true {
            files[url]?.held[token] = nil
        }
        files[url]?.revisions[lease] = nil
    }

    /// The account changed or signed out: every lease and held write ends and the erase under way
    /// stops, so nothing in flight writes this account's log again.
    ///
    /// - Parameter left: `leave` was already called for this sign-out.
    public func retire(left: Bool = false) {
        if !left { leave() }
        files = [:]
        changes += 1
        generation += 1
        erase = Erase()
        erasedSerial = 0
        target = nil
        close = nil
        eraseAgain = false
        eraseTask?.cancel()
        eraseTask = nil
    }

    /// A delete with no chat open. True when the file is gone, also when there was none. The engine
    /// owes the erase too, so a failure is tried again.
    @discardableResult
    public func erase(_ url: URL) -> Bool {
        files[url] = Leases()
        changes += 1
        return remover(url)
    }

    /// The help chat was deleted, before its erase runs: every lease from before that delete ends,
    /// with its held write; a chat opened since keeps its lease, also when the event comes late.
    /// With no token (the engine cannot say), every lease ends. `eraseIfOwed` follows.
    ///
    /// - Returns: the leases that ended: the service closes their chats.
    @discardableResult
    public func deleted(_ url: URL, through token: String? = nil) -> Set<Int> {
        // A late event for a delete whose file is already gone: any valid lease was given after it.
        // A token without a serial (0) takes the usual path.
        if let token, case let serial = TeamEraseToken.serial(token), serial > 0, serial <= erasedSerial { return [] }
        let before = files[url] ?? Leases()
        if let token {
            _ = owe(url, token: token)
        } else {
            files[url] = Leases()
        }
        changes += 1
        generation += 1
        let after = files[url] ?? Leases()
        return before.valid.union(before.pending.keys).subtracting(after.valid.union(after.pending.keys))
    }

    /// Erases the log if the engine owes it, in steps: every lease from before the delete ends and
    /// its chats close; the file goes; the engine is told; then chats opened meanwhile may save. A
    /// step that cannot finish is tried again after `eraseRetries` while the account stays. One
    /// erase runs at a time; a call meanwhile runs it once more.
    ///
    /// - Parameters:
    /// - retries: replaces `eraseRetries` from now on.
    /// - close: closes the chats holding the given leases.
    public func eraseIfOwed(_ url: URL, retries: [Duration]? = nil, close: @escaping @MainActor @Sendable (Set<Int>) -> Void) {
        if let retries, !retries.isEmpty { eraseRetries = retries }
        if target != url { erase = Erase() }
        target = url
        self.close = close
        eraseAgain = true
        guard eraseTask == nil else { return }
        eraseTask = Task { await self.runErase() }
    }

    public var isErasing: Bool { eraseTask != nil }

    public func holds(_ url: URL, lease: Int) -> Bool {
        files[url]?.valid.contains(lease) == true || files[url]?.pending[lease] != nil
    }

    public func erased() async {
        while let task = eraseTask { await task.value }
    }

    private func runErase() async {
        var waits = eraseRetries[...]
        while eraseAgain, let url = target, !Task.isCancelled {
            eraseAgain = false
            switch await step(url) {
            case .done:
                break
            case .next:
                eraseAgain = true
            case .later:
                try? await Task.sleep(for: waits.popFirst() ?? eraseRetries.last ?? .seconds(120))
                eraseAgain = true
            }
        }
        // A sign-out cancels a run and may start another: only a run not cancelled ends itself.
        if !Task.isCancelled { eraseTask = nil }
    }

    /// Every wait is followed by a check that no delete or sign-out came meanwhile; if one did, the
    /// rest is the next step's.
    private func step(_ url: URL) async -> Step {
        let started = generation
        let granted = grants
        let state = await eraseState()
        guard generation == started else { return .next }
        // This "owed" may be from before an erase that is done, and ending a chat let write since
        // would lose its entries. Read again.
        if case .owed = state, grants != granted { return .next }
        switch state {
        case .unknown:
            // A read that failed is never "none".
            return .later
        case .none:
            // A removal acknowledged earlier whose settle could not run settles now.
            if let token = erase.unsettled { settle(url, token: token) }
            erase = Erase()
            return .done
        case .owed(let token):
            // Every lease from before this delete ends and its chat closes; chats opened while it
            // is owed keep theirs.
            let ended = owe(url, token: token)
            if !ended.isEmpty, let close {
                await close(ended)
                guard generation == started else { return .next }
            }
            // A newer delete: the older one's waiting chats were from before it (`owe` dropped them).
            if erase.unsettled != token { erase.unsettled = nil }
            guard remover(url) else { return .later }
            erasedSerial = max(erasedSerial, TeamEraseToken.serial(token))
            await acknowledge(token)
            guard generation == started else { return .next }
            // None settles, a newer delete goes on. The same token again means the acknowledgement
            // was not stored: tried again later.
            let first = erase.acknowledged != token
            erase.acknowledged = token
            erase.unsettled = token
            return first ? .next : .later
        }
    }

    /// Every valid lease ends, and so do leases waiting on an older erase. All are returned so
    /// their chats close: none stays on screen unable to save.
    private func owe(_ url: URL, token: String) -> Set<Int> {
        var leases = files[url] ?? Leases()
        var ended = leases.valid
        leases.valid = []
        // Chats opened while this delete or a newer one is owed keep their leases.
        let serial = TeamEraseToken.serial(token)
        ended.formUnion(leases.pending.filter { TeamEraseToken.serial($0.value) < serial }.keys)
        leases.pending = leases.pending.filter { TeamEraseToken.serial($0.value) >= serial }
        leases.held = leases.held.filter { TeamEraseToken.serial($0.key) >= serial }
        files[url] = leases
        changes += 1
        return ended
    }

    /// The erase owed under `token` is done: chats opened while it was owed may write now, and
    /// their latest held write is saved.
    private func settle(_ url: URL, token: String) {
        var leases = files[url] ?? Leases()
        // A newer delete's waiting chats keep their leases.
        let promoted = leases.pending.filter { $0.value == token }.keys
        leases.valid.formUnion(promoted)
        leases.pending = leases.pending.filter { $0.value != token }
        let held = leases.held[token]
        leases.held[token] = nil
        files[url] = leases
        changes += 1
        // The latest write of a chat opened while this erase was owed.
        if let held, !promoted.isEmpty { Self.save(held, to: url) }
    }

    /// True when it is gone, also when there was none.
    public nonisolated static func remove(_ url: URL) -> Bool {
        do {
            try FileManager.default.removeItem(at: url)
            return true
        } catch let error as CocoaError where error.code == .fileNoSuchFile {
            return true
        } catch let error as NSError where error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT) {
            return true
        } catch {
            return false
        }
    }
}
