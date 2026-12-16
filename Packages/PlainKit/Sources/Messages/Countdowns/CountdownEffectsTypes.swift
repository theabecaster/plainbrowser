import MessagesCore

// Pure value types for the countdown effects decision core (docs/research/chat-timer-plan.md
// §13.3, §13.4, §13.6, §13.7; ported from Packages/PlainKit/Tests/CountdownModelTests/Model/
// World.swift, Effects.swift, Reducer.swift, Rules.swift). No I/O, no clocks, no system frameworks,
// and no global mutable state.

/// Exact rule tags from the executable countdown effects model (`Effects.swift`, `Reducer.swift`,
/// `Rules.swift`), plus `editDeliveredRowGoes` outside the model (lead ruling 2026-12-13 #2).
/// Emitted as signpost messages by the runner and asserted in tests.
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
    /// Outside the executable model (lead ruling 2026-12-13 #2): removes a delivered reminder row
    /// when the countdown message's words were edited so a ring never shows changed wording.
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
    /// A second local card of the same countdown (a start storm left extras): keep the oldest id.
    public static let cardSecondLocal = "13.4#14l"
    public static let cardUnverified = "13.4.unverified"
    public static let cardUnverifiedEnded = "13.4.unverifiedEnded"
    /// A replaced countdown's card changed in place to the countdown that replaced it (owner,
    /// 2026-12-15), instead of an end and a start.
    public static let cardRetarget = "13.4.retarget"
    /// A countdown past zero whose sender's next countdown in the chat has its own card: the old
    /// card ends at once instead of at settle (TestFlight b84).
    public static let cardSuperseded = "13.4.superseded"
    public static let firstRemoval = "13.9.firstRemoval"
    public static let cantFirstRemoval = "13.7.firstRemoval"
    public static let queueClosesStop = "13.7.queueClosesStop"
    public static let stopDeadline = "13.7.stopDeadline"
    public static let tapRedraw = "13.7.tapRedraw"
    public static let cantEndsCardsFirst = "R5.cantEndsCardsFirst"
    public static let tapWaitsForStart = "R5.tapWaitsForStart"
}

/// Parsed components of a countdown reminder notification identifier (`countdown.<accountTag>.<key>`
/// or the legacy 2-part `countdown.<key>`; §13.3, lead ruling 2026-12-13 #6).
public struct ParsedCountdownReminderID: Hashable, Sendable {
    /// The account tag from `countdown.<accountTag>.<key>`, or `nil` for legacy `countdown.<key>`.
    public var accountTag: String?
    /// The countdown key (`CountdownBody.key`).
    public var key: String
    /// True when parsed from the legacy 2-part `countdown.<key>` format.
    public var isLegacy: Bool { accountTag == nil }

    public init(accountTag: String?, key: String) {
        self.accountTag = accountTag
        self.key = key
    }
}

/// Text visibility on a Live Activity or delivered reminder row (ports model `Words`, `World.swift`;
/// §13.4, §14.8 R17).
public enum CountdownWordsVisibility: UInt8, Hashable, Sendable {
    case generic
    case full
    case redacted
}

/// The App Group record a Live Activity's view reads (ports model `Record`, `World.swift`, G9;
/// §13.4). Public so the app target's `ActivityKit` and record-store adapters can share it.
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
    /// The card's words when `label` is too long for it (model or cut at a word); nil when the
    /// label fits or is redacted, exactly as `label`.
    public var shortLabel: String? = nil
    /// The replacing countdown's end on a replaced countdown's record while its pushed card waits
    /// to be moved (`CountdownActivityRecord.end`); nil on every other record.
    public var shownEndServerMs: UInt64? = nil
    /// Who the card is from (photo or initial, group, and whether it shows only unlocked); nil
    /// exactly when the words are not shown.
    public var face: CountdownRecordFace? = nil
    /// When the countdown is over, server ms: its card's own end (zero, then the 15 minutes of
    /// "Now"). Past it, Plain and the notification extension delete the record at their next run
    /// (privacy policy; countdown-card-closed). Nil on records written before ends were kept.
    /// Not compared by `matchesIgnoringRev`: it never changes what a card draws.
    public var overServerMs: UInt64? = nil
    /// The sender's account ID (lower-case UUID): the extension removes a countdown its sender
    /// replaced (a newer one from them in the chat). Not compared by `matchesIgnoringRev`.
    public var senderID: String? = nil
    /// The +5 pushes already counted into `overServerMs` (their row seq), so a push delivered
    /// twice moves the end once. Not compared by `matchesIgnoringRev`.
    public var extendSeqs: [UInt64] = []
    /// Written by the notification extension (Plain's own writes clear it): Plain keeps such a
    /// record it has not been able to read yet (no fold, no stop, no full read of its queue since
    /// it first saw it), as its push-to-start card can come before the message. Not compared by
    /// `matchesIgnoringRev`.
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

    /// Compares every displayed field ignoring `rev` (ports model `Derived.recordMatches`,
    /// `Derived.swift`; §13.4 redraw rule). `offsetToleranceMs` allows ignoring sub-threshold clock
    /// jitter (0 for exact model equality; `dueWindowMs` in the pass per §13.4's 2 s rule).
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

/// A card photo's source: `id` names the photo (its SHA-256, hex, as `ProfilePhotoFile.id`) and
/// `source` is the path of the file where this phone holds it, for the record writer to make the card's thumbnail.
/// Equal by `id` only: a record read back from the App Group has no source, and the same photo
/// must not look changed (that would rewrite the record on every pass).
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

/// Content state carried by a Live Activity (ports model `Content` minus server-only `end`,
/// `World.swift`; §13.4). Public for the app target's `ActivityKit` adapter.
public struct CountdownCardContent: Hashable, Sendable {
    public var endServerMs: UInt64
    public var zero: Bool
    public var stamp: Int64
    /// The countdown the card shows when it is not the one it started for (`ContentState.k`):
    /// set when a sender's replace moved the card in place (owner, 2026-12-15); nil otherwise.
    /// Every update of the card carries it on, so the card never falls back to its first key.
    public var shownKey: String?

    public init(endServerMs: UInt64, zero: Bool, stamp: Int64, shownKey: String? = nil) {
        self.endServerMs = endServerMs
        self.zero = zero
        self.stamp = stamp
        self.shownKey = shownKey
    }
}

/// Snapshot of one live ActivityKit card (ports model `Card` non-ghost fields, `World.swift`;
/// §13.4). Public for the app target's `ActivityKit` adapter.
public struct CountdownCardSnapshot: Hashable, Sendable {
    public var id: String
    /// The countdown the card shows now (`ContentState.k ?? attributes.c`): every rule that maps
    /// a card to its countdown reads this.
    public var key: String
    /// The countdown the card was started for (`attributes.c`); differs from `key` only on a card
    /// moved in place by a replace.
    public var startKey: String
    public var accountTag: String?
    public var isPushed: Bool
    /// Start intent id parsed from a local card's `attributes.o` (`"l.<id>"`), or `nil` for pushed
    /// cards and cards without a local origin (§13.4, G13).
    public var localStartIntentID: String?
    public var content: CountdownCardContent
    /// Newest stamp ActivityKit applied (model `Card.stamp`).
    public var appliedStamp: Int64
    /// Wall-clock `staleDate` currently on the card, ms (model `Card.staleWall`).
    public var staleWallMs: UInt64?
    /// Last App Group record drawn by the card (`nil` represents generic / no record).
    public var drawn: CountdownRecordContent?
    /// Wall-clock moment of the last draw, ms.
    public var drawnWallMs: UInt64?
    /// Whether the card was already stale when last drawn.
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

/// Timing and capacity bounds for the pure decision core (ports model `Config` timing fields,
/// `World.swift`, plus multi-countdown limits from `CountdownChoices`; §13.3, §13.4, §13.6, §13.7).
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
    /// Maximum time an ordinary runner effect op waits for `CountdownEffectLock` before deferring
    /// the key to the next trigger (F9).
    public var ordinaryEffectLockDeadlineMs: UInt64
    /// Minimum next-moment interval for a late-grace reminder replace (§13.3 step 4; defaults to
    /// `dueWindowMs`, decoupled so whole-tick differential testing can vary tolerance independently).
    public var lateGraceStepMs: UInt64
    /// Minimum work steps per serial pass before yielding to a continuation pass.
    public var minPassSteps: Int
    /// Per-key work steps per serial pass before yielding to a continuation pass.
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

/// How a reminder removal is recorded when read back (ports model `Readback`, `Effects.swift`;
/// §13.3 step 1).
enum CountdownReadback: Hashable, Sendable {
    /// Consumed when fired evidence holds (delivered row, fire moment past, or fired during call),
    /// else none.
    case fired
    /// Consumed whatever the read-back says (late grace, NSE mark, already consumed or rung).
    case consumed
    /// Consumed only if it rang (delivered row present), else none (a stored +5 made it early).
    case rang
}

/// Why no request may be pending, or why the pending one goes (ports model `Removal`,
/// `Effects.swift`; §13.3 steps 1, 2, 4; §13.7; sign-out).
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
    /// A due (or clockless) request with words while the message is hidden (§13.3 step 2).
    case hiddenDue
    /// Words would show while the message is hidden: Hide acts at once (§13.9, R4).
    case words
    /// A stored +5 makes it ring before the end (inside the due window too; §13.3 step 4).
    case early
    /// The removal half of a replace (§13.3 step 4, including the late grace's next moment).
    case replace

    /// Ports model `Removal.readback` (`Effects.swift`, §13.3 step 1).
    var readback: CountdownReadback {
        switch self {
        case .nseMark, .consumed, .rang, .pastGrace: .consumed
        case .early: .rang
        default: .fired
        }
    }

    /// Whether the delivered row goes with the request (ports model `Removal.row`, `Effects.swift`).
    var removesRow: Bool {
        switch self {
        case .notSignedIn, .consumed, .rang, .early, .words, .replace: false
        default: true
        }
    }

    /// Ports model `Removal.rule` (`Effects.swift`).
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

    /// Tag for the post-add check right after an add returns (ports model `Removal.afterAddRule`,
    /// `Effects.swift`; §13.3 "checks the mark again after the add returns").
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

/// The reminder's durable local state (ports model `Rem`, `World.swift`; §13.3, G13).
public enum CountdownRemState: Hashable, Sendable {
    case none
    case arming(fireServerMs: UInt64)
    case armed
    case removing(decidedConsumed: Bool)
    case consumed
}

/// A removal Plain makes at once, without the effect lock (ports model `AtOnce`, `Effects.swift`;
/// §13.9).
struct CountdownAtOnce: Hashable, Sendable {
    var key: String
    var why: CountdownRemoval
    var request: Bool
    var row: Bool
}

/// Snapshot of one pending local notification request (ports model `Request` non-ghost fields,
/// `World.swift`; §13.3).
public struct CountdownRequestSnapshot: Hashable, Sendable {
    public var id: String
    public var key: String
    /// Parsed account tag (`nil` for legacy 2-part `countdown.<key>`).
    public var accountTag: String?
    /// Trigger's next fire date on this phone's wall clock, ms.
    public var fireWallMs: UInt64
    /// Countdown end in server time that Plain computed this add for (`userInfo[endKey]`).
    public var endServerMs: UInt64
    public var redacted: Bool
    /// True when the fire moment is inside the 2 s due window (model `Request.dueOpen`).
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

/// Snapshot of one delivered countdown reminder row (ports model `Phone.deliveredRow` + `deliveredEnd`
/// and delivered body for lead ruling 2026-12-13 #2; §13.3).
public struct CountdownDeliveredRowSnapshot: Hashable, Sendable {
    public var id: String
    public var key: String
    /// Parsed account tag (`nil` for legacy 2-part `countdown.<key>`).
    public var accountTag: String?
    public var words: CountdownWordsVisibility
    /// End time in server ms carried in the delivered row's `userInfo` (0 if absent).
    public var endServerMs: UInt64
    /// Delivered notification body text (used for `edit.deliveredRowGoes`, lead ruling #2).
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

/// In-flight notification calls for one key (ports model `Phone.nCalls` + `nseRemovalAt` queries,
/// `World.swift` & `Effects.swift`).
public struct CountdownInFlightNotifications: Hashable, Sendable {
    /// An add call is queued with iOS (and not yet applied).
    public var hasAddInFlight: Bool
    /// An unredacted add call is queued with iOS with no removal queued after it.
    public var hasUnredactedAddInFlight: Bool
    /// A removal call (app or NSE) is submitted and not yet applied (model `Phone.removalInFlight`).
    public var hasRemovalInFlight: Bool
    /// The most recently submitted notification call for this key is a removal.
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

/// Durable delivery status of a drained countdown action (model `Action.Sent`, `World.swift:498`).
public enum CountdownActionSentState: Hashable, Sendable {
    case queued
    case inFlight
    case sent(seq: UInt64)
    case refused
    case dropped
    case ignored
}

/// Derived outcome of a drained countdown action (model `Outcome`, `World.swift:510`).
/// Never persisted; always computed at read time from `sentState` and the fold (`Derived.swift:55-76`).
public enum CountdownActionOutcome: UInt8, Hashable, Sendable {
    case pending
    case landed
    case refused
    case droppedLate
    case ignored
}

/// One drained answer action in the per-account action log (model `Action`, `World.swift:496-508`).
public struct CountdownActionRecord: Hashable, Sendable {
    public var lc: Int64
    public var key: String
    /// Client ID of the reaction event sent for this action (empty when unassigned or ignored).
    public var clientID: String
    public var value: CountdownJournalAnswer
    /// Sampled server-time moment of the tap in ms, or `nil` when unsampled (G2).
    public var momentServerMs: UInt64?
    public var sentState: CountdownActionSentState
    /// Plain reaction made while this phone showed the countdown ended: not L while pending.
    public var postEnd: Bool
    /// Made from a notification on a countdown this phone did not hold yet.
    public var unread: Bool
    /// Made from a delivered reminder row's notification action (§13.7).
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

/// Durable suppression cut recorded for a countdown key (G11, l3b-design-plan §3.1).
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

/// Provenance of the answer returned by `CountdownOrder.effective` or `CountdownOrder.selection`
/// (model `World.Source`, `Derived.swift:93`).
public enum CountdownEffectiveSource: Hashable, Sendable {
    case none
    case action(lc: Int64)
    case fold(seq: UInt64, fromThisDevice: Bool, lc: Int64?)
    case tap(lc: Int64)
}

/// Pure fold facts consumed by `CountdownOrder` derivations (model `Fold` + stored self-copies,
/// `World.swift:412-433`, `Derived.swift:55-137`).
public struct CountdownOrderFold: Hashable, Sendable {
    /// Metadata of the signed-in account's newest counted reaction in the fold (including a plain
    /// reaction whose `answer` is `.none`, so `.fold(seq:...)` stays intact; `Derived.swift:111-112`).
    public struct OwnAnswer: Hashable, Sendable {
        public var answer: CountdownJournalAnswer
        public var seq: UInt64
        public var atServerMs: UInt64
        public var fromThisDevice: Bool
        /// Local `lc` when `fromThisDevice == true` and matched to a local action; `nil` otherwise.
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
    /// Client IDs of reaction events authored by this device whose self-copy is stored locally.
    public var storedOwnEventClientIDs: Set<String>
    /// Client IDs of reaction events counted by the fold (`CountdownTimeline.State.countedClientIDs`).
    public var countedOwnEventClientIDs: Set<String>
    /// Server `seq`s of events stored locally on this phone (for `.sent(seq)` self-copy lookup).
    public var storedEventSeqs: Set<UInt64>
    /// Server `seq`s of events counted by the fold (for `.sent(seq)` self-copy lookup).
    public var countedEventSeqs: Set<UInt64>
    /// Signed-in account's newest counted reaction in the fold, if any.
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

    /// Builds a `CountdownOrderFold` from `MessagesCore.CountdownTimeline.State` and the local
    /// device's action log, matching `ownAnswerMeta.clientID` back to its local `lc`.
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

/// Raw per-key journal, action log, cut, and fold metadata consumed by `CountdownEffects` via
/// `CountdownOrder` instead of pre-computed stub answers/suppression flags.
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

    /// Convenience builder for synthetic unit-test folds without raw SQLite rows, deriving
    /// `effective`, `selection`, and `lifted` strictly through `CountdownOrder`.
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

/// Durable + derived local state for one countdown key (ports non-ghost `Phone` fields,
/// `World.swift`; §13.3, §13.4, §13.7).
public struct CountdownLocalState: Hashable, Sendable {
    public var rem: CountdownRemState
    public var remFireServerMs: UInt64?
    public var remRedacted: Bool
    public var verificationEndServerMs: UInt64?
    /// Local stop order number (`lc`) set by a Can't tap (model `Phone.stopLc`, §13.7).
    /// Always kept in lockstep with `stopMark` (`stopMark == (stopLc != nil)`, lead ruling Q8).
    public var stopLc: Int64? {
        didSet {
            let active = (stopLc != nil)
            if stopMark != active { stopMark = active }
        }
    }
    /// Local stop mark, kept in lockstep with `stopLc != nil` (lead ruling Q8).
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
    /// L3 NSE durable removal mark (real input field; caller sets `false` in L2 until L3).
    public var nseMark: Bool
    public var seenCardIDs: [String]
    public var seenBoot: Int64
    /// Per card ID, the `nextLc` watermark when Plain first saw the card (§13.4 row 8;
    /// model `Card.seenLc`).
    public var seenLcByCardID: [String: Int64]
    /// Boot session in which a seen card vanished without Plain's own end (§13.4 rows 11–12).
    public var goneBoot: Int64?
    public var endingCardIDs: [String]
    public var verifiedCardIDs: [String]
    public var startIntentCardID: String?
    public var deliveredEndServerMs: UInt64?
    public var chatOpened: Bool
    public var rowAnsweredNothing: Bool
    /// Highest Can't tap `lc` whose reminder-removal result has already been applied to `rem`
    /// (idempotent completion marker for F14 crash replay before `reconciled`).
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

/// Pending Can't reminder-removal evidence read from an undrained `.tap(.out)` journal entry,
/// replayed before ordinary missing-request reconciliation (F14).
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

/// Shared fold + display facts for one countdown (ports model `Fold` + account settings + sender
/// phone fields, `World.swift`, `Derived.swift`; §13.1, §13.2, §13.6).
public struct CountdownFoldSnapshot: Hashable, Sendable {
    /// Ports model `CState` (`World.swift`).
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
    /// Chat history gap (§5.3, L3 input field; caller sets `false` until L3).
    public var historyIncomplete: Bool
    /// Raw L3b order state (journal, actions, `cutLc`, fold metadata). `CountdownEffects` derives
    /// `effective`, `selection`, and `lifted` exclusively through `CountdownOrder`.
    public var orderState: CountdownOrderState
    /// The Live Activity's words when `label` is too long for it: the on-device model's short
    /// text if this phone made one for these words, else `label` cut at a word. Nil when the
    /// label fits (owner, 2026-12-14).
    public var shortLabel: String? = nil
    /// The key of the sender's next countdown in this chat: the one that replaced it (`state ==
    /// .replaced`), or one that came after it ended or was cancelled, so this one's Live Activity
    /// changes in place to that one (owner, 2026-12-15; after zero: TestFlight b84). Nil when
    /// none came. An unsent one keeps it so a chain reads through it, but hands no card on
    /// (`CountdownEffects.superseded`).
    public var replacedByKey: String? = nil
    /// The sender's profile photo as the chat shows it (the signed-in account's own for one's own
    /// countdown); nil with none. Set by the facts reader from the photos the chat shows.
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

/// Environment + phone-level inputs for one decision pass (ports phone-level `Phone` fields,
/// `World.swift`, `Derived.swift`; §13.3, §13.4, §13.6, G2).
public struct CountdownPhoneContext: Hashable, Sendable {
    /// Account tag of the signed-in account (`nil` when signed out).
    public var signedInAccountTag: String?
    /// Account tag whose sign-out cleanup intent is currently open (`nil` when none).
    public var signOutOpenForAccountTag: String?
    /// Monotonic server now in ms, or `nil` before the first server sample this boot (G2).
    public var serverNowMs: UInt64?
    /// Wall clock now in ms (used only for clock offset, `staleDate`, and local card start stamp).
    public var wallNowMs: UInt64
    /// Current OS boot session (per-boot `goneBoot` and `seenBoot`, §13.4 rows 11–12).
    public var bootSession: Int64
    public var isForeground: Bool
    /// First-unlock status for App Group readability (L3 input field; caller sets `true` in L2).
    public var unlocked: Bool
    public var notifAuth: Bool
    public var laAuth: Bool
    /// Lock Screen preview setting (`Show Previews == .always`, §14.8 R17).
    public var showPreviewsAlways: Bool
    /// `Show Previews == .whenAuthenticated` (iOS's default on a Face ID iPhone): the card gets
    /// the words, marked to show only while the phone is unlocked.
    public var showPreviewsWhenUnlocked: Bool = false
    public var startRefused: Bool
    /// Highest `lc` of a queue read attempt that finished or timed out (model `Phone.readLc`,
    /// `World.swift:790`; gates journal `.tap` draining in `Reducer.swift:160`).
    public var readLc: Int64
    /// Highest `lc` of a queue read that reached the head (model `Phone.fullReadLc`,
    /// `World.swift:792`; gates §13.4 row 8 in `Effects.swift:208`).
    public var fullReadLc: Int64
    /// Next `lc` to be assigned in the intake journal (model `Phone.nextLc`, `World.swift:739`;
    /// stamped as `seenLc` when a card is first seen in `Reducer.swift:130`).
    public var nextLc: Int64
    public var openConversationID: String?
    /// Engine session/store/token epoch at snapshot time so mutating ops drop or undo across
    /// account switches and re-enrollments (B2).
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

/// Full per-key snapshot bundle passed into `CountdownEffects`.
struct CountdownKeyInput: Hashable, Sendable {
    var key: String
    var fold: CountdownFoldSnapshot?
    var local: CountdownLocalState = CountdownLocalState()
    var pendingRequest: CountdownRequestSnapshot?
    var deliveredRow: CountdownDeliveredRowSnapshot?
    var liveCards: [CountdownCardSnapshot] = []
    var record: CountdownRecordContent?
    var inFlightNotifications: CountdownInFlightNotifications = CountdownInFlightNotifications()
    /// True when an add op's callback arrived and its post-add check has not yet run (model
    /// `callbackPending(p, add: true)`).
    var addCallbackPending: Bool = false
    /// Live card IDs that must be redrawn once on the first pass after launch or a failed redraw
    /// (model `Phone.redrawPending`, §13.4 row 4).
    var redrawPendingCardIDs: Set<String> = []
    /// True when the signed-in account has left this countdown's conversation, even when the
    /// countdown message itself is not held on this phone (§13.4 row 8left, lead ruling 2026-12-13).
    var conversationLeft: Bool = false
    /// True when this countdown's conversation (or message) was deleted in durable state, even when
    /// its fold is no longer held (`13.4#7`, model `Derived.answerable` `!f.deleted`).
    var conversationDeleted: Bool = false
    /// True when this countdown's sender is blocked in durable state, even when its fold is no
    /// longer held (`13.4#7`, model `Derived.answerable` `!blocked`).
    var senderBlocked: Bool = false
    /// On a replaced countdown: its card that goes to the countdown that replaced it, so it is
    /// not ended here (`CountdownEffects.handoff`; owner, 2026-12-15).
    var handoffCardID: String? = nil
    /// On a replaced countdown whose pushed card waits for its server's move: the replacing
    /// countdown's fold, which this key's record shows meanwhile, so the card's words, tap and
    /// buttons are already the new countdown's (only its time waits for the push).
    var recordFold: CountdownFoldSnapshot? = nil
    /// The `nextLc` when Plain first saw this key's extension record with no fold (runner memory,
    /// not stored: after a relaunch it is seen anew): the record is kept until a full read of the
    /// queue reaches past it (`CountdownEffects.keepsUnreadRecord`).
    var recordSeenLc: Int64? = nil
    /// On the countdown that replaced another: that one's card, which changes in place to this
    /// one instead of a new card starting (`CountdownEffects.handoff`): Plain moves a local one,
    /// the server a pushed one.
    var inheritedCard: CountdownCardSnapshot? = nil
    /// On a countdown past zero whose sender's later countdown in this chat (any of
    /// the chain) shows a card now, one its own rules keep or one handed to it: this one's card
    /// ends at once, not at settle, so the chat shows one card per sender (TestFlight b84). Set
    /// only once that card is there, so a later countdown that cannot have one leaves this
    /// card as it was.
    var successorHasCard: Bool = false
}

/// What the countdown's effects on a phone should be now (ports model `Desired`, `Effects.swift`;
/// §13.3, §13.4).
struct CountdownDesired: Hashable, Sendable {
    /// Ports model `Desired.Request` (`Effects.swift`).
    enum Request: Hashable, Sendable {
        /// None may be pending. `atOnce`: a running Plain removes a pending one without the lock.
        case none(CountdownRemoval, atOnce: Bool)
        /// One ringing at the end with these words; `late`: inside the late grace (next moment).
        case ring(redacted: Bool, late: Bool)
        /// No clock sample yet (G2): pending stays and nothing is added; hidden words still go.
        case unknown(redacted: Bool)
    }

    /// Ports model `Desired.CardEnd` (`Effects.swift`).
    struct CardEnd: Hashable, Sendable {
        var id: String
        var rule: String
    }

    var request: Request = .unknown(redacted: false)
    /// An add may be made when none is pending: Armable, record `.none`, no mark, within budget.
    var add: Bool = false
    /// The delivered row goes by this rule (`nil`: it may stay).
    var rowGoesRule: String?
    /// Cards Plain ends, in §13.4 step 3 order, each with its rule tag.
    var ends: [CardEnd] = []
    /// The App Group record is needed (a card is live or starts).
    var needRecord: Bool = false
    /// A local card starts (§13.4 row 2).
    var start: Bool = false
    /// The replaced countdown's local card changes in place to this one (owner, 2026-12-15).
    var retarget: CountdownCardSnapshot?
}

/// What a trigger runs of the diff (ports model `Scope`, `Effects.swift`).
enum CountdownScope: Hashable, Sendable {
    /// The serial queue's pass: everything, in the order of §13.3 and §13.4.
    case pass
    /// Before the journal: removals owed at once, a sign-out's and a stop's open intents.
    case first
    /// A stop's open intents only (fast path; with `.owned`, its deadline).
    case stop
    /// Removals a running Plain owes at once, without the lock (§13.9).
    case atOnce
    /// A tap's or Hide's redraw (§13.7): a card that does not draw the current record.
    case redraw
}

/// How far an at-once removal reaches (ports model `Reach`, `Effects.swift`).
enum CountdownReach: Hashable, Sendable {
    /// A request iOS holds (after any event; an add's second check).
    case pending
    /// Also an add on its way and a delivered row alone (person's action ending Wants, stop).
    case owned
    /// Hide: words (request, in-flight add, or row with words) as `owned`, the rest as `pending`.
    case hide
}

/// Payload to schedule a local countdown reminder notification (§13.3 steps 3–4).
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

/// Outside call to execute under the effect lock (ports model `Op.Kind`, `World.swift`; G13).
enum CountdownOpKind: Hashable, Sendable {
    case remAdd(CountdownReminderPayload)
    case remRemove(key: String, id: String, readback: CountdownReadback, stop: Bool, delivered: Bool, andThen: CountdownReminderPayload?)
    case rowRemove(key: String, id: String)
    case cardEnd(key: String, cardID: String, stop: Bool)
    case cardStart(key: String, endServerMs: UInt64, staleWallMs: UInt64, verificationStamp: Int64)
    case cardRedraw(key: String, cardID: String, content: CountdownCardContent, stamp: Int64, staleWallMs: UInt64)
    /// The card of `fromKey` (replaced) changes in place to `key`, the countdown that replaced it.
    case cardRetarget(key: String, fromKey: String, cardID: String)
}

/// Next unit of effect work returned by the pure diff (ports effects cases of model `Work`,
/// `Reducer.swift` & `Effects.swift`; G14).
enum CountdownWork: Hashable, Sendable {
    case now(CountdownAtOnce)
    case begin(CountdownOpKind, rule: String)
    case writeRecord(key: String, content: CountdownRecordContent)
    case deleteRecord(key: String)
}

/// Read-back result of a notification add or removal call (ports model `CallResult`,
/// `Effects.swift`; §13.3 step 1, G13).
enum CountdownCallResult: Hashable, Sendable {
    case added(pending: Bool, failed: Bool, fired: Bool)
    case removed(CountdownReadback, fired: Bool, rang: Bool)
}

/// Output of resolving open intents against the system's lists (ports model `Reducer.reconciled`,
/// `Reducer.swift`; G13).
struct CountdownReconcileOutput: Hashable, Sendable {
    var local: CountdownLocalState
    var changed: Bool
    var rulesHit: [String]
}
