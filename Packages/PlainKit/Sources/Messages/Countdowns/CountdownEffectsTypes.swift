import MessagesCore

// Value types for the countdown effects core, ported from the executable model in
// Tests/CountdownModelTests/Model. No I/O, no clocks, no system frameworks, no global mutable
// state.

/// The executable model's rule tags, plus `editDeliveredRowGoes`. The runner emits them as signpost
/// messages.
public enum CountdownEffectsRule {
    public static let signOutLateAddRemoved = "signOut.lateAddRemoved"
    public static let signOutRemove = "signOut.remove"
    public static let signOutRowRemoved = "signOut.rowRemoved"
    public static let signOutEnd = "signOut.end"
    public static let nseMarkRemoves = "13.3.nseMarkRemoves"
    public static let stopMarkRemoves = "13.3.stopMarkRemoves"
    public static let wantsEndedRemoved = "13.3#3"
    public static let consumedPendingRemoved = "13.3.consumedPendingRemoved"
    public static let rangDuringAdd = "13.3.rangDuringAdd"
    public static let pastGrace = "13.3.pastGrace"
    public static let hiddenDueRemoved = "13.3.hiddenDueRemoved"
    public static let hideAtOnce = "hide.atOnce"
    public static let obsoleteRemoved = "13.3.obsoleteRemoved"
    public static let obsoleteRemovedNoLock = "13.3.obsoleteRemovedNoLock"
    public static let replace = "13.3#2"
    public static let add = "13.3.add"
    public static let armed = "13.3#1"
    public static let consumedReadback = "13.3#5"
    public static let rearmed = "13.3#7"
    public static let graceReplace = "13.3.graceReplace"
    public static let rowRemoved = "13.3.rowRemoved"
    /// Not in the model: a delivered reminder row goes when the message's words were edited.
    public static let editDeliveredRowGoes = "edit.deliveredRowGoes"
    public static let nseMarkAfterAdd = "13.3.nseMarkAfterAdd"
    public static let stopMarkAfterAdd = "13.3.stopMarkAfterAdd"
    public static let endMovedAfterAdd = "13.3.endMovedAfterAdd"
    public static let wantsEndedAfterAdd = "13.3.wantsEndedAfterAdd"
    public static let budgetEvicted = "13.3#4"
    public static let cardStart = "13.4.start"
    public static let cardVerified = "13.4#2"
    public static let cardLocalUnderPushed = "13.4#3"
    public static let cardRedraw = "13.4#4"
    public static let cardLocalRetimed = "13.4#5"
    public static let cardNotKept = "13.4#7"
    public static let cardWrongAccountOrStop = "13.4#8a"
    public static let cardConversationLeft = "13.4#8left"
    public static let cardUnmatchedEnded = "13.4#8end"
    public static let cardRoomEvicted = "13.4#9"
    public static let cardGoneForBoot = "13.4#11"
    public static let cardSecondPushed = "13.4#14"
    /// A second local card of the same countdown: keep the oldest id.
    public static let cardSecondLocal = "13.4#14l"
    public static let cardUnverified = "13.4.unverified"
    public static let cardUnverifiedEnded = "13.4.unverifiedEnded"
    /// A replaced countdown's card changed in place to the one that replaced it.
    public static let cardRetarget = "13.4.retarget"
    /// Past zero, and the sender's next countdown in the chat has its own card: the old card ends
    /// at once, not at settle.
    public static let cardSuperseded = "13.4.superseded"
    public static let firstRemoval = "13.9.firstRemoval"
    public static let cantFirstRemoval = "13.7.firstRemoval"
    public static let queueClosesStop = "13.7.queueClosesStop"
    public static let stopDeadline = "13.7.stopDeadline"
    public static let tapRedraw = "13.7.tapRedraw"
    public static let cantEndsCardsFirst = "R5.cantEndsCardsFirst"
    public static let tapWaitsForStart = "R5.tapWaitsForStart"
}

public struct ParsedCountdownReminderID: Hashable, Sendable {
    /// `nil` for the legacy `countdown.<key>`.
    public var accountTag: String?
    public var key: String
    public var isLegacy: Bool { accountTag == nil }

    public init(accountTag: String?, key: String) {
        self.accountTag = accountTag
        self.key = key
    }
}

public enum CountdownWordsVisibility: UInt8, Hashable, Sendable {
    case generic
    case full
    case redacted
}

/// The App Group record a Live Activity's view reads.
public struct CountdownRecordContent: Hashable, Sendable {
    public var rev: Int
    public var accountTag: String
    public var key: String
    public var conversationID: String
    public var messageID: String
    public var words: CountdownWordsVisibility
    public var label: String?
    public var senderName: String?
    public var startServerMs: UInt64
    public var selection: CountdownAnswer?
    public var buttons: Bool
    public var serverMinusWallMs: Int64
    public var goingNames: [String]
    public var isMine: Bool
    /// The card's words when `label` is too long for it; nil when the label fits, and redacted
    /// exactly as `label`.
    public var shortLabel: String? = nil
    /// The replacing countdown's end, on a replaced countdown's record while its pushed card waits
    /// to be moved; nil on every other.
    public var shownEndServerMs: UInt64? = nil
    /// Who the card is from; nil exactly when the words are not shown.
    public var face: CountdownRecordFace? = nil
    /// When the countdown is over, server ms: zero, then the 15 minutes of "Now". Past it, Plain
    /// and the notification extension delete the record at their next run (the privacy policy
    /// promises it). Nil on older records. Not compared by `matchesIgnoringRev`: it never changes
    /// what a card draws.
    public var overServerMs: UInt64? = nil
    /// The sender's account ID (lower-case UUID), so the extension can find the countdown a newer
    /// one replaces. Not compared by `matchesIgnoringRev`.
    public var senderID: String? = nil
    /// The +5 pushes already counted into `overServerMs` (their row seq), so one delivered twice
    /// counts once. Not compared by `matchesIgnoringRev`.
    public var extendSeqs: [UInt64] = []
    /// Written by the notification extension (Plain's own writes clear it): see
    /// `CountdownEffects.keepsUnreadRecord`. Not compared by `matchesIgnoringRev`.
    public var fromExtension = false

    public init(
        rev: Int,
        accountTag: String,
        key: String,
        conversationID: String,
        messageID: String,
        words: CountdownWordsVisibility,
        label: String?,
        senderName: String?,
        startServerMs: UInt64,
        selection: CountdownAnswer?,
        buttons: Bool,
        serverMinusWallMs: Int64,
        goingNames: [String],
        isMine: Bool,
        shortLabel: String? = nil
    ) {
        self.shortLabel = shortLabel
        self.rev = rev
        self.accountTag = accountTag
        self.key = key
        self.conversationID = conversationID
        self.messageID = messageID
        self.words = words
        self.label = label
        self.senderName = senderName
        self.startServerMs = startServerMs
        self.selection = selection
        self.buttons = buttons
        self.serverMinusWallMs = serverMinusWallMs
        self.goingNames = goingNames
        self.isMine = isMine
    }

    /// Compares every displayed field. `offsetToleranceMs` ignores small clock jitter.
    public func matchesIgnoringRev(_ other: CountdownRecordContent, offsetToleranceMs: Int64 = 0) -> Bool {
        let offsetDiff: UInt64 = serverMinusWallMs >= other.serverMinusWallMs
            ? UInt64(bitPattern: serverMinusWallMs &- other.serverMinusWallMs)
            : UInt64(bitPattern: other.serverMinusWallMs &- serverMinusWallMs)
        let tolerance = UInt64(max(0, offsetToleranceMs))
        return accountTag == other.accountTag
            && key == other.key
            && conversationID == other.conversationID
            && messageID == other.messageID
            && words == other.words
            && label == other.label
            && senderName == other.senderName
            && startServerMs == other.startServerMs
            && selection == other.selection
            && buttons == other.buttons
            && offsetDiff <= tolerance
            && goingNames == other.goingNames
            && isMine == other.isMine
            && shortLabel == other.shortLabel
            && shownEndServerMs == other.shownEndServerMs
            && face == other.face
    }
}

/// `id` is the photo's SHA-256 in hex; `source` is the file this phone holds it in, for the
/// thumbnail. Equal by `id` only: a record read back from the App Group has no source, and a
/// difference would rewrite the record on every pass.
public struct CountdownPhotoRef: Hashable, Sendable {
    public var id: String
    public var source: String?

    public init(id: String, source: String? = nil) {
        self.id = id
        self.source = source
    }

    public static func == (a: Self, b: Self) -> Bool { a.id == b.id }
    public func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

/// The record's `CountdownCardFace` before it is written: the photo with its source.
public struct CountdownRecordFace: Hashable, Sendable {
    public var photo: CountdownPhotoRef?
    public var initial: String
    public var wash: Int
    public var group: String?
    public var sensitive: Bool

    public init(photo: CountdownPhotoRef?, initial: String, wash: Int, group: String?, sensitive: Bool) {
        self.photo = photo
        self.initial = initial
        self.wash = wash
        self.group = group
        self.sensitive = sensitive
    }
}

public struct CountdownCardContent: Hashable, Sendable {
    public var endServerMs: UInt64
    public var zero: Bool
    public var stamp: Int64
    /// The countdown the card shows when it is not the one it started for (`ContentState.k`); nil
    /// otherwise. Every update carries it on, so the card never falls back to its first key.
    public var shownKey: String?

    public init(endServerMs: UInt64, zero: Bool, stamp: Int64, shownKey: String? = nil) {
        self.endServerMs = endServerMs
        self.zero = zero
        self.stamp = stamp
        self.shownKey = shownKey
    }
}

public struct CountdownCardSnapshot: Hashable, Sendable {
    public var id: String
    /// The countdown the card shows now (`ContentState.k ?? attributes.c`): every rule that maps a
    /// card to its countdown reads this.
    public var key: String
    /// The countdown the card was started for (`attributes.c`).
    public var startKey: String
    public var accountTag: String?
    public var isPushed: Bool
    /// From a local card's `attributes.o` (`"l.<id>"`); `nil` for pushed cards.
    public var localStartIntentID: String?
    public var content: CountdownCardContent
    /// Newest stamp ActivityKit applied.
    public var appliedStamp: Int64
    /// The card's `staleDate`, wall clock ms.
    public var staleWallMs: UInt64?
    /// The last record drawn; `nil` is the generic view.
    public var drawn: CountdownRecordContent?
    public var drawnWallMs: UInt64?
    public var isStaleAtDraw: Bool

    public init(
        id: String,
        key: String,
        accountTag: String?,
        isPushed: Bool,
        content: CountdownCardContent,
        appliedStamp: Int64,
        staleWallMs: UInt64?,
        drawn: CountdownRecordContent? = nil,
        drawnWallMs: UInt64? = nil,
        isStaleAtDraw: Bool = false,
        localStartIntentID: String? = nil,
        startKey: String? = nil
    ) {
        self.id = id
        self.key = key
        self.startKey = startKey ?? key
        self.accountTag = accountTag
        self.isPushed = isPushed
        self.localStartIntentID = localStartIntentID
        self.content = content
        self.appliedStamp = appliedStamp
        self.staleWallMs = staleWallMs
        self.drawn = drawn
        self.drawnWallMs = drawnWallMs
        self.isStaleAtDraw = isStaleAtDraw
    }
}

// MARK: - Decision & Snapshot Types

public struct CountdownEffectsConfig: Hashable, Sendable {
    public var settleAfterMs: UInt64
    public var lateReminderGraceMs: UInt64
    public var minLeadReminderMs: UInt64
    public var minLeadCardMs: UInt64
    public var dueWindowMs: UInt64
    public var reminderBudget: Int
    public var maxActivities: Int
    public var stampMarginSeconds: Int64
    public var endStampOffsetSeconds: Int64
    public var stopFastPathDeadlineMs: UInt64
    /// The longest an ordinary op waits for `CountdownEffectLock` before its key waits for the next
    /// trigger.
    public var ordinaryEffectLockDeadlineMs: UInt64
    /// Shortest step to the next moment for a late reminder replace.
    public var lateGraceStepMs: UInt64
    /// Fewest work steps per pass before a continuation pass.
    public var minPassSteps: Int
    public var passStepsPerKey: Int

    public init(
        settleAfterMs: UInt64 = UInt64(CountdownChoices.settleSeconds) * 1_000,
        lateReminderGraceMs: UInt64 = CountdownChoices.lateReminderGraceMs,
        minLeadReminderMs: UInt64 = CountdownChoices.reminderMinLeadMs,
        minLeadCardMs: UInt64 = CountdownChoices.activityMinLeadMs,
        dueWindowMs: UInt64 = CountdownChoices.dueWindowMs,
        reminderBudget: Int = CountdownChoices.reminderBudget,
        maxActivities: Int = CountdownChoices.maxActivities,
        stampMarginSeconds: Int64 = CountdownChoices.stampMarginSeconds,
        endStampOffsetSeconds: Int64 = CountdownChoices.endStampOffsetSeconds,
        stopFastPathDeadlineMs: UInt64 = CountdownChoices.stopFastPathDeadlineMs,
        ordinaryEffectLockDeadlineMs: UInt64 = CountdownChoices.ordinaryEffectLockDeadlineMs,
        lateGraceStepMs: UInt64 = CountdownChoices.dueWindowMs,
        minPassSteps: Int = CountdownChoices.minPassSteps,
        passStepsPerKey: Int = CountdownChoices.passStepsPerKey
    ) {
        self.settleAfterMs = settleAfterMs
        self.lateReminderGraceMs = lateReminderGraceMs
        self.minLeadReminderMs = minLeadReminderMs
        self.minLeadCardMs = minLeadCardMs
        self.dueWindowMs = dueWindowMs
        self.reminderBudget = reminderBudget
        self.maxActivities = maxActivities
        self.stampMarginSeconds = stampMarginSeconds
        self.endStampOffsetSeconds = endStampOffsetSeconds
        self.stopFastPathDeadlineMs = stopFastPathDeadlineMs
        self.ordinaryEffectLockDeadlineMs = ordinaryEffectLockDeadlineMs
        self.lateGraceStepMs = lateGraceStepMs
        self.minPassSteps = minPassSteps
        self.passStepsPerKey = passStepsPerKey
    }

    public static let `default` = CountdownEffectsConfig()
}

/// How a reminder removal is recorded when read back.
enum CountdownReadback: Hashable, Sendable {
    /// Consumed when it fired (delivered row, or fire moment past), else none.
    case fired
    /// Consumed whatever the read-back says.
    case consumed
    /// Consumed only if it rang, else none (a +5 made it early).
    case rang
}

/// Why no request may be pending, or why the pending one goes.
enum CountdownRemoval: CaseIterable, Hashable, Sendable {
    case notSignedIn
    case signOut
    case nseMark
    case stopMark
    case wantsEnded
    case notHeld
    case consumed
    case rang
    case pastGrace
    /// A due (or clockless) request with words while the message is hidden.
    case hiddenDue
    /// Words would show while the message is hidden: Hide acts at once.
    case words
    /// A stored +5 makes it ring before the end.
    case early
    /// The removal half of a replace.
    case replace

    var readback: CountdownReadback {
        switch self {
        case .nseMark, .consumed, .rang, .pastGrace: .consumed
        case .early: .rang
        default: .fired
        }
    }

    /// Whether the delivered row goes with the request.
    var removesRow: Bool {
        switch self {
        case .notSignedIn, .consumed, .rang, .early, .words, .replace: false
        default: true
        }
    }

    var rule: String {
        switch self {
        case .notSignedIn: CountdownEffectsRule.signOutLateAddRemoved
        case .signOut: CountdownEffectsRule.signOutRemove
        case .nseMark: CountdownEffectsRule.nseMarkRemoves
        case .stopMark: CountdownEffectsRule.stopMarkRemoves
        case .wantsEnded, .notHeld: CountdownEffectsRule.wantsEndedRemoved
        case .consumed: CountdownEffectsRule.consumedPendingRemoved
        case .rang: CountdownEffectsRule.rangDuringAdd
        case .pastGrace: CountdownEffectsRule.pastGrace
        case .hiddenDue: CountdownEffectsRule.hiddenDueRemoved
        case .words: CountdownEffectsRule.hideAtOnce
        case .early: CountdownEffectsRule.obsoleteRemoved
        case .replace: CountdownEffectsRule.replace
        }
    }

    /// The tag for the check right after an add returns.
    var afterAddRule: String {
        switch self {
        case .nseMark: CountdownEffectsRule.nseMarkAfterAdd
        case .stopMark: CountdownEffectsRule.stopMarkAfterAdd
        case .rang, .consumed: CountdownEffectsRule.rangDuringAdd
        case .early: CountdownEffectsRule.endMovedAfterAdd
        default: CountdownEffectsRule.wantsEndedAfterAdd
        }
    }
}

/// The reminder's durable local state.
public enum CountdownRemState: Hashable, Sendable {
    case none
    case arming(fireServerMs: UInt64)
    case armed
    case removing(decidedConsumed: Bool)
    case consumed
}

/// A removal Plain makes at once, without the effect lock.
struct CountdownAtOnce: Hashable, Sendable {
    var key: String
    var why: CountdownRemoval
    var request: Bool
    var row: Bool
}

public struct CountdownRequestSnapshot: Hashable, Sendable {
    public var id: String
    public var key: String
    /// `nil` for the legacy `countdown.<key>`.
    public var accountTag: String?
    /// Wall clock, ms.
    public var fireWallMs: UInt64
    /// The end (server ms) this add was computed for.
    public var endServerMs: UInt64
    public var redacted: Bool
    /// Inside the 2 s due window.
    public var dueOpen: Bool
    public var title: String
    public var subtitle: String
    public var body: String

    public init(
        id: String,
        key: String,
        accountTag: String? = nil,
        fireWallMs: UInt64,
        endServerMs: UInt64,
        redacted: Bool = false,
        dueOpen: Bool = false,
        title: String = "",
        subtitle: String = "",
        body: String = ""
    ) {
        self.id = id
        self.key = key
        self.accountTag = accountTag
        self.fireWallMs = fireWallMs
        self.endServerMs = endServerMs
        self.redacted = redacted
        self.dueOpen = dueOpen
        self.title = title
        self.subtitle = subtitle
        self.body = body
    }
}

public struct CountdownDeliveredRowSnapshot: Hashable, Sendable {
    public var id: String
    public var key: String
    /// `nil` for the legacy `countdown.<key>`.
    public var accountTag: String?
    public var words: CountdownWordsVisibility
    /// From the row's `userInfo`; 0 if absent.
    public var endServerMs: UInt64
    /// Compared to find edited words.
    public var body: String

    public init(
        id: String,
        key: String,
        accountTag: String? = nil,
        words: CountdownWordsVisibility = .full,
        endServerMs: UInt64 = 0,
        body: String = ""
    ) {
        self.id = id
        self.key = key
        self.accountTag = accountTag
        self.words = words
        self.endServerMs = endServerMs
        self.body = body
    }
}

public struct CountdownInFlightNotifications: Hashable, Sendable {
    public var hasAddInFlight: Bool
    /// With no removal queued after it.
    public var hasUnredactedAddInFlight: Bool
    /// Submitted by the app or the extension, not yet applied.
    public var hasRemovalInFlight: Bool
    public var lastCallIsRemoval: Bool

    public init(
        hasAddInFlight: Bool = false,
        hasUnredactedAddInFlight: Bool = false,
        hasRemovalInFlight: Bool = false,
        lastCallIsRemoval: Bool = false
    ) {
        self.hasAddInFlight = hasAddInFlight
        self.hasUnredactedAddInFlight = hasUnredactedAddInFlight
        self.hasRemovalInFlight = hasRemovalInFlight
        self.lastCallIsRemoval = lastCallIsRemoval
    }
}

public enum CountdownActionSentState: Hashable, Sendable {
    case queued
    case inFlight
    case sent(seq: UInt64)
    case refused
    case dropped
    case ignored
}

/// Never persisted: computed at read time from `sentState` and the fold.
public enum CountdownActionOutcome: UInt8, Hashable, Sendable {
    case pending
    case landed
    case refused
    case droppedLate
    case ignored
}

public struct CountdownActionRecord: Hashable, Sendable {
    public var lc: Int64
    public var key: String
    /// The reaction event sent for this action; empty when unassigned or ignored.
    public var clientID: String
    public var value: CountdownJournalAnswer
    /// The tap's server time in ms, or `nil` when unsampled.
    public var momentServerMs: UInt64?
    public var sentState: CountdownActionSentState
    /// A plain reaction made while this phone showed the countdown ended.
    public var postEnd: Bool
    /// Made from a notification on a countdown this phone did not hold yet.
    public var unread: Bool
    /// Made from a delivered reminder row.
    public var fromRow: Bool

    public init(
        lc: Int64 = CountdownChoices.initialLc,
        key: String = "",
        clientID: String = "",
        value: CountdownJournalAnswer = .none,
        momentServerMs: UInt64? = nil,
        sentState: CountdownActionSentState = .queued,
        postEnd: Bool = false,
        unread: Bool = false,
        fromRow: Bool = false
    ) {
        self.lc = lc
        self.key = key
        self.clientID = clientID
        self.value = value
        self.momentServerMs = momentServerMs
        self.sentState = sentState
        self.postEnd = postEnd
        self.unread = unread
        self.fromRow = fromRow
    }
}

/// A leave or block's durable suppression of a countdown, at `lc`.
public struct CountdownCutRecord: Hashable, Sendable {
    public var key: String
    public var cutLc: Int64
    public var provisionalAtMs: UInt64?
    public var expiresAtMs: UInt64

    public init(
        key: String = "",
        cutLc: Int64 = CountdownChoices.initialLc,
        provisionalAtMs: UInt64? = nil,
        expiresAtMs: UInt64 = 0
    ) {
        self.key = key
        self.cutLc = cutLc
        self.provisionalAtMs = provisionalAtMs
        self.expiresAtMs = expiresAtMs
    }
}

/// Where the answer `CountdownOrder` returned came from.
public enum CountdownEffectiveSource: Hashable, Sendable {
    case none
    case action(lc: Int64)
    case fold(seq: UInt64, fromThisDevice: Bool, lc: Int64?)
    case tap(lc: Int64)
}

/// The fold facts `CountdownOrder` derives from.
public struct CountdownOrderFold: Hashable, Sendable {
    /// This account's newest counted reaction, a plain one (`answer` `.none`) included.
    public struct OwnAnswer: Hashable, Sendable {
        public var answer: CountdownJournalAnswer
        public var seq: UInt64
        public var atServerMs: UInt64
        public var fromThisDevice: Bool
        /// Set when the reaction matches a local action.
        public var lc: Int64?

        public init(
            answer: CountdownJournalAnswer = .none,
            seq: UInt64 = 0,
            atServerMs: UInt64 = 0,
            fromThisDevice: Bool = false,
            lc: Int64? = nil
        ) {
            self.answer = answer
            self.seq = seq
            self.atServerMs = atServerMs
            self.fromThisDevice = fromThisDevice
            self.lc = lc
        }
    }

    public var held: Bool
    public var state: CountdownFoldSnapshot.State
    public var endServerMs: UInt64
    /// This device's reaction events whose self-copy is stored here.
    public var storedOwnEventClientIDs: Set<String>
    /// Reaction events counted by the fold.
    public var countedOwnEventClientIDs: Set<String>
    /// `seq`s of events stored here, to find a `.sent(seq)` self-copy.
    public var storedEventSeqs: Set<UInt64>
    /// `seq`s of events counted by the fold.
    public var countedEventSeqs: Set<UInt64>
    public var ownAnswer: OwnAnswer?

    public init(
        held: Bool = false,
        state: CountdownFoldSnapshot.State = .running,
        endServerMs: UInt64 = 0,
        storedOwnEventClientIDs: Set<String> = [],
        countedOwnEventClientIDs: Set<String> = [],
        storedEventSeqs: Set<UInt64> = [],
        countedEventSeqs: Set<UInt64> = [],
        ownAnswer: OwnAnswer? = nil
    ) {
        self.held = held
        self.state = state
        self.endServerMs = endServerMs
        self.storedOwnEventClientIDs = storedOwnEventClientIDs
        self.countedOwnEventClientIDs = countedOwnEventClientIDs
        self.storedEventSeqs = storedEventSeqs
        self.countedEventSeqs = countedEventSeqs
        self.ownAnswer = ownAnswer
    }

    /// Matches `ownAnswerMeta.clientID` back to its local `lc`.
    public init(
        held: Bool,
        timeline: CountdownTimeline.State,
        actions: [CountdownActionRecord] = [],
        storedOwnEventClientIDs: Set<String> = [],
        storedEventSeqs: Set<UInt64> = [],
        countedEventSeqs: Set<UInt64> = []
    ) {
        let mappedState: CountdownFoldSnapshot.State = switch timeline.terminal {
        case nil: .running
        case .cancelled: .cancelled
        case .replaced: .replaced
        case .unsent: .unsent
        }
        let countedIDs = Set(timeline.countedClientIDs.map(\.uuidString))
        let own: OwnAnswer? = timeline.ownAnswerMeta.map { meta in
            let lc: Int64? = if meta.fromThisDevice, let cid = meta.clientID?.uuidString {
                actions.first(where: { $0.clientID == cid })?.lc
            } else {
                nil
            }
            return OwnAnswer(
                answer: CountdownJournalAnswer(meta.answer),
                seq: meta.seq,
                atServerMs: meta.at,
                fromThisDevice: meta.fromThisDevice,
                lc: lc
            )
        }
        self.init(
            held: held,
            state: mappedState,
            endServerMs: timeline.end,
            storedOwnEventClientIDs: storedOwnEventClientIDs,
            countedOwnEventClientIDs: countedIDs,
            storedEventSeqs: storedEventSeqs,
            countedEventSeqs: countedEventSeqs,
            ownAnswer: own
        )
    }
}

/// Raw per-key journal, actions, cut and fold metadata: answers are always derived from it through
/// `CountdownOrder`.
public struct CountdownOrderState: Hashable, Sendable {
    public var journal: [CountdownJournalEntry]
    public var actions: [CountdownActionRecord]
    public var cutLc: Int64?
    public var fold: CountdownOrderFold

    public init(
        journal: [CountdownJournalEntry] = [],
        actions: [CountdownActionRecord] = [],
        cutLc: Int64? = nil,
        fold: CountdownOrderFold = CountdownOrderFold()
    ) {
        self.journal = journal
        self.actions = actions
        self.cutLc = cutLc
        self.fold = fold
    }

    /// For tests: a state without SQLite rows.
    public static func synthetic(
        held: Bool = true,
        state: CountdownFoldSnapshot.State = .running,
        endServerMs: UInt64 = 0,
        answer: CountdownAnswer? = nil,
        suppressed: Bool = false,
        cutLc: Int64? = nil,
        journal: [CountdownJournalEntry] = [],
        actions: [CountdownActionRecord] = []
    ) -> CountdownOrderState {
        let ownAnswer: CountdownOrderFold.OwnAnswer? = answer.map {
            CountdownOrderFold.OwnAnswer(
                answer: CountdownJournalAnswer($0),
                seq: 1,
                atServerMs: 1,
                fromThisDevice: true,
                lc: 1
            )
        }
        let resolvedCutLc: Int64? = cutLc ?? (suppressed ? 2 : nil)
        return CountdownOrderState(
            journal: journal,
            actions: actions,
            cutLc: resolvedCutLc,
            fold: CountdownOrderFold(
                held: held,
                state: state,
                endServerMs: endServerMs,
                ownAnswer: ownAnswer
            )
        )
    }
}

/// Durable and derived local state for one countdown.
public struct CountdownLocalState: Hashable, Sendable {
    public var rem: CountdownRemState
    public var remFireServerMs: UInt64?
    public var remRedacted: Bool
    public var verificationEndServerMs: UInt64?
    /// The `lc` of a Can't tap that stops this countdown here. `stopMark == (stopLc != nil)`,
    /// always.
    public var stopLc: Int64? {
        didSet {
            let active = (stopLc != nil)
            if stopMark != active { stopMark = active }
        }
    }
    /// Setting `true` while `stopLc == nil` sets `stopLc = 0`; setting `false` clears `stopLc`.
    public var stopMark: Bool {
        didSet {
            if stopMark {
                if stopLc == nil { stopLc = 0 }
            } else if stopLc != nil {
                stopLc = nil
            }
        }
    }
    public var stopRemoveOpen: Bool
    public var stopEndOpen: [String]
    /// The extension's durable removal mark.
    public var nseMark: Bool
    public var seenCardIDs: [String]
    public var seenBoot: Int64
    /// The `nextLc` when Plain first saw each card.
    public var seenLcByCardID: [String: Int64]
    /// The boot session in which a seen card vanished without Plain's own end.
    public var goneBoot: Int64?
    public var endingCardIDs: [String]
    public var verifiedCardIDs: [String]
    public var startIntentCardID: String?
    public var deliveredEndServerMs: UInt64?
    public var chatOpened: Bool
    public var rowAnsweredNothing: Bool
    /// The highest Can't tap whose reminder result is already applied to `rem`, so a replay after a
    /// crash applies it once.
    public var cantRemAppliedLc: Int64?

    public init(
        rem: CountdownRemState = .none,
        remFireServerMs: UInt64? = nil,
        remRedacted: Bool = false,
        verificationEndServerMs: UInt64? = nil,
        stopLc: Int64? = nil,
        stopMark: Bool = false,
        stopRemoveOpen: Bool = false,
        stopEndOpen: [String] = [],
        nseMark: Bool = false,
        seenCardIDs: [String] = [],
        seenBoot: Int64 = 0,
        seenLcByCardID: [String: Int64] = [:],
        goneBoot: Int64? = nil,
        endingCardIDs: [String] = [],
        verifiedCardIDs: [String] = [],
        startIntentCardID: String? = nil,
        deliveredEndServerMs: UInt64? = nil,
        chatOpened: Bool = false,
        rowAnsweredNothing: Bool = false,
        cantRemAppliedLc: Int64? = nil
    ) {
        self.rem = rem
        self.remFireServerMs = remFireServerMs
        self.remRedacted = remRedacted
        self.verificationEndServerMs = verificationEndServerMs
        let resolvedStopLc: Int64? = if let stopLc {
            stopLc
        } else if stopMark {
            0
        } else {
            nil
        }
        self.stopLc = resolvedStopLc
        self.stopMark = (resolvedStopLc != nil)
        self.stopRemoveOpen = stopRemoveOpen
        self.stopEndOpen = stopEndOpen
        self.nseMark = nseMark
        self.seenCardIDs = seenCardIDs
        self.seenBoot = seenBoot
        self.seenLcByCardID = seenLcByCardID
        self.goneBoot = goneBoot
        self.endingCardIDs = endingCardIDs
        self.verifiedCardIDs = verifiedCardIDs
        self.startIntentCardID = startIntentCardID
        self.deliveredEndServerMs = deliveredEndServerMs
        self.chatOpened = chatOpened
        self.rowAnsweredNothing = rowAnsweredNothing
        self.cantRemAppliedLc = cantRemAppliedLc
    }
}

/// Can't's removal evidence from an undrained `.tap(.out)` journal entry.
public struct CountdownPendingCantRemoval: Hashable, Sendable {
    public var key: String
    public var lc: Int64
    public var removal: CountdownCantReminderRemoval

    public init(key: String, lc: Int64, removal: CountdownCantReminderRemoval) {
        self.key = key
        self.lc = lc
        self.removal = removal
    }
}

/// Fold and display facts for one countdown.
public struct CountdownFoldSnapshot: Hashable, Sendable {
    public enum State: UInt8, Hashable, Sendable {
        case running
        case cancelled
        case replaced
        case unsent
    }

    public var key: String
    public var conversationID: String
    public var messageID: String
    public var thread: String?
    public var title: String
    public var senderName: String
    public var senderAccountID: String
    public var isGroup: Bool
    public var label: String
    public var seq: UInt64
    public var startServerMs: UInt64
    public var endServerMs: UInt64
    public var state: State
    public var held: Bool
    public var void: Bool
    public var member: Bool
    public var deleted: Bool
    public var isMine: Bool
    public var provisional: Bool
    public var senderLeft: Bool
    public var goingNames: [String]
    public var isHidden: Bool
    public var isMuted: Bool
    public var senderBlocked: Bool
    /// The chat's history here has a gap.
    public var historyIncomplete: Bool
    /// `CountdownEffects` derives answers from it only through `CountdownOrder`.
    public var orderState: CountdownOrderState
    /// The Live Activity's words when `label` is too long: the on-device model's short text for
    /// these words, else `label` cut at a word. Nil when it fits.
    public var shortLabel: String? = nil
    /// The sender's next countdown in this chat: one that replaced this one, or one that came after
    /// it ended or was cancelled. An unsent countdown keeps it so a chain reads through it, but
    /// hands no card on (`CountdownEffects.superseded`).
    public var replacedByKey: String? = nil
    /// The sender's photo as the chat shows it.
    public var senderPhoto: CountdownPhotoRef? = nil

    public init(
        key: String,
        conversationID: String,
        messageID: String,
        thread: String?,
        title: String,
        senderName: String,
        senderAccountID: String,
        isGroup: Bool,
        label: String,
        seq: UInt64,
        startServerMs: UInt64,
        endServerMs: UInt64,
        state: State,
        held: Bool,
        void: Bool,
        member: Bool,
        deleted: Bool,
        isMine: Bool,
        provisional: Bool,
        senderLeft: Bool,
        goingNames: [String],
        isHidden: Bool,
        isMuted: Bool,
        senderBlocked: Bool,
        historyIncomplete: Bool,
        orderState: CountdownOrderState = CountdownOrderState()
    ) {
        self.key = key
        self.conversationID = conversationID
        self.messageID = messageID
        self.thread = thread
        self.title = title
        self.senderName = senderName
        self.senderAccountID = senderAccountID
        self.isGroup = isGroup
        self.label = label
        self.seq = seq
        self.startServerMs = startServerMs
        self.endServerMs = endServerMs
        self.state = state
        self.held = held
        self.void = void
        self.member = member
        self.deleted = deleted
        self.isMine = isMine
        self.provisional = provisional
        self.senderLeft = senderLeft
        self.goingNames = goingNames
        self.isHidden = isHidden
        self.isMuted = isMuted
        self.senderBlocked = senderBlocked
        self.historyIncomplete = historyIncomplete
        self.orderState = orderState
    }
}

/// Phone-level inputs for one decision pass.
public struct CountdownPhoneContext: Hashable, Sendable {
    public var signedInAccountTag: String?
    /// The account whose sign-out cleanup is open.
    public var signOutOpenForAccountTag: String?
    /// Monotonic, ms; `nil` before the first server sample this boot.
    public var serverNowMs: UInt64?
    /// Only for the clock offset, `staleDate`, and a local card's start stamp.
    public var wallNowMs: UInt64
    public var bootSession: Int64
    public var isForeground: Bool
    /// Unlocked since boot, so the App Group is readable.
    public var unlocked: Bool
    public var notifAuth: Bool
    public var laAuth: Bool
    public var showPreviewsAlways: Bool
    /// iOS's default on a Face ID iPhone: the card gets the words, marked to show only while the
    /// phone is unlocked.
    public var showPreviewsWhenUnlocked: Bool = false
    public var startRefused: Bool
    /// Highest `lc` of a queue read that finished or timed out: a journal `.tap` drains only after
    /// it.
    public var readLc: Int64
    /// Highest `lc` of a queue read that reached the head: an unmatched pushed card stays until it
    /// passes its sighting.
    public var fullReadLc: Int64
    /// The next `lc`, stamped as `seenLc` when a card is first seen.
    public var nextLc: Int64
    public var openConversationID: String?
    /// Session epoch at snapshot time: mutating ops drop or undo when it has moved on.
    public var sessionEpoch: Int

    public init(
        signedInAccountTag: String?,
        signOutOpenForAccountTag: String?,
        serverNowMs: UInt64?,
        wallNowMs: UInt64,
        bootSession: Int64,
        isForeground: Bool,
        unlocked: Bool,
        notifAuth: Bool,
        laAuth: Bool,
        showPreviewsAlways: Bool,
        showPreviewsWhenUnlocked: Bool = false,
        startRefused: Bool,
        readLc: Int64 = -1,
        fullReadLc: Int64 = -1,
        nextLc: Int64 = CountdownChoices.initialLc,
        openConversationID: String?,
        sessionEpoch: Int = 0
    ) {
        self.signedInAccountTag = signedInAccountTag
        self.signOutOpenForAccountTag = signOutOpenForAccountTag
        self.serverNowMs = serverNowMs
        self.wallNowMs = wallNowMs
        self.bootSession = bootSession
        self.isForeground = isForeground
        self.unlocked = unlocked
        self.notifAuth = notifAuth
        self.laAuth = laAuth
        self.showPreviewsAlways = showPreviewsAlways
        self.showPreviewsWhenUnlocked = showPreviewsWhenUnlocked
        self.startRefused = startRefused
        self.readLc = readLc
        self.fullReadLc = fullReadLc
        self.nextLc = nextLc
        self.openConversationID = openConversationID
        self.sessionEpoch = sessionEpoch
    }
}

struct CountdownKeyInput: Hashable, Sendable {
    var key: String
    var fold: CountdownFoldSnapshot?
    var local: CountdownLocalState = CountdownLocalState()
    var pendingRequest: CountdownRequestSnapshot?
    var deliveredRow: CountdownDeliveredRowSnapshot?
    var liveCards: [CountdownCardSnapshot] = []
    var record: CountdownRecordContent?
    var inFlightNotifications: CountdownInFlightNotifications = CountdownInFlightNotifications()
    /// An add's callback arrived and its second check has not run yet.
    var addCallbackPending: Bool = false
    /// Live cards to redraw once, on the first pass after launch or after a failed redraw.
    var redrawPendingCardIDs: Set<String> = []
    /// Set even when the message is not held here.
    var conversationLeft: Bool = false
    /// Set even when the fold is no longer held.
    var conversationDeleted: Bool = false
    /// Set even when the fold is no longer held.
    var senderBlocked: Bool = false
    /// On a replaced countdown: its card that goes to the one that replaced it, so it is not ended
    /// here (`CountdownEffects.handoff`).
    var handoffCardID: String? = nil
    /// On a replaced countdown whose pushed card waits for its server's move: the replacing
    /// countdown's fold, which this key's record shows meanwhile, so only the card's time waits for
    /// the push.
    var recordFold: CountdownFoldSnapshot? = nil
    /// The `nextLc` when Plain first saw this key's extension record with no fold (runner memory,
    /// not stored).
    var recordSeenLc: Int64? = nil
    /// On the countdown that replaced another: that one's card, which changes in place to this one.
    /// Plain moves a local card, the server a pushed one.
    var inheritedCard: CountdownCardSnapshot? = nil
    /// On a countdown past zero: its sender's later countdown in this chat shows a card now, so
    /// this one's ends at once, not at settle. Set only once that card is there.
    var successorHasCard: Bool = false
}

/// What the countdown's effects on a phone should be now.
struct CountdownDesired: Hashable, Sendable {
    enum Request: Hashable, Sendable {
        /// None may be pending. `atOnce`: a running Plain removes a pending one without the lock.
        case none(CountdownRemoval, atOnce: Bool)
        /// One ringing at the end; `late`: inside the late grace (next moment).
        case ring(redacted: Bool, late: Bool)
        /// No clock sample yet: pending stays and nothing is added; hidden words still go.
        case unknown(redacted: Bool)
    }

    struct CardEnd: Hashable, Sendable {
        var id: String
        var rule: String
    }

    var request: Request = .unknown(redacted: false)
    /// An add may be made when none is pending.
    var add: Bool = false
    /// The delivered row goes by this rule (`nil`: it may stay).
    var rowGoesRule: String?
    /// In priority order.
    var ends: [CardEnd] = []
    /// A card is live or starts.
    var needRecord: Bool = false
    var start: Bool = false
    /// The replaced countdown's local card that changes in place to this one.
    var retarget: CountdownCardSnapshot?
}

/// What a trigger runs of the diff.
enum CountdownScope: Hashable, Sendable {
    case pass
    /// Before the journal: removals owed at once, a sign-out's and a stop's open intents.
    case first
    /// A stop's open intents only.
    case stop
    /// Without the lock.
    case atOnce
    /// A card that does not draw the current record.
    case redraw
}

/// How far an at-once removal reaches.
enum CountdownReach: Hashable, Sendable {
    /// A request iOS holds.
    case pending
    /// Also an add on its way and a delivered row alone.
    case owned
    /// Hide: anything with words as `owned`, the rest as `pending`.
    case hide
}

public struct CountdownReminderPayload: Hashable, Sendable {
    public var id: String
    public var key: String
    public var accountTag: String
    public var fireServerMs: UInt64
    public var intervalSeconds: Double
    public var redacted: Bool
    public var endServerMs: UInt64
    public var title: String
    public var subtitle: String
    public var body: String
    public var isMine: Bool
    public var conversationID: String
    public var thread: String?
    public var senderAccountID: String
    public var seq: UInt64

    public init(
        id: String,
        key: String,
        accountTag: String,
        fireServerMs: UInt64,
        intervalSeconds: Double,
        redacted: Bool,
        endServerMs: UInt64,
        title: String,
        subtitle: String,
        body: String,
        isMine: Bool,
        conversationID: String,
        thread: String?,
        senderAccountID: String,
        seq: UInt64
    ) {
        self.id = id
        self.key = key
        self.accountTag = accountTag
        self.fireServerMs = fireServerMs
        self.intervalSeconds = intervalSeconds
        self.redacted = redacted
        self.endServerMs = endServerMs
        self.title = title
        self.subtitle = subtitle
        self.body = body
        self.isMine = isMine
        self.conversationID = conversationID
        self.thread = thread
        self.senderAccountID = senderAccountID
        self.seq = seq
    }
}

/// An outside call made under the effect lock.
enum CountdownOpKind: Hashable, Sendable {
    case remAdd(CountdownReminderPayload)
    case remRemove(key: String, id: String, readback: CountdownReadback, stop: Bool, delivered: Bool, andThen: CountdownReminderPayload?)
    case rowRemove(key: String, id: String)
    case cardEnd(key: String, cardID: String, stop: Bool)
    case cardStart(key: String, endServerMs: UInt64, staleWallMs: UInt64, verificationStamp: Int64)
    case cardRedraw(key: String, cardID: String, content: CountdownCardContent, stamp: Int64, staleWallMs: UInt64)
    /// The card of `fromKey` (replaced) changes in place to `key`.
    case cardRetarget(key: String, fromKey: String, cardID: String)
}

enum CountdownWork: Hashable, Sendable {
    case now(CountdownAtOnce)
    case begin(CountdownOpKind, rule: String)
    case writeRecord(key: String, content: CountdownRecordContent)
    case deleteRecord(key: String)
}

enum CountdownCallResult: Hashable, Sendable {
    case added(pending: Bool, failed: Bool, fired: Bool)
    case removed(CountdownReadback, fired: Bool, rang: Bool)
}

struct CountdownReconcileOutput: Hashable, Sendable {
    var local: CountdownLocalState
    var changed: Bool
    var rulesHit: [String]
}
