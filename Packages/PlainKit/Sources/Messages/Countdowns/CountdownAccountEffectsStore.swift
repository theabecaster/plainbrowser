import Foundation
import MessagesCore

// Cross-sign-out durable countdown effects state (`<dir>.countdown-effects.json`, l2-design-plan
// §5.4, §14.8 R29, G12). Lives beside the Messages store directory so `removeStoreFiles()` at Sign
// Out leaves it intact. Keyed by per-install `accountTag`, writes atomically off the main thread,
// migrates legacy `<dir>.countdowns.json` consumed keys once on first read, and never writes any
// field, key, or tag to output (V5).

/// Per-boot card disappearance tombstone that outlives a sign-out within the same boot session
/// (§13.4 rows 11–12, lead ruling 2026-12-13 #3, l2-design-plan §5.4).
public struct CountdownGoneBootRecord: Codable, Hashable, Sendable {
    public var boot: Int64
    public var untilMs: UInt64

    public init(boot: Int64, untilMs: UInt64) {
        self.boot = boot
        self.untilMs = untilMs
    }
}

/// Durable cross-sign-out countdown effects state for one `accountTag`.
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

/// Per-account cross-sign-out file store (`<dir>.countdown-effects.json`), executing all disk I/O
/// off the main thread inside its actor executor.
public actor CountdownAccountEffectsStore {
    private struct StoreFile: Codable, Equatable {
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

    public nonisolated let url: URL?
    public nonisolated let legacyURL: URL?
    private var memoryFile = StoreFile()

    /// Sibling file `<dir>.countdown-effects.json` outside `directory`, surviving `removeStoreFiles()`.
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
    }

    public init(storeDirectory: URL?) {
        url = storeDirectory.map(Self.fileURL(forStoreDirectory:))
        legacyURL = storeDirectory.map(Self.legacyTombstonesURL(forStoreDirectory:))
    }

    /// Reads the non-expired effects entry for `accountTag`, migrating legacy consumed keys once
    /// on the first read for a non-empty account tag.
    public func entry(for accountTag: String, nowMs: UInt64) -> CountdownAccountEffectsEntry {
        guard !accountTag.isEmpty else { return CountdownAccountEffectsEntry() }
        var file = loadFile()
        if migrateLegacyIfNeeded(&file, accountTag: accountTag, nowMs: nowMs) {
            saveFile(file)
        }
        return Self.pruned(file.accounts[accountTag] ?? CountdownAccountEffectsEntry(), nowMs: nowMs)
    }

    /// Marks `key` as consumed for `accountTag` with the 2-day `CountdownChoices.effectsRecordTTLMs` TTL.
    public func recordConsumed(key: String, accountTag: String, nowMs: UInt64) {
        guard !accountTag.isEmpty, !key.isEmpty else { return }
        var file = loadFile()
        _ = migrateLegacyIfNeeded(&file, accountTag: accountTag, nowMs: nowMs)
        var entry = Self.pruned(file.accounts[accountTag] ?? CountdownAccountEffectsEntry(), nowMs: nowMs)
        let until = Self.saturatingAdd(nowMs, CountdownChoices.effectsRecordTTLMs)
        if let existing = entry.consumed[key] {
            entry.consumed[key] = max(existing, until)
        } else {
            entry.consumed[key] = until
        }
        file.accounts[accountTag] = entry
        saveFile(file)
    }

    /// Records a per-boot card disappearance for `(accountTag, key)` with the 2-day TTL.
    public func recordGoneBoot(key: String, boot: Int64, accountTag: String, nowMs: UInt64) {
        guard !accountTag.isEmpty, !key.isEmpty else { return }
        var file = loadFile()
        _ = migrateLegacyIfNeeded(&file, accountTag: accountTag, nowMs: nowMs)
        var entry = Self.pruned(file.accounts[accountTag] ?? CountdownAccountEffectsEntry(), nowMs: nowMs)
        let until = Self.saturatingAdd(nowMs, CountdownChoices.effectsRecordTTLMs)
        if let existing = entry.goneBoot[key], existing.boot == boot {
            entry.goneBoot[key] = CountdownGoneBootRecord(boot: boot, untilMs: max(existing.untilMs, until))
        } else {
            entry.goneBoot[key] = CountdownGoneBootRecord(boot: boot, untilMs: until)
        }
        file.accounts[accountTag] = entry
        saveFile(file)
    }

    /// Opens the durable sign-out cleanup intent for `accountTag`.
    public func setSignOutOpen(for accountTag: String) {
        guard !accountTag.isEmpty else { return }
        var file = loadFile()
        var entry = file.accounts[accountTag] ?? CountdownAccountEffectsEntry()
        entry.signOutOpen = true
        file.accounts[accountTag] = entry
        saveFile(file)
    }

    /// Closes the durable sign-out cleanup intent for `accountTag`.
    public func completeSignOut(for accountTag: String) {
        guard !accountTag.isEmpty else { return }
        var file = loadFile()
        guard var entry = file.accounts[accountTag] else { return }
        entry.signOutOpen = false
        file.accounts[accountTag] = entry.isEmpty ? nil : entry
        saveFile(file)
    }

    /// Returns an account tag whose `signOutOpen` intent is currently open (`preferred` first if
    /// open, otherwise the lexicographically smallest open tag), or `nil` when none is open.
    public func openSignOutAccountTag(preferred: String? = nil) -> String? {
        let file = loadFile()
        if let preferred, !preferred.isEmpty, file.accounts[preferred]?.signOutOpen == true {
            return preferred
        }
        return file.accounts.filter { $0.value.signOutOpen }.keys.sorted().first
    }

    // MARK: Private Persistence & Legacy Migration

    private func loadFile() -> StoreFile {
        guard let url else { return memoryFile }
        guard let data = try? Data(contentsOf: url) else { return StoreFile() }
        return (try? JSONDecoder().decode(StoreFile.self, from: data)) ?? StoreFile()
    }

    private func saveFile(_ file: StoreFile) {
        guard let url else {
            memoryFile = file
            return
        }
        guard let data = try? JSONEncoder().encode(file) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        #if os(iOS)
        let options: Data.WritingOptions = [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
        #else
        let options: Data.WritingOptions = [.atomic]
        #endif
        try? data.write(to: url, options: options)
    }

    /// Imports unexpired `consumed` keys from legacy `<dir>.countdowns.json` once into
    /// `accountTag`. Returns `true` when `file` changed and must be persisted.
    private func migrateLegacyIfNeeded(_ file: inout StoreFile, accountTag: String, nowMs: UInt64) -> Bool {
        guard !file.legacyMigrated, let legacyURL else { return false }
        guard FileManager.default.fileExists(atPath: legacyURL.path) else {
            return false
        }
        file.legacyMigrated = true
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

    private static func pruned(_ entry: CountdownAccountEffectsEntry, nowMs: UInt64) -> CountdownAccountEffectsEntry {
        CountdownAccountEffectsEntry(
            signOutOpen: entry.signOutOpen,
            consumed: entry.consumed.filter { $0.value > nowMs },
            goneBoot: entry.goneBoot.filter { $0.value.untilMs > nowMs }
        )
    }

    private static func saturatingAdd(_ lhs: UInt64, _ rhs: UInt64) -> UInt64 {
        let (sum, overflow) = lhs.addingReportingOverflow(rhs)
        return overflow ? UInt64.max : sum
    }
}
