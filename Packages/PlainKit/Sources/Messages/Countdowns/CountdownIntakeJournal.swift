import Darwin
import Foundation
import MessagesCore

// Durable App Group intake journal and per-account local order counter (`lc`) for countdowns.
//
// `<appGroup>/countdowns/journal.json` is published atomically under `flock` on `journal.lock`, the
// leaf of the global lock order `effect (1) -> record (2) -> journal (3)`: while it is held, never
// take `record.lock` or `CountdownEffectLock`, await an actor, or call SQLite or an OS framework.
// All disk and lock work runs off the main thread, and nothing is logged.

/// `.none`: a take-back, or a plain emoji reaction that clears the countdown answer.
public enum CountdownJournalAnswer: String, Codable, Hashable, Sendable {
    case going = "in"
    case late = "late"
    case out = "cant"
    case none = "none"

    public init(_ answer: CountdownAnswer?) {
        switch answer {
        case .going: self = .going
        case .late: self = .late
        case .out: self = .out
        case nil: self = .none
        }
    }

    public var countdownAnswer: CountdownAnswer? {
        switch self {
        case .going: .going
        case .late: .late
        case .out: .out
        case .none: nil
        }
    }

    public var isInOrLate: Bool {
        self == .going || self == .late
    }
}

/// From a notification tap on a countdown not held here yet.
public struct CountdownUnreadTarget: Codable, Hashable, Sendable {
    public var conversationServerID: String
    public var targetClientID: String
    public var targetSenderAccountID: String

    public init(
        conversationServerID: String = "",
        targetClientID: String = "",
        targetSenderAccountID: String = ""
    ) {
        self.conversationServerID = conversationServerID
        self.targetClientID = targetClientID
        self.targetSenderAccountID = targetSenderAccountID
    }
}

public enum CountdownCutScope: String, Codable, Hashable, Sendable {
    case chat
    case sender
    case key
}

/// A plain reaction on a countdown message, kept until the drain builds its outbox envelope.
public struct CountdownPlainReactionPayload: Codable, Hashable, Sendable {
    /// `nil` when removing the current reaction.
    public var emoji: String?
    public var remove: Bool

    public init(emoji: String? = nil, remove: Bool = false) {
        self.emoji = emoji
        self.remove = remove
    }
}

/// Can't's reminder-removal evidence, inside its `.tap(.out)` entry, so a crash before the local
/// state is saved replays the exact outcome.
public struct CountdownCantReminderRemoval: Codable, Hashable, Sendable {
    public var fired: Bool
    public var rang: Bool

    public init(fired: Bool = false, rang: Bool = false) {
        self.fired = fired
        self.rang = rang
    }
}

public struct CountdownJournalTap: Codable, Hashable, Sendable {
    public var key: String
    public var answer: CountdownJournalAnswer
    /// The tap's server time in ms, or `nil` when unsampled.
    public var momentServerMs: UInt64?
    /// Made from a delivered reminder row.
    public var fromRow: Bool
    /// A plain reaction tapped while the countdown appeared ended.
    public var postEnd: Bool
    /// The countdown was not held here at the tap.
    public var unread: Bool
    public var unreadTarget: CountdownUnreadTarget?
    /// Wall clock ms, for retention only; never used as `momentServerMs`.
    public var tappedWallMs: UInt64
    /// Set when this `.none` tap came from `react(emoji:...)`; `nil` for countdown answers and
    /// take-backs.
    public var plainReaction: CountdownPlainReactionPayload?
    public var cantReminderRemoval: CountdownCantReminderRemoval?

    public init(
        key: String = "",
        answer: CountdownJournalAnswer = .none,
        momentServerMs: UInt64? = nil,
        fromRow: Bool = false,
        postEnd: Bool = false,
        unread: Bool = false,
        unreadTarget: CountdownUnreadTarget? = nil,
        tappedWallMs: UInt64 = 0,
        plainReaction: CountdownPlainReactionPayload? = nil,
        cantReminderRemoval: CountdownCantReminderRemoval? = nil
    ) {
        self.key = key
        self.answer = answer
        self.momentServerMs = momentServerMs
        self.fromRow = fromRow
        self.postEnd = postEnd
        self.unread = unread
        self.unreadTarget = unreadTarget
        self.tappedWallMs = tappedWallMs
        self.plainReaction = plainReaction
        self.cantReminderRemoval = cantReminderRemoval
    }
}

public struct CountdownJournalCut: Codable, Hashable, Sendable {
    public var scope: CountdownCutScope
    public var key: String?
    public var conversationServerID: String?
    public var senderAccountID: String?
    /// Wall clock ms when the cut was recorded, for retention.
    public var provisionalWallMs: UInt64

    public init(
        scope: CountdownCutScope = .chat,
        key: String? = nil,
        conversationServerID: String? = nil,
        senderAccountID: String? = nil,
        provisionalWallMs: UInt64 = 0
    ) {
        self.scope = scope
        self.key = key
        self.conversationServerID = conversationServerID
        self.senderAccountID = senderAccountID
        self.provisionalWallMs = provisionalWallMs
    }
}

/// Carries no message text, handles, or names.
public struct CountdownJournalEntry: Codable, Hashable, Sendable {
    public enum Kind: Hashable, Sendable {
        case tap(CountdownJournalTap)
        case cut(CountdownJournalCut)
    }

    public var lc: Int64
    public var kind: Kind
    /// Set on every pending `.tap` of an account when Sign Out opens: a lost tap can never be sent.
    public var lost: Bool
    /// `nil` for the extension's writes and legacy entries.
    public var sessionEpoch: Int?

    public init(
        lc: Int64 = CountdownChoices.initialLc,
        kind: Kind = .cut(CountdownJournalCut()),
        lost: Bool = false,
        sessionEpoch: Int? = nil
    ) {
        self.lc = lc
        self.kind = kind
        self.lost = lost
        self.sessionEpoch = sessionEpoch
    }

    private enum CodingKeys: String, CodingKey {
        case lc
        case kind
        case lost
        case sessionEpoch
        case key
        case answer
        case momentServerMs
        case fromRow
        case postEnd
        case unread
        case unreadTarget
        case tappedWallMs
        case plainReaction
        case cantReminderRemoval
        case scope
        case conversationServerID
        case senderAccountID
        case provisionalWallMs
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        lc = try c.decode(Int64.self, forKey: .lc)
        lost = try c.decode(Bool.self, forKey: .lost)
        sessionEpoch = try c.decodeIfPresent(Int.self, forKey: .sessionEpoch)
        let kindTag = try c.decode(String.self, forKey: .kind)
        switch kindTag {
        case "tap":
            let tap = CountdownJournalTap(
                key: try c.decode(String.self, forKey: .key),
                answer: try c.decode(CountdownJournalAnswer.self, forKey: .answer),
                momentServerMs: try c.decodeIfPresent(UInt64.self, forKey: .momentServerMs),
                fromRow: try c.decode(Bool.self, forKey: .fromRow),
                postEnd: try c.decodeIfPresent(Bool.self, forKey: .postEnd) ?? false,
                unread: try c.decode(Bool.self, forKey: .unread),
                unreadTarget: try c.decodeIfPresent(CountdownUnreadTarget.self, forKey: .unreadTarget),
                tappedWallMs: try c.decode(UInt64.self, forKey: .tappedWallMs),
                plainReaction: try c.decodeIfPresent(CountdownPlainReactionPayload.self, forKey: .plainReaction),
                cantReminderRemoval: try c.decodeIfPresent(CountdownCantReminderRemoval.self, forKey: .cantReminderRemoval)
            )
            kind = .tap(tap)
        case "cut":
            let cut = CountdownJournalCut(
                scope: try c.decode(CountdownCutScope.self, forKey: .scope),
                key: try c.decodeIfPresent(String.self, forKey: .key),
                conversationServerID: try c.decodeIfPresent(String.self, forKey: .conversationServerID),
                senderAccountID: try c.decodeIfPresent(String.self, forKey: .senderAccountID),
                provisionalWallMs: try c.decode(UInt64.self, forKey: .provisionalWallMs)
            )
            kind = .cut(cut)
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .kind,
                in: c,
                debugDescription: "Unknown countdown journal entry kind"
            )
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(lc, forKey: .lc)
        try c.encode(lost, forKey: .lost)
        try c.encodeIfPresent(sessionEpoch, forKey: .sessionEpoch)
        switch kind {
        case .tap(let tap):
            try c.encode("tap", forKey: .kind)
            try c.encode(tap.key, forKey: .key)
            try c.encode(tap.answer, forKey: .answer)
            try c.encodeIfPresent(tap.momentServerMs, forKey: .momentServerMs)
            try c.encode(tap.fromRow, forKey: .fromRow)
            if tap.postEnd {
                try c.encode(tap.postEnd, forKey: .postEnd)
            }
            try c.encode(tap.unread, forKey: .unread)
            try c.encodeIfPresent(tap.unreadTarget, forKey: .unreadTarget)
            try c.encode(tap.tappedWallMs, forKey: .tappedWallMs)
            try c.encodeIfPresent(tap.plainReaction, forKey: .plainReaction)
            try c.encodeIfPresent(tap.cantReminderRemoval, forKey: .cantReminderRemoval)
        case .cut(let cut):
            try c.encode("cut", forKey: .kind)
            try c.encode(cut.scope, forKey: .scope)
            try c.encodeIfPresent(cut.key, forKey: .key)
            try c.encodeIfPresent(cut.conversationServerID, forKey: .conversationServerID)
            try c.encodeIfPresent(cut.senderAccountID, forKey: .senderAccountID)
            try c.encode(cut.provisionalWallMs, forKey: .provisionalWallMs)
        }
    }
}

public struct CountdownJournalAccountSnapshot: Hashable, Sendable {
    public var nextLc: Int64
    public var entries: [CountdownJournalEntry]

    public init(
        nextLc: Int64 = CountdownChoices.initialLc,
        entries: [CountdownJournalEntry] = []
    ) {
        self.nextLc = nextLc
        self.entries = entries
    }
}

#if DEBUG
/// Debug-only: records a violation when a lower-numbered lock is taken while a higher one is held,
/// in the order `effect (1) -> record (2) -> journal (3)`.
enum CountdownLockOrder {
    enum Level: Int, Comparable, Equatable, Sendable {
        case effect = 1
        case record = 2
        case journal = 3

        static func < (lhs: Level, rhs: Level) -> Bool {
            lhs.rawValue < rhs.rawValue
        }
    }

    struct Event: Equatable, Sendable {
        enum Kind: Equatable, Sendable {
            case acquire
            case release
            case violation(held: Level)
        }

        var level: Level
        var kind: Kind
    }

    /// Task-local, so parallel tests never see each other's lock events.
    final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var events: [Event] = []

        func record(_ event: Event) {
            lock.lock()
            defer { lock.unlock() }
            events.append(event)
        }

        func clear() {
            lock.lock()
            defer { lock.unlock() }
            events.removeAll()
        }

        func snapshot() -> [Event] {
            lock.lock()
            defer { lock.unlock() }
            return events
        }
    }

    @TaskLocal static var heldLevels: [Level] = []
    @TaskLocal static var recorder: Recorder?

    /// Returns the stack to bind for the critical section.
    @discardableResult
    static func recordAcquire(_ level: Level, inherited: [Level]? = nil) -> [Level] {
        let current = inherited ?? heldLevels
        if let higher = current.first(where: { $0 > level }) {
            recorder?.record(Event(level: level, kind: .violation(held: higher)))
        } else {
            recorder?.record(Event(level: level, kind: .acquire))
        }
        return current + [level]
    }

    static func recordRelease(_ level: Level) {
        recorder?.record(Event(level: level, kind: .release))
    }
}

/// Debug-only main-thread guard and counter for every countdown lock acquire.
public enum CountdownLockMainThreadCheck {
    public enum Source: Sendable {
        case intakeJournal
        case effectsStore
        case effectLock
        case recordStore
    }

    public struct Snapshot: Equatable, Sendable {
        public var totalAcquires: Int
        public var mainThreadAcquires: Int
        public var intakeJournalAcquires: Int
        public var effectsStoreAcquires: Int
        public var effectLockAcquires: Int
        public var recordStoreAcquires: Int
    }

    private final class CounterBox: @unchecked Sendable {
        private let lock = NSLock()
        private var state = Snapshot(
            totalAcquires: 0,
            mainThreadAcquires: 0,
            intakeJournalAcquires: 0,
            effectsStoreAcquires: 0,
            effectLockAcquires: 0,
            recordStoreAcquires: 0
        )

        func record(_ source: Source, onMainThread: Bool) {
            lock.lock()
            state.totalAcquires += 1
            if onMainThread {
                state.mainThreadAcquires += 1
            }
            switch source {
            case .intakeJournal:
                state.intakeJournalAcquires += 1
            case .effectsStore:
                state.effectsStoreAcquires += 1
            case .effectLock:
                state.effectLockAcquires += 1
            case .recordStore:
                state.recordStoreAcquires += 1
            }
            lock.unlock()
        }

        func snapshot() -> Snapshot {
            lock.lock()
            defer { lock.unlock() }
            return state
        }

        func reset() {
            lock.lock()
            state = Snapshot(
                totalAcquires: 0,
                mainThreadAcquires: 0,
                intakeJournalAcquires: 0,
                effectsStoreAcquires: 0,
                effectLockAcquires: 0,
                recordStoreAcquires: 0
            )
            lock.unlock()
        }
    }

    private static let counters = CounterBox()

    public static func assertOffMainAndRecord(_ source: Source) {
        let onMain = Thread.isMainThread
        counters.record(source, onMainThread: onMain)
        if onMain {
            assertionFailure("Countdown lock acquired on the main thread")
        }
    }

    public static func snapshot() -> Snapshot {
        counters.snapshot()
    }

    public static func reset() {
        counters.reset()
    }
}
#endif

/// The journal, and the strictly monotonic `lc` counter of each account.
///
/// A `nil` `directory` always fails with `Failure.missingContainerURL`, and a damaged
/// `journal.json` with `Failure.corruptJournal`: never a silent fallback, nor `nextLc` back at 1.
public final class CountdownIntakeJournal: @unchecked Sendable {
    public enum Failure: Error, Equatable, Sendable {
        case missingContainerURL
        case invalidAccountTag
        case retiredOwnership
        case lockUnavailable
        case lockTimedOut
        case readFailed
        case corruptJournal
        case encodeFailed
        case writeFailed
        case deleteFailed
    }

    /// The account and session epoch a write was decided under, so a retired or superseded session
    /// is rejected inside `journal.lock`.
    public struct OwnershipFence: Hashable, Sendable {
        public var accountTag: String
        public var sessionEpoch: Int

        public init(accountTag: String, sessionEpoch: Int) {
            self.accountTag = accountTag
            self.sessionEpoch = sessionEpoch
        }
    }

    private struct AccountBucket: Codable, Equatable, Sendable {
        var nextLc: Int64
        var entries: [CountdownJournalEntry]
    }

    private struct JournalFile: Codable, Equatable, Sendable {
        var version: Int
        var accounts: [String: AccountBucket]
    }

    private static let ioQueue = DispatchQueue(
        label: "plain.countdown.intake-journal",
        qos: .utility,
        attributes: .concurrent
    )

    public let directory: URL?
    public var fileURL: URL? { directory?.appending(path: "journal.json") }
    public var lockURL: URL? { directory?.appending(path: "journal.lock") }

    /// `nil` when the App Group container is unavailable.
    public static func directoryURL(fromRecordsFileURL recordsFileURL: URL?) -> URL? {
        recordsFileURL?
            .deletingLastPathComponent()
            .appending(path: "countdowns", directoryHint: .isDirectory)
    }

    private final class GateWaiter: @unchecked Sendable {
        enum State {
            case pending
            case cancelledBeforeRegister
            case resolved
            case waiting(CheckedContinuation<Void, any Error>)
        }

        var state: State = .pending
        var timeoutTask: Task<Void, Never>?
    }

    private let gateLock = NSLock()
    /// The journal lock's hold while it is held.
    private let currentHold = SharedFileLock.CurrentHold()
    private var gateHeld = false
    private var gateWaiters: [GateWaiter] = []
    private let floorLock = NSLock()
    private var lcFloorByAccount: [String: Int64] = [:]
    /// Guards in-memory epoch tracking only; never held across disk I/O or waits.
    private let epochLock = NSLock()
    /// Under `epochLock`, so a session adoption never waits for a contended `journal.lock`.
    private var retiredMaxEpochByTag: [String: Int] = [:]
    private var retiredAllMaxEpochByKeepTag: [String: Int] = [:]
    private var retiredAllNoKeepMaxEpoch: Int? = nil
    private var highestActiveEpochByTag: [String: Int] = [:]
    private var highestObservedEpoch: Int? = nil
    #if DEBUG
    private let hookLock = NSLock()
    private var beforePublishHook: (@Sendable () -> Void)?
    private var insideLockHook: (@Sendable () -> Void)?
    private var failMarkAllTapsLostSyncFlag = false
    private var fileAccessCountValue = 0
    private var lockTimeoutMsValue: UInt64 = CountdownChoices.fileLockTimeoutMs
    #endif

    public init(directory: URL?) {
        self.directory = directory
    }

    #if DEBUG
    func setBeforePublishHook(_ hook: (@Sendable () -> Void)?) {
        hookLock.lock()
        defer { hookLock.unlock() }
        beforePublishHook = hook
    }

    func setInsideLockHook(_ hook: (@Sendable () -> Void)?) {
        hookLock.lock()
        defer { hookLock.unlock() }
        insideLockHook = hook
    }

    /// Test seam: `markAllTapsLostSync` fails to write.
    public func setFailMarkAllTapsLostSync(_ fail: Bool) {
        hookLock.lock()
        defer { hookLock.unlock() }
        failMarkAllTapsLostSyncFlag = fail
    }

    private func getBeforePublishHook() -> (@Sendable () -> Void)? {
        hookLock.lock()
        defer { hookLock.unlock() }
        return beforePublishHook
    }

    private func getInsideLockHook() -> (@Sendable () -> Void)? {
        hookLock.lock()
        defer { hookLock.unlock() }
        return insideLockHook
    }

    private func shouldFailMarkAllTapsLostSync() -> Bool {
        hookLock.lock()
        defer { hookLock.unlock() }
        return failMarkAllTapsLostSyncFlag
    }

    public var debugFileAccessCount: Int {
        hookLock.lock()
        defer { hookLock.unlock() }
        return fileAccessCountValue
    }

    public func resetDebugFileAccessCount() {
        hookLock.lock()
        defer { hookLock.unlock() }
        fileAccessCountValue = 0
    }

    private func recordDebugFileAccess() {
        hookLock.lock()
        fileAccessCountValue += 1
        hookLock.unlock()
    }

    public func setLockTimeoutMs(_ ms: UInt64) {
        hookLock.lock()
        lockTimeoutMsValue = ms
        hookLock.unlock()
    }
    #endif

    private func currentLockTimeoutMs() -> UInt64 {
        #if DEBUG
        hookLock.lock()
        defer { hookLock.unlock() }
        return lockTimeoutMsValue
        #else
        return CountdownChoices.fileLockTimeoutMs
        #endif
    }

    /// Opens neither the journal nor its lock file.
    public var hasJournalFileOnDisk: Bool {
        guard let dataURL = fileURL else { return false }
        return FileManager.default.fileExists(atPath: dataURL.path)
    }

    /// The highest `nextLc` this instance has seen (at least `CountdownChoices.initialLc`). Never
    /// decreases, even if the file is damaged.
    public func knownLcFloor(for accountTag: String) -> Int64 {
        floorLock.lock()
        defer { floorLock.unlock() }
        return max(lcFloorByAccount[accountTag] ?? CountdownChoices.initialLc, CountdownChoices.initialLc)
    }

    /// `nil` when no floor has been observed yet.
    public func knownHighestLc(for accountTag: String) -> Int64? {
        guard !accountTag.isEmpty else { return nil }
        floorLock.lock()
        defer { floorLock.unlock() }
        guard let floor = lcFloorByAccount[accountTag] else { return nil }
        return max(floor - 1, 0)
    }

    /// Highest `lc` per account, for a wildcard retirement that lands late.
    public func knownHighestLcByAccount() -> [String: Int64] {
        floorLock.lock()
        defer { floorLock.unlock() }
        var out: [String: Int64] = [:]
        out.reserveCapacity(lcFloorByAccount.count)
        for (tag, floor) in lcFloorByAccount {
            out[tag] = max(floor - 1, 0)
        }
        return out
    }

    /// Takes no `journal.lock`. A retirement of an earlier epoch that lands later never marks the
    /// newer session's taps lost.
    public func noteSessionAdopted(accountTag: String, sessionEpoch: Int) {
        guard !accountTag.isEmpty, !CountdownAccountEffectsStore.isWildcardSignOutTag(accountTag) else {
            return
        }
        epochLock.lock()
        highestActiveEpochByTag[accountTag] = max(highestActiveEpochByTag[accountTag] ?? Int.min, sessionEpoch)
        highestObservedEpoch = max(highestObservedEpoch ?? Int.min, sessionEpoch)
        epochLock.unlock()
    }

    // MARK: Atomic Allocation & Append

    /// Allocates the next `lc` (or uses `preallocatedLc`), appends the entry in ascending `lc`
    /// order, and publishes durably under `journal.lock`.
    public func appendTap(
        accountTag: String,
        key: String,
        answer: CountdownJournalAnswer,
        momentServerMs: UInt64?,
        fromRow: Bool = false,
        postEnd: Bool = false,
        unread: Bool = false,
        unreadTarget: CountdownUnreadTarget? = nil,
        tappedWallMs: UInt64,
        preallocatedLc: Int64? = nil,
        plainReaction: CountdownPlainReactionPayload? = nil,
        cantReminderRemoval: CountdownCantReminderRemoval? = nil,
        ownership: OwnershipFence? = nil
    ) async throws -> CountdownJournalEntry {
        try validateAccountTag(accountTag)
        return try await withJournalLockAsync { _, dataURL in
            try self.appendTapLocked(
                accountTag: accountTag,
                key: key,
                answer: answer,
                momentServerMs: momentServerMs,
                fromRow: fromRow,
                postEnd: postEnd,
                unread: unread,
                unreadTarget: unreadTarget,
                tappedWallMs: tappedWallMs,
                preallocatedLc: preallocatedLc,
                plainReaction: plainReaction,
                cantReminderRemoval: cantReminderRemoval,
                ownership: ownership,
                dataURL: dataURL
            )
        }
    }

    /// As `appendTap`, for a `.cut` entry.
    public func appendCut(
        accountTag: String,
        scope: CountdownCutScope,
        key: String? = nil,
        conversationServerID: String? = nil,
        senderAccountID: String? = nil,
        provisionalWallMs: UInt64,
        preallocatedLc: Int64? = nil,
        ownership: OwnershipFence? = nil
    ) async throws -> CountdownJournalEntry {
        try validateAccountTag(accountTag)
        return try await withJournalLockAsync { _, dataURL in
            try self.appendCutLocked(
                accountTag: accountTag,
                scope: scope,
                key: key,
                conversationServerID: conversationServerID,
                senderAccountID: senderAccountID,
                provisionalWallMs: provisionalWallMs,
                preallocatedLc: preallocatedLc,
                ownership: ownership,
                dataURL: dataURL
            )
        }
    }

    /// Allocates and persists the next `lc` without an entry.
    public func allocateReadLc(
        accountTag: String,
        ownership: OwnershipFence? = nil
    ) async throws -> Int64 {
        try validateAccountTag(accountTag)
        return try await withJournalLockAsync { _, dataURL in
            try self.allocateReadLcLocked(accountTag: accountTag, ownership: ownership, dataURL: dataURL)
        }
    }

    // MARK: Read Operations (Strict; Never Increment `nextLc`)

    /// The current `nextLc`, not incremented. Throws `.corruptJournal` if the file is damaged.
    public func peekNextLc(for accountTag: String) async throws -> Int64 {
        try await snapshot(for: accountTag).nextLc
    }

    /// In ascending `lc` order.
    public func entries(for accountTag: String) async throws -> [CountdownJournalEntry] {
        try await snapshot(for: accountTag).entries
    }

    /// The oldest pending entry.
    public func headEntry(for accountTag: String) async throws -> CountdownJournalEntry? {
        try await snapshot(for: accountTag).entries.first
    }

    /// `nextLc` and the pending entries in one atomic read.
    public func snapshot(for accountTag: String) async throws -> CountdownJournalAccountSnapshot {
        try validateAccountTag(accountTag)
        return try await withJournalLockAsync { _, dataURL in
            try self.snapshotLocked(for: accountTag, dataURL: dataURL)
        }
    }

    #if DEBUG
    /// Never call it on the main thread.
    public func snapshotSync(for accountTag: String) throws -> CountdownJournalAccountSnapshot {
        try validateAccountTag(accountTag)
        return try withJournalLock { _, dataURL in
            try self.snapshotLocked(for: accountTag, dataURL: dataURL)
        }
    }
    #endif

    public func hasAccountBucket(for accountTag: String) async throws -> Bool {
        try validateAccountTag(accountTag)
        return try await withJournalLockAsync { _, dataURL in
            let file = try self.loadStrict(from: dataURL)
            return file.accounts[accountTag] != nil
        }
    }

    public func accountTags() async throws -> [String] {
        try await withJournalLockAsync { _, dataURL in
            let file = try self.loadStrict(from: dataURL)
            return file.accounts.keys.sorted()
        }
    }

    // MARK: Trim / Move-Out (For Store Drain in Step 4)

    /// Removes one entry and keeps `nextLc`. Idempotent, for a crash between SQLite commit and
    /// journal trim; `true` if an entry was removed.
    @discardableResult
    public func removeEntry(accountTag: String, lc: Int64) async throws -> Bool {
        try validateAccountTag(accountTag)
        return try await withJournalLockAsync { _, dataURL in
            try self.removeEntryLocked(accountTag: accountTag, lc: lc, dataURL: dataURL)
        }
    }

    /// Removes and returns the entries with `lc <= maxLc`, keeping `nextLc` so no `lc` is ever
    /// reused.
    @discardableResult
    public func removeEntries(accountTag: String, throughLc maxLc: Int64) async throws -> [CountdownJournalEntry] {
        try validateAccountTag(accountTag)
        return try await withJournalLockAsync { _, dataURL in
            try self.removeEntriesLocked(accountTag: accountTag, throughLc: maxLc, dataURL: dataURL)
        }
    }

    // MARK: Sign-Out (Lead Ruling Q1 / Ruling A; Reducer.swift:697-710)

    /// Marks every pending `.tap` of `accountTag` (wildcard `*`: of every account but
    /// `keepingAccountTag`) as `lost` and publishes durably, before sign-out erases anything.
    /// `.cut` entries and other accounts' buckets stay. Never call it on the main thread.
    public func markAllTapsLostSync(
        for accountTag: String,
        keepingAccountTag: String? = nil,
        retiringEpoch: Int? = nil,
        throughLc: Int64? = nil,
        throughLcByAccount: [String: Int64]? = nil
    ) throws {
        #if DEBUG
        if shouldFailMarkAllTapsLostSync() {
            throw Failure.writeFailed
        }
        #endif
        guard !accountTag.isEmpty else { return }
        let isWildcard = CountdownAccountEffectsStore.isWildcardSignOutTag(accountTag)
        let keepTag = normalizedKeepingTag(keepingAccountTag)
        try withJournalLock { _, dataURL in
            try self.markAllTapsLostLocked(
                accountTag: accountTag,
                isWildcard: isWildcard,
                keepTag: keepTag,
                retiringEpoch: retiringEpoch,
                throughLc: throughLc,
                throughLcByAccount: throughLcByAccount,
                dataURL: dataURL
            )
        }
    }

    public func markAllTapsLost(
        for accountTag: String,
        keepingAccountTag: String? = nil,
        retiringEpoch: Int? = nil,
        throughLc: Int64? = nil,
        throughLcByAccount: [String: Int64]? = nil
    ) async throws {
        #if DEBUG
        if shouldFailMarkAllTapsLostSync() {
            throw Failure.writeFailed
        }
        #endif
        guard !accountTag.isEmpty else { return }
        let isWildcard = CountdownAccountEffectsStore.isWildcardSignOutTag(accountTag)
        let keepTag = normalizedKeepingTag(keepingAccountTag)
        try await withJournalLockAsync { _, dataURL in
            try self.markAllTapsLostLocked(
                accountTag: accountTag,
                isWildcard: isWildcard,
                keepTag: keepTag,
                retiringEpoch: retiringEpoch,
                throughLc: throughLc,
                throughLcByAccount: throughLcByAccount,
                dataURL: dataURL
            )
        }
    }

    /// Drops the account's whole bucket once Sign Out finishes (wildcard `*`: every bucket but
    /// `keepingAccountTag`'s), and `journal.json` once none remain.
    public func dropAccountBucket(
        for accountTag: String,
        keepingAccountTag: String? = nil,
        retiringEpoch: Int? = nil
    ) async throws {
        guard !accountTag.isEmpty else { return }
        let isWildcard = CountdownAccountEffectsStore.isWildcardSignOutTag(accountTag)
        let keepTag = normalizedKeepingTag(keepingAccountTag)
        try await withJournalLockAsync { dir, dataURL in
            try self.dropAccountBucketLocked(
                accountTag: accountTag,
                isWildcard: isWildcard,
                keepTag: keepTag,
                retiringEpoch: retiringEpoch,
                dir: dir,
                dataURL: dataURL
            )
        }
    }

    /// Drops every bucket not `keepingAccountTag`'s (all when `nil`), and `journal.json` once
    /// empty. With `expectedSessionEpoch`, refused inside `journal.lock` if that epoch was retired
    /// or superseded.
    @discardableResult
    public func dropOrphanBuckets(
        keepingAccountTag: String?,
        expectedSessionEpoch: Int? = nil
    ) async throws -> Bool {
        let keepTag = normalizedKeepingTag(keepingAccountTag)
        guard let dir = directory, let dataURL = fileURL, let lockFileURL = lockURL else {
            throw Failure.missingContainerURL
        }
        try Task.checkCancellation()
        let timeoutMs = currentLockTimeoutMs()
        let deadline = ContinuousClock.now + .milliseconds(Int64(clamping: timeoutMs))
        try await acquireInProcessAsync(deadline: deadline)
        defer { releaseInProcess() }
        let fastPathResult: Bool? = try await runOnIOQueue {
            self.dropOrphanBucketsFastPathHoldingGate(
                dataURL: dataURL,
                keepTag: keepTag,
                expectedSessionEpoch: expectedSessionEpoch
            )
        }
        if let fastPathResult {
            return fastPathResult
        }
        return try await acquireFlockAndRunAsync(
            dir: dir,
            dataURL: dataURL,
            lockFileURL: lockFileURL,
            deadline: deadline
        ) { dir, dataURL in
            try self.dropOrphanBucketsLocked(
                keepTag: keepTag,
                expectedSessionEpoch: expectedSessionEpoch,
                dir: dir,
                dataURL: dataURL
            )
        }
    }

    // MARK: Locked Core Implementations

    private func snapshotLocked(
        for accountTag: String,
        dataURL: URL
    ) throws -> CountdownJournalAccountSnapshot {
        let file = try loadStrict(from: dataURL)
        let floor = knownLcFloor(for: accountTag)
        guard let bucket = file.accounts[accountTag] else {
            return CountdownJournalAccountSnapshot(nextLc: floor, entries: [])
        }
        let effectiveNextLc = max(bucket.nextLc, floor)
        raiseLcFloor(to: effectiveNextLc, for: accountTag)
        return CountdownJournalAccountSnapshot(nextLc: effectiveNextLc, entries: bucket.entries)
    }

    private func markAllTapsLostLocked(
        accountTag: String,
        isWildcard: Bool,
        keepTag: String?,
        retiringEpoch: Int?,
        throughLc: Int64?,
        throughLcByAccount: [String: Int64]?,
        dataURL: URL
    ) throws {
        recordRetirementUnderLock(
            accountTag: accountTag,
            keepingAccountTag: keepTag,
            retiringEpoch: retiringEpoch
        )
        var file = try loadStrict(from: dataURL)
        guard !file.accounts.isEmpty else { return }
        var changed = false
        if isWildcard {
            for tag in file.accounts.keys.sorted() where tag != keepTag {
                guard var bucket = file.accounts[tag] else { continue }
                let superseded = retiringEpoch.map { isAccountSuperseded(accountTag: tag, retiringEpoch: $0) } ?? false
                let tagBoundary = throughLcByAccount?[tag] ?? throughLc
                if Self.markBucketTapsLost(
                    &bucket,
                    retiringEpoch: retiringEpoch,
                    throughLc: tagBoundary,
                    supersededByNewerEpoch: superseded
                ) {
                    file.accounts[tag] = bucket
                    changed = true
                }
            }
        } else if var bucket = file.accounts[accountTag] {
            let superseded = retiringEpoch.map { isAccountSuperseded(accountTag: accountTag, retiringEpoch: $0) } ?? false
            let tagBoundary = throughLc ?? throughLcByAccount?[accountTag]
            if Self.markBucketTapsLost(
                &bucket,
                retiringEpoch: retiringEpoch,
                throughLc: tagBoundary,
                supersededByNewerEpoch: superseded
            ) {
                file.accounts[accountTag] = bucket
                changed = true
            }
        }
        if changed {
            try publish(file, to: dataURL)
        }
    }

    private func dropAccountBucketLocked(
        accountTag: String,
        isWildcard: Bool,
        keepTag: String?,
        retiringEpoch: Int?,
        dir: URL,
        dataURL: URL
    ) throws {
        recordRetirementUnderLock(
            accountTag: accountTag,
            keepingAccountTag: keepTag,
            retiringEpoch: retiringEpoch
        )
        var file = try loadStrict(from: dataURL)
        guard !file.accounts.isEmpty else { return }
        var changed = false
        if isWildcard {
            for tag in Array(file.accounts.keys) where tag != keepTag {
                file.accounts.removeValue(forKey: tag)
                changed = true
            }
        } else if file.accounts.removeValue(forKey: accountTag) != nil {
            changed = true
        }
        guard changed else { return }
        if file.accounts.isEmpty {
            do {
                try FileManager.default.removeItem(at: dataURL)
                try DurableFile.sync(directory: dir)
            } catch {
                if !Self.isFileNotFoundError(error) {
                    throw Failure.deleteFailed
                }
            }
        } else {
            try publish(file, to: dataURL)
        }
    }

    /// Call only while the in-process gate is held.
    private func dropOrphanBucketsFastPathHoldingGate(
        dataURL: URL,
        keepTag: String?,
        expectedSessionEpoch: Int?
    ) -> Bool? {
        // No file, so no buckets: record the epoch in memory only, and an idle account never
        // creates the journal or its lock file.
        guard !FileManager.default.fileExists(atPath: dataURL.path) else { return nil }
        if let expectedSessionEpoch {
            guard !isSweepStaleOrRetiredUnderLock(
                keepingAccountTag: keepTag,
                sessionEpoch: expectedSessionEpoch
            ) else {
                return false
            }
            noteObservedEpochUnderLock(expectedSessionEpoch, activeAccountTag: keepTag)
        }
        return true
    }

    private func dropOrphanBucketsLocked(
        keepTag: String?,
        expectedSessionEpoch: Int?,
        dir: URL,
        dataURL: URL
    ) throws -> Bool {
        if let expectedSessionEpoch {
            guard !isSweepStaleOrRetiredUnderLock(
                keepingAccountTag: keepTag,
                sessionEpoch: expectedSessionEpoch
            ) else {
                return false
            }
            noteObservedEpochUnderLock(expectedSessionEpoch, activeAccountTag: keepTag)
        }
        var file = try loadStrict(from: dataURL)
        guard !file.accounts.isEmpty else { return true }
        var changed = false
        for tag in Array(file.accounts.keys) where tag != keepTag {
            file.accounts.removeValue(forKey: tag)
            changed = true
        }
        guard changed else { return true }
        if file.accounts.isEmpty {
            do {
                try FileManager.default.removeItem(at: dataURL)
                try DurableFile.sync(directory: dir)
            } catch {
                if !Self.isFileNotFoundError(error) {
                    throw Failure.deleteFailed
                }
            }
        } else {
            try publish(file, to: dataURL)
        }
        return true
    }

    private func appendTapLocked(
        accountTag: String,
        key: String,
        answer: CountdownJournalAnswer,
        momentServerMs: UInt64?,
        fromRow: Bool,
        postEnd: Bool,
        unread: Bool,
        unreadTarget: CountdownUnreadTarget?,
        tappedWallMs: UInt64,
        preallocatedLc: Int64?,
        plainReaction: CountdownPlainReactionPayload?,
        cantReminderRemoval: CountdownCantReminderRemoval?,
        ownership: OwnershipFence?,
        dataURL: URL
    ) throws -> CountdownJournalEntry {
        if let ownership {
            try verifyOwnershipUnderLock(ownership, expectedAccountTag: accountTag)
        }
        var file = try loadStrict(from: dataURL)
        var bucket = bucketWithFloor(for: accountTag, in: file)
        let lc: Int64
        if let preallocatedLc, preallocatedLc >= CountdownChoices.initialLc {
            lc = preallocatedLc
            if let existing = bucket.entries.first(where: { $0.lc == lc }) {
                return existing
            }
        } else {
            lc = bucket.nextLc
        }
        let nextLc = max(bucket.nextLc, lc + 1)
        let entry = CountdownJournalEntry(
            lc: lc,
            kind: .tap(CountdownJournalTap(
                key: key,
                answer: answer,
                momentServerMs: momentServerMs,
                fromRow: fromRow,
                postEnd: postEnd,
                unread: unread,
                unreadTarget: unreadTarget,
                tappedWallMs: tappedWallMs,
                plainReaction: plainReaction,
                cantReminderRemoval: cantReminderRemoval
            )),
            lost: false,
            sessionEpoch: ownership?.sessionEpoch
        )
        bucket.nextLc = nextLc
        bucket.entries.append(entry)
        bucket.entries.sort { $0.lc < $1.lc }
        file.accounts[accountTag] = bucket
        try publish(file, to: dataURL)
        raiseLcFloor(to: nextLc, for: accountTag)
        return entry
    }

    private func appendCutLocked(
        accountTag: String,
        scope: CountdownCutScope,
        key: String?,
        conversationServerID: String?,
        senderAccountID: String?,
        provisionalWallMs: UInt64,
        preallocatedLc: Int64?,
        ownership: OwnershipFence?,
        dataURL: URL
    ) throws -> CountdownJournalEntry {
        if let ownership {
            try verifyOwnershipUnderLock(ownership, expectedAccountTag: accountTag)
        }
        var file = try loadStrict(from: dataURL)
        var bucket = bucketWithFloor(for: accountTag, in: file)
        let lc: Int64
        if let preallocatedLc, preallocatedLc >= CountdownChoices.initialLc {
            lc = preallocatedLc
            if let existing = bucket.entries.first(where: { $0.lc == lc }) {
                return existing
            }
        } else {
            lc = bucket.nextLc
        }
        let nextLc = max(bucket.nextLc, lc + 1)
        let entry = CountdownJournalEntry(
            lc: lc,
            kind: .cut(CountdownJournalCut(
                scope: scope,
                key: key,
                conversationServerID: conversationServerID,
                senderAccountID: senderAccountID,
                provisionalWallMs: provisionalWallMs
            )),
            lost: false,
            sessionEpoch: ownership?.sessionEpoch
        )
        bucket.nextLc = nextLc
        bucket.entries.append(entry)
        bucket.entries.sort { $0.lc < $1.lc }
        file.accounts[accountTag] = bucket
        try publish(file, to: dataURL)
        raiseLcFloor(to: nextLc, for: accountTag)
        return entry
    }

    private func allocateReadLcLocked(
        accountTag: String,
        ownership: OwnershipFence?,
        dataURL: URL
    ) throws -> Int64 {
        if let ownership {
            try verifyOwnershipUnderLock(ownership, expectedAccountTag: accountTag)
        }
        var file = try loadStrict(from: dataURL)
        var bucket = bucketWithFloor(for: accountTag, in: file)
        let lc = bucket.nextLc
        let nextLc = lc + 1
        bucket.nextLc = nextLc
        file.accounts[accountTag] = bucket
        try publish(file, to: dataURL)
        raiseLcFloor(to: nextLc, for: accountTag)
        return lc
    }

    private func removeEntryLocked(accountTag: String, lc: Int64, dataURL: URL) throws -> Bool {
        var file = try loadStrict(from: dataURL)
        guard var bucket = file.accounts[accountTag] else { return false }
        let beforeCount = bucket.entries.count
        bucket.entries.removeAll { $0.lc == lc }
        guard bucket.entries.count != beforeCount else { return false }
        let floor = knownLcFloor(for: accountTag)
        if bucket.nextLc < floor { bucket.nextLc = floor }
        file.accounts[accountTag] = bucket
        try publish(file, to: dataURL)
        raiseLcFloor(to: bucket.nextLc, for: accountTag)
        return true
    }

    private func removeEntriesLocked(
        accountTag: String,
        throughLc maxLc: Int64,
        dataURL: URL
    ) throws -> [CountdownJournalEntry] {
        var file = try loadStrict(from: dataURL)
        guard var bucket = file.accounts[accountTag] else { return [] }
        let movedOut = bucket.entries.filter { $0.lc <= maxLc }
        guard !movedOut.isEmpty else { return [] }
        bucket.entries.removeAll { $0.lc <= maxLc }
        let floor = knownLcFloor(for: accountTag)
        if bucket.nextLc < floor { bucket.nextLc = floor }
        file.accounts[accountTag] = bucket
        try publish(file, to: dataURL)
        raiseLcFloor(to: bucket.nextLc, for: accountTag)
        return movedOut
    }

    // MARK: Lock, Ownership Fence, Strict I/O, and Floor Helpers

    /// Call only while `epochLock` is held.
    private func isTagRetiredLocked(accountTag: String, sessionEpoch: Int) -> Bool {
        if let maxRetired = retiredMaxEpochByTag[accountTag], sessionEpoch <= maxRetired {
            return true
        }
        if let maxAll = retiredAllNoKeepMaxEpoch, sessionEpoch <= maxAll {
            return true
        }
        for (kept, maxEpoch) in retiredAllMaxEpochByKeepTag where kept != accountTag {
            if sessionEpoch <= maxEpoch {
                return true
            }
        }
        return false
    }

    private func recordRetirementUnderLock(
        accountTag: String,
        keepingAccountTag keepTag: String?,
        retiringEpoch: Int?
    ) {
        guard let retiringEpoch else { return }
        epochLock.lock()
        defer { epochLock.unlock() }
        if CountdownAccountEffectsStore.isWildcardSignOutTag(accountTag) {
            if let keepTag {
                retiredAllMaxEpochByKeepTag[keepTag] = max(retiredAllMaxEpochByKeepTag[keepTag] ?? Int.min, retiringEpoch)
            } else {
                retiredAllNoKeepMaxEpoch = max(retiredAllNoKeepMaxEpoch ?? Int.min, retiringEpoch)
            }
        } else if !accountTag.isEmpty {
            retiredMaxEpochByTag[accountTag] = max(retiredMaxEpochByTag[accountTag] ?? Int.min, retiringEpoch)
        }
        highestObservedEpoch = max(highestObservedEpoch ?? Int.min, retiringEpoch)
    }

    private func noteObservedEpochUnderLock(_ epoch: Int, activeAccountTag: String? = nil) {
        epochLock.lock()
        defer { epochLock.unlock() }
        if let activeAccountTag,
           !activeAccountTag.isEmpty,
           !CountdownAccountEffectsStore.isWildcardSignOutTag(activeAccountTag)
        {
            highestActiveEpochByTag[activeAccountTag] = max(highestActiveEpochByTag[activeAccountTag] ?? Int.min, epoch)
        }
        highestObservedEpoch = max(highestObservedEpoch ?? Int.min, epoch)
    }

    private func isAccountSuperseded(accountTag: String, retiringEpoch: Int) -> Bool {
        epochLock.lock()
        defer { epochLock.unlock() }
        if let active = highestActiveEpochByTag[accountTag], active > retiringEpoch {
            return true
        }
        return false
    }

    private func verifyOwnershipUnderLock(_ fence: OwnershipFence, expectedAccountTag: String) throws {
        guard fence.accountTag == expectedAccountTag,
              !fence.accountTag.isEmpty,
              !CountdownAccountEffectsStore.isWildcardSignOutTag(fence.accountTag)
        else {
            throw Failure.retiredOwnership
        }
        epochLock.lock()
        defer { epochLock.unlock() }
        if isTagRetiredLocked(accountTag: fence.accountTag, sessionEpoch: fence.sessionEpoch) {
            throw Failure.retiredOwnership
        }
        if let highest = highestObservedEpoch, fence.sessionEpoch < highest {
            throw Failure.retiredOwnership
        }
        highestActiveEpochByTag[fence.accountTag] = max(highestActiveEpochByTag[fence.accountTag] ?? Int.min, fence.sessionEpoch)
        highestObservedEpoch = max(highestObservedEpoch ?? Int.min, fence.sessionEpoch)
    }

    private func isSweepStaleOrRetiredUnderLock(keepingAccountTag keepTag: String?, sessionEpoch: Int) -> Bool {
        epochLock.lock()
        defer { epochLock.unlock() }
        if let keepTag {
            if isTagRetiredLocked(accountTag: keepTag, sessionEpoch: sessionEpoch) {
                return true
            }
        } else if let maxAll = retiredAllNoKeepMaxEpoch, sessionEpoch <= maxAll {
            return true
        }
        if let highest = highestObservedEpoch, sessionEpoch < highest {
            return true
        }
        return false
    }

    private func validateAccountTag(_ accountTag: String) throws {
        guard !accountTag.isEmpty, !CountdownAccountEffectsStore.isWildcardSignOutTag(accountTag) else {
            throw Failure.invalidAccountTag
        }
    }

    private func normalizedKeepingTag(_ keepingAccountTag: String?) -> String? {
        guard let keepingAccountTag,
              !keepingAccountTag.isEmpty,
              !CountdownAccountEffectsStore.isWildcardSignOutTag(keepingAccountTag)
        else { return nil }
        return keepingAccountTag
    }

    private static func tapBelongsToRetiringEpoch(
        _ entry: CountdownJournalEntry,
        retiringEpoch: Int?,
        throughLc: Int64?,
        supersededByNewerEpoch: Bool
    ) -> Bool {
        guard let retiringEpoch else {
            if let throughLc {
                return entry.lc <= throughLc
            }
            return true
        }
        if let entryEpoch = entry.sessionEpoch {
            return entryEpoch <= retiringEpoch
        }
        if supersededByNewerEpoch {
            guard let throughLc else { return false }
            return entry.lc <= throughLc
        }
        return true
    }

    private static func markBucketTapsLost(
        _ bucket: inout AccountBucket,
        retiringEpoch: Int? = nil,
        throughLc: Int64? = nil,
        supersededByNewerEpoch: Bool = false
    ) -> Bool {
        var changed = false
        for idx in bucket.entries.indices where !bucket.entries[idx].lost {
            guard case .tap = bucket.entries[idx].kind else { continue }
            if !Self.tapBelongsToRetiringEpoch(
                bucket.entries[idx],
                retiringEpoch: retiringEpoch,
                throughLc: throughLc,
                supersededByNewerEpoch: supersededByNewerEpoch
            ) { continue }
            bucket.entries[idx].lost = true
            changed = true
        }
        return changed
    }

    private func bucketWithFloor(for accountTag: String, in file: JournalFile) -> AccountBucket {
        let floor = knownLcFloor(for: accountTag)
        var bucket = file.accounts[accountTag] ?? AccountBucket(nextLc: floor, entries: [])
        if bucket.nextLc < floor {
            bucket.nextLc = floor
        }
        return bucket
    }

    /// Never decreases. For attaching a journal to a store that already allocated higher `lc`
    /// values.
    public func raiseLcFloor(to value: Int64, for accountTag: String) {
        guard !accountTag.isEmpty else { return }
        floorLock.lock()
        defer { floorLock.unlock() }
        let current = lcFloorByAccount[accountTag] ?? CountdownChoices.initialLc
        if value > current {
            lcFloorByAccount[accountTag] = value
        }
    }

    private func recordFloors(from file: JournalFile) {
        floorLock.lock()
        defer { floorLock.unlock() }
        for (tag, bucket) in file.accounts {
            let current = lcFloorByAccount[tag] ?? CountdownChoices.initialLc
            if bucket.nextLc > current {
                lcFloorByAccount[tag] = bucket.nextLc
            }
        }
    }

    private func runOnIOQueue<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
        #if DEBUG
        let inheritedLevels = CountdownLockOrder.heldLevels
        let inheritedRecorder = CountdownLockOrder.recorder
        #endif
        return try await withCheckedThrowingContinuation { continuation in
            Self.ioQueue.async {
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

    private func openLockDescriptor(at dir: URL, lockFileURL: URL) throws -> Int32 {
        #if DEBUG
        recordDebugFileAccess()
        #endif
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        } catch {
            throw Failure.lockUnavailable
        }
        let fd = open(lockFileURL.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            throw Failure.lockUnavailable
        }
        #if os(iOS)
        try? FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: lockFileURL.path
        )
        #endif
        return fd
    }

    private func executeInsideJournalLock<T>(
        dir: URL,
        dataURL: URL,
        _ body: (_ dir: URL, _ dataURL: URL) throws -> T
    ) throws -> T {
        #if DEBUG
        let nextLevels = CountdownLockOrder.recordAcquire(.journal)
        defer { CountdownLockOrder.recordRelease(.journal) }
        return try CountdownLockOrder.$heldLevels.withValue(nextLevels) {
            if let hook = getInsideLockHook() {
                hook()
            }
            return try body(dir, dataURL)
        }
        #else
        return try body(dir, dataURL)
        #endif
    }

    private func tryAcquireInProcessImmediate() -> Bool {
        gateLock.lock()
        defer { gateLock.unlock() }
        if !gateHeld {
            gateHeld = true
            return true
        }
        return false
    }

    private func acquireInProcessAsync(deadline: ContinuousClock.Instant) async throws {
        #if DEBUG
        CountdownLockMainThreadCheck.assertOffMainAndRecord(.intakeJournal)
        #endif
        try Task.checkCancellation()
        if tryAcquireInProcessImmediate() { return }
        if ContinuousClock.now >= deadline { throw Failure.lockTimedOut }

        let slot = GateWaiter()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let immediate: Result<Void, any Error>? = {
                    gateLock.lock()
                    defer { gateLock.unlock() }
                    if case .cancelledBeforeRegister = slot.state {
                        slot.state = .resolved
                        return .failure(CancellationError())
                    }
                    if !gateHeld {
                        gateHeld = true
                        slot.state = .resolved
                        return .success(())
                    }
                    let remaining = ContinuousClock.now.duration(to: deadline)
                    if remaining <= .zero {
                        slot.state = .resolved
                        return .failure(Failure.lockTimedOut)
                    }
                    slot.state = .waiting(continuation)
                    gateWaiters.append(slot)
                    slot.timeoutTask = Task { [weak self] in
                        try? await Task.sleep(for: remaining)
                        guard !Task.isCancelled else { return }
                        self?.failInProcessWaiter(slot, error: Failure.lockTimedOut)
                    }
                    return nil
                }()
                if let immediate {
                    continuation.resume(with: immediate)
                }
            }
        } onCancel: {
            self.failInProcessWaiter(slot, error: CancellationError(), beforeRegister: true)
        }
    }

    private func failInProcessWaiter(
        _ slot: GateWaiter,
        error: any Error,
        beforeRegister: Bool = false
    ) {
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
                gateWaiters.removeAll { $0 === slot }
                return cont
            default:
                return nil
            }
        }()
        continuation?.resume(throwing: error)
    }

    private func releaseInProcess() {
        let next: CheckedContinuation<Void, any Error>? = {
            gateLock.lock()
            defer { gateLock.unlock() }
            while !gateWaiters.isEmpty {
                let slot = gateWaiters.removeFirst()
                slot.timeoutTask?.cancel()
                slot.timeoutTask = nil
                if case .waiting(let cont) = slot.state {
                    slot.state = .resolved
                    return cont
                }
            }
            gateHeld = false
            return nil
        }()
        next?.resume()
    }

    private enum AsyncLockAttempt<T: Sendable>: Sendable {
        case completed(T)
        case contended(SharedFileLock.Hold)
    }

    private func runLockedBodyHoldingFlock<T: Sendable>(
        hold: SharedFileLock.Hold,
        dir: URL,
        dataURL: URL,
        _ body: (_ dir: URL, _ dataURL: URL) throws -> T
    ) throws -> T {
        currentHold.set(hold)
        defer {
            currentHold.set(nil)
            hold.release()
            _ = close(hold.fd)
        }
        return try executeInsideJournalLock(dir: dir, dataURL: dataURL, body)
    }

    /// One try, under the wait's one background assertion. An assertion that ran out counts as a
    /// lock timeout: the work stays owed.
    private func tryJournalFlockAndRun<T: Sendable>(
        hold: SharedFileLock.Hold,
        dir: URL,
        dataURL: URL,
        _ body: (_ dir: URL, _ dataURL: URL) throws -> T
    ) throws -> AsyncLockAttempt<T> {
        switch hold.tryLock() {
        case .locked:
            return .completed(try runLockedBodyHoldingFlock(hold: hold, dir: dir, dataURL: dataURL, body))
        case .busy:
            return .contended(hold)
        case .expired:
            hold.release()
            _ = close(hold.fd)
            throw Failure.lockTimedOut
        case .failed:
            hold.release()
            _ = close(hold.fd)
            throw Failure.lockUnavailable
        }
    }

    /// Ends a wait that never got the lock: the assertion, then the descriptor.
    private func giveUpAsync(_ hold: SharedFileLock.Hold) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            Self.ioQueue.async {
                hold.release()
                _ = close(hold.fd)
                continuation.resume()
            }
        }
    }

    /// Polls a nonblocking `flock` until `deadline`, then runs `body` on `Self.ioQueue`. Callers
    /// must already hold the in-process gate.
    private func acquireFlockAndRunAsync<T: Sendable>(
        dir: URL,
        dataURL: URL,
        lockFileURL: URL,
        deadline lockDeadline: ContinuousClock.Instant,
        _ body: @escaping @Sendable (_ dir: URL, _ dataURL: URL) throws -> T
    ) async throws -> T {
        var deadline = lockDeadline
        let initial: AsyncLockAttempt<T> = try await runOnIOQueue {
            let fd = try self.openLockDescriptor(at: dir, lockFileURL: lockFileURL)
            let hold = SharedFileLock.begin(fd: fd, reason: "Plain countdown journal")
            return try self.tryJournalFlockAndRun(hold: hold, dir: dir, dataURL: dataURL, body)
        }
        let hold: SharedFileLock.Hold
        switch initial {
        case .completed(let value):
            return value
        case .contended(let waiting):
            hold = waiting
        }
        let pollInterval = Duration.milliseconds(Int64(clamping: CountdownChoices.fileLockPollIntervalMs))
        while true {
            if Task.isCancelled {
                await giveUpAsync(hold)
                throw CancellationError()
            }
            if hold.isStarting {
                // The assertion's start has its own bound and does not use up this lock's deadline.
                guard await hold.awaitStart(extending: &deadline) else {
                    await giveUpAsync(hold)
                    throw Failure.lockTimedOut
                }
            } else {
                let remaining = ContinuousClock.now.duration(to: deadline)
                if remaining <= .zero {
                    await giveUpAsync(hold)
                    throw Failure.lockTimedOut
                }
                do {
                    try await Task.sleep(for: min(remaining, pollInterval))
                } catch {
                    await giveUpAsync(hold)
                    throw error
                }
            }
            if Task.isCancelled {
                await giveUpAsync(hold)
                throw CancellationError()
            }
            let retry: AsyncLockAttempt<T> = try await runOnIOQueue {
                try self.tryJournalFlockAndRun(hold: hold, dir: dir, dataURL: dataURL, body)
            }
            if case .completed(let value) = retry {
                return value
            }
        }
    }

    private func withJournalLockAsync<T: Sendable>(
        _ body: @escaping @Sendable (_ dir: URL, _ dataURL: URL) throws -> T
    ) async throws -> T {
        guard let dir = directory, let dataURL = fileURL, let lockFileURL = lockURL else {
            throw Failure.missingContainerURL
        }
        try Task.checkCancellation()
        let timeoutMs = currentLockTimeoutMs()
        let deadline = ContinuousClock.now + .milliseconds(Int64(clamping: timeoutMs))
        try await acquireInProcessAsync(deadline: deadline)
        defer { releaseInProcess() }
        return try await acquireFlockAndRunAsync(
            dir: dir,
            dataURL: dataURL,
            lockFileURL: lockFileURL,
            deadline: deadline,
            body
        )
    }

    /// One nonblocking try: `.lockTimedOut` at once if contended, so a cooperative thread never
    /// stalls.
    private func withJournalLock<T>(_ body: (_ dir: URL, _ dataURL: URL) throws -> T) throws -> T {
        #if DEBUG
        CountdownLockMainThreadCheck.assertOffMainAndRecord(.intakeJournal)
        #endif
        guard let dir = directory, let dataURL = fileURL, let lockFileURL = lockURL else {
            throw Failure.missingContainerURL
        }
        guard tryAcquireInProcessImmediate() else {
            throw Failure.lockTimedOut
        }
        defer { releaseInProcess() }
        let fd = try openLockDescriptor(at: dir, lockFileURL: lockFileURL)
        let hold: SharedFileLock.Hold
        switch SharedFileLock.tryLock(fd: fd, reason: "Plain countdown journal") {
        case .locked(let held):
            hold = held
        case .busy, .refused:
            _ = close(fd)
            throw Failure.lockTimedOut
        case .failed:
            _ = close(fd)
            throw Failure.lockUnavailable
        }
        currentHold.set(hold)
        defer {
            currentHold.set(nil)
            hold.release()
            _ = close(fd)
        }
        return try executeInsideJournalLock(dir: dir, dataURL: dataURL, body)
    }

    /// A missing file is an empty journal; an unreadable or invalid one throws, never resetting
    /// `nextLc` to 1.
    private func loadStrict(from dataURL: URL) throws -> JournalFile {
        let data: Data
        do {
            data = try Data(contentsOf: dataURL)
        } catch {
            if Self.isFileNotFoundError(error) {
                return JournalFile(version: CountdownChoices.intakeJournalSchemaVersion, accounts: [:])
            }
            throw Failure.readFailed
        }
        let decoded: JournalFile
        do {
            decoded = try JSONDecoder().decode(JournalFile.self, from: data)
        } catch {
            throw Failure.corruptJournal
        }
        guard decoded.version == CountdownChoices.intakeJournalSchemaVersion else {
            throw Failure.corruptJournal
        }
        for (tag, bucket) in decoded.accounts {
            guard !tag.isEmpty, bucket.nextLc >= CountdownChoices.initialLc else {
                throw Failure.corruptJournal
            }
            var previousLc: Int64 = 0
            for entry in bucket.entries {
                guard entry.lc >= CountdownChoices.initialLc,
                      entry.lc > previousLc,
                      entry.lc < bucket.nextLc
                else {
                    throw Failure.corruptJournal
                }
                previousLc = entry.lc
            }
        }
        recordFloors(from: decoded)
        return decoded
    }

    private func publish(_ file: JournalFile, to dataURL: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data: Data
        do {
            data = try encoder.encode(file)
        } catch {
            throw Failure.encodeFailed
        }
        #if DEBUG
        if let hook = getBeforePublishHook() {
            hook()
        }
        #endif
        // The lock was dropped when the background assertion expired: another process may own the
        // journal now, so write nothing.
        guard currentHold.intact else { throw Failure.lockTimedOut }
        do {
            try DurableFile.publish(data, at: dataURL)
        } catch {
            throw Failure.writeFailed
        }
    }

    private static func isFileNotFoundError(_ error: any Error) -> Bool {
        var current: NSError? = error as NSError
        var depth = 0
        while let nsError = current, depth < 8 {
            if nsError.domain == NSCocoaErrorDomain && (nsError.code == NSFileReadNoSuchFileError || nsError.code == NSFileNoSuchFileError) {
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
