import Foundation
import MessagesCore

// Per-account durable countdown effects store (`<dir>.countdown-effects.json`, l2-design-plan
// §5.4, §14.8 R29, G12; lead ruling 2026-12-13 "Sign Out leaves nothing of the account"; L2 r1 #5).
// Lives beside the Messages store directory ONLY so an open sign-out cleanup intent survives
// `removeStoreFiles()` across a crash during Sign Out until cleanup finishes; then it goes too.
// Sign Out erases `consumed`, `goneBoot`, any legacy `<dir>.countdowns.json`, and (on completion)
// the account's entire entry and the empty file itself. Keyed by per-install `accountTag`, writes
// atomically with read-back verification off the main thread, migrates legacy `<dir>.countdowns.json`
// only for the signed-in account (deleting the legacy file), and never writes any field, key, or
// tag to output (V5).

/// Per-boot card disappearance tombstone for the currently signed-in account
/// (§13.4 rows 11–12, lead ruling 2026-12-13 #3, l2-design-plan §5.4). Erased at Sign Out.
public struct CountdownGoneBootRecord: Codable, Hashable, Sendable {
    public var boot: Int64
    public var untilMs: UInt64

    public init(boot: Int64, untilMs: UInt64) {
        self.boot = boot
        self.untilMs = untilMs
    }
}

/// Durable countdown effects state for one `accountTag`. At Sign Out, `consumed` and `goneBoot`
/// are erased immediately and only `signOutOpen` persists until cleanup completes, after which
/// the entry is removed completely (lead ruling 2026-12-13).
public struct CountdownAccountEffectsEntry: Codable, Hashable, Sendable {
    public var signOutOpen: Bool
    /// Countdown key -> expiration timestamp (ms) using `CountdownChoices.effectsRecordTTLMs`.
    public var consumed: [String: UInt64]
    /// Countdown key -> per-boot gone record with expiration timestamp (ms).
    public var goneBoot: [String: CountdownGoneBootRecord]

    public init(
        signOutOpen: Bool = false,
        consumed: [String: UInt64] = [:],
        goneBoot: [String: CountdownGoneBootRecord] = [:]
    ) {
        self.signOutOpen = signOutOpen
        self.consumed = consumed
        self.goneBoot = goneBoot
    }

    var isEmpty: Bool {
        !signOutOpen && consumed.isEmpty && goneBoot.isEmpty
    }
}

/// Per-account durable countdown effects file store (`<dir>.countdown-effects.json`), executing
/// all disk I/O off the main thread.
public actor CountdownAccountEffectsStore {
    /// Persistence failures surfaced when writing or verifying durable sign-out state (L2 r1 #5).
    public enum PersistenceError: Error, Equatable, Sendable {
        case writeFailed
        case readbackMismatch
    }

    private struct StoreFile: Codable, Equatable, Sendable {
        var accounts: [String: CountdownAccountEffectsEntry] = [:]
        var legacyMigrated: Bool = false

        init(accounts: [String: CountdownAccountEffectsEntry] = [:], legacyMigrated: Bool = false) {
            self.accounts = accounts
            self.legacyMigrated = legacyMigrated
        }

        private enum CodingKeys: String, CodingKey {
            case accounts, legacyMigrated
        }

        init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            accounts = try c.decodeIfPresent([String: CountdownAccountEffectsEntry].self, forKey: .accounts) ?? [:]
            legacyMigrated = try c.decodeIfPresent(Bool.self, forKey: .legacyMigrated) ?? false
        }
    }

    private struct LegacyTombstones: Decodable {
        var consumed: [String: UInt64] = [:]

        private enum CodingKeys: String, CodingKey {
            case consumed
        }

        init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            consumed = try c.decodeIfPresent([String: UInt64].self, forKey: .consumed) ?? [:]
        }
    }

    private final class StorageBox: @unchecked Sendable {
        private let lock = NSLock()
        private var memoryFile = StoreFile()
        private var failWrites = false

        func withLock<R>(_ body: (inout StoreFile, Bool) throws -> R) rethrows -> R {
            lock.lock()
            defer { lock.unlock() }
            return try body(&memoryFile, failWrites)
        }

        func setFailWrites(_ value: Bool) {
            lock.lock()
            defer { lock.unlock() }
            failWrites = value
        }
    }

    public nonisolated let url: URL?
    public nonisolated let legacyURL: URL?
    private nonisolated let storeDirectory: URL?
    private nonisolated let storage = StorageBox()

    /// Sibling file `<dir>.countdown-effects.json` outside `directory`, surviving `removeStoreFiles()`
    /// only while a sign-out cleanup intent is open.
    public static func fileURL(forStoreDirectory directory: URL) -> URL {
        directory.deletingLastPathComponent().appending(path: directory.lastPathComponent + ".countdown-effects.json")
    }

    /// Legacy sibling file `<dir>.countdowns.json` written by `CountdownTombstones`.
    public static func legacyTombstonesURL(forStoreDirectory directory: URL) -> URL {
        directory.deletingLastPathComponent().appending(path: directory.lastPathComponent + ".countdowns.json")
    }

    public init(url: URL?, legacyURL: URL? = nil) {
        self.url = url
        self.legacyURL = legacyURL
        self.storeDirectory = nil
    }

    public init(storeDirectory: URL?) {
        self.storeDirectory = storeDirectory
        url = storeDirectory.map(Self.fileURL(forStoreDirectory:))
        legacyURL = storeDirectory.map(Self.legacyTombstonesURL(forStoreDirectory:))
    }

    /// Test-only fault injection: causes sign-out intent writes to fail with `.writeFailed`.
    nonisolated func setFailWrites(_ value: Bool) {
        storage.setFailWrites(value)
    }

    /// Reads the non-expired effects entry for `accountTag`, migrating legacy consumed keys once
    /// ONLY for the signed-in account when its store is present and no sign-out is open.
    public func entry(for accountTag: String, nowMs: UInt64) -> CountdownAccountEffectsEntry {
        guard !accountTag.isEmpty else { return CountdownAccountEffectsEntry() }
        return storage.withLock { memoryFile, failWrites in
            var file = Self.loadFileLossy(url: url, memoryFile: memoryFile)
            if migrateLegacyIfEligible(&file, accountTag: accountTag, nowMs: nowMs) {
                try? Self.persistFileChecked(
                    file, url: url, memoryFile: &memoryFile, failWrites: failWrites,
                    verify: { $0 == file }
                )
            }
            return Self.pruned(file.accounts[accountTag] ?? CountdownAccountEffectsEntry(), nowMs: nowMs)
        }
    }

    /// True when the store currently holds any entry (open sign-out, consumed, or goneBoot) for
    /// `accountTag`. Always `false` after `completeSignOut(for:)` finishes (lead ruling 2026-12-13).
    public func hasEntry(for accountTag: String) -> Bool {
        guard !accountTag.isEmpty else { return false }
        return storage.withLock { memoryFile, _ in
            Self.loadFileLossy(url: url, memoryFile: memoryFile).accounts[accountTag] != nil
        }
    }

    /// Marks `key` as consumed for `accountTag` with the 2-day `CountdownChoices.effectsRecordTTLMs`
    /// TTL. Ignored once Sign Out has opened for `accountTag` (lead ruling 2026-12-13).
    public func recordConsumed(key: String, accountTag: String, nowMs: UInt64) {
        guard !accountTag.isEmpty, !key.isEmpty else { return }
        storage.withLock { memoryFile, failWrites in
            var file = Self.loadFileLossy(url: url, memoryFile: memoryFile)
            guard file.accounts[accountTag]?.signOutOpen != true else { return }
            _ = migrateLegacyIfEligible(&file, accountTag: accountTag, nowMs: nowMs)
            var entry = Self.pruned(file.accounts[accountTag] ?? CountdownAccountEffectsEntry(), nowMs: nowMs)
            let until = Self.saturatingAdd(nowMs, CountdownChoices.effectsRecordTTLMs)
            if let existing = entry.consumed[key] {
                entry.consumed[key] = max(existing, until)
            } else {
                entry.consumed[key] = until
            }
            file.accounts[accountTag] = entry
            try? Self.persistFileChecked(
                file, url: url, memoryFile: &memoryFile, failWrites: failWrites,
                verify: { $0.accounts[accountTag]?.consumed[key] != nil }
            )
        }
    }

    /// Records a per-boot card disappearance for `(accountTag, key)` with the 2-day TTL.
    /// Ignored once Sign Out has opened for `accountTag` (lead ruling 2026-12-13).
    public func recordGoneBoot(key: String, boot: Int64, accountTag: String, nowMs: UInt64) {
        guard !accountTag.isEmpty, !key.isEmpty else { return }
        storage.withLock { memoryFile, failWrites in
            var file = Self.loadFileLossy(url: url, memoryFile: memoryFile)
            guard file.accounts[accountTag]?.signOutOpen != true else { return }
            _ = migrateLegacyIfEligible(&file, accountTag: accountTag, nowMs: nowMs)
            var entry = Self.pruned(file.accounts[accountTag] ?? CountdownAccountEffectsEntry(), nowMs: nowMs)
            let until = Self.saturatingAdd(nowMs, CountdownChoices.effectsRecordTTLMs)
            if let existing = entry.goneBoot[key], existing.boot == boot {
                entry.goneBoot[key] = CountdownGoneBootRecord(boot: boot, untilMs: max(existing.untilMs, until))
            } else {
                entry.goneBoot[key] = CountdownGoneBootRecord(boot: boot, untilMs: until)
            }
            file.accounts[accountTag] = entry
            try? Self.persistFileChecked(
                file, url: url, memoryFile: &memoryFile, failWrites: failWrites,
                verify: { $0.accounts[accountTag]?.goneBoot[key]?.boot == boot }
            )
        }
    }

    /// Synchronously erases `consumed`, `goneBoot`, and any legacy consumed file for `accountTag`,
    /// durably writes `signOutOpen = true`, and reads back to verify before returning (L2 r1 #5;
    /// lead ruling 2026-12-13). Must only be called off the main thread (e.g. `MessagesEngine`).
    nonisolated func openSignOutSync(for accountTag: String) throws {
        guard !accountTag.isEmpty else { return }
        try storage.withLock { memoryFile, failWrites in
            var file = try Self.loadFileChecked(url: url, memoryFile: memoryFile)
            // Erase consumed & goneBoot immediately so ONLY the open sign-out intent persists
            // across sign-out steps (crash safety), and remove any legacy consumed file so a
            // subsequent account can never import it (lead ruling 2026-12-13).
            if let legacyURL, FileManager.default.fileExists(atPath: legacyURL.path) {
                try? FileManager.default.removeItem(at: legacyURL)
                file.legacyMigrated = true
            }
            let openOnly = CountdownAccountEffectsEntry(signOutOpen: true, consumed: [:], goneBoot: [:])
            file.accounts[accountTag] = openOnly
            try Self.persistFileChecked(
                file, url: url, memoryFile: &memoryFile, failWrites: failWrites,
                verify: { $0.accounts[accountTag] == openOnly }
            )
        }
    }

    /// Opens the durable sign-out cleanup intent for `accountTag`, erasing `consumed`/`goneBoot`
    /// and reading back to verify durability. Propagates persistence failures (L2 r1 #5).
    public func setSignOutOpen(for accountTag: String) throws {
        try openSignOutSync(for: accountTag)
    }

    /// Completes Sign Out for `accountTag`: removes the account's entire entry (leaving nothing
    /// of the account on the device, hashed or not; lead ruling 2026-12-13), removes any leftover
    /// legacy file, deletes `<dir>.countdown-effects.json` when empty, and reads back to verify.
    public func completeSignOut(for accountTag: String) throws {
        guard !accountTag.isEmpty else { return }
        try storage.withLock { memoryFile, failWrites in
            var file = try Self.loadFileChecked(url: url, memoryFile: memoryFile)
            if let legacyURL, FileManager.default.fileExists(atPath: legacyURL.path) {
                try? FileManager.default.removeItem(at: legacyURL)
            }
            file.accounts.removeValue(forKey: accountTag)
            if file.accounts.isEmpty {
                file.legacyMigrated = false
            }
            try Self.persistFileChecked(
                file, url: url, memoryFile: &memoryFile, failWrites: failWrites,
                verify: { $0.accounts[accountTag] == nil }
            )
        }
    }

    /// Returns an account tag whose `signOutOpen` intent is currently open (`preferred` first if
    /// open, otherwise the lexicographically smallest open tag), or `nil` when none is open.
    public func openSignOutAccountTag(preferred: String? = nil) -> String? {
        storage.withLock { memoryFile, _ in
            let file = Self.loadFileLossy(url: url, memoryFile: memoryFile)
            if let preferred, !preferred.isEmpty, file.accounts[preferred]?.signOutOpen == true {
                return preferred
            }
            return file.accounts.filter { $0.value.signOutOpen }.keys.sorted().first
        }
    }

    // MARK: Private Persistence & Legacy Migration

    private nonisolated static func loadFileLossy(url: URL?, memoryFile: StoreFile) -> StoreFile {
        guard let url else { return memoryFile }
        guard let data = try? Data(contentsOf: url) else { return StoreFile() }
        return (try? JSONDecoder().decode(StoreFile.self, from: data)) ?? StoreFile()
    }

    private nonisolated static func loadFileChecked(url: URL?, memoryFile: StoreFile) throws -> StoreFile {
        guard let url else { return memoryFile }
        guard FileManager.default.fileExists(atPath: url.path) else { return StoreFile() }
        let data = try Data(contentsOf: url)
        return (try? JSONDecoder().decode(StoreFile.self, from: data)) ?? StoreFile()
    }

    private nonisolated static func persistFileChecked(
        _ file: StoreFile,
        url: URL?,
        memoryFile: inout StoreFile,
        failWrites: Bool,
        verify: (StoreFile) -> Bool
    ) throws {
        if failWrites { throw PersistenceError.writeFailed }
        guard let url else {
            memoryFile = file
            guard verify(memoryFile) else { throw PersistenceError.readbackMismatch }
            return
        }
        if file.accounts.isEmpty {
            if FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.removeItem(at: url)
            }
            if FileManager.default.fileExists(atPath: url.path) {
                throw PersistenceError.readbackMismatch
            }
            guard verify(StoreFile()) else { throw PersistenceError.readbackMismatch }
            return
        }
        let data = try JSONEncoder().encode(file)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        #if os(iOS)
        let options: Data.WritingOptions = [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
        #else
        let options: Data.WritingOptions = [.atomic]
        #endif
        try data.write(to: url, options: options)
        let readBackData = try Data(contentsOf: url)
        let readBack = try JSONDecoder().decode(StoreFile.self, from: readBackData)
        guard verify(readBack) else { throw PersistenceError.readbackMismatch }
    }

    /// Imports unexpired `consumed` keys from legacy `<dir>.countdowns.json` once ONLY for the
    /// currently signed-in account (never after store removal and never when a sign-out is open),
    /// deleting the legacy file so another account can never inherit it (lead ruling 2026-12-13).
    private nonisolated func migrateLegacyIfEligible(_ file: inout StoreFile, accountTag: String, nowMs: UInt64) -> Bool {
        guard !file.legacyMigrated, let legacyURL else { return false }
        guard !file.accounts.values.contains(where: \.signOutOpen) else { return false }
        guard FileManager.default.fileExists(atPath: legacyURL.path) else { return false }
        if let storeDirectory {
            let dbPath = storeDirectory.appending(path: "messages.sqlite").path
            guard FileManager.default.fileExists(atPath: dbPath) else { return false }
        }
        file.legacyMigrated = true
        defer { try? FileManager.default.removeItem(at: legacyURL) }
        guard let data = try? Data(contentsOf: legacyURL),
              let legacy = try? JSONDecoder().decode(LegacyTombstones.self, from: data)
        else {
            return true
        }
        let valid = legacy.consumed.filter { $0.value > nowMs }
        if !valid.isEmpty {
            var entry = file.accounts[accountTag] ?? CountdownAccountEffectsEntry()
            for (key, until) in valid {
                if let existing = entry.consumed[key] {
                    entry.consumed[key] = max(existing, until)
                } else {
                    entry.consumed[key] = until
                }
            }
            file.accounts[accountTag] = entry
        }
        return true
    }

    private nonisolated static func pruned(_ entry: CountdownAccountEffectsEntry, nowMs: UInt64) -> CountdownAccountEffectsEntry {
        CountdownAccountEffectsEntry(
            signOutOpen: entry.signOutOpen,
            consumed: entry.consumed.filter { $0.value > nowMs },
            goneBoot: entry.goneBoot.filter { $0.value.untilMs > nowMs }
        )
    }

    private nonisolated static func saturatingAdd(_ lhs: UInt64, _ rhs: UInt64) -> UInt64 {
        let (sum, overflow) = lhs.addingReportingOverflow(rhs)
        return overflow ? UInt64.max : sum
    }
}
