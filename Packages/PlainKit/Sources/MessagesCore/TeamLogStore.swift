import Foundation

/// Whether this phone's help log is owed an erase after a delete (the engine's record, kept
/// until the file is gone): none, owed under a token, or unknown (the engine cannot say now).
public enum TeamHelpEraseState: Sendable, Equatable {
    case none
    case owed(String)
    case unknown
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
/// - An open that finds the engine unable to say tries again a few times. If it still cannot,
///   the chat starts empty with a waiting lease: once the engine says none is owed, the lease
///   becomes valid if there is no older log to lose; with one, its writes are dropped until the
///   chat opens again (r24).
/// - The engine's answer is read again when an `owe` or `settle` ran while it was being read, so
///   an answer from before an erase never decides after it.
public actor TeamLogStore {
    private struct Leases {
        var valid: Set<Int> = []
        /// Leases of chats opened while an erase was owed, by that erase's token; `unknownToken`
        /// for chats opened while the engine could not say.
        var pending: [Int: String] = [:]
        /// The latest write of a pending lease, by token: saved when that erase settles.
        var held: [String: Data] = [:]
    }

    /// The token of a lease opened while the engine could not say whether an erase is owed.
    private static let unknownToken = ""

    private var files: [URL: Leases] = [:]
    private var nextLease = 1
    /// Moves on every `owe`, `revoke`, `settle` and `erase`.
    private var changes = 0
    private let eraseState: @Sendable () async -> TeamHelpEraseState
    private let openRetries: [Duration]

    /// - Parameters:
    ///   - eraseState: the engine's record of an erase owed (`teamHelpEraseState`); none by
    ///     default (fixtures).
    ///   - openRetries: the waits before an open asks again while the engine cannot say.
    public init(
        eraseState: @escaping @Sendable () async -> TeamHelpEraseState = { .none },
        openRetries: [Duration] = [.milliseconds(250), .milliseconds(500), .seconds(1), .seconds(2), .seconds(4)]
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

    /// The log's bytes and the lease its writes carry. No bytes while an erase is owed or the
    /// engine cannot say: a deleted log never comes back.
    public func open(_ url: URL) async -> (data: Data?, lease: Int) {
        var state = await current()
        for wait in openRetries where state == .unknown {
            try? await Task.sleep(for: wait)
            state = await current()
        }
        let lease = nextLease
        nextLease += 1
        switch state {
        case .none:
            files[url, default: Leases()].valid.insert(lease)
            return (try? Data(contentsOf: url), lease)
        case .owed(let token):
            files[url, default: Leases()].pending[lease] = token
            return (nil, lease)
        case .unknown:
            files[url, default: Leases()].pending[lease] = Self.unknownToken
            return (nil, lease)
        }
    }

    /// Writes the log for a valid lease while no erase is owed; anything else is dropped. The
    /// folder is left out of device backups: the log is this phone's only (§10.1).
    public func write<Value: Encodable & Sendable>(_ value: Value, to url: URL, lease: Int) async {
        guard let data = try? JSONEncoder().encode(value) else { return }
        if files[url]?.valid.contains(lease) != true {
            guard let token = files[url]?.pending[lease] else { return }
            // A chat opened while the engine could not say: once it says none is owed, the lease
            // is valid if no older log would be lost by this chat's write.
            if token == Self.unknownToken, case .none = await current(), files[url]?.pending[lease] == Self.unknownToken,
               !FileManager.default.fileExists(atPath: url.path) {
                files[url]?.pending[lease] = nil
                files[url]?.valid.insert(lease)
            } else {
                // Held until its erase settles; dropped if another delete comes first.
                if files[url]?.pending[lease] == token { files[url]?.held[token] = data }
                return
            }
        }
        guard case .none = await current(), files[url]?.valid.contains(lease) == true else { return }
        Self.save(data, to: url)
    }

    /// Writes the bytes, the folder left out of device backups: the log is this phone's only (§10.1).
    private static func save(_ data: Data, to url: URL) {
        var folder = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? folder.setResourceValues(values)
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
        files[url]?.pending[lease] = nil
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
        leases.pending = leases.pending.filter { $0.value == token }
        leases.held = leases.held.filter { $0.key == token }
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
        leases.valid.formUnion(leases.pending.filter { $0.value == token }.keys)
        // Leases opened while the engine could not say stay waiting (they came after this delete:
        // `owe` dropped the older ones).
        leases.pending = leases.pending.filter { $0.value == Self.unknownToken }
        let held = leases.held[token]
        leases.held = leases.held.filter { $0.key == Self.unknownToken }
        files[url] = leases
        changes += 1
        // The latest write of a chat opened while this erase was owed (r24).
        if let held { Self.save(held, to: url) }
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
