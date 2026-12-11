import Foundation

/// Whether this phone's help log is owed an erase after a delete (the engine's record, kept
/// until the file is gone): none, owed under a token, or unknown (the engine cannot say now).
public enum TeamHelpEraseState: Sendable, Equatable {
    case none
    case owed(String)
    case unknown
}

/// An erase token: "<serial>.<id>", the serial one past the last delete's (the engine counts
/// them), so the log's owner tells a newer delete from an older one whatever the clock says
/// (review r27). A token without one (from before) is serial 0.
public enum TeamEraseToken {
    public static func make(serial: UInt64, id: String) -> String { "\(serial).\(id)" }

    public static func serial(_ token: String) -> UInt64 {
        guard let dot = token.firstIndex(of: ".") else { return 0 }
        return UInt64(token[..<dot]) ?? 0
    }
}

/// The Plain Team help log's files on this device, with one owner for all of them (design
/// §10.1): every chat's reads and writes and every erase go through it, one at a time, off the
/// main thread (reviews r22, r23).
///
/// - A chat holds a lease. Only a valid lease writes, and only while the engine positively says
///   no erase is owed: unknown is never "none".
/// - A delete (`owe`, or `revoke` on the delete's event) ends every valid lease, so nothing
///   written before the delete comes back after it. A chat opened while the erase is owed reads
///   nothing and gets a lease that becomes valid once that erase is done (`settle`); its latest
///   write meanwhile is held and saved then, so its own new entries are kept (r24).
/// - An open waits while the engine cannot say, asking again with growing waits, until it can or
///   the opening chat goes away: a chat never starts on a log it may not read, nor with a lease
///   that cannot save (r25).
/// - The engine's answer is read again when an `owe` or `settle` ran while it was being read, so
///   an answer from before an erase never decides after it.
public actor TeamLogStore {
    private struct Leases {
        var valid: Set<Int> = []
        /// Leases of chats opened while an erase was owed, by that erase's token.
        var pending: [Int: String] = [:]
        /// The latest write of a pending lease, by token: saved when that erase settles.
        var held: [String: Data] = [:]
        /// The newest revision written or under way, by lease: an older one never lands after it.
        var revisions: [Int: Int] = [:]
    }


    private var files: [URL: Leases] = [:]
    private var nextLease = 1
    /// Moves on every `owe`, `revoke`, `settle` and `erase`.
    private var changes = 0
    private let eraseState: @Sendable () async -> TeamHelpEraseState
    private let openRetries: [Duration]

    /// - Parameters:
    ///   - eraseState: the engine's record of an erase owed (`teamHelpEraseState`); none by
    ///     default (fixtures).
    ///   - openRetries: the waits before an open asks again while the engine cannot say; the
    ///     last repeats.
    public init(
        eraseState: @escaping @Sendable () async -> TeamHelpEraseState = { .none },
        openRetries: [Duration] = [.milliseconds(250), .milliseconds(500), .seconds(1), .seconds(2), .seconds(5)]
    ) {
        self.eraseState = eraseState
        self.openRetries = openRetries
    }

    /// The engine's answer, read again while an `owe` or `settle` ran during the read; unknown
    /// after a few tries.
    private func current() async -> TeamHelpEraseState {
        for _ in 0..<5 {
            let seen = changes
            let state = await eraseState()
            if seen == changes { return state }
        }
        return .unknown
    }

    /// The log's bytes and the lease its writes carry. No bytes while an erase is owed: a deleted
    /// log never comes back. While the engine cannot say, it waits; a cancelled open gets lease
    /// 0, which never writes.
    public func open(_ url: URL) async -> (data: Data?, lease: Int) {
        var state = await current()
        var waits = openRetries[...]
        while state == .unknown {
            if Task.isCancelled { return (nil, 0) }
            try? await Task.sleep(for: waits.popFirst() ?? openRetries.last ?? .seconds(5))
            state = await current()
        }
        let lease = nextLease
        nextLease += 1
        Self.makeFolder(for: url)
        switch state {
        case .none:
            files[url, default: Leases()].valid.insert(lease)
            return (try? Data(contentsOf: url), lease)
        case .owed(let token):
            files[url, default: Leases()].pending[lease] = token
            return (nil, lease)
        case .unknown:
            return (nil, 0)
        }
    }

    /// Writes the log for a valid lease while no erase is owed; anything else is dropped. The
    /// folder is left out of device backups: the log is this phone's only (§10.1).
    ///
    /// `revision` orders one chat's writes (`TeamChat.save` counts them): a write older than one
    /// already taken is dropped, also after a wait for the engine (review r25). 0 is unordered.
    public func write<Value: Encodable & Sendable>(_ value: Value, to url: URL, lease: Int, revision: Int = 0) async {
        guard let data = try? JSONEncoder().encode(value) else { return }
        if revision > 0 {
            if let newest = files[url]?.revisions[lease], newest >= revision { return }
            files[url, default: Leases()].revisions[lease] = revision
        }
        let isNewest = { [revision] (leases: Leases?) in revision == 0 || leases?.revisions[lease] == revision }
        if files[url]?.valid.contains(lease) != true {
            // A chat opened while an erase was owed: its latest write is held until that erase
            // settles, and dropped if another delete comes first.
            if let token = files[url]?.pending[lease] { files[url]?.held[token] = data }
            return
        }
        // While the engine cannot say, the write waits (review r26): it lands once the engine says
        // no erase is owed, unless a delete ends its lease or a newer save replaces it first.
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

    /// Writes the bytes, the folder left out of device backups: the log is this phone's only (§10.1).
    /// The log's folder, kept out of backups (design §10.1).
    private static func makeFolder(for url: URL) {
        var folder = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? folder.setResourceValues(values)
    }

    /// Writes the log. It never makes the folder: `open` does, for an account that is signed in,
    /// so a write that comes after the account's files went (a sign-out) brings nothing back
    /// (review r27).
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

    /// A chat ends (closed, or the account left): its lease writes no more. The file stays.
    public func release(_ url: URL, lease: Int) {
        files[url]?.valid.remove(lease)
        // A closed chat's held write goes with it, unless another chat waits on the same erase:
        // a later settle never saves what no open chat holds (review r27).
        if let token = files[url]?.pending.removeValue(forKey: lease), files[url]?.pending.values.contains(token) != true {
            files[url]?.held[token] = nil
        }
        files[url]?.revisions[lease] = nil
    }

    /// The account changed or signed out (review r27): every lease and held write ends, so
    /// nothing in flight writes this account's log again.
    public func retire() {
        files = [:]
        changes += 1
    }

    /// A delete with no chat open: every lease ends and the file goes. True when it is gone,
    /// also when there was none. The engine owes the erase too, so a failure is tried again.
    @discardableResult
    public func erase(_ url: URL) -> Bool {
        files[url] = Leases()
        changes += 1
        return Self.remove(url)
    }

    /// An erase is owed under `token`: every valid lease ends, and so do leases waiting on
    /// another erase. Before the help chats are closed and the file removed.
    public func owe(_ url: URL, token: String) {
        var leases = files[url] ?? Leases()
        leases.valid = []
        // Chats opened while this delete or a newer one is owed keep their leases: an owe that
        // reaches the owner late (its step suspended across a newer delete) never ends a newer
        // delete's chat (review r27).
        let serial = TeamEraseToken.serial(token)
        leases.pending = leases.pending.filter { TeamEraseToken.serial($0.value) >= serial }
        leases.held = leases.held.filter { TeamEraseToken.serial($0.key) >= serial }
        files[url] = leases
        changes += 1
    }

    /// The help chat was deleted (the engine's event), before its erase is read: every lease
    /// ends, waiting or not, and nothing held is saved: all of it is from before the delete (r24).
    public func revoke(_ url: URL) {
        files[url] = Leases()
        changes += 1
    }

    /// Removes the file of an erase owed; true when it is gone, also when there was none.
    public func removeOwed(_ url: URL) -> Bool {
        Self.remove(url)
    }

    /// The erase owed under `token` is done and the engine owes none: chats opened while it was
    /// owed may write now (their entries are all from after the delete), and the latest write
    /// one of them made meanwhile is saved.
    public func settle(_ url: URL, token: String) {
        var leases = files[url] ?? Leases()
        // Only this delete's chats: a newer delete's waiting chats keep their leases (review r26).
        let promoted = leases.pending.filter { $0.value == token }.keys
        leases.valid.formUnion(promoted)
        leases.pending = leases.pending.filter { $0.value != token }
        let held = leases.held[token]
        leases.held[token] = nil
        files[url] = leases
        changes += 1
        // The latest write of a chat opened while this erase was owed (r24).
        if let held, !promoted.isEmpty { Self.save(held, to: url) }
    }

    /// Removes the file; true when it is gone, also when there was none. Any other failure
    /// (permissions, an I/O error) is false.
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
