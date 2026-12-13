// The countdown model: an executable, pure model of the phone side of §13 of
// docs/research/chat-timer-plan.md (the answer, the reminder, the Live Activity, the buttons), with
// just enough of the server (§13.5) to produce its pushes. No UIKit, ActivityKit,
// UserNotifications, files or network: states, events, one reducer (Reducer.swift), and every
// outside effect as a recorded intent (G13). The explorer (Explorer.swift) runs the properties
// (Properties.swift) over every interleaving of events to a bounded depth, and over long random
// walks. The plan's §13 and §14 follow this model; where they disagree, the model is the source.
//
// Time is whole ticks of server time. One countdown, key `c`, sent by account S to a chat with
// account R, who has two phones. Phone 0 and phone 1 are the same code. With `senderPhone`, S's
// sending phone is modelled too (SenderPhone): its provisional card, the send's acceptance or
// failure, its own reminder naming who is in, and its view of R's answer (an observer).
//
// Processes: Plain's own computation takes no time; only a system call can stall. So while a
// process runs (Plain in the foreground or holding a background assertion, the NSE) and has work
// that is not a stalled call, time does not move. A process may be killed at any point, and
// Plain may be suspended when its assertion runs out (only while no step is half done).
//
// System calls (round 4): every call Plain makes is the system's once made. It waits in the
// system's queue for its subsystem (notifications: adds and removals; ActivityKit: starts, updates
// and ends), each applied in the order made, by its own event, whether or not the process that
// made it still lives. The process that made it waits for its callback; a killed process loses
// only that continuation, never the call. A removal reaches iOS within one tick (the plan's
// "milliseconds"); any other call may stall.

/// An answer value. `none` is a plain reaction or a reaction removal: it clears the answer.
enum Ans: UInt8, Hashable, Sendable, CustomStringConvertible {
    case none, inn, late, cant
    var description: String { ["none", "in", "late", "cant"][Int(rawValue)] }
    var isInOrLate: Bool { self == .inn || self == .late }
}

/// The account a phone is signed in as. `other` is a second account on the same phone.
enum Acct: UInt8, Hashable, Sendable, CustomStringConvertible {
    case none, r, other
    var description: String { ["none", "R", "other"][Int(rawValue)] }
}

/// The bounds of one exploration. Durations are ticks; the plan's values are in comments.
struct Config: Hashable, Sendable {
    var duration = 3          // the countdown's duration (60 s to 4 h)
    var extendBy = 2          // +5 min
    var maxExtensions = 1     // 3 in the plan; 1 keeps the space small, the rule is the same
    var settleAfter = 3       // settle = end + 15 min
    var grace = 2             // messagesCountdownLateReminderGrace, 60 s
    var minLeadReminder = 1   // Armable: at least 5 s left
    var minLeadCard = 1       // CardStartable: at least 30 s left
    var maxTime = 7           // the last tick explored
    var tierB = true          // the server starts a pushed card (tier B)
    /// Device check C14 (f): a push-to-start delivered after the channel's stored message
    /// receives that stored message (its end). Explored both ways.
    var lateStartGetsStoredEnd = true
    /// Two phones of account R; phone 1 may be limited to answering (see `phoneOneFull`).
    var phoneOneFull = true
    var families: Set<Family> = Set(Family.allCases)
    var budget = Budget()
    /// Narrower alphabets for the bounded search (the random walks use everything).
    var senderEvents: Set<SenderEvent> = Set(SenderEvent.allCases)
    var tapValues: [Ans] = [.inn, .cant, .none]
    /// Each stored event may reach a phone on its own, in any order; else only queue reads.
    var individualDelivery = true
    /// S's sending phone takes part: the send is accepted or fails, after its provisional card.
    var senderPhone = false
    /// The countdown message fails its shape check (void, §13.1): no effects anywhere.
    var voidCountdown = false
    /// Account-level membership events (leave, rejoin, Delete Conversation) the search may use.
    var memberEvents: Set<MemberEvent> = Set(MemberEvent.allCases)
    /// A push-to-start for a countdown this phone never holds reaches each phone (§13.4 row 8, L9).
    var strayStart = false
    /// R5 design (b), owner 2026-12-11 ("after a Can't, no card may appear"): a Can't is taken only
    /// once no local card start is in flight (it waits for the start to land: `request` returns
    /// with the card), and its first step ends every card of the countdown, like its first removal.
    /// False is the round-4 design, kept to show the property failing on it.
    var cantWaitsForStarts = true
    /// L7, L8 (round 8, lead 2026-12-11): a modified sender's client whose server part disagrees
    /// with the encrypted part. Nil: they agree (every other scenario). Explored in its own small
    /// configuration beside the main ones, never multiplied into them. (A countdown with no server
    /// part at all is tier A for everyone: the tier A scenarios.)
    var modified: Modified? = nil

    /// The server part's end minus the encrypted end (L8).
    var serverEndDelta: Int { if case .serverEnd(let d)? = modified { d } else { 0 } }
}

enum Modified: Hashable, Sendable {
    /// The sender's changes (an extension, a cancel, a replacement) carry no server part (L7): the
    /// server's row and channel never see them.
    case encryptedOnlyChanges
    /// The countdown's server part names another end than the encrypted one (L8).
    case serverEnd(Int)
}

enum MemberEvent: Int, CaseIterable, Hashable, Sendable { case leave, rejoin, deleteConversation, historyGap }

/// The sender's own changes. `leave`, `rejoin` and `blockR` need S's phone (`senderPhone`).
enum SenderEvent: Int, CaseIterable, Hashable, Sendable { case extend, cancel, unsend, replace, deleted, leave, rejoin, blockR }

/// How many times an event family may happen in one trace (keeps the space finite).
struct Budget: Hashable, Sendable {
    var taps = 2
    var senderChanges = 2
    var crashes = 1
    var reboots = 1
    var samples = 2
    var wallJumps = 1
    var hides = 1
    var signOuts = 1
    var blocks = 1
    var mutes = 1
    var swipes = 1
    var drops = 1
    var refusals = 1
    var nse = 2
    var failures = 1
    var membership = 1
    var suspends = 1
    var auth = 1

    func limit(_ f: Family) -> Int {
        switch f {
        case .tap: taps
        case .sender: senderChanges
        case .crash: crashes
        case .reboot: reboots
        case .sample: samples
        case .wallJump: wallJumps
        case .hide: hides
        case .signOut: signOuts
        case .block: blocks
        case .mute: mutes
        case .swipe: swipes
        case .drop: drops
        case .refuse: refusals
        case .nse: nse
        case .fail: failures
        case .member: membership
        case .suspend: suspends
        case .auth: auth
        default: Int.max
        }
    }
}

/// Event families: what a scenario allows, and what a budget counts.
enum Family: Int, CaseIterable, Hashable, Sendable {
    case tick, sender, deliver, start, content, tap, appStep, fast, nse, dispatch, refuse, fire,
         swipe, drop, crash, launch, background, reboot, unlock, sample, wallJump, hide, signOut,
         block, mute, send, member, fail, suspend, auth, sphone
}

/// Every event the world can take. Phone events carry the phone's index.
enum Ev: Hashable, Sendable, CustomStringConvertible {
    case tick
    case extend, cancel, unsend, replace, senderDeleted
    case deliver(Int, Int)          // the phone's queue read stores server event `seq`
    case readStart(Int)             // round 9: a queue read to the head starts (it takes an lc and the log's head now)
    case queueRead(Int)             // the read in flight reaches its head: stores the events up to it
    case deliverStart(Int)          // the push-to-start reaches the phone
    case deliverContent(Int, Int)   // channel content `index` reaches the phone's pushed card
    case tap(Int, Ans)              // In, Late, Can't, or a plain reaction (none)
    case notifTap(Int, Ans)         // round 9: an In, Late or Can't on the delivered reminder's row
    case dueWindow(Int)             // round 9: the pending request's fire moment is now 2 s or less ahead (§13.3 "due")
    case appStep(Int)               // the serial queue runs one step
    case fastStep(Int)              // a tap's fast path runs one step (needs the effect lock)
    case fastDeadline(Int)          // the stop's fast path gives up waiting for the lock
    case nsePush(Int, Int)          // the message push of change `seq` starts the NSE (it reads the record)
    case nseStep(Int)               // the NSE's next step: first removal, mark, second removal under the lock
    case nseDeadline(Int)           // the NSE removes at its deadline, without the lock
    case nseKill(Int)               // the system kills the NSE between any two steps
    case nApply(Int)                // iOS applies the oldest notification call of phone p (add or removal)
    case aApply(Int)                // ActivityKit applies the oldest card call of phone p (start, update, end)
    case nseApply(Int)              // iOS applies the NSE's removal
    case readTimeout(Int)           // a button's queue read gives up at `replyWait` (offline): the tap is validated locally
    case deliverStray(Int)          // a push-to-start for a countdown this phone never holds arrives
    case senderLeave, senderRejoin  // S leaves (or is removed from) the chat, S rejoins
    case sBlock                     // S blocks R
    case dispatch(Int)              // the outbox sends its oldest queued action (it leaves on the wire)
    /// The server takes the oldest request of phone p on the wire, whether or not the process that
    /// sent it still runs: accepted (stored, or answered with the copy it has) or refused; its
    /// reply reaches the outbox, or is lost (then the outbox sends the action again).
    case serverTake(Int, accepted: Bool, replyLost: Bool)
    case takeTap(Int)               // Plain takes the oldest tap that waited for a local start (design b)
    case fire(Int)                  // iOS fires the pending reminder
    case swipe(Int, Int)            // the person (or iOS) removes a card: phone, card id
    case dropRequest(Int)           // iOS drops the pending request
    case crash(Int)                 // the app process dies (extensions are separate)
    case launch(Int)                // the app comes to the foreground (launching if dead)
    case background(Int)            // the app goes to the background
    case reboot(Int)
    case unlock(Int)                // the first unlock after a boot (App Group readable)
    case sample(Int, Int)           // a server-time sample: the phone's projection error
    case wallJump(Int, Int)         // the wall clock is set by hand
    case hide(Int), unhide(Int)
    case signOut(Int), signIn(Int, Acct)
    case block(Int), unblock(Int)
    case mute(Int)
    case sendAccepted               // the server accepts S's countdown (S's phone: provisional until then)
    case sendFailed                 // S's send fails for good
    case member(MemberEvent, Int)   // R leaves, rejoins, deletes the conversation (from phone p), or
                                    // phone p's history of the chat becomes incomplete
    case callFails(Int, Bool)       // the oldest call of phone p fails (true: a card call; false: an add)
    case crashAfterFirstRemoval(Int) // a Can't tap's process dies right after its first removal call
    case suspend(Int)               // Plain's background assertion runs out: suspended
    case notifications(Int, Bool)   // the person turns notifications for Plain off or on
    case liveActivities(Int, Bool)  // the person turns Live Activities for Plain off or on
    case sStep                      // S's phone: one step of its queue
    case sFire                      // S's phone: its reminder fires
    case sCrash, sLaunch            // S's phone: Plain killed, Plain opened
    case sRead                      // S's phone: a queue read to the head
    case chatOpen(Int)              // the person opens the chat
    case readThenCrash(Int)         // Plain reads to the head and is killed before its removal
    /// A trace marker: everything pending ran to the end (`World.completed`).
    case settled

    var family: Family {
        switch self {
        case .settled: .appStep
        case .tick: .tick
        case .extend, .cancel, .unsend, .replace, .senderDeleted: .sender
        case .deliver, .queueRead, .readStart: .deliver
        case .deliverStart: .start
        case .deliverContent: .content
        case .tap, .notifTap: .tap
        case .dueWindow: .fire
        case .appStep: .appStep
        case .fastStep, .fastDeadline: .fast
        case .nsePush, .nseStep, .nseDeadline: .nse
        case .nseKill: .crash
        case .nApply, .aApply, .nseApply: .tick
        case .readTimeout: .deliver
        case .takeTap: .appStep
        case .deliverStray: .start
        case .senderLeave, .senderRejoin, .sBlock: .sender
        case .dispatch: .dispatch
        case .serverTake(_, let accepted, let lost): lost ? .fail : accepted ? .dispatch : .refuse
        case .fire: .fire
        case .swipe: .swipe
        case .dropRequest: .drop
        case .crash: .crash
        case .launch: .launch
        case .background: .background
        case .reboot: .reboot
        case .unlock: .unlock
        case .sample: .sample
        case .wallJump: .wallJump
        case .hide, .unhide: .hide
        case .signOut, .signIn: .signOut
        case .block, .unblock: .block
        case .mute: .mute
        case .sendAccepted, .sendFailed: .send
        case .member: .member
        case .callFails: .fail
        case .crashAfterFirstRemoval: .crash
        case .suspend: .suspend
        case .notifications, .liveActivities: .auth
        case .sStep, .sFire, .sCrash, .sLaunch, .sRead: .sphone
        case .chatOpen: .launch
        case .readThenCrash: .crash
        }
    }

    /// Only these count against the budget (the follow-up steps of a family do not).
    var counted: Bool {
        switch self {
        case .nseStep, .nseDeadline, .signIn, .unblock, .unhide, .settled, .sendAccepted, .sendFailed,
             .sStep, .sFire, .sLaunch, .sRead, .chatOpen, .nApply, .aApply, .nseApply, .readTimeout,
             .deliverStray, .takeTap, .dueWindow: false
        default: true
        }
    }

    var description: String {
        switch self {
        case .tick: "tick"
        case .extend: "sender +5"
        case .cancel: "sender cancel"
        case .unsend: "sender unsend"
        case .replace: "sender replaces"
        case .senderDeleted: "sender account deleted"
        case .deliver(let p, let s): "p\(p) stores seq \(s)"
        case .readStart(let p): "p\(p) queue read starts"
        case .queueRead(let p): "p\(p) queue read to head"
        case .deliverStart(let p): "p\(p) push-to-start arrives"
        case .deliverContent(let p, let i): "p\(p) channel content \(i) arrives"
        case .tap(let p, let a): "p\(p) taps \(a)"
        case .notifTap(let p, let a): "p\(p) taps \(a) on the reminder's row"
        case .dueWindow(let p): "p\(p) request enters its 2 s due window"
        case .appStep(let p): "p\(p) queue step"
        case .fastStep(let p): "p\(p) fast path step"
        case .fastDeadline(let p): "p\(p) fast path deadline"
        case .nsePush(let p, let s): "p\(p) NSE runs for seq \(s)"
        case .nseStep(let p): "p\(p) NSE removes under lock"
        case .nseDeadline(let p): "p\(p) NSE deadline removal"
        case .nseKill(let p): "p\(p) NSE killed"
        case .nApply(let p): "p\(p) iOS applies the oldest notification call"
        case .aApply(let p): "p\(p) ActivityKit applies the oldest card call"
        case .nseApply(let p): "p\(p) iOS applies the NSE's removal"
        case .readTimeout(let p): "p\(p) queue read times out (offline)"
        case .takeTap(let p): "p\(p) takes a tap that waited for a card start"
        case .deliverStray(let p): "p\(p) push-to-start for an unknown countdown arrives"
        case .senderLeave: "S leaves the chat"
        case .senderRejoin: "S rejoins the chat"
        case .sBlock: "S blocks R"
        case .dispatch(let p): "p\(p) outbox sends its oldest action"
        case .serverTake(let p, let ok, let lost): "server takes p\(p)'s request (\(ok ? "accepted" : "refused")\(lost ? ", reply lost" : ""))"
        case .fire(let p): "p\(p) reminder fires"
        case .swipe(let p, let c): "p\(p) card \(c) removed (swipe/system)"
        case .dropRequest(let p): "p\(p) iOS drops the request"
        case .crash(let p): "p\(p) app killed"
        case .launch(let p): "p\(p) app to foreground"
        case .background(let p): "p\(p) app to background"
        case .reboot(let p): "p\(p) reboot"
        case .unlock(let p): "p\(p) first unlock"
        case .sample(let p, let k): "p\(p) server-time sample, error \(k)"
        case .wallJump(let p, let d): "p\(p) wall clock moved \(d)"
        case .hide(let p): "p\(p) Hide"
        case .unhide(let p): "p\(p) unhide"
        case .signOut(let p): "p\(p) sign out"
        case .signIn(let p, let a): "p\(p) sign in as \(a)"
        case .block(let p): "p\(p) blocks the sender"
        case .unblock(let p): "p\(p) unblocks the sender"
        case .mute(let p): "p\(p) mutes the chat"
        case .settled: "(everything pending ran)"
        case .sendAccepted: "server accepts the send"
        case .sendFailed: "the send fails"
        case .member(let m, let p): ["p\(p): R leaves the chat", "p\(p): R rejoins", "p\(p): R deletes the conversation", "p\(p): history incomplete"][m.rawValue]
        case .callFails(let p, let card): "p\(p) \(card ? "card" : "add") call fails"
        case .crashAfterFirstRemoval(let p): "p\(p) taps cant, killed after the first removal"
        case .suspend(let p): "p\(p) suspended"
        case .notifications(let p, let on): "p\(p) notifications \(on ? "on" : "off")"
        case .liveActivities(let p, let on): "p\(p) Live Activities \(on ? "on" : "off")"
        case .sStep: "S queue step"
        case .sFire: "S reminder fires"
        case .sCrash: "S app killed"
        case .sLaunch: "S app opened"
        case .sRead: "S queue read to head"
        case .chatOpen(let p): "p\(p) opens the chat"
        case .readThenCrash(let p): "p\(p) reads to the head, killed before its removal"
        }
    }
}

// MARK: - Server

/// One event of the conversation, as the server stores it: `seq` is its index + 1, `at` its server time.
struct SEvent: Hashable, Sendable {
    enum Kind: Hashable, Sendable {
        case countdown, extend, cancel, unsend, replace
        case answer(Ans, phone: Int, lc: Int)
        /// R's membership (account-level, synced through the log): leave, rejoin, and a Delete
        /// Conversation whose `through_seq` covers the countdown.
        case leave, rejoin, deleteThrough
        /// Round 11: R's account settings that follow the account (§13.6, G11; Messages: a block
        /// list, the Hide marks and a chat's mute sync to every device of the account). Made on
        /// one phone, stored there at once, and reaching each other phone like any stored event.
        case block, unblock, hide, unhide, mute
        /// S's own membership: a leave (or removal) is a chat cut on S's devices that nothing
        /// lifts (R40); the countdown keeps running for the others (P16).
        case senderLeave, senderRejoin
    }
    var kind: Kind
    var at: Int
}

/// The countdown's shared state as one phone (or the server) folds it (§13.1, §13.2).
enum CState: UInt8, Hashable, Sendable { case running, cancelled, replaced, unsent }

struct Content: Hashable, Sendable {
    var e: Int
    var z: Bool
    var w: Int
    var end: Bool
}

/// The server: the conversation's log, the countdown's row (tier B) and its publisher.
struct Server: Hashable, Sendable {
    var now = 0
    var log: [SEvent] = [SEvent(kind: .countdown, at: 0)]
    /// Published contents in stamp order (§13.5 publisher step 1). Empty without tier B.
    var contents: [Content] = []
    var zeroFor: Int?
    var tornDown = false
    /// Per phone: the push-to-start is still in flight (never retried, §13.5 step 3).
    var startInFlight: [Bool] = [false, false]
    /// Per phone: channel contents not yet delivered (bit i = content i).
    var contentInFlight: [UInt32] = [0, 0]
    /// The countdown is accepted (readable by the recipients); `failed`: the send failed for good.
    var accepted = true
    var failed = false
    /// Per phone: a push-to-start for a countdown this phone never holds is in flight (`strayStart`).
    var strayInFlight: [Bool] = [false, false]
    /// Answer requests on the wire, in the order sent: immutable once sent (round 6).
    var wire: [WireReq] = []
    /// L7 (round 8): log entries that carry no server part (bit i = entry i): the row skips them.
    var encryptedOnly: UInt64 = 0

    /// The server's own row (§13.5): its server parts only, at the server part's end (L7, L8). The
    /// channel publishes this; phones fold the encrypted parts (`foldEvents` over every entry).
    func row(_ cfg: Config) -> Fold {
        foldEvents(log, stored: ((1 << UInt64(log.count)) - 1) & ~encryptedOnly, cfg, endDelta: cfg.serverEndDelta)
    }
}

/// One answer request on its way to the server: what the outbox sent, never rewritten.
struct WireReq: Hashable, Sendable {
    var phone: Int
    var lc: Int
    var value: Ans
}

/// The fold (§13.1, §13.2): one pure function of the stored events, in `seq` order.
struct Fold: Hashable, Sendable {
    var held = false
    var state = CState.running
    var end = 0
    var extensions = 0
    /// Account R's folded answer and where it came from.
    var answer = Ans.none
    var answerSeq: Int?
    var answerPhone = -1
    var answerLc = -1
    var answerAt = 0
    /// Answer events the fold counted (bit = seq).
    var counted: UInt64 = 0
    /// R is a member of the chat; `deleted`: a Delete Conversation covers the countdown;
    /// `leaves`: leaves stored (each one is a chat cut, G11); `void`: the message failed its check.
    var member = true
    var deleted = false
    var leaves = 0
    var void = false
    /// S left the chat at some point (a cut on S's devices nothing lifts, R40).
    var senderLeft = false
}

func foldEvents(_ log: [SEvent], stored: UInt64, _ cfg: Config, endDelta: Int = 0) -> Fold {
    var f = Fold()
    if stored & 1 == 0 {
        // Leaving a chat is a conversation-level fact known whether or not this phone holds the
        // countdown message (lead ruling 2026-12-13); every other fold field stays default.
        for i in 1..<log.count where stored & (1 << UInt64(i)) != 0 {
            switch log[i].kind {
            case .leave: f.member = false
            case .rejoin: f.member = true
            case .senderLeave: f.senderLeft = true
            default: break
            }
        }
        return f
    }
    f.held = true
    f.void = cfg.voidCountdown
    f.end = log[0].at + cfg.duration + endDelta
    for i in 1..<log.count where stored & (1 << UInt64(i)) != 0 {
        let e = log[i]
        switch e.kind {
        case .countdown: break
        case .extend:
            if f.state == .running, e.at < f.end, f.extensions < cfg.maxExtensions {
                f.end += cfg.extendBy
                f.extensions += 1
            }
        case .cancel:
            if f.state == .running, e.at < f.end { f.state = .cancelled }
        case .replace:
            if f.state == .running, e.at < f.end { f.state = .replaced }
        case .unsend:
            f.state = .unsent
        case .leave: f.member = false; f.leaves += 1
        case .rejoin: f.member = true
        case .deleteThrough: f.deleted = true
        case .senderLeave: f.senderLeft = true
        case .senderRejoin: break
        // The account's settings are the phone's, from the same stored events (`World.store`).
        case .block, .unblock, .hide, .unhide, .mute: break
        case .answer(let v, let p, let lc):
            if f.state == .running, e.at < f.end, f.member, !f.deleted {
                f.answer = v
                f.answerSeq = i
                f.answerPhone = p
                f.answerLc = lc
                f.answerAt = e.at
                f.counted |= 1 << UInt64(i)
            }
        }
    }
    return f
}

// MARK: - Phone

/// `suspended`: in memory, runs nothing. `running`: in the background with an assertion (a tap's
/// intent, a push-to-start wake, a pass finishing after the person left). Both of the last two run.
enum AppState: UInt8, Hashable, Sendable { case dead, suspended, running, foreground }

/// One answer action in the action log (§13.2). Its outcome is derived (`outcome(_:)`).
struct Action: Hashable, Sendable {
    /// `inFlight`: sent, the reply not back yet (a crash, or a lost reply, makes it queued again).
    enum Sent: Hashable, Sendable { case queued, inFlight, sent(Int), refused, dropped, ignored }
    var lc: Int
    var value: Ans
    /// Server-time moment of the tap, when a sample existed.
    var moment: Int?
    var sent = Sent.queued
    /// A plain reaction made while this phone showed the countdown ended: not L while pending.
    var postEnd = false
    /// Made from a notification on a countdown this phone did not hold yet.
    var unread = false
}

enum Outcome: UInt8, Hashable, Sendable { case pending, landed, refused, late, ignored }

/// One entry of the intake journal (§13.2): taken at intake, drained by the queue in `lc` order.
struct Entry: Hashable, Sendable {
    enum Kind: Hashable, Sendable {
        case tap(Ans, moment: Int?, postEnd: Bool, unread: Bool)
        case cut
    }
    var lc: Int
    var kind: Kind
    /// Round 8: a tap still in the journal when sign-out opened answers nothing (§13.3 Sign-out),
    /// whoever is signed in when the queue drains it.
    var lost = false
}

/// The reminder's local record (§13.3, G13).
enum Rem: Hashable, Sendable {
    case none
    case arming(fire: Int)
    case armed
    case removing(decidedConsumed: Bool)
    case consumed
}

/// The pending notification request, as iOS keeps it. `fire` is in true server time.
struct Request: Hashable, Sendable {
    var fire: Int
    var redacted: Bool
    /// The countdown's end Plain computed the add for (a later stored +5 makes it obsolete).
    var end: Int
    /// Ghost: a running Plain has seen this request since iOS applied the add that made it (the
    /// add's own second check, or any later pass). False is the witness of R1 ordering (2): the
    /// add completed in iOS after Plain died or was suspended, before its second check (§13.9).
    /// Round 12: written only at events: false when iOS applies the add; true at the add's own
    /// result (its second check) or after any event that leaves a Plain process running while no
    /// continuation waits for this add's result (`waiter`).
    var checked = true
    /// Round 9: its fire moment is 2 s or less ahead (§13.3 step 1 "due"), inside the last tick.
    var dueOpen = false
    /// Round 12 ghosts, written at the add's events: `inFlightAtStop` the add that made it was on
    /// its way when the current stop was taken (its op had begun, or its call was out: written by
    /// the Can't's intake, carried by the call to its landing); `waiter` a continuation waits for
    /// its result (set at landing from the call, cleared by the result and by a crash);
    /// `diedOwing` the crash event found Plain running with this request pending while a ring
    /// would be wrong (R1 (3)), cleared once Plain runs again.
    var inFlightAtStop = false
    var waiter = false
    var diedOwing = false
}

enum Words: UInt8, Hashable, Sendable { case generic, full, redacted }

/// What the card's view draws: from the App Group record at the moment of its last applied write.
struct Drawn: Hashable, Sendable {
    var rev: Int
    var words: Words
    var sel: Ans
    var buttons: Bool
    var offset: Int
    static let generic = Drawn(rev: -1, words: .generic, sel: .none, buttons: false, offset: 0)
}

/// A live card, as ActivityKit keeps it.
struct Card: Hashable, Sendable {
    var id: Int
    var pushed: Bool
    var a: Acct
    var content: Content
    /// The newest stamp ActivityKit applied (a write with an older stamp is ignored).
    var stamp: Int
    var drawn: Drawn
    /// Ghost: the wall-clock time of the last draw (for `staleHidesButtons`).
    var drawnWall = 0
    /// The wall-clock moment the system marks the card stale (`staleDate`): the view then hides
    /// the answer buttons with no process running. The server sets the end itself; Plain sets the
    /// end converted with its server-to-wall offset.
    var staleWall: Int
    /// Ghost: the wall offset when `staleWall` was last written (what a later hand-set clock moves).
    var wallAtWrite = 0
    /// Ghost: a push-to-start that arrived after the channel had published newer content, with
    /// C14 (f) failing, so the card never gets that content (stated, §13.5 step 3).
    var missedContent = false
    /// A pushed card for a countdown this phone never holds (another key, §13.4 row 8, L9).
    var stray = false
    /// Plain's card record (§13.4): the local sequence number current when Plain first saw this
    /// card. A queue read whose start lc is at least this began after it (row 8, round 10: order
    /// by lc only).
    var seenLc: Int?
    /// Ghost (round 10), the oracle's own: the lc current when Plain first saw this card, written
    /// by the event that saw it, never read by the reducer.
    var traceSeenLc: Int?
    /// Round 12 ghosts. `verifiedAtStart`: written at the start's read-back from the card as it
    /// was then, the verification write's stamp is the card's (§13.4 Stamps); `localCardVerified`
    /// reads it, never the reducer's `verified` list. `endIssued`: Plain issued its end (an end
    /// intent, a stop's or a call), written where it does; a card that leaves after it is Plain's
    /// own end, never gone (G13).
    var verifiedAtStart = false
    var endIssued = false
    /// Round 12 ghost: Plain's end call for it has been issued (`pushA`).
    var endCallIssued = false
    /// Ghost: a running Plain has seen this card since ActivityKit applied its start. False is the
    /// witness of residual R5: a start that completed after Plain died or was suspended (§13.9).
    var checked = true
    /// Ghost: the server time `checked` became true, and the time the card appeared (round 7: the
    /// flash's time bound).
    var checkedAt = 0
    var appearedAt = 0
}

/// A notification call Plain made, waiting in iOS's queue (applied in the order made).
enum NCall: Hashable, Sendable {
    /// An add: the interval Plain computed from its clock at the call; iOS counts it from when it
    /// applies the add, so an add applied late fires late (the pass then replaces it, §13.3).
    /// `by`: the continuation waiting for its callback (nil once its process died).
    /// `atStop` (round 12 ghost): the add was on its way when the current stop was taken.
    case add(interval: Int, redacted: Bool, by: Holder?, at: Int, end: Int, atStop: Bool)
    /// A removal of the request (pending), submitted at server time `at`.
    case remove(at: Int)
}

/// A card call Plain made, waiting in ActivityKit's queue (applied in the order made).
enum ACall: Hashable, Sendable {
    /// A local card's request: its end, stale date and wall offset as Plain computed them at the
    /// call; the start stamp is the wall clock when ActivityKit takes it.
    case start(id: Int, w: Int, e: Int, staleWall: Int, wall: Int, by: Holder?)
    case end(id: Int, by: Holder?)
    /// A redraw (§13.4): the content and stamp read at the start, sent by the call; the view
    /// reads the App Group record when the call lands (C14 a, c).
    case redraw(id: Int, content: Content, stamp: Int, staleWall: Int, wall: Int, by: Holder?)

    var by: Holder? {
        switch self {
        case .start(_, _, _, _, _, let b), .end(_, let b), .redraw(_, _, _, _, _, let b): b
        }
    }

    func orphaned() -> ACall {
        switch self {
        case .start(let i, let w, let e, let sw, let wall, _): .start(id: i, w: w, e: e, staleWall: sw, wall: wall, by: nil)
        case .end(let i, _): .end(id: i, by: nil)
        case .redraw(let i, let c, let s, let sw, let w, _): .redraw(id: i, content: c, stamp: s, staleWall: sw, wall: w, by: nil)
        }
    }
}

/// The NSE's run (§13.3, the extension's removals), one step at a time; it can be killed between
/// any two: received (record read), mark written, first removal made (then it waits for the lock
/// for its second removal). Round 6: the mark comes first, so an NSE killed after its removal has
/// left the mark that stops a later add of Plain's (its second check reads it).
enum NSEStage: Hashable, Sendable { case received, marked, removed }

/// A tap that arrived while a local card start was in flight (design (b)): its order and the
/// moment Plain's clock gave it at arrival.
struct ReadInFlight: Hashable, Sendable {
    var lc: Int
    var head: Int
}

struct WaitingTap: Hashable, Sendable {
    var lc: Int
    var value: Ans
    var moment: Int?
    var at: Int
    /// A Can't's first removal at arrival saw evidence that the reminder fired.
    var fired = false
    /// Round 12: that first removal took the delivered reminder's row (it rang, G8).
    var rang = false
    /// Round 9: made on the delivered reminder's row (a notification action), not in the app.
    var fromRow = false
}

/// What the drain (or the promotion of an unread action) read when it judged a tap: the durable
/// facts `Answerable` reads, recorded by the event for the answer oracle (never its decision).
struct Judge: Hashable, Sendable {
    var stored: UInt64
    var signedIn: Bool
    var gap: Bool
}

/// The App Group record a card's view reads (G9): written only by Plain, under the record lock.
struct Record: Hashable, Sendable {
    var rev: Int
    var words: Words
    var sel: Ans
    var buttons: Bool
    var offset: Int
}

/// An outside call in flight (G13): intent written, then the call, then the result.
struct Op: Hashable, Sendable {
    /// A replace: the add that follows the removal, under the same lock.
    struct Then: Hashable, Sendable {
        var fire: Int
        var redacted: Bool
    }
    enum Kind: Hashable, Sendable {
        case remAdd(fire: Int, redacted: Bool)
        /// How its read-back is recorded (`Readback`; `.consumed`: whatever the read-back, as the
        /// late grace and an NSE mark decide). `stop`: a local stop's removal. `delivered`: also
        /// remove the delivered row.
        case remRemove(Readback, stop: Bool, delivered: Bool, andThen: Then?)
        case cardEnd(Int, stop: Bool)
        case cardStart(id: Int, w: Int)
        /// A redraw (§13.4): the content and stamp read at the start, sent by the call; the view
        /// reads the App Group record when the call lands (C14 a, c).
        case redraw(id: Int, content: Content, stamp: Int, staleWall: Int, wall: Int)
        /// Removal of the delivered reminder row only (§13.3 "Delivered rows").
        case rowRemove
    }
    var kind: Kind
    /// 0: intent written, lock held, call not made. 1: call made, waiting for the system to apply
    /// it (its callback). 2: callback received (or no callback: a removal), result not recorded.
    var phase: UInt8 = 0
    /// The request fired while this op was in flight (its read-back sees the delivered row).
    var sawFire = false
    /// The call failed (an error, or authorization off).
    var failed = false
    /// Round 12 ghost, written by a Can't's intake: this op had begun when the stop was taken (an
    /// add it makes is on its way at the stop, `NCall.add.atStop`). Never read by the reducer.
    var atStop = false
}

enum Holder: UInt8, Hashable, Sendable { case queue, fast, nse }

struct Phone: Hashable, Sendable {
    // Durable store (survives a crash; the App Group parts survive a reboot too).
    var stored: UInt64 = 0
    var journal: [Entry] = []
    var actions: [Action] = []
    var nextLc = 1
    var cutLc: Int?
    var stopLc: Int?
    var stopMark = false
    var stopRemoveOpen = false
    var stopEndOpen: [Int] = []
    var nseMark = false
    /// The system's queues of Plain's calls (round 4): they outlive the process that made them.
    var nCalls: [NCall] = []
    var aCalls: [ACall] = []
    /// The server time each card call in `aCalls` was made (same order): every ActivityKit call
    /// lands within one tick of being made (round 7), like every notification call.
    var aCallsAt: [Int] = []
    /// Ghosts (round 7): Plain's process ran after the last event, and since when without a break.
    var wasRunning = false
    var runningSince = 0
    /// The NSE's removal, submitted at this server time and not yet applied by iOS.
    var nseRemovalAt: Int?
    var rem = Rem.none
    var remFire = 0
    var remRedacted = false
    var verificationEnd: Int?
    var seen: [Int] = []
    var seenBoot = 0
    var goneBoot: Int?
    var ending: [Int] = []
    var verified: [Int] = []
    var startIntent: Int?
    var record: Record?
    /// The record's revision counter: never reused, even after the record is deleted.
    var revCounter = 0
    /// Round 11: the account's Hide of this message, mute of the chat and block of the sender, as
    /// this phone knows them: the latest of each among its stored events, written only by `store`.
    var hidden = false
    var muted = false
    var blocked = false
    /// The cuts this phone recorded for the account's leaves (G11): one per stored leave.
    var leavesCut = 0
    /// This phone's history of the chat is incomplete (§5.3): no effects for the countdown.
    var historyIncomplete = false
    var notifAuth = true
    var laAuth = true
    /// The fold's end when the delivered row fired (a later extension makes its "Now" wrong).
    var deliveredEnd = 0
    var account = Acct.r
    var signOutOpen = false
    // The clock record (G2), one per phone, shared by every process.
    var sampled = false
    var skew = 0
    var mark = 0
    var wallOffset = 0
    var boot = 0
    var unlocked = true
    // iOS.
    var request: Request?
    var deliveredRow: Words?
    /// Round 9: a notification action on the row answered nothing, so the row goes (§13.7).
    var rowAnsweredNothing = false
    /// Round 9: a local card start the system refused (its limit, an error); no new start until
    /// Plain next comes to the foreground (lead 2026-12-11). Answers and reminders go on.
    var startRefused = false
    var cards: [Card] = []
    var nextCardId = 1
    // Processes.
    var app = AppState.foreground
    var op: Op?
    /// Cards the first pass after a launch redraws once (§13.4 row 4).
    var redrawPending: [Int] = []
    var fastOp: Op?
    var fastRedraw = false
    var nse: NSEStage?
    var nseDone: UInt64 = 0
    var lock: Holder?
    // Ghost state for the properties (never read by the reducer's decisions).
    var rings = 0
    var badRing: String?
    var badTap = false
    var badClock = false
    var tapRev = -2
    /// The cards live when the last tap wrote the record: the ones it must redraw at once.
    var tapCards: [Int] = []
    /// Rings with a witness of R1 ordering (2) or (3).
    var orphanRings = 0
    /// Ghost: the NSE was killed after receiving a change and before its first removal (R1 (4)).
    var nseDiedEarly = false
    /// Ghost: rings for a change this phone could not know (not stored, no NSE mark): offline,
    /// before the first unlock, or the NSE did not run. Counted, stated (§13.8 R2).
    var unknownChangeRings = 0
    /// Ghost: every answer tap, with the moment this phone recorded, for the answer oracle.
    var tapLog: [TapRecord] = []
    /// Ghost: the `lc` of every chat cut this phone journaled (a block, a leave), for the oracle.
    var cutLcs: [Int] = []
    /// Ghost: the outbox actions the server refused (the event, not the reducer's decision).
    var refused: [Int] = []
    /// Round 9: the queue read in flight: the lc it took at its start and the log's head then.
    /// One at a time; a crash or a timeout ends it.
    var readInFlight: ReadInFlight?
    /// Round 10, order by lc only (§13.2, §13.7): the highest start lc of a queue read that
    /// finished or timed out (round 11: a timeout covers only what its own read began after). A
    /// journal tap is validated only when this is above its lc. And the highest start lc of a read that reached its head: an
    /// unmatched pushed card goes once this is at least its `seenLc` (§13.4 row 8).
    var readLc = -1
    var fullReadLc = -1
    /// Round 10: the oracle's own trace (ghost), written only by ghost code at the events.
    var trace = Trace()
    /// Ghost: a card of the countdown appeared while a Can't's stop held (how), for
    /// `noCardAfterCant`; and the cards live when the stop was taken.
    var cardAfterCant: String?
    /// Design (b): taps that arrived while a local card start was in flight, after one Can't
    /// arrived that way, in arrival order (memory only: a killed process loses them).
    var waiting: [WaitingTap] = []
    /// Ghost: every action lc that reached the server's log from this phone (never rewritten).
    var sentLcs: [Int] = []
    /// Ghosts (round 6): every tap as it arrived (its lc and value, never rewritten), the lcs Plain
    /// took in the order taken, and the waiting taps a killed process lost before taking them.
    var arrivals: [WaitingTap] = []
    var taken: [Int] = []
    var lostTaps: [Int] = []
    /// Ghost: the NSE wrote its mark and was killed before its first removal, with no Plain process
    /// running since (R1 (4) with the mark written).
    var nseOrphaned = false
    /// The person opened the chat since the delivered row appeared (§13.3 "Delivered rows").
    var chatOpened = false
    /// Ghosts for the stated residuals: rings with a witness of R1 ordering (1), a removal that
    /// reached iOS too late; and R4, a card still drawing the words of a hidden message because
    /// Plain died before the Hide's redraw.
    var lateRemovalRings = 0
    var hideResidual = false
    var everArmed = false
    var lastNow = 0
    var lastNowBoot = 0

    /// A removal is submitted and iOS has not applied it yet (asynchronous, Apple).
    var removalInFlight: Bool {
        nseRemovalAt != nil || nCalls.contains { if case .remove = $0 { true } else { false } }
    }
}

extension TapRecord {
    func refusedBy(_ ph: Phone) -> Bool { ph.refused.contains(lc) }
}

struct TapRecord: Hashable, Sendable {
    var lc: Int
    var value: Ans
    var moment: Int?
    /// Ghosts for the answer oracle, recorded by the event, not by the reducer: server time at the
    /// tap, the account signed in, the history known incomplete (round 11: a block is the oracle's
    /// own, from the stored events).
    var at = 0
    var acct = Acct.r
    var gap = false
    /// What the drain read (`nil` until drained): the raw facts then (the events stored, the
    /// session, the history gap), never a decision. The action waits to be promoted (it reads
    /// `promoted`) when the tap was unread at intake and the drain still held no countdown.
    var drained: Judge?
    var promoted: Judge?
    /// Round 12 ghost, written at intake from the events stored then (the server's read state at
    /// the tap): the countdown was not held, so the tap is an unread action (§13.2). Never the
    /// reducer's journal flag.
    var unreadAtTap = false
    /// What the outbox read when it dispatched the action: this phone's server now and stored events.
    var dispatchNow: Int?
    var dispatchStored: UInt64 = 0
    /// Round 8 ghost, set by the sign-out event: the tap was not yet drained when sign-out opened.
    var lostAtSignOut = false
    /// Round 9 ghost: made on the delivered reminder's row (§13.7: if it answers nothing, the row goes).
    var fromRow = false
    /// Round 12 ghost: the server time Plain took the tap (its intake), clamped like the round-7
    /// time ghosts; for a Can't, the stop's moment (`noCardAfterCant`'s time bound).
    var takenAt = 0
    /// Round 10 ghost, written by its drain from the trace: when it was validated, a queue read
    /// that began after it had finished (or timed out), or no read was owed (not signed in; round
    /// 12: a read is owed before S's send is accepted too). False is a failure of
    /// `tapValidatedAfterItsRead`.
    var readFirst = true
}

/// Round 10: the oracle's own trace of what happened on a phone, kept apart from the reducer's
/// fields so a check never compares the reducer with itself. Written only by ghost code at the
/// events (a read starts, finishes or times out; a card is first seen; a call is issued; the
/// reminder's record is written), never read by the reducer. Maxima and flags, not lists, so
/// states the reducer cannot tell apart stay equal for the search's dedup.
struct Trace: Hashable, Sendable {
    /// The lc the queue read in flight took at its start.
    var readStart: Int?
    /// The highest start lc of a read attempt that finished or timed out (round 11: the trace's
    /// own copy of the attempt's start, never the lc current at the timeout): a tap with a lower
    /// lc may be validated.
    var readDone = -1
    /// The highest start lc of a read that reached its head (row 8).
    var fullReadDone = -1
    /// The reminder's record was written consumed (G8), and later written as something else.
    var consumed = false
    var leftConsumed = false
    /// An add was issued after the record was written consumed.
    var addAfterConsumed = false
    /// Plain issued the end of an unmatched pushed card before a qualifying read, other than by
    /// row 8a, a stop or sign-out (§13.4 row 8).
    var unmatchedEndedEarly = false
    // Round 12: the facts a consumed reminder (G8) may rest on, each written by the event that
    // makes it true. iOS fired R's request (`rang`: with notifications on, so it rang).
    var fired = false
    var rang = false
    /// iOS dropped the pending request without anyone's removal.
    var requestDropped = false
    /// A Can't's first removal took a pending request, and its record died with it (R1b).
    var unrecordedRemoval = false
    /// Why the record was first written consumed, judged at that write from the facts above, the
    /// NSE's mark, the fire moment Plain asked for and the late grace (`World.consumeCause`); nil
    /// with `consumed` set: written consumed with no cause, a failure of `consumedStaysConsumed`.
    var consumedWhy: ConsumeCause?
    /// The cause the facts gave when Plain recorded its intent to remove (`removing`): the write
    /// that resolves that intent may come after a restart without a clock sample, so the facts
    /// Plain decided on are kept with the intent.
    var intentCause: ConsumeCause?
    /// Round 12, G8 "gone for this boot": the boot session in which a card of this countdown that
    /// Plain had seen left without Plain's end (a swipe, Live Activities off, the channel's end),
    /// written by that event. Never the reducer's `goneBoot`.
    var goneBoot: Int?
    /// A local card start was refused by the system, and Plain has not been launched to the
    /// foreground since (§13.4: a refused start waits for the next foreground), written by those
    /// events. Never the reducer's `startRefused`.
    var startRefused = false
    /// Round 12, R1 (1): removal calls issued (Plain's or the NSE's) that iOS has not applied yet,
    /// counted at the issue and the landing events.
    var removalsOut = 0
    /// Round 12, R5: the local card starts on their way (call out, or op begun) when a Can't was
    /// taken, by card id, written by the Can't's intake.
    var startsOutAtStop: Set<Int> = []
}

/// Round 12: why a reminder may be recorded consumed (§13.3 step 1, G8, R1b, R34).
enum ConsumeCause: Hashable, Sendable {
    /// iOS fired the request (it rang, or fired silently with notifications off).
    case fired
    /// iOS dropped it.
    case dropped
    /// The NSE's mark (§13.3, the extension's removals).
    case nseMark
    /// A Can't's first removal took the pending request and its record died with it (R1b).
    case unrecordedRemoval
    /// The fire moment Plain asked for is past: Plain cannot tell whether it fired (§13.3 step 1).
    case pastFire
    /// No ring can come within the late grace any more: its next moment on Plain's clock is at or past it (§13.3 step 4).
    case pastGrace
}

extension Phone {
    /// Ghost: the trace's view of a record write (called by the three writers of `rem`).
    /// Round 12: `cause` is the oracle's own judgement, from the facts written at events
    /// (`World.consumeCause`), taken before the write; the first consumed write keeps it.
    mutating func traceRem(_ new: Rem, cause: ConsumeCause?) {
        if new == .consumed {
            if !trace.consumed { trace.consumedWhy = cause }
            trace.consumed = true
        } else if trace.consumed {
            trace.leftConsumed = true
        }
    }
}

/// S's sending phone (`Config.senderPhone`): skew 0, always sampled, no Hide or sign-out (those
/// are R's phones' rules, the same code). It runs Plain's queue for the sender's side.
struct SenderPhone: Hashable, Sendable {
    var app = AppState.foreground
    var stored: UInt64 = 0
    /// The provisional card started at the tap (end = tap estimate + duration), then the card.
    var card: SenderCard? = SenderCard(e: 3, provisional: true)
    var request: SenderRequest?
    var rem = Rem.none
    var deliveredNames: Ans?
    var op: SenderOp?
    /// S blocked R: S's phone drops R's face from then on (P7); R's phone is not told.
    var blockedR = false
    // Ghost.
    var rings = 0
    var badRing: String?
}

struct SenderCard: Hashable, Sendable {
    var e: Int
    var provisional: Bool
    /// R's answer as the faces count shows it.
    var faces = Ans.none
}

/// S's reminder: "Ana, Leo in" names who is in; here, whether R is.
struct SenderRequest: Hashable, Sendable {
    var fire: Int
    var names: Ans
}

enum SenderOp: Hashable, Sendable {
    case add(fire: Int, names: Ans)
    case remove(replaceWith: SenderRequest?)
}

struct World: Hashable, Sendable {
    /// The id of the card another countdown's push-to-start makes (`Config.strayStart`).
    static let strayId = 100
    var server = Server()
    var phones: [Phone] = [Phone(), Phone()]
    var sender = SenderPhone()
    var used: [UInt8] = Array(repeating: 0, count: Family.allCases.count)
}

extension Op.Kind {
    /// A removal needs no time and never stalls (G2): it is submitted and has no callback.
    var isRemoval: Bool {
        switch self {
        case .remRemove, .rowRemove: true
        default: false
        }
    }
}

extension Card {
    init(appearing at: Int, id: Int, pushed: Bool, a: Acct, content: Content, stamp: Int, drawn: Drawn, drawnWall: Int = 0,
         staleWall: Int, wallAtWrite: Int = 0, missedContent: Bool = false, stray: Bool = false, checked: Bool = true) {
        self.init(id: id, pushed: pushed, a: a, content: content, stamp: stamp, drawn: drawn, drawnWall: drawnWall,
                  staleWall: staleWall, wallAtWrite: wallAtWrite, missedContent: missedContent, stray: stray, checked: checked)
        appearedAt = at
    }
}

extension NCall {
    var isAdd: Bool { if case .add = self { true } else { false } }
    var by: Holder? { if case .add(_, _, let b, _, _, _) = self { b } else { nil } }
    /// The server time the call was made: every notification call reaches iOS within one tick.
    var at: Int {
        switch self {
        case .add(_, _, _, let a, _, _), .remove(let a): a
        }
    }
    /// Round 12 ghost: an add out when a stop is taken is on its way at the stop.
    func markedAtStop() -> NCall {
        if case .add(let i, let r, let b, let at, let e, _) = self { return .add(interval: i, redacted: r, by: b, at: at, end: e, atStop: true) }
        return self
    }
    func orphaned() -> NCall {
        if case .add(let i, let r, _, let at, let e, let s) = self { return .add(interval: i, redacted: r, by: nil, at: at, end: e, atStop: s) }
        return self
    }
}
