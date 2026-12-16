import Darwin
import Foundation
import MessagesCore
import PlainShared

// Production `CountdownRecordStoreLike` over the App Group `countdowns.json` file that
// `CountdownActivityWidget` reads (l2-design-plan §3.2, §5.1; l3b-design-plan §2.2; §13.4,
// §14.8 R17, G9). Runs all disk and lock I/O off the main thread, serializes cross-process
// writers via POSIX `flock` on `<appGroup>/countdowns/record.lock` (while `PlainWidgets` keeps
// reading `countdowns.json` lock-free per Q9), obeys global lock order `effect -> record ->
// journal`, reports `isUnlocked() == false` when data protection blocks reading an existing file,
// and degrades any unreadable file to empty (generic view). Zero output calls (V5).

public actor SystemCountdownRecordStore: CountdownRecordStoreLike {
    /// Failures surfaced when sign-out cannot durably delete or verify App Group records (L2 r2 F4b).
    public enum SignOutDeleteError: Error, Equatable, Sendable {
        case readFailed
        case writeFailed
        case deleteFailed
        case verificationFailed
    }

    /// Failures surfaced when writing or deleting the App Group countdown record file fails (L2 r2 G4, I1 #4).
    public enum WriteError: Error, Equatable, Sendable {
        case missingContainerURL
        case lockUnavailable
        case lockTimedOut
        case encodeFailed
        case writeFailed
        case deleteFailed
    }

    private final class GateWaiter: @unchecked Sendable {
        let id = UUID()
        var continuation: CheckedContinuation<Void, any Error>?
        var timeoutTask: Task<Void, Never>?
        var resolved = false
    }

    private struct LockError: Error, Sendable {
        var posixCode: Int32
    }

    private struct ReadAllResult: Sendable {
        var revCounter: Int
        var records: [String: CountdownRecordContent]
    }

    private nonisolated let owedThumbnails = OwedThumbnails()
    /// The record lock's hold while it is held: every write checks it is still intact first.
    private nonisolated let currentHold = SharedFileLock.CurrentHold()

    /// Throws (the write stays owed) when the record lock was dropped at the background
    /// assertion's expiry: another process may own the files now.
    private nonisolated func ensureLockIntact() throws {
        guard currentHold.intact else { throw LockError(posixCode: ETIMEDOUT) }
    }

    /// Thumbnails found missing under the record lock, made after it is let go.
    private final class OwedThumbnails: @unchecked Sendable {
        struct Item: Sendable { let source: String; let accountTag: String; let photoID: String; let file: URL }
        private let mutex = NSLock()
        private var items: [Item] = []
        func add(_ item: Item) { mutex.withLock { items.append(item) } }
        func drain() -> [Item] { mutex.withLock { defer { items = [] }; return items } }
    }

    private static let lockQueue = DispatchQueue(
        label: "plain.countdown.record-lock",
        qos: .utility,
        attributes: .concurrent
    )

    /// Derives `<appGroup>/countdowns/record.lock` beside `countdowns.json` (or `nil` when `fileURL` is `nil`).
    public static func defaultLockURL(for fileURL: URL?) -> URL? {
        fileURL?
            .deletingLastPathComponent()
            .appending(path: "countdowns", directoryHint: .isDirectory)
            .appending(path: "record.lock")
    }

    public nonisolated let url: URL?
    public nonisolated let lockURL: URL?
    /// The card photos' folder beside the records (`CountdownCardPhotos`).
    public nonisolated var photosURL: URL? { CountdownCardPhotos.directory(forRecordsFile: url) }
    #if DEBUG
    private nonisolated let readFileHook: @Sendable (URL) throws -> Data
    private nonisolated let writeFileHook: @Sendable (Data, URL) throws -> Void
    private nonisolated let removeFileHook: @Sendable (URL) throws -> Void
    #endif
    private var lastRevCounter: Int = 0
    private var lockGateHeld = false
    private var lockGateWaiters: [GateWaiter] = []
    #if DEBUG
    private var lockTimeoutMs: UInt64 = CountdownChoices.fileLockTimeoutMs
    #endif

    #if DEBUG
    public init(
        url: URL? = CountdownActivityRecords.fileURL,
        readFile: (@Sendable (URL) throws -> Data)? = nil,
        writeFile: (@Sendable (Data, URL) throws -> Void)? = nil,
        removeFile: (@Sendable (URL) throws -> Void)? = nil,
        lockURL: URL? = nil
    ) {
        self.url = url
        self.lockURL = lockURL ?? Self.defaultLockURL(for: url)
        self.readFileHook = readFile ?? { try SystemCountdownRecordStore.defaultReadFile($0) }
        self.writeFileHook = writeFile ?? { try SystemCountdownRecordStore.defaultWriteFile($0, to: $1) }
        self.removeFileHook = removeFile ?? { try SystemCountdownRecordStore.defaultRemoveFile($0) }
    }
    #else
    public init(url: URL? = CountdownActivityRecords.fileURL, lockURL: URL? = nil) {
        self.url = url
        self.lockURL = lockURL ?? Self.defaultLockURL(for: url)
    }
    #endif

    private nonisolated static func defaultReadFile(_ url: URL) throws -> Data {
        try Data(contentsOf: url)
    }

    /// Atomic through a temp file of our own, never in a backup (`CountdownCardFiles`).
    private nonisolated static func defaultWriteFile(_ data: Data, to url: URL) throws {
        try CountdownCardFiles.writeAtomically(data, to: url)
    }

    private nonisolated static func defaultRemoveFile(_ url: URL) throws {
        try FileManager.default.removeItem(at: url)
    }

    private nonisolated func readFile(_ url: URL) throws -> Data {
        #if DEBUG
        try readFileHook(url)
        #else
        try Self.defaultReadFile(url)
        #endif
    }

    private nonisolated func writeFile(_ data: Data, _ url: URL) throws {
        // Right before the write: a lock dropped at expiry writes nothing (owed).
        try ensureLockIntact()
        #if DEBUG
        try writeFileHook(data, url)
        #else
        try Self.defaultWriteFile(data, to: url)
        #endif
    }

    private nonisolated func removeFile(_ url: URL) throws {
        try ensureLockIntact()
        #if DEBUG
        try removeFileHook(url)
        #else
        try Self.defaultRemoveFile(url)
        #endif
    }

    #if DEBUG
    /// Test-only override for `record.lock` acquisition deadline in milliseconds (F9).
    public func setLockTimeoutMs(_ ms: UInt64) {
        lockTimeoutMs = ms
    }
    #endif

    private var currentLockTimeoutMs: UInt64 {
        #if DEBUG
        lockTimeoutMs
        #else
        CountdownChoices.fileLockTimeoutMs
        #endif
    }

    // MARK: In-Actor FIFO Gate & Cross-Process `record.lock`

    private func acquireLockGate(deadline: ContinuousClock.Instant) async throws {
        #if DEBUG
        CountdownLockMainThreadCheck.assertOffMainAndRecord(.recordStore)
        #endif
        try Task.checkCancellation()
        if !lockGateHeld {
            lockGateHeld = true
            return
        }
        if ContinuousClock.now >= deadline {
            throw LockError(posixCode: ETIMEDOUT)
        }
        let waiter = GateWaiter()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                if waiter.resolved {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                if !lockGateHeld {
                    lockGateHeld = true
                    waiter.resolved = true
                    continuation.resume()
                    return
                }
                let remaining = ContinuousClock.now.duration(to: deadline)
                if remaining <= .zero {
                    waiter.resolved = true
                    continuation.resume(throwing: LockError(posixCode: ETIMEDOUT))
                    return
                }
                waiter.continuation = continuation
                lockGateWaiters.append(waiter)
                waiter.timeoutTask = Task { [weak self] in
                    try? await Task.sleep(for: remaining)
                    guard !Task.isCancelled else { return }
                    await self?.failLockGateWaiter(waiter, error: LockError(posixCode: ETIMEDOUT))
                }
            }
        } onCancel: {
            Task { [weak self] in
                await self?.failLockGateWaiter(waiter, error: CancellationError())
            }
        }
    }

    private func failLockGateWaiter(_ waiter: GateWaiter, error: any Error) {
        guard !waiter.resolved else { return }
        waiter.resolved = true
        waiter.timeoutTask?.cancel()
        waiter.timeoutTask = nil
        lockGateWaiters.removeAll { $0.id == waiter.id }
        let cont = waiter.continuation
        waiter.continuation = nil
        cont?.resume(throwing: error)
    }

    private func releaseLockGate() {
        while !lockGateWaiters.isEmpty {
            let next = lockGateWaiters.removeFirst()
            next.timeoutTask?.cancel()
            next.timeoutTask = nil
            if !next.resolved, let cont = next.continuation {
                next.resolved = true
                next.continuation = nil
                cont.resume()
                return
            }
        }
        lockGateHeld = false
    }

    private func acquireRecordLockFD(
        at targetLockURL: URL,
        deadline lockDeadline: ContinuousClock.Instant
    ) async throws -> SharedFileLock.Hold {
        var deadline = lockDeadline
        try Task.checkCancellation()
        let fd: Int32 = try await withCheckedThrowingContinuation { continuation in
            Self.lockQueue.async {
                do {
                    try FileManager.default.createDirectory(
                        at: targetLockURL.deletingLastPathComponent(),
                        withIntermediateDirectories: true
                    )
                } catch {
                    let code = Self.posixErrorCode(from: error) ?? EIO
                    continuation.resume(throwing: LockError(posixCode: code))
                    return
                }
                let descriptor = open(targetLockURL.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
                guard descriptor >= 0 else {
                    continuation.resume(throwing: LockError(posixCode: errno))
                    return
                }
                #if os(iOS)
                try? FileManager.default.setAttributes(
                    [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                    ofItemAtPath: targetLockURL.path
                )
                #endif
                continuation.resume(returning: descriptor)
            }
        }
        // A place in the shared background assertion over the whole wait and the hold (SharedFileLock),
        // asked for before the first try. No background time counts as a timeout: the write stays owed.
        // Never waits for the system: until the assertion runs, tries read as busy.
        let hold = SharedFileLock.begin(fd: fd, reason: "Plain countdown records")
        let pollInterval = Duration.milliseconds(Int64(clamping: CountdownChoices.fileLockPollIntervalMs))
        while true {
            if Task.isCancelled {
                await Self.releaseRecordLockAsync(hold)
                throw CancellationError()
            }
            let attempt: SharedFileLock.Try = await withCheckedContinuation { continuation in
                Self.lockQueue.async { continuation.resume(returning: hold.tryLock()) }
            }
            switch attempt {
            case .locked:
                return hold
            case .busy where hold.isStarting:
                // The shared assertion is still starting: resumed the moment it answers; the start
                // has its own bound and does not use up this lock's deadline.
                guard await hold.awaitStart(extending: &deadline) else {
                    await Self.releaseRecordLockAsync(hold)
                    throw LockError(posixCode: ETIMEDOUT)
                }
                continue
            case .busy:
                break
            case .expired:
                await Self.releaseRecordLockAsync(hold)
                throw LockError(posixCode: ETIMEDOUT)
            case .failed(let code):
                await Self.releaseRecordLockAsync(hold)
                throw LockError(posixCode: code)
            }
            let remaining = ContinuousClock.now.duration(to: deadline)
            if remaining <= .zero {
                await Self.releaseRecordLockAsync(hold)
                throw LockError(posixCode: ETIMEDOUT)
            }
            do {
                try await Task.sleep(for: min(remaining, pollInterval))
            } catch {
                await Self.releaseRecordLockAsync(hold)
                throw error
            }
        }
    }

    private nonisolated static func closeRecordLockFDAsync(_ fd: Int32) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            Self.lockQueue.async {
                _ = close(fd)
                continuation.resume()
            }
        }
    }

    private nonisolated static func releaseRecordLockAsync(_ hold: SharedFileLock.Hold) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            Self.lockQueue.async {
                hold.release()
                _ = close(hold.fd)
                continuation.resume()
            }
        }
    }

    private nonisolated static func runOnLockQueue<T: Sendable>(
        _ body: @escaping @Sendable () throws -> T
    ) async throws -> T {
        #if DEBUG
        let inheritedLevels = CountdownLockOrder.heldLevels
        let inheritedRecorder = CountdownLockOrder.recorder
        #endif
        return try await withCheckedThrowingContinuation { continuation in
            Self.lockQueue.async {
                do {
                    #if DEBUG
                    let result = try CountdownLockOrder.$recorder.withValue(inheritedRecorder) {
                        try CountdownLockOrder.$heldLevels.withValue(inheritedLevels) {
                            try body()
                        }
                    }
                    #else
                    let result = try body()
                    #endif
                    continuation.resume(returning: result)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private func withHeldRecordLock<T>(
        _ body: () async throws -> T
    ) async throws -> T {
        let result: Result<T, any Error>
        do {
            result = .success(try await withHeldRecordLockOnce(body))
        } catch {
            result = .failure(error)
        }
        await publishOwedThumbnails()
        return try result.get()
    }

    private func withHeldRecordLockOnce<T>(
        _ body: () async throws -> T
    ) async throws -> T {
        let deadline = ContinuousClock.now + .milliseconds(Int64(clamping: currentLockTimeoutMs))
        try await acquireLockGate(deadline: deadline)
        defer { releaseLockGate() }
        guard let targetLockURL = lockURL else {
            return try await body()
        }
        let hold = try await acquireRecordLockFD(at: targetLockURL, deadline: deadline)
        currentHold.set(hold)
        #if DEBUG
        let nextLevels = CountdownLockOrder.recordAcquire(.record)
        #endif
        let result: Result<T, any Error>
        do {
            #if DEBUG
            let value = try await CountdownLockOrder.$heldLevels.withValue(nextLevels) {
                try await body()
            }
            result = .success(value)
            #else
            result = .success(try await body())
            #endif
        } catch {
            result = .failure(error)
        }
        #if DEBUG
        CountdownLockOrder.recordRelease(.record)
        #endif
        currentHold.set(nil)
        await Self.releaseRecordLockAsync(hold)
        return try result.get()
    }

    private func withRecordLock<T: Sendable>(
        _ body: @escaping @Sendable () throws -> T
    ) async throws -> T {
        try await withHeldRecordLock {
            try await Self.runOnLockQueue(body)
        }
    }

    public func readAll() async -> (revCounter: Int, records: [String: CountdownRecordContent]) {
        guard let url else { return (lastRevCounter, [:]) }
        #if !DEBUG
        let fileExists = try? await Self.runOnLockQueue {
            FileManager.default.fileExists(atPath: url.path)
        }
        guard fileExists == true else { return (lastRevCounter, [:]) }
        #endif
        let baseRev = lastRevCounter
        let result: ReadAllResult
        do {
            result = try await withRecordLock {
                let loaded = self.readAllLocked(baseRev: baseRev)
                return ReadAllResult(revCounter: loaded.revCounter, records: loaded.records)
            }
        } catch {
            return (lastRevCounter, [:])
        }
        if result.revCounter > lastRevCounter { lastRevCounter = result.revCounter }
        return (result.revCounter, result.records)
    }

    public func write(revCounter: Int, records: [String: CountdownRecordContent]) async throws {
        guard url != nil else {
            throw WriteError.missingContainerURL
        }
        do {
            try await withRecordLock {
                try self.writeLocked(revCounter: revCounter, records: records)
            }
        } catch let lockError as LockError {
            throw lockError.posixCode == ETIMEDOUT ? WriteError.lockTimedOut : WriteError.lockUnavailable
        }
        if revCounter > lastRevCounter { lastRevCounter = revCounter }
    }

    @discardableResult
    public func update<T: Sendable>(
        _ transform: @Sendable (_ revCounter: inout Int, _ records: inout [String: CountdownRecordContent]) -> T
    ) async throws -> T {
        let baseRev = lastRevCounter
        let outcome: (value: T, revCounter: Int)
        do {
            outcome = try await withHeldRecordLock {
                let before = try await Self.runOnLockQueue {
                    let loaded = self.readAllLocked(baseRev: baseRev)
                    return ReadAllResult(revCounter: loaded.revCounter, records: loaded.records)
                }
                var rev = before.revCounter
                var records = before.records
                let value = transform(&rev, &records)
                if rev != before.revCounter || records != before.records {
                    let nextRev = rev
                    let nextRecords = records
                    try await Self.runOnLockQueue {
                        try self.writeLocked(revCounter: nextRev, records: nextRecords)
                    }
                }
                return (value, max(before.revCounter, rev))
            }
        } catch let lockError as LockError {
            throw lockError.posixCode == ETIMEDOUT ? WriteError.lockTimedOut : WriteError.lockUnavailable
        }
        if outcome.revCounter > lastRevCounter { lastRevCounter = outcome.revCounter }
        return outcome.value
    }

    /// `update` with `precheck` run while the record lock is held, right before the read and the
    /// write: nothing changes when it says no (a Show Previews switch or an account switch that
    /// came after the caller decided). Nil when refused.
    public func updateChecked<T: Sendable>(
        precheck: @escaping @Sendable () -> Bool,
        _ transform: @Sendable (_ revCounter: inout Int, _ records: inout [String: CountdownRecordContent]) -> T
    ) async throws -> T? {
        let baseRev = lastRevCounter
        let outcome: (value: T, revCounter: Int)?
        do {
            outcome = try await withHeldRecordLock { () async throws -> (value: T, revCounter: Int)? in
                // Synchronous: nothing waits on another process or the system while the lock is
                // held (SharedFileLock). Async facts (Show Previews) are read just before and
                // just after, by the caller.
                guard try await Self.runOnLockQueue({ precheck() }) else { return nil }
                // A file that is there but cannot be read or decoded is never taken for empty: a
                // write on top of it would drop every record in it. Nothing is written then.
                guard let before = try await Self.runOnLockQueue({ () -> ReadAllResult? in
                    self.readAllLockedStrict(baseRev: baseRev)
                }) else { return nil }
                var rev = before.revCounter
                var records = before.records
                let value = transform(&rev, &records)
                if rev != before.revCounter || records != before.records {
                    let nextRev = rev
                    let nextRecords = records
                    try await Self.runOnLockQueue {
                        try self.writeLocked(revCounter: nextRev, records: nextRecords)
                    }
                }
                return (value, max(before.revCounter, rev))
            }
        } catch let lockError as LockError {
            throw lockError.posixCode == ETIMEDOUT ? WriteError.lockTimedOut : WriteError.lockUnavailable
        }
        guard let outcome else { return nil }
        if outcome.revCounter > lastRevCounter { lastRevCounter = outcome.revCounter }
        return outcome.value
    }

    /// The records file read without the lock (a look only: never written from); nil when it
    /// cannot be read.
    public nonisolated func peekRecords() -> [String: CountdownRecordContent]? {
        guard url != nil else { return nil }
        return readAllLockedStrict(baseRev: 0)?.records
    }

    /// One read-check-write in a single synchronous hold on the calling thread: no suspension
    /// point inside it (SharedFileLock), for the notification extension, which must never hand
    /// its notification back while it holds the lock. The lock is waited for at most `wait`, and
    /// no longer once `gate` is closed; the check and the write run inside `gate`, so once
    /// `gate.close()` returns nothing here writes or holds the lock. A hold whose assertion ran
    /// out (`lostLock`) writes nothing. Nil when nothing was written for any of these reasons,
    /// the check said no, or the records file is unreadable (never written over).
    public nonisolated func updateCheckedNow<T>(
        wait: Duration,
        gate: CountdownWriteGate,
        precheck: () -> Bool,
        _ transform: (_ revCounter: inout Int, _ records: inout [String: CountdownRecordContent]) -> T
    ) -> T? {
        guard url != nil, let lockURL, !gate.isClosed else { return nil }
        try? FileManager.default.createDirectory(at: lockURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let fd = open(lockURL.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        let hold = SharedFileLock.begin(fd: fd, reason: "Plain countdown records")
        defer { hold.release() }
        // Thumbnails a write finds missing are the app's to make (no decoding here).
        defer { _ = owedThumbnails.drain() }
        let deadline = ContinuousClock.now + wait
        while true {
            // Each try runs inside the gate from the lock to its release (`release` lets go of
            // it at once), so once `gate.close()` returns this writer holds no lock and takes
            // none (codex 2a-final F6). The wait between tries is outside it.
            let step: CountdownLockStep<T>? = gate.run { () -> CountdownLockStep<T> in
                switch hold.tryLock() {
                case .locked:
                    defer { hold.release() }
                    guard !hold.lostLock, precheck(), let before = self.readAllLockedStrict(baseRev: 0) else { return .done(nil) }
                    var rev = before.revCounter
                    var records = before.records
                    let value = transform(&rev, &records)
                    guard rev != before.revCounter || records != before.records else { return .done(value) }
                    guard !hold.lostLock, (try? self.writeLocked(revCounter: rev, records: records)) != nil else { return .done(nil) }
                    return .done(value)
                case .busy:
                    return .busy
                case .expired, .failed:
                    return .stop
                }
            }
            switch step {
            case .done(let value)?:
                return value
            case .busy?:
                guard ContinuousClock.now < deadline, !gate.isClosed else { return nil }
                usleep(useconds_t(CountdownChoices.fileLockPollIntervalMs * 1000))
            case .stop?, nil:
                return nil
            }
        }
    }

    /// Photos a write could not remove (`photos/.owed`) are tried again against the records on
    /// disk, under the record lock: each pass of the app calls it.
    public func repairOwedPhotos() async {
        guard let photosURL, FileManager.default.fileExists(atPath: photosURL.appending(path: Self.owedName).path) else { return }
        _ = try? await withRecordLock {
            let loaded = self.readAllLocked(baseRev: 0)
            self.syncPhotos(loaded.records)
        }
    }

    public func removeRecordsForSignOut(signOutTag: String, keepingAccountTag: String?) async throws {
        guard !signOutTag.isEmpty else { return }
        guard let url else {
            lastRevCounter += 1
            return
        }
        let baseRev = lastRevCounter
        let newRev: Int
        do {
            newRev = try await withRecordLock {
                try self.removePhotosForSignOut(signOutTag: signOutTag, keepingAccountTag: keepingAccountTag)
                return try self.removeRecordsForSignOutLocked(
                    url: url,
                    signOutTag: signOutTag,
                    keepingAccountTag: keepingAccountTag,
                    baseRev: baseRev
                )
            }
        } catch is LockError {
            throw SignOutDeleteError.readFailed
        }
        if newRev > lastRevCounter { lastRevCounter = newRev }
    }

    private nonisolated func removeRecordsForSignOutLocked(
        url: URL,
        signOutTag: String,
        keepingAccountTag: String?,
        baseRev: Int
    ) throws -> Int {
        try ensureLockIntact()
        guard FileManager.default.fileExists(atPath: url.path) else {
            return baseRev + 1
        }
        let isWildcard = CountdownAccountEffectsStore.isWildcardSignOutTag(signOutTag)
        let keepTag = keepingAccountTag.flatMap { $0.isEmpty ? nil : $0 }

        // Fail closed when wildcard sign-out runs while signed out: delete the file directly,
        // even if its contents are unreadable or corrupt, throwing if deletion fails (L2 r2 F4a/b).
        if isWildcard, keepTag == nil {
            do {
                try removeFile(url)
            } catch {
                throw SignOutDeleteError.deleteFailed
            }
            if FileManager.default.fileExists(atPath: url.path) {
                throw SignOutDeleteError.verificationFailed
            }
            return baseRev + 1
        }

        let data: Data
        do {
            data = try readFile(url)
        } catch {
            throw SignOutDeleteError.readFailed
        }
        let decoded: [String: CountdownActivityRecord]
        do {
            decoded = try JSONDecoder().decode([String: CountdownActivityRecord].self, from: data)
        } catch {
            do {
                try removeFile(url)
            } catch {
                throw SignOutDeleteError.deleteFailed
            }
            if FileManager.default.fileExists(atPath: url.path) {
                throw SignOutDeleteError.verificationFailed
            }
            return baseRev + 1
        }
        let maxRev = max(baseRev, decoded.values.map(\.rev).max() ?? 0)

        let filtered = decoded.filter { _, rec in
            !CountdownEffects.matchesSignOutTarget(
                artifactAccountTag: rec.accountTag,
                signOutTag: signOutTag,
                signedInAccountTag: keepTag
            )
        }
        if filtered.isEmpty {
            do {
                try removeFile(url)
            } catch {
                throw SignOutDeleteError.deleteFailed
            }
            if FileManager.default.fileExists(atPath: url.path) {
                throw SignOutDeleteError.verificationFailed
            }
            return maxRev + 1
        }

        do {
            let encoded = try JSONEncoder().encode(filtered)
            try writeFile(encoded, url)
        } catch {
            throw SignOutDeleteError.writeFailed
        }
        guard let readBackData = try? readFile(url),
              let readBack = try? JSONDecoder().decode([String: CountdownActivityRecord].self, from: readBackData),
              !readBack.values.contains(where: {
                  CountdownEffects.matchesSignOutTarget(
                      artifactAccountTag: $0.accountTag,
                      signOutTag: signOutTag,
                      signedInAccountTag: keepTag
                  )
              })
        else {
            throw SignOutDeleteError.verificationFailed
        }
        return maxRev + 1
    }

    nonisolated static func decodeRecords(from data: Data) -> [String: CountdownRecordContent]? {
        guard let decoded = try? JSONDecoder().decode([String: CountdownActivityRecord].self, from: data) else {
            return nil
        }
        var records: [String: CountdownRecordContent] = [:]
        records.reserveCapacity(decoded.count)
        for (key, rec) in decoded {
            let showWords = rec.label != nil
            let words: CountdownWordsVisibility = showWords ? .full : .redacted
            let offsetMs = Int64((rec.offset * 1_000.0).rounded())
            let startServerMs = UInt64(max(0, ((rec.start + rec.offset) * 1_000.0).rounded()))
            records[key] = CountdownRecordContent(
                rev: rec.rev,
                accountTag: rec.accountTag ?? "",
                key: rec.key,
                conversationID: rec.conversationID,
                messageID: rec.messageID,
                words: words,
                label: showWords ? rec.label : nil,
                senderName: showWords ? rec.sender : nil,
                startServerMs: startServerMs,
                selection: rec.answer.flatMap(CountdownAnswer.init(rawValue:)),
                buttons: rec.canAnswer,
                serverMinusWallMs: offsetMs,
                goingNames: showWords ? rec.goingNames : [],
                isMine: rec.isMine,
                shortLabel: showWords ? rec.shortLabel : nil
            )
            if let end = rec.end, end.isFinite, end >= 0 {
                records[key]?.shownEndServerMs = UInt64((end * 1_000).rounded())
            }
            if let over = rec.over, over.isFinite, over >= 0 {
                records[key]?.overServerMs = UInt64((over * 1_000).rounded())
            }
            records[key]?.senderID = rec.senderID
            records[key]?.extendSeqs = rec.extendSeqs ?? []
            records[key]?.fromExtension = rec.fromExtension == true
            if showWords, let face = rec.face {
                records[key]?.face = CountdownRecordFace(
                    photo: face.photo.map { CountdownPhotoRef(id: $0) },
                    initial: face.initial, wash: face.wash, group: face.group, sensitive: face.sensitive
                )
            }
        }
        return records
    }

    /// `readAllLocked`, but nil when the file exists and cannot be read or decoded.
    private nonisolated func readAllLockedStrict(baseRev: Int) -> ReadAllResult? {
        guard let url else { return ReadAllResult(revCounter: baseRev, records: [:]) }
        let data: Data
        do {
            data = try readFile(url)
        } catch {
            return Self.isFileNotFoundError(error) ? ReadAllResult(revCounter: baseRev, records: [:]) : nil
        }
        guard let records = Self.decodeRecords(from: data) else { return nil }
        return ReadAllResult(revCounter: max(baseRev, records.values.map(\.rev).max() ?? 0), records: records)
    }

    private nonisolated func readAllLocked(baseRev: Int) -> (revCounter: Int, records: [String: CountdownRecordContent]) {
        guard let url,
              let data = try? readFile(url),
              let records = Self.decodeRecords(from: data)
        else {
            return (baseRev, [:])
        }
        let maxRev = max(baseRev, records.values.map(\.rev).max() ?? 0)
        return (maxRev, records)
    }

    private nonisolated func writeLocked(revCounter: Int, records: [String: CountdownRecordContent]) throws {
        try ensureLockIntact()
        guard let url else {
            throw WriteError.missingContainerURL
        }
        if records.isEmpty {
            if FileManager.default.fileExists(atPath: url.path) {
                do {
                    try removeFile(url)
                } catch let lockError as LockError {
                    throw lockError
                } catch {
                    if !Self.isFileNotFoundError(error) {
                        throw WriteError.deleteFailed
                    }
                }
            }
            prunePhotos(keeping: [])
            return
        }
        var encoded: [String: CountdownActivityRecord] = [:]
        encoded.reserveCapacity(records.count)
        for (key, content) in records {
            let showWords = content.words == .full
            let offsetSec = Double(content.serverMinusWallMs) / 1_000.0
            let startWallSec = Double(content.startServerMs) / 1_000.0 - offsetSec
            encoded[key] = CountdownActivityRecord(
                key: content.key,
                conversationID: content.conversationID,
                messageID: content.messageID,
                label: showWords ? content.label : nil,
                sender: (showWords && !content.isMine) ? content.senderName : nil,
                start: startWallSec,
                canAnswer: content.buttons,
                answer: content.selection?.rawValue,
                rev: content.rev,
                offset: offsetSec,
                accountTag: content.accountTag.isEmpty ? nil : content.accountTag,
                goingNames: showWords ? content.goingNames : [],
                isMine: content.isMine,
                shortLabel: showWords ? content.shortLabel : nil,
                face: showWords ? content.face.map {
                    CountdownCardFace(photo: $0.photo?.id, initial: $0.initial, wash: $0.wash, group: $0.group, sensitive: $0.sensitive)
                } : nil,
                end: content.shownEndServerMs.map { Double($0) / 1_000 }
            )
            encoded[key]?.over = content.overServerMs.map { Double($0) / 1_000 }
            encoded[key]?.senderID = content.senderID
            encoded[key]?.extendSeqs = content.extendSeqs.isEmpty ? nil : content.extendSeqs
            encoded[key]?.fromExtension = content.fromExtension ? true : nil
        }
        let data: Data
        do {
            data = try JSONEncoder().encode(encoded)
        } catch {
            throw WriteError.encodeFailed
        }
        do {
            try writeFile(data, url)
        } catch let lockError as LockError {
            throw lockError
        } catch {
            throw WriteError.writeFailed
        }
        syncPhotos(records)
    }

    /// The card photos become exactly the ones `records` name: a missing thumbnail is made from
    /// its source photo, and every other one leaves (a person's new photo has a new id, so the
    /// old thumbnail goes with the record that named it). Under the record lock, off the main
    /// thread; the thumbnails themselves are made after it is let go (`publishOwedThumbnails`). A thumbnail that cannot be made is left out: the card then shows the initial.
    private nonisolated func syncPhotos(_ records: [String: CountdownRecordContent]) {
        guard let photosURL else { return }
        var keep = Set<CountdownCardPhotoName>()
        for content in records.values where content.words == .full {
            guard let photo = content.face?.photo,
                  let file = CountdownCardPhotos.url(in: photosURL, accountTag: content.accountTag, photo: photo.id)
            else { continue }
            keep.insert(CountdownCardPhotoName(accountTag: content.accountTag, photo: photo.id))
            // Only the photo the record names: the bytes read now must still be that photo (a
            // person's or one's own photo file can change after the id was taken).
            if !FileManager.default.fileExists(atPath: file.path), let source = photo.source {
                owedThumbnails.add(OwedThumbnails.Item(source: source, accountTag: content.accountTag, photoID: photo.id, file: file))
            }
        }
        prunePhotos(keeping: keep)
    }

    static let owedName = ".owed"

    /// Prunes the photos to `keep`; a photo that stays is owed (`photos/.owed`) and tried again
    /// at the next write and pass (`repairOwedPhotos`), as at Sign Out.
    private nonisolated func prunePhotos(keeping keep: Set<CountdownCardPhotoName>) {
        guard let photosURL else { return }
        let fm = FileManager.default
        let owed = photosURL.appending(path: Self.owedName)
        let clean = CountdownCardPhotos.prune(in: photosURL, keeping: keep)
        if clean {
            try? fm.removeItem(at: owed)
        } else {
            try? fm.createDirectory(at: photosURL, withIntermediateDirectories: true)
            try? Data().write(to: owed)
        }
    }

    /// Makes the thumbnails `syncPhotos` found missing: decoded and encoded with no lock held (a
    /// hold stays short), then published under the record lock only while a record still names the
    /// photo (a sign-out's clean-up in between keeps its photos gone). One that cannot be made is
    /// left out: the card shows the initial.
    private func publishOwedThumbnails() async {
        let owed = owedThumbnails.drain()
        guard !owed.isEmpty else { return }
        let made: [(OwedThumbnails.Item, Data)] = (try? await Self.runOnLockQueue {
            owed.compactMap { item -> (OwedThumbnails.Item, Data)? in
                guard !FileManager.default.fileExists(atPath: item.file.path),
                      let bytes = try? Data(contentsOf: URL(fileURLWithPath: item.source)),
                      // Only the photo the record names: the bytes read now must still be that photo.
                      Crypto.sha256(bytes).hex == item.photoID,
                      let data = CountdownCardThumbnail.make(from: bytes)
                else { return nil }
                return (item, data)
            }
        }) ?? []
        guard !made.isEmpty else { return }
        let baseRev = lastRevCounter
        _ = try? await withHeldRecordLockOnce {
            try await Self.runOnLockQueue {
                let records = self.readAllLocked(baseRev: baseRev).records
                for (item, data) in made {
                    let named = records.values.contains {
                        $0.words == .full && $0.accountTag == item.accountTag && $0.face?.photo?.id == item.photoID
                    }
                    guard named, !FileManager.default.fileExists(atPath: item.file.path),
                          self.currentHold.intact else { continue }
                    try? CountdownCardThumbnail.publish(data, to: item.file)
                }
            }
        }
    }

    /// The card photos of the accounts a sign-out targets leave with their records; throws when
    /// one is still there, so the sign-out's clean-up is not counted done (it is retried).
    private nonisolated func removePhotosForSignOut(signOutTag: String, keepingAccountTag: String?) throws {
        try ensureLockIntact()
        guard let photosURL else { return }
        let fm = FileManager.default
        let tags: [String]
        do {
            tags = try fm.contentsOfDirectory(atPath: photosURL.path)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            // Only a folder confirmed absent is done; any other failure is retried.
            return
        } catch {
            if Self.isFileNotFoundError(error) { return }
            throw SignOutDeleteError.readFailed
        }
        let keep = keepingAccountTag.flatMap { $0.isEmpty ? nil : $0 }
        for tag in tags where CountdownEffects.matchesSignOutTarget(artifactAccountTag: tag, signOutTag: signOutTag, signedInAccountTag: keep) {
            do {
                try ensureLockIntact()
                try fm.removeItem(at: photosURL.appending(path: tag, directoryHint: .isDirectory))
            } catch {
                if !Self.isFileNotFoundError(error) { throw SignOutDeleteError.deleteFailed }
            }
        }
    }

    /// Returns `false` when `countdowns.json` exists on disk but cannot be read due to file data
    /// protection / permission denial; `true` when the file is readable or absent.
    public func isUnlocked() async -> Bool {
        guard let url else { return true }
        do {
            return try await withRecordLock {
                guard FileManager.default.fileExists(atPath: url.path) else { return true }
                do {
                    _ = try self.readFile(url)
                    return true
                } catch {
                    return !Self.isDataProtectionError(error)
                }
            }
        } catch let lockError as LockError {
            return lockError.posixCode != EPERM && lockError.posixCode != EACCES && lockError.posixCode != ETIMEDOUT
        } catch {
            return !Self.isDataProtectionError(error)
        }
    }

    private nonisolated static func posixErrorCode(from error: any Error) -> Int32? {
        var current: NSError? = error as NSError
        var depth = 0
        while let nsError = current, depth < 8 {
            if nsError.domain == NSPOSIXErrorDomain {
                return Int32(nsError.code)
            }
            if nsError.domain == NSCocoaErrorDomain && nsError.code == NSFileReadNoPermissionError {
                return EPERM
            }
            current = nsError.userInfo[NSUnderlyingErrorKey] as? NSError
            depth += 1
        }
        return nil
    }

    private nonisolated static func isDataProtectionError(_ error: any Error) -> Bool {
        var current: NSError? = error as NSError
        var depth = 0
        while let nsError = current, depth < 8 {
            if nsError.domain == NSCocoaErrorDomain && nsError.code == NSFileReadNoPermissionError {
                return true
            }
            if nsError.domain == NSPOSIXErrorDomain && (nsError.code == Int(EPERM) || nsError.code == Int(EACCES)) {
                return true
            }
            current = nsError.userInfo[NSUnderlyingErrorKey] as? NSError
            depth += 1
        }
        return false
    }

    private nonisolated static func isFileNotFoundError(_ error: any Error) -> Bool {
        var current: NSError? = error as NSError
        var depth = 0
        while let nsError = current, depth < 8 {
            if nsError.domain == NSCocoaErrorDomain && nsError.code == NSFileNoSuchFileError {
                return true
            }
            if nsError.domain == NSPOSIXErrorDomain && nsError.code == Int(ENOENT) {
                return true
            }
            current = nsError.userInfo[NSUnderlyingErrorKey] as? NSError
            depth += 1
        }
        return false
    }
}

/// One try of `SystemCountdownRecordStore.updateCheckedNow`: done (with the transform's value or
/// nil), the lock busy, or stop (the assertion ran out, or `flock` failed).
private enum CountdownLockStep<T> {
    case done(T?)
    case busy
    case stop
}
