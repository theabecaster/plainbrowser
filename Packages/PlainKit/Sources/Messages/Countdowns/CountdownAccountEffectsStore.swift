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
    /// Reserved key for a durable sign-out intent persisted when the signing-out account's
    /// `accountTag` cannot be computed (L2 r2 F4a / #5).
    public static let anyAccountSignOutTag = CountdownChoices.wildcardSignOutTag

    /// True when `tag` is the fail-closed wildcard sign-out key (`anyAccountSignOutTag`).
    public static func isWildcardSignOutTag(_ tag: String) -> Bool {
        tag == anyAccountSignOutTag
    }

    /// Persistence failures surfaced when writing or verifying durable sign-out state (L2 r1 #5).
    public enum PersistenceError: Error, Equatable, Sendable {
        case writeFailed
        case readbackMismatch
        case lockTimedOut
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

    private static let ioQueue = DispatchQueue(
        label: "plain.countdown.account-effects",
        qos: .utility,
        attributes: .concurrent
    )

    private final class StorageBox: @unchecked Sendable {
        private final class WaiterSlot: @unchecked Sendable {
            enum State {
                case pending
                case cancelledBeforeRegister
                case resolved
                case waiting(CheckedContinuation<Void, any Error>)
            }

            var state: State = .pending
            var timeoutTask: Task<Void, Never>?
        }

        // Guards only O(1) in-memory gate state; never held across disk I/O or waits.
        private let gateLock = NSLock()
        private var gateHeld = false
        private var waiters: [WaiterSlot] = []
        #if DEBUG
        private var testingWaiters: [DispatchSemaphore] = []
        private let configLock = NSLock()
        private var lockTimeoutMsValue: UInt64 = CountdownChoices.fileLockTimeoutMs
        private var failWrites = false
        private var beforeRecordWriteHook: (@Sendable () async -> Void)?
        #endif
        private var memoryFile = StoreFile()
        private var nextGeneration: UInt64 = 0
        private var accountGenerations: [String: UInt64] = [:]
        private var seenAccountTags: Set<String> = []
        private var globalGeneration: UInt64 = 0

        private var writesForcedToFail: Bool {
            #if DEBUG
            configLock.lock()
            defer { configLock.unlock() }
            return failWrites
            #else
            return false
            #endif
        }

        private func lockTimeoutMs() -> UInt64 {
            #if DEBUG
            configLock.lock()
            defer { configLock.unlock() }
            return lockTimeoutMsValue
            #else
            return CountdownChoices.fileLockTimeoutMs
            #endif
        }

        private func tryAcquireImmediate() -> Bool {
            gateLock.lock()
            defer { gateLock.unlock() }
            if gateHeld { return false }
            gateHeld = true
            return true
        }

        private func acquireAsync() async throws {
            #if DEBUG
            CountdownLockMainThreadCheck.assertOffMainAndRecord(.effectsStore)
            #endif
            try Task.checkCancellation()
            if tryAcquireImmediate() { return }
            let timeoutMs = lockTimeoutMs()
            if timeoutMs == 0 {
                throw CountdownAccountEffectsStore.PersistenceError.lockTimedOut
            }
            let deadline = ContinuousClock.now + .milliseconds(Int64(clamping: timeoutMs))
            let slot = WaiterSlot()
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                    let immediate: Result<Void, any Error>? = {
                        self.gateLock.lock()
                        defer { self.gateLock.unlock() }
                        if case .cancelledBeforeRegister = slot.state {
                            slot.state = .resolved
                            return .failure(CancellationError())
                        }
                        if !self.gateHeld {
                            self.gateHeld = true
                            slot.state = .resolved
                            return .success(())
                        }
                        let remaining = ContinuousClock.now.duration(to: deadline)
                        if remaining <= .zero {
                            slot.state = .resolved
                            return .failure(CountdownAccountEffectsStore.PersistenceError.lockTimedOut)
                        }
                        slot.state = .waiting(continuation)
                        self.waiters.append(slot)
                        slot.timeoutTask = Task { [weak self] in
                            try? await Task.sleep(for: remaining)
                            guard !Task.isCancelled else { return }
                            self?.failWaiter(
                                slot,
                                error: CountdownAccountEffectsStore.PersistenceError.lockTimedOut
                            )
                        }
                        return nil
                    }()
                    if let immediate {
                        continuation.resume(with: immediate)
                    }
                }
            } onCancel: {
                self.failWaiter(slot, error: CancellationError(), beforeRegister: true)
            }
        }

        private func failWaiter(_ slot: WaiterSlot, error: any Error, beforeRegister: Bool = false) {
            let continuation: CheckedContinuation<Void, any Error>? = {
                gateLock.lock()
                defer { gateLock.unlock() }
                switch slot.state {
                case .pending where beforeRegister:
                    slot.state = .cancelledBeforeRegister
                    return nil
                case .waiting(let cont):
                    slot.state = .resolved
                    slot.timeoutTask?.cancel()
                    slot.timeoutTask = nil
                    waiters.removeAll { $0 === slot }
                    return cont
                default:
                    return nil
                }
            }()
            continuation?.resume(throwing: error)
        }

        private func release() {
            enum NextHolder {
                case none
                case asyncWaiter(CheckedContinuation<Void, any Error>)
                #if DEBUG
                case testingWaiter(DispatchSemaphore)
                #endif
            }
            let next: NextHolder = {
                gateLock.lock()
                defer { gateLock.unlock() }
                while !waiters.isEmpty {
                    let slot = waiters.removeFirst()
                    slot.timeoutTask?.cancel()
                    slot.timeoutTask = nil
                    if case .waiting(let cont) = slot.state {
                        slot.state = .resolved
                        return .asyncWaiter(cont)
                    }
                }
                #if DEBUG
                if !testingWaiters.isEmpty {
                    return .testingWaiter(testingWaiters.removeFirst())
                }
                #endif
                gateHeld = false
                return .none
            }()
            switch next {
            case .none:
                break
            case .asyncWaiter(let cont):
                cont.resume()
            #if DEBUG
            case .testingWaiter(let sem):
                sem.signal()
            #endif
            }
        }

        private static func runOnIOQueue<R: Sendable>(
            _ body: @escaping @Sendable () throws -> R
        ) async throws -> R {
            try await withCheckedThrowingContinuation { continuation in
                CountdownAccountEffectsStore.ioQueue.async {
                    do {
                        continuation.resume(returning: try body())
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        }

        private func currentGenerationLocked(for tag: String) -> UInt64 {
            max(accountGenerations[tag] ?? 0, globalGeneration)
        }

        private func bumpGenerationLocked(tag: String, keepingTag: String?, extraTags: [String]) {
            nextGeneration &+= 1
            if CountdownAccountEffectsStore.isWildcardSignOutTag(tag) {
                if let keepingTag, !keepingTag.isEmpty,
                   !CountdownAccountEffectsStore.isWildcardSignOutTag(keepingTag)
                {
                    var targets = seenAccountTags.union(accountGenerations.keys)
                    targets.formUnion(extraTags)
                    for other in targets
                        where other != keepingTag && !CountdownAccountEffectsStore.isWildcardSignOutTag(other)
                    {
                        accountGenerations[other] = nextGeneration
                    }
                } else {
                    globalGeneration = nextGeneration
                }
            } else {
                seenAccountTags.insert(tag)
                accountGenerations[tag] = nextGeneration
            }
        }

        func withLockAsync<R: Sendable>(
            _ body: @escaping @Sendable (inout StoreFile, Bool) throws -> R
        ) async throws -> R {
            try await acquireAsync()
            defer { release() }
            return try await Self.runOnIOQueue { [self] in
                try body(&self.memoryFile, self.writesForcedToFail)
            }
        }

        func withGenerationLockAsync<R: Sendable>(
            _ body: @escaping @Sendable (
                _ memoryFile: inout StoreFile,
                _ failWrites: Bool,
                _ currentGeneration: (String) -> UInt64,
                _ bumpGeneration: (String, String?, [String]) -> Void
            ) throws -> R
        ) async throws -> R {
            try await acquireAsync()
            defer { release() }
            return try await Self.runOnIOQueue { [self] in
                try body(
                    &self.memoryFile,
                    self.writesForcedToFail,
                    { self.currentGenerationLocked(for: $0) },
                    { self.bumpGenerationLocked(tag: $0, keepingTag: $1, extraTags: $2) }
                )
            }
        }

        func generationAsync(for accountTag: String) async -> UInt64 {
            do {
                try await acquireAsync()
            } catch {
                // Fail closed so an in-flight record save observes a generation mismatch rather
                // than hanging or writing stale state while the storage lock is contended (F9).
                return UInt64.max
            }
            defer { release() }
            if !accountTag.isEmpty, !CountdownAccountEffectsStore.isWildcardSignOutTag(accountTag) {
                seenAccountTags.insert(accountTag)
            }
            return currentGenerationLocked(for: accountTag)
        }

        func withTryGenerationLock<R>(
            _ body: (
                _ memoryFile: inout StoreFile,
                _ failWrites: Bool,
                _ currentGeneration: (String) -> UInt64,
                _ bumpGeneration: (String, String?, [String]) -> Void
            ) throws -> R
        ) throws -> R {
            #if DEBUG
            CountdownLockMainThreadCheck.assertOffMainAndRecord(.effectsStore)
            #endif
            guard tryAcquireImmediate() else {
                throw CountdownAccountEffectsStore.PersistenceError.lockTimedOut
            }
            defer { release() }
            return try body(
                &memoryFile,
                writesForcedToFail,
                { self.currentGenerationLocked(for: $0) },
                { self.bumpGenerationLocked(tag: $0, keepingTag: $1, extraTags: $2) }
            )
        }

        #if DEBUG
        func setLockTimeoutMs(_ ms: UInt64) {
            configLock.lock()
            lockTimeoutMsValue = ms
            configLock.unlock()
        }

        func acquireLockForTesting() {
            CountdownLockMainThreadCheck.assertOffMainAndRecord(.effectsStore)
            let sem: DispatchSemaphore? = {
                gateLock.lock()
                defer { gateLock.unlock() }
                if !gateHeld {
                    gateHeld = true
                    return nil
                }
                let waiter = DispatchSemaphore(value: 0)
                testingWaiters.append(waiter)
                return waiter
            }()
            sem?.wait()
        }

        func releaseLockForTesting() {
            release()
        }

        func setFailWrites(_ value: Bool) {
            configLock.lock()
            failWrites = value
            configLock.unlock()
        }

        func getBeforeRecordWriteHook() -> (@Sendable () async -> Void)? {
            configLock.lock()
            defer { configLock.unlock() }
            return beforeRecordWriteHook
        }

        func setBeforeRecordWriteHook(_ hook: (@Sendable () async -> Void)?) {
            configLock.lock()
            beforeRecordWriteHook = hook
            configLock.unlock()
        }
        #endif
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

    #if DEBUG
    /// Test-only fault injection: causes writes to fail with `.writeFailed`.
    nonisolated func setFailWrites(_ value: Bool) {
        storage.setFailWrites(value)
    }

    /// Test-only hook invoked inside `recordConsumed` / `recordGoneBoot` after capturing the
    /// caller's generation and before acquiring the storage lock to persist (L2 r2 F3).
    nonisolated func setBeforeRecordWriteHook(_ hook: (@Sendable () async -> Void)?) {
        storage.setBeforeRecordWriteHook(hook)
    }

    /// Test-only override for the effects store lock deadline in milliseconds (F9).
    public nonisolated func setLockTimeoutMs(_ ms: UInt64) {
        storage.setLockTimeoutMs(ms)
    }

    /// Test-only seam to hold the internal storage lock from another holder thread to test
    /// bounded deadline failure and retry (F9).
    nonisolated func acquireLockForTesting() {
        storage.acquireLockForTesting()
    }

    nonisolated func releaseLockForTesting() {
        storage.releaseLockForTesting()
    }
    #endif

    /// Cooperative async generation counter, bumped whenever Sign Out opens or completes so an
    /// in-flight save started before Sign Out cannot recreate erased history afterwards (L2 r2 F3 / #4).
    /// Waits up to the lock deadline without blocking any cooperative thread-pool thread; returns
    /// `UInt64.max` (fail-closed) on timeout.
    public func currentGeneration(for accountTag: String) async -> UInt64 {
        guard !accountTag.isEmpty else { return 0 }
        return await storage.generationAsync(for: accountTag)
    }

    /// Reads the non-expired effects entry for `accountTag`, migrating legacy consumed keys once
    /// ONLY for the signed-in account when its store is present and no sign-out is open. Order:
    /// read legacy -> write new -> read back/verify -> delete legacy (L2 r2 F5).
    public func entry(for accountTag: String, nowMs: UInt64) async -> CountdownAccountEffectsEntry {
        guard !accountTag.isEmpty else { return CountdownAccountEffectsEntry() }
        let result = try? await storage.withLockAsync { memoryFile, failWrites in
            var file = Self.loadFileLossy(url: self.url, memoryFile: memoryFile)
            if let migratedKeys = self.prepareLegacyMigration(&file, accountTag: accountTag, nowMs: nowMs) {
                do {
                    try Self.persistFileChecked(
                        file, url: self.url, memoryFile: &memoryFile, failWrites: failWrites,
                        verify: { readBack in
                            if migratedKeys.isEmpty {
                                return readBack.accounts == file.accounts
                            }
                            guard let readEntry = readBack.accounts[accountTag] else { return false }
                            return readBack.legacyMigrated
                                && migratedKeys.allSatisfy { key, until in
                                    (readEntry.consumed[key] ?? 0) >= until
                                }
                        }
                    )
                    self.deleteLegacyFileAfterVerifiedPersist()
                } catch {
                    // Write or read-back verification failed: keep the legacy file on disk for
                    // later retry while honoring the read history in this snapshot (L2 r2 F5).
                }
            }
            return Self.pruned(file.accounts[accountTag] ?? CountdownAccountEffectsEntry(), nowMs: nowMs)
        }
        return result ?? CountdownAccountEffectsEntry()
    }

    /// True when the store currently holds any entry (open sign-out, consumed, or goneBoot) for
    /// `accountTag`. Always `false` after `completeSignOut(for:)` finishes (lead ruling 2026-12-13).
    public func hasEntry(for accountTag: String) async -> Bool {
        guard !accountTag.isEmpty else { return false }
        let result = try? await storage.withLockAsync { memoryFile, _ in
            Self.loadFileLossy(url: self.url, memoryFile: memoryFile).accounts[accountTag] != nil
        }
        return result ?? true
    }

    /// Marks `key` as consumed for `accountTag` with the 2-day `CountdownChoices.effectsRecordTTLMs`
    /// TTL. Ignored once Sign Out has opened or completed since `expectedGeneration` (lead ruling
    /// 2026-12-13; L2 r2 F3 / #4).
    public func recordConsumed(
        key: String,
        accountTag: String,
        nowMs: UInt64,
        expectedGeneration: UInt64? = nil
    ) async {
        guard !accountTag.isEmpty, !Self.isWildcardSignOutTag(accountTag), !key.isEmpty else { return }
        let readGeneration: UInt64
        if let expectedGeneration {
            readGeneration = expectedGeneration
        } else {
            readGeneration = await currentGeneration(for: accountTag)
        }
        #if DEBUG
        if let hook = storage.getBeforeRecordWriteHook() {
            await hook()
        }
        #endif
        try? await storage.withGenerationLockAsync { memoryFile, failWrites, currentGeneration, _ in
            guard currentGeneration(accountTag) == readGeneration else { return }
            var file = Self.loadFileLossy(url: self.url, memoryFile: memoryFile)
            guard file.accounts[accountTag]?.signOutOpen != true else { return }
            let migratedKeys = self.prepareLegacyMigration(&file, accountTag: accountTag, nowMs: nowMs)
            var entry = Self.pruned(file.accounts[accountTag] ?? CountdownAccountEffectsEntry(), nowMs: nowMs)
            let until = Self.saturatingAdd(nowMs, CountdownChoices.effectsRecordTTLMs)
            if let existing = entry.consumed[key] {
                entry.consumed[key] = max(existing, until)
            } else {
                entry.consumed[key] = until
            }
            file.accounts[accountTag] = entry
            do {
                try Self.persistFileChecked(
                    file, url: self.url, memoryFile: &memoryFile, failWrites: failWrites,
                    verify: { readBack in
                        guard let readEntry = readBack.accounts[accountTag],
                              readEntry.consumed[key] != nil
                        else { return false }
                        if let migratedKeys {
                            return migratedKeys.allSatisfy { mKey, mUntil in
                                (readEntry.consumed[mKey] ?? 0) >= mUntil
                            }
                        }
                        return true
                    }
                )
                if migratedKeys != nil {
                    self.deleteLegacyFileAfterVerifiedPersist()
                }
            } catch {
                // Keep the legacy file untouched when persisting the new file fails (L2 r2 F5).
            }
        }
    }

    /// Records a per-boot card disappearance for `(accountTag, key)` with the 2-day TTL.
    /// Ignored once Sign Out has opened or completed since `expectedGeneration` (lead ruling
    /// 2026-12-13; L2 r2 F3 / #4).
    public func recordGoneBoot(
        key: String,
        boot: Int64,
        accountTag: String,
        nowMs: UInt64,
        expectedGeneration: UInt64? = nil
    ) async {
        guard !accountTag.isEmpty, !Self.isWildcardSignOutTag(accountTag), !key.isEmpty else { return }
        let readGeneration: UInt64
        if let expectedGeneration {
            readGeneration = expectedGeneration
        } else {
            readGeneration = await currentGeneration(for: accountTag)
        }
        #if DEBUG
        if let hook = storage.getBeforeRecordWriteHook() {
            await hook()
        }
        #endif
        try? await storage.withGenerationLockAsync { memoryFile, failWrites, currentGeneration, _ in
            guard currentGeneration(accountTag) == readGeneration else { return }
            var file = Self.loadFileLossy(url: self.url, memoryFile: memoryFile)
            guard file.accounts[accountTag]?.signOutOpen != true else { return }
            let migratedKeys = self.prepareLegacyMigration(&file, accountTag: accountTag, nowMs: nowMs)
            var entry = Self.pruned(file.accounts[accountTag] ?? CountdownAccountEffectsEntry(), nowMs: nowMs)
            let until = Self.saturatingAdd(nowMs, CountdownChoices.effectsRecordTTLMs)
            if let existing = entry.goneBoot[key], existing.boot == boot {
                entry.goneBoot[key] = CountdownGoneBootRecord(boot: boot, untilMs: max(existing.untilMs, until))
            } else {
                entry.goneBoot[key] = CountdownGoneBootRecord(boot: boot, untilMs: until)
            }
            file.accounts[accountTag] = entry
            do {
                try Self.persistFileChecked(
                    file, url: self.url, memoryFile: &memoryFile, failWrites: failWrites,
                    verify: { readBack in
                        guard let readEntry = readBack.accounts[accountTag],
                              readEntry.goneBoot[key]?.boot == boot
                        else { return false }
                        if let migratedKeys {
                            return migratedKeys.allSatisfy { mKey, mUntil in
                                (readEntry.consumed[mKey] ?? 0) >= mUntil
                            }
                        }
                        return true
                    }
                )
                if migratedKeys != nil {
                    self.deleteLegacyFileAfterVerifiedPersist()
                }
            } catch {
                // Keep the legacy file untouched when persisting the new file fails (L2 r2 F5).
            }
        }
    }

    private nonisolated static func normalizedKeepTag(_ keepingAccountTag: String?) -> String? {
        guard let keepingAccountTag,
              !keepingAccountTag.isEmpty,
              !Self.isWildcardSignOutTag(keepingAccountTag)
        else { return nil }
        return keepingAccountTag
    }

    private nonisolated func openSignOutLocked(
        for accountTag: String,
        normalizedKeepTag: String?,
        memoryFile: inout StoreFile,
        failWrites: Bool,
        bumpGeneration: (String, String?, [String]) -> Void
    ) throws {
        var file = try Self.loadFileChecked(url: url, memoryFile: memoryFile)
        let hadLegacyFile = legacyURL.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
        if hadLegacyFile {
            file.legacyMigrated = true
        }
        let existingTags = Array(file.accounts.keys)
        if Self.isWildcardSignOutTag(accountTag) {
            // Tag could not be computed: fail closed per Ruling A by erasing consumed and
            // goneBoot across all entries NOT belonging to `normalizedKeepTag` (keeping any
            // already-open sign-out intents and the signed-in account's history) and recording
            // the wildcard sign-out intent so cleanup removes every artifact not belonging to
            // the signed-in account (L2 r2 F4a / #5, I1 #3).
            for (existingTag, existingEntry) in file.accounts {
                if existingTag == normalizedKeepTag {
                    continue
                }
                if existingEntry.signOutOpen {
                    file.accounts[existingTag] = CountdownAccountEffectsEntry(signOutOpen: true, consumed: [:], goneBoot: [:])
                } else {
                    file.accounts.removeValue(forKey: existingTag)
                }
            }
        }
        let openOnly = CountdownAccountEffectsEntry(signOutOpen: true, consumed: [:], goneBoot: [:])
        file.accounts[accountTag] = openOnly
        try Self.persistFileChecked(
            file, url: url, memoryFile: &memoryFile, failWrites: failWrites,
            verify: { $0.accounts[accountTag] == openOnly }
        )
        // Erase any legacy consumed file after sign-out intent is durably open so a subsequent
        // account can never import it (lead ruling 2026-12-13).
        if hadLegacyFile {
            deleteLegacyFileAfterVerifiedPersist()
        }
        bumpGeneration(accountTag, normalizedKeepTag, existingTags)
    }

    /// Synchronously erases `consumed`, `goneBoot`, and any legacy consumed file for `accountTag`,
    /// durably writes `signOutOpen = true`, and reads back to verify before returning (L2 r1 #5;
    /// lead ruling 2026-12-13). Nonblocking: throws `.lockTimedOut` immediately if the gate is
    /// contended so synchronous actor paths never block a cooperative thread. Prefer
    /// `setSignOutOpen(for:keepingAccountTag:)` from async callers.
    nonisolated func openSignOutSync(for accountTag: String, keepingAccountTag: String? = nil) throws {
        guard !accountTag.isEmpty else { return }
        let keepTag = Self.normalizedKeepTag(keepingAccountTag)
        try storage.withTryGenerationLock { memoryFile, failWrites, _, bumpGeneration in
            try self.openSignOutLocked(
                for: accountTag,
                normalizedKeepTag: keepTag,
                memoryFile: &memoryFile,
                failWrites: failWrites,
                bumpGeneration: bumpGeneration
            )
        }
    }

    /// Opens the durable sign-out cleanup intent for `accountTag`, erasing `consumed`/`goneBoot`
    /// (preserving `keepingAccountTag` on wildcard sign-out) and reading back to verify durability.
    /// Waits cooperatively off the pool up to the lock deadline and runs file I/O on `ioQueue`.
    /// Propagates persistence failures (L2 r1 #5, I1 #3).
    public func setSignOutOpen(for accountTag: String, keepingAccountTag: String? = nil) async throws {
        guard !accountTag.isEmpty else { return }
        let keepTag = Self.normalizedKeepTag(keepingAccountTag)
        try await storage.withGenerationLockAsync { memoryFile, failWrites, _, bumpGeneration in
            try self.openSignOutLocked(
                for: accountTag,
                normalizedKeepTag: keepTag,
                memoryFile: &memoryFile,
                failWrites: failWrites,
                bumpGeneration: bumpGeneration
            )
        }
    }

    /// Completes Sign Out for `accountTag`: removes the account's entire entry (leaving nothing
    /// of the account on the device, hashed or not; lead ruling 2026-12-13), removes any leftover
    /// legacy file, deletes `<dir>.countdown-effects.json` when empty, and reads back to verify.
    public func completeSignOut(for accountTag: String) async throws {
        guard !accountTag.isEmpty else { return }
        try await storage.withGenerationLockAsync { memoryFile, failWrites, _, bumpGeneration in
            var file = try Self.loadFileChecked(url: self.url, memoryFile: memoryFile)
            file.accounts.removeValue(forKey: accountTag)
            if file.accounts.isEmpty {
                file.legacyMigrated = false
            }
            try Self.persistFileChecked(
                file, url: self.url, memoryFile: &memoryFile, failWrites: failWrites,
                verify: { $0.accounts[accountTag] == nil }
            )
            self.deleteLegacyFileAfterVerifiedPersist()
            if !Self.isWildcardSignOutTag(accountTag) {
                bumpGeneration(accountTag, nil, [])
            }
        }
    }

    private nonisolated func openSignOutAccountTagLocked(preferred: String?, memoryFile: StoreFile) -> String? {
        let file = Self.loadFileLossy(url: url, memoryFile: memoryFile)
        if let preferred, !preferred.isEmpty, file.accounts[preferred]?.signOutOpen == true {
            return preferred
        }
        if file.accounts[Self.anyAccountSignOutTag]?.signOutOpen == true {
            return Self.anyAccountSignOutTag
        }
        return file.accounts.filter { $0.value.signOutOpen }.keys.sorted().first
    }

    /// Returns an account tag whose `signOutOpen` intent is currently open (`preferred` first if
    /// open, then the fail-closed wildcard `*` if open, otherwise the lexicographically smallest
    /// open tag), or `nil` when none is open.
    public func openSignOutAccountTag(preferred: String? = nil) async -> String? {
        let result = try? await storage.withLockAsync { memoryFile, _ in
            self.openSignOutAccountTagLocked(preferred: preferred, memoryFile: memoryFile)
        }
        return result ?? nil
    }

    /// Cooperative async check for whether a sign-out intent is currently open for `accountTag`.
    /// Fails closed (returns `true`) if lock acquisition times out.
    public func isSignOutOpen(for accountTag: String) async -> Bool {
        guard !accountTag.isEmpty else { return false }
        let result = try? await storage.withLockAsync { memoryFile, _ in
            Self.loadFileLossy(url: self.url, memoryFile: memoryFile).accounts[accountTag]?.signOutOpen == true
        }
        return result ?? true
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
        #if DEBUG
        if failWrites { throw PersistenceError.writeFailed }
        #endif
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

    /// Reads and merges unexpired `consumed` keys from legacy `<dir>.countdowns.json` into `file`
    /// WITHOUT deleting the legacy file yet (L2 r2 F5). Callers must durably write and read-back
    /// verify the new effects store first, and only then call `deleteLegacyFileAfterVerifiedPersist()`.
    /// On any read or decode failure returns `nil` so the legacy file stays intact for retry.
    private nonisolated func prepareLegacyMigration(
        _ file: inout StoreFile,
        accountTag: String,
        nowMs: UInt64
    ) -> [String: UInt64]? {
        guard !file.legacyMigrated, let legacyURL else { return nil }
        guard !Self.isWildcardSignOutTag(accountTag) else { return nil }
        guard !file.accounts.values.contains(where: \.signOutOpen) else { return nil }
        guard FileManager.default.fileExists(atPath: legacyURL.path) else { return nil }
        if let storeDirectory {
            let dbPath = storeDirectory.appending(path: "messages.sqlite").path
            guard FileManager.default.fileExists(atPath: dbPath) else { return nil }
        }
        guard let data = try? Data(contentsOf: legacyURL),
              let legacy = try? JSONDecoder().decode(LegacyTombstones.self, from: data)
        else {
            return nil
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
        file.legacyMigrated = true
        return valid
    }

    private nonisolated func deleteLegacyFileAfterVerifiedPersist() {
        guard let legacyURL, FileManager.default.fileExists(atPath: legacyURL.path) else { return }
        try? FileManager.default.removeItem(at: legacyURL)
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
