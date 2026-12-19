import Darwin
import Foundation
import MessagesCore

// Durable App Group intake journal and per-account local order counter (`lc`) for countdowns
// (build/l3b-design-plan.md §2.1–§2.7; model World.swift / Reducer.swift; §13.2, §13.3, §13.7).
//
// Stores `<appGroup>/countdowns/journal.json` published atomically via `DurableFile.publish`
// under POSIX `flock` on `<appGroup>/countdowns/journal.lock`. Strictly a leaf lock in the
// global hierarchy `effect (1) -> record (2) -> journal (3)`: never acquires `record.lock` or
// `CountdownEffectLock`, awaits no actor, and performs no SQLite or OS framework call while held.
// All disk and lock work runs off the main thread. Zero output calls (V5).

/// Answer value carried by a countdown journal tap entry (model `Ans`, `World.swift`; §13.2).
/// `.none` represents a take-back or plain emoji reaction clearing the countdown answer.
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

/// Target metadata captured on a notification tap for a countdown not yet held locally (§13.2).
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

/// Scope of a suppression cut entry recorded in the intake journal (G11, §13.2).
public enum CountdownCutScope: String, Codable, Hashable, Sendable {
    case chat
    case sender
    case key
}

/// Carries the emoji or removal intent of a plain reaction on a countdown message through the
/// intake journal and post-tap read gate until SQLite drain builds the outbox envelope (F11).
public struct CountdownPlainReactionPayload: Codable, Hashable, Sendable {
    /// The single-grapheme emoji to add, or `nil` when removing the current reaction.
    public var emoji: String?
    /// True when removing the current reaction (`emoji == nil`).
    public var remove: Bool

    public init(emoji: String? = nil, remove: Bool = false) {
        self.emoji = emoji
        self.remove = remove
    }
}

/// Carries the reminder-removal evidence captured during Can't intake inside the `.tap(.out)`
/// journal entry so a crash between journal append and local-state persistence replays the exact
/// removal outcome before ordinary missing-request reconciliation (`Reducer.swift:1196-1200`, F14).
public struct CountdownCantReminderRemoval: Codable, Hashable, Sendable {
    public var fired: Bool
    public var rang: Bool

    public init(fired: Bool = false, rang: Bool = false) {
        self.fired = fired
        self.rang = rang
    }
}

/// Payload of a `.tap` intake journal entry (model `Entry.Kind.tap`, `World.swift`; §2.1).
public struct CountdownJournalTap: Codable, Hashable, Sendable {
    public var key: String
    public var answer: CountdownJournalAnswer
    /// Sampled server clock in ms at tap time, or `nil` when unsampled (G2).
    public var momentServerMs: UInt64?
    /// True when made from a delivered reminder row's notification action (§13.7).
    public var fromRow: Bool
    /// True when a plain reaction was tapped while the countdown appeared ended (model `postEnd`).
    public var postEnd: Bool
    /// True when the countdown was not held locally at tap intake (model `unread`).
    public var unread: Bool
    /// Target envelope identifiers for an unread notification tap (`nil` when held).
    public var unreadTarget: CountdownUnreadTarget?
    /// Wall clock ms at tap intake (used only for G12 retention, never as `momentServerMs`).
    public var tappedWallMs: UInt64
    /// Optional plain-reaction wire payload when this `.none` tap originated from `react(emoji:...)`
    /// rather than a countdown answer button (F11). `nil` for countdown answers and take-backs.
    public var plainReaction: CountdownPlainReactionPayload?
    /// Optional reminder-removal evidence persisted atomically with Can't's `.tap(.out)` entry
    /// so relaunch replays the reminder result idempotently before `reconciled` runs (F14).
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

/// Payload of a `.cut` intake journal entry (model `Entry.Kind.cut`, `World.swift`; G11, §2.1).
public struct CountdownJournalCut: Codable, Hashable, Sendable {
    public var scope: CountdownCutScope
    public var key: String?
    public var conversationServerID: String?
    public var senderAccountID: String?
    /// Wall clock ms when the cut was recorded (used for provisional retention floor, G11/G12).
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

/// One entry of the durable App Group intake journal (model `Entry`, `World.swift`; §2.1).
/// Carries no message text, handles, or names (V5).
public struct CountdownJournalEntry: Codable, Hashable, Sendable {
    public enum Kind: Hashable, Sendable {
        case tap(CountdownJournalTap)
        case cut(CountdownJournalCut)
    }

    public var lc: Int64
    public var kind: Kind
    /// Set to `true` synchronously on every pending `.tap` for an account when Sign Out opens
    /// (`Reducer.swift:703-710`, lead ruling Q1). A lost tap can never be sent.
    public var lost: Bool
    /// Session epoch of the ownership fence that appended this entry, when known (`nil` for
    /// cross-process extension writes or legacy entries without an ownership fence).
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

/// Read-only snapshot of one account's bucket in `CountdownIntakeJournal`.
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
/// Debug-only lock-hierarchy observer pinning the §13.2 / §13.3 global lock order:
/// `effect (1) -> record (2) -> journal (3)`.
/// Acquiring a lower-numbered lock while already holding a higher-numbered lock records a
/// `.violation(held:)` event. Compiles out completely in Release builds.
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

    /// Task-isolated event collector installed via `CountdownLockOrder.$recorder.withValue(...)`
    /// so parallel tests never observe each other's lock events.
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

    /// Records acquisition of `level` on top of `inherited` (or the current task-local stack)
    /// and returns the updated stack to bind for the critical section.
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

/// Debug-only main-thread guard and acquire counter for every countdown lock acquire (async and
/// sync) across `CountdownIntakeJournal`, `CountdownAccountEffectsStore`, `CountdownEffectLock`,
/// and `SystemCountdownRecordStore`. Compiles out completely in Release builds.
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

/// Durable App Group intake journal (`<appGroup>/countdowns/journal.json`) and per-account
/// strictly monotonic `lc` counter, serialized across processes via POSIX `flock` on
/// `<appGroup>/countdowns/journal.lock` and published atomically with `DurableFile.publish`.
///
/// A `nil` `directory` always fails with `Failure.missingContainerURL` (never falling back
/// silently to memory or another folder). A damaged `journal.json` fails strictly with
/// `Failure.corruptJournal` rather than silently resetting `nextLc` to 1.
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

    /// Ownership generation (account tag + session epoch) passed into journal publication and
    /// orphan sweeps so retired or superseded sessions are rejected inside `journal.lock` (F6, F7).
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

    /// Derives `<appGroup>/countdowns/` from the App Group `countdowns.json` URL (or `nil` when
    /// the App Group container is unavailable).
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
    /// The journal lock's hold while it is held (one holder at a time: the in-process gate).
    private let currentHold = SharedFileLock.CurrentHold()
    private var gateHeld = false
    private var gateWaiters: [GateWaiter] = []
    private let floorLock = NSLock()
    private var lcFloorByAccount: [String: Int64] = [:]
    /// Guards O(1) in-memory ownership/retirement epoch tracking; never held across disk I/O or waits.
    private let epochLock = NSLock()
    /// Retired ownership epochs, highest active epoch per account tag, and highest observed session
    /// epoch (F6, F7). Disk operations still serialize under `journal.lock`, while `epochLock`
    /// allows non-blocking session-adoption notifications while `journal.lock` is contended.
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

    /// Test seam injecting a write failure inside `markAllTapsLostSync` (for example on the
    /// account-ban path) so orphan-bucket sweep recovery at next launch can be pinned.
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

    /// Number of times this journal opened or accessed its lock/data files on disk.
    public var debugFileAccessCount: Int {
        hookLock.lock()
        defer { hookLock.unlock() }
        return fileAccessCountValue
    }

    /// Resets the debug file-access counter to zero.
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

    /// Test-only override for `journal.lock` acquisition deadline in milliseconds (F9).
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

    /// Cheap `stat(2)` check for whether `journal.json` exists on disk without opening the
    /// journal or lock file.
    public var hasJournalFileOnDisk: Bool {
        guard let dataURL = fileURL else { return false }
        return FileManager.default.fileExists(atPath: dataURL.path)
    }

    /// Highest monotonic `nextLc` floor observed by this instance for `accountTag` (at least
    /// `CountdownChoices.initialLc`). Never decreases, even if the file on disk is damaged.
    public func knownLcFloor(for accountTag: String) -> Int64 {
        floorLock.lock()
        defer { floorLock.unlock() }
        return max(lcFloorByAccount[accountTag] ?? CountdownChoices.initialLc, CountdownChoices.initialLc)
    }

    /// Highest `lc` observed by this instance for `accountTag` (`floor - 1`), or `nil` when no
    /// floor has been observed for `accountTag` yet.
    public func knownHighestLc(for accountTag: String) -> Int64? {
        guard !accountTag.isEmpty else { return nil }
        floorLock.lock()
        defer { floorLock.unlock() }
        guard let floor = lcFloorByAccount[accountTag] else { return nil }
        return max(floor - 1, 0)
    }

    /// Snapshot of highest observed `lc` per account tag (`floor - 1`) for delayed wildcard retirements.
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

    /// Records that `accountTag` was adopted under `sessionEpoch` without acquiring `journal.lock`,
    /// so delayed retirements for earlier epochs never mark taps of the newer session lost.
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

    /// Atomically allocates the next `lc` for `accountTag` (or uses `preallocatedLc` when the
    /// caller already reserved an `lc` from this journal), appends a `.tap` entry in ascending
    /// `lc` order, and publishes `journal.json` durably under `journal.lock`.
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

    /// Atomically allocates the next `lc` for `accountTag` (or uses `preallocatedLc`), appends a
    /// `.cut` entry in ascending `lc` order, and publishes `journal.json` durably under `journal.lock`.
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

    /// Atomically allocates and persists the next `lc` for `accountTag` without appending an entry
    /// (matches `.readStart` in `Reducer.swift:485-495`).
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

    /// Returns the current `nextLc` for `accountTag` without incrementing it (used to stamp
    /// `Card.seenLc`, `Reducer.swift:130`). Throws `.corruptJournal` if the file on disk is damaged.
    public func peekNextLc(for accountTag: String) async throws -> Int64 {
        try await snapshot(for: accountTag).nextLc
    }

    /// Returns all pending journal entries for `accountTag` in ascending `lc` order.
    public func entries(for accountTag: String) async throws -> [CountdownJournalEntry] {
        try await snapshot(for: accountTag).entries
    }

    /// Returns the oldest pending entry for `accountTag`, or `nil` when empty.
    public func headEntry(for accountTag: String) async throws -> CountdownJournalEntry? {
        try await snapshot(for: accountTag).entries.first
    }

    /// Returns both `nextLc` and pending entries for `accountTag` in one atomic read.
    public func snapshot(for accountTag: String) async throws -> CountdownJournalAccountSnapshot {
        try validateAccountTag(accountTag)
        return try await withJournalLockAsync { _, dataURL in
            try self.snapshotLocked(for: accountTag, dataURL: dataURL)
        }
    }

    #if DEBUG
    /// Synchronous off-main-thread snapshot read for synchronous test hooks (never call on the main thread).
    public func snapshotSync(for accountTag: String) throws -> CountdownJournalAccountSnapshot {
        try validateAccountTag(accountTag)
        return try withJournalLock { _, dataURL in
            try self.snapshotLocked(for: accountTag, dataURL: dataURL)
        }
    }
    #endif

    /// True when `journal.json` currently contains a bucket for `accountTag`.
    public func hasAccountBucket(for accountTag: String) async throws -> Bool {
        try validateAccountTag(accountTag)
        return try await withJournalLockAsync { _, dataURL in
            let file = try self.loadStrict(from: dataURL)
            return file.accounts[accountTag] != nil
        }
    }

    /// Returns every account tag currently holding a bucket in `journal.json`, sorted.
    public func accountTags() async throws -> [String] {
        try await withJournalLockAsync { _, dataURL in
            let file = try self.loadStrict(from: dataURL)
            return file.accounts.keys.sorted()
        }
    }

    // MARK: Trim / Move-Out (For Store Drain in Step 4)

    /// Removes the single entry with `lc` from `accountTag`'s bucket while preserving `nextLc`.
    /// Idempotent across crashes between SQLite drain commit and journal trim; returns `true` if
    /// an entry was removed.
    @discardableResult
    public func removeEntry(accountTag: String, lc: Int64) async throws -> Bool {
        try validateAccountTag(accountTag)
        return try await withJournalLockAsync { _, dataURL in
            try self.removeEntryLocked(accountTag: accountTag, lc: lc, dataURL: dataURL)
        }
    }

    /// Removes and returns all entries for `accountTag` with `entry.lc <= maxLc` in ascending `lc`
    /// order, preserving `nextLc` so no `lc` is ever reused.
    @discardableResult
    public func removeEntries(accountTag: String, throughLc maxLc: Int64) async throws -> [CountdownJournalEntry] {
        try validateAccountTag(accountTag)
        return try await withJournalLockAsync { _, dataURL in
            try self.removeEntriesLocked(accountTag: accountTag, throughLc: maxLc, dataURL: dataURL)
        }
    }

    // MARK: Sign-Out (Lead Ruling Q1 / Ruling A; Reducer.swift:697-710)

    /// Synchronously marks every pending `.tap` entry for `accountTag` (or every account other
    /// than `keepingAccountTag` when `accountTag` is the wildcard `*`) as `lost = true` and
    /// publishes durably before destructive sign-out erasure. Leaves `.cut` entries and every
    /// other account's bucket untouched. Must only be called off the main thread.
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

    /// Async off-main wrapper around `markAllTapsLostSync(for:keepingAccountTag:retiringEpoch:throughLc:throughLcByAccount:)`.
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

    /// Drops `accountTag`'s entire journal bucket once Sign Out finishes (lead ruling Q1 / Ruling A),
    /// leaving every other account's bucket intact and removing `journal.json` from disk once no
    /// account buckets remain. When `accountTag` is wildcard `*`, drops every bucket except
    /// `keepingAccountTag`.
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

    /// Sweeps orphan journal buckets: drops every bucket whose account tag is not
    /// `keepingAccountTag` (when signed out / `nil`, drops all buckets) and deletes `journal.json`
    /// once empty. When `expectedSessionEpoch` is provided, rejects the sweep inside `journal.lock`
    /// if that ownership generation was retired or superseded by a newer epoch (F6).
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

    /// Must be called only while the in-process gate is held.
    private func dropOrphanBucketsFastPathHoldingGate(
        dataURL: URL,
        keepTag: String?,
        expectedSessionEpoch: Int?
    ) -> Bool? {
        // When `journal.json` does not exist on disk there are no orphan buckets to drop.
        // Verify and record `expectedSessionEpoch` in memory under the in-process gate without
        // creating or opening `journal.lock` / `journal.json` so idle accounts never touch the
        // journal file.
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

    /// Must be called only while `epochLock` is already held.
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

    /// Raises the in-memory monotonic `nextLc` floor for `accountTag` (never decreases).
    /// Used when attaching a journal to an engine/SQLite store that already allocated higher `lc`
    /// values before the journal file existed.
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

    /// One try at `journal.lock` under the wait's one background assertion (`SharedFileLock`).
    /// An assertion that ran out counts as a lock timeout: the work stays owed for the next wake.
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

    /// Acquires `journal.lock` via nonblocking `flock(LOCK_EX | LOCK_NB)` on `Self.ioQueue` with
    /// cooperative `Task.sleep` polling until `deadline`, then executes `body` on `Self.ioQueue`.
    /// Callers must already hold the in-process gate (`acquireInProcessAsync`).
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
                // The shared assertion is still starting: resumed the moment it answers, then one
                // try at once (as the effect lock and the records do); the start has its own bound
                // and does not use up this lock's deadline.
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

    /// Nonblocking synchronous lock acquisition: tries the in-process gate and `flock(LOCK_EX | LOCK_NB)`
    /// once without sleeping or blocking the caller's thread, failing closed with `.lockTimedOut`
    /// if contended so cooperative-pool callers never stall.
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

    /// Reads and validates `journal.json` strictly: a missing file (`ENOENT`) yields a fresh empty
    /// structure, while any unreadable, malformed, wrong-version, or invariant-violating file
    /// throws instead of silently resetting `nextLc` back to 1.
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
        // The lock was dropped at the background assertion's expiry: another process may own the
        // journal now; write nothing, the work stays owed (a lock timeout to the caller).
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
