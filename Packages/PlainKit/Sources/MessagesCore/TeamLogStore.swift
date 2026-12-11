import Foundation

/// The Plain Team help log's files on this device, with one owner for all of them (design
/// §10.1): every chat's reads and writes and every erase go through it, one at a time, off the
/// main thread. Codex r22: a chat's write and the service's erase used to run apart, so a write
/// already under way could bring a deleted log back after the erase was counted done.
///
/// - An erase ends every lease on its file: a write made under an older lease is dropped, so
///   nothing written before the erase comes back after it.
/// - While an erase is owed (a delete here or on another phone, recorded by the engine until the
///   file is gone), the file is neither read nor written: a chat opened then starts empty, and the
///   old log never returns, even when its removal keeps failing.
public actor TeamLogStore {
    private var leases: [URL: Int] = [:]
    private var owed: Set<URL> = []
    /// Asks the engine whether an erase is owed (it survives a relaunch); nil: never (fixtures).
    private let eraseOwed: (@Sendable () async -> Bool)?

    public init(eraseOwed: (@Sendable () async -> Bool)? = nil) {
        self.eraseOwed = eraseOwed
    }

    /// The log's bytes, if any, and the lease its writes carry. No bytes while an erase is owed.
    public func open(_ url: URL) async -> (data: Data?, lease: Int) {
        if !owed.contains(url), let eraseOwed, await eraseOwed() { owed.insert(url) }
        let lease = leases[url, default: 0]
        guard !owed.contains(url) else { return (nil, lease) }
        return (try? Data(contentsOf: url), lease)
    }

    /// Writes the log, unless an erase came after `lease` or one is owed. The folder is left out
    /// of device backups: the log is this phone's only (§10.1).
    public func write<Value: Encodable & Sendable>(_ value: Value, to url: URL, lease: Int) {
        guard lease == leases[url, default: 0], !owed.contains(url), let data = try? JSONEncoder().encode(value) else { return }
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

    /// Erases the log and ends every lease on it. True when it is gone, also when there was none.
    @discardableResult
    public func erase(_ url: URL) -> Bool {
        leases[url, default: 0] += 1
        return Self.remove(url)
    }

    /// An erase is owed: no read or write of the file until `settle`.
    public func owe(_ url: URL) {
        owed.insert(url)
        leases[url, default: 0] += 1
    }

    /// The erase owed is done (the engine owes none any more): a chat opened from now on reads and
    /// writes the file again, under a new lease.
    public func settle(_ url: URL) {
        owed.remove(url)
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
