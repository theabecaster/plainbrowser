import Foundation
import MessagesCore

// Per-account durable countdown effects (`<dir>.countdown-effects.json`). It lives beside the
// Messages store directory only so that an open sign-out cleanup intent survives
// `removeStoreFiles()` and a crash during Sign Out; once cleanup finishes, nothing of the account
// stays. Keyed by per-install `accountTag`. Writes are atomic, read back to verify, and off the
// main thread. The legacy `<dir>.countdowns.json` is migrated only for the signed-in account. No
// field, key or tag is ever written to a log.

/// A card's disappearance, remembered for one boot. Erased at Sign Out.
public struct CountdownGoneBootRecord: Codable, Hashable, Sendable {
    public var boot: Int64
    public var untilMs: UInt64

    public init(boot: Int64, untilMs: UInt64) {
        self.boot = boot
        self.untilMs = untilMs
    }
}

/// At Sign Out, `consumed` and `goneBoot` are erased at once and only `signOutOpen` stays until
/// cleanup completes; then the entry goes.
public struct CountdownAccountEffectsEntry: Codable, Hashable, Sendable {
    public var signOutOpen: Bool
    /// Countdown key to expiration (ms).
    public var consumed: [String: UInt64]
    /// Countdown key to a per-boot gone record with its expiration (ms).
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

/// All disk I/O runs off the main thread.
public actor CountdownAccountEffectsStore {
    /// Stands for a sign-out whose account tag cannot be computed.
    public static let anyAccountSignOutTag = CountdownChoices.wildcardSignOutTag

    public static func isWildcardSignOutTag(_ tag: String) -> Bool {
        tag == anyAccountSignOutTag
    }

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
                // Fail closed: an in-flight save sees a generation mismatch rather than writing
                // stale state.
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

    /// Outside `directory`, so it survives `removeStoreFiles()`.
    public static func fileURL(forStoreDirectory directory: URL) -> URL {
        directory.deletingLastPathComponent().appending(path: directory.lastPathComponent + ".countdown-effects.json")
    }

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
    nonisolated func setFailWrites(_ value: Bool) {
        storage.setFailWrites(value)
    }

    /// Test hook: after the caller's generation is captured, before the storage lock is taken.
    nonisolated func setBeforeRecordWriteHook(_ hook: (@Sendable () async -> Void)?) {
        storage.setBeforeRecordWriteHook(hook)
    }

    public nonisolated func setLockTimeoutMs(_ ms: UInt64) {
        storage.setLockTimeoutMs(ms)
    }

    /// Holds the storage lock from another thread, for tests of the deadline.
    nonisolated func acquireLockForTesting() {
        storage.acquireLockForTesting()
    }

    nonisolated func releaseLockForTesting() {
        storage.releaseLockForTesting()
    }
    #endif

    /// Bumped whenever Sign Out opens or completes, so a save started before it cannot recreate
    /// erased history. Waits up to the lock deadline without blocking a cooperative thread; returns
    /// `UInt64.max` (fail closed) on timeout.
    public func currentGeneration(for accountTag: String) async -> UInt64 {
        guard !accountTag.isEmpty else { return 0 }
        return await storage.generationAsync(for: accountTag)
    }

    /// The non-expired entry for `accountTag`. Migrates legacy consumed keys once, only for the
    /// signed-in account with its store present and no sign-out open: read legacy, write new,
    /// verify, then delete legacy.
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
                    // Not persisted: the legacy file stays for a later try, and this snapshot still
                    // honors what it said.
                }
            }
            return Self.pruned(file.accounts[accountTag] ?? CountdownAccountEffectsEntry(), nowMs: nowMs)
        }
        return result ?? CountdownAccountEffectsEntry()
    }

    /// Always `false` after `completeSignOut(for:)` finishes.
    public func hasEntry(for accountTag: String) async -> Bool {
        guard !accountTag.isEmpty else { return false }
        let result = try? await storage.withLockAsync { memoryFile, _ in
            Self.loadFileLossy(url: self.url, memoryFile: memoryFile).accounts[accountTag] != nil
        }
        return result ?? true
    }

    /// Ignored once Sign Out has opened or completed since `expectedGeneration`.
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
                // The legacy file stays when the new one could not be written.
            }
        }
    }

    /// Ignored once Sign Out has opened or completed since `expectedGeneration`.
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
                // The legacy file stays when the new one could not be written.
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
            // The tag could not be computed: fail closed. Erase the history of every entry but the
            // signed-in account's, keep sign-out intents already open, and record the wildcard
            // intent, so cleanup removes everything not the signed-in account's.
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
        // Only after the intent is durably open. A later account must never import the legacy file.
        if hadLegacyFile {
            deleteLegacyFileAfterVerifiedPersist()
        }
        bumpGeneration(accountTag, normalizedKeepTag, existingTags)
    }

    /// Erases the account's history and any legacy file, durably writes `signOutOpen = true`, and
    /// reads it back before returning. Never blocks: throws `.lockTimedOut` at once if the gate is
    /// contended. Async callers use `setSignOutOpen(for:keepingAccountTag:)`.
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

    /// As `openSignOutSync`, but waits up to the lock deadline without blocking a cooperative
    /// thread. A wildcard sign-out keeps `keepingAccountTag`'s history.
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

    /// Removes the account's whole entry and any legacy file, deletes the store file when empty,
    /// and reads back to verify.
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

    /// An account tag whose sign-out intent is open: `preferred` first, then the wildcard `*`, then
    /// the smallest open tag.
    public func openSignOutAccountTag(preferred: String? = nil) async -> String? {
        let result = try? await storage.withLockAsync { memoryFile, _ in
            self.openSignOutAccountTagLocked(preferred: preferred, memoryFile: memoryFile)
        }
        return result ?? nil
    }

    /// Fails closed: `true` if the lock is not had in time.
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

    /// Merges unexpired legacy `consumed` keys into `file` without deleting the legacy file: the
    /// caller must write and verify the new store first, then call
    /// `deleteLegacyFileAfterVerifiedPersist()`. Nil on a read or decode failure, so it stays for
    /// retry.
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
