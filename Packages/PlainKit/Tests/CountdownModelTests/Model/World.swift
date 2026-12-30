// The countdown model: an executable, pure model of the phone side of the countdown (the § numbers
// are those of docs/research/chat-timer-plan.md), with just enough of the server (§13.5) to produce
// its pushes. States, events, one reducer (Reducer.swift), and every outside effect as a recorded
// intent (G13). Where the plan and the model disagree, the model is the source.
//
// Time is whole ticks of server time. One countdown, key `c`, sent by account S to a chat with
// account R, who has two phones running the same code. With `senderPhone`, S's sending phone is
// modelled too.
//
// Plain's own computation takes no time; only a system call can stall. So while a process runs and
// has work that is not a stalled call, time does not move. A process may be killed at any point,
// and Plain suspended only while no step is half done.
//
// Every call Plain makes is the system's once made. It waits in its subsystem's queue
// (notifications; ActivityKit), applied in the order made, whether or not the process that made it
// still lives: a killed process loses only the callback. A removal reaches iOS within one tick; any
// other call may stall.
//
// A "ghost" is a fact written at an event for the properties to read, never read by the reducer's
// decisions.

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

/// The bounds of one exploration. Durations are ticks.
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
    /// A Can't is taken only once no local card start is in flight (`request` returns with the
    /// card), and its first step ends every card of the countdown. False is a design without that,
    /// kept to show `noCardAfterCant` failing on it.
    var cantWaitsForStarts = true
    /// L7, L8: a modified sender's client whose server part disagrees with the encrypted part. Nil:
    /// they agree. Explored in its own small configuration, never multiplied into the others.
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
    /// sent it still runs. When the reply is lost, the outbox sends the action again.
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
        /// R's membership, account-level: leave, rejoin, and a Delete Conversation whose
        /// `through_seq` covers the countdown.
        case leave, rejoin, deleteThrough
        /// R's settings that follow the account (§13.6, G11). Made on one phone, stored there at
        /// once, and reaching the other like any stored event.
        case block, unblock, hide, unhide, mute
        /// S's own membership: a leave (or removal) is a cut on S's devices that nothing lifts
        /// (R40); the countdown keeps running for the others (P16).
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
    /// Answer requests on the wire, in the order sent: immutable once sent.
    var wire: [WireReq] = []
    /// L7: log entries that carry no server part (bit i = entry i): the row skips them.
    var encryptedOnly: UInt64 = 0

    /// The server's own row (§13.5), from its server parts only (L7, L8). The channel publishes
    /// this; phones fold the encrypted parts.
    func row(_ cfg: Config) -> Fold {
        foldEvents(log, stored: ((1 << UInt64(log.count)) - 1) & ~encryptedOnly, cfg, endDelta: cfg.serverEndDelta)
    }
}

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
        // Leaving a chat is known whether or not this phone holds the countdown; every other field
        // keeps its default.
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

/// `suspended`: in memory, runs nothing. `running`: in the background with an assertion.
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
    /// A tap still in the journal when sign-out opened answers nothing (§13.3 Sign-out), whoever is
    /// signed in when the queue drains it.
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
    /// Ghost: a running Plain has seen this request since iOS applied the add that made it. False
    /// is the witness of R1 ordering (2): the add completed after Plain died or was suspended,
    /// before its second check (§13.9).
    var checked = true
    /// Its fire moment is 2 s or less ahead (§13.3 step 1 "due"), inside the last tick.
    var dueOpen = false
    /// Ghosts. `inFlightAtStop`: the add was on its way when the current stop was taken. `waiter`:
    /// a continuation waits for its result. `diedOwing`: Plain crashed with this request pending
    /// while a ring would be wrong (R1 (3)), cleared once Plain runs again.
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
    /// The wall-clock moment the system marks the card stale (`staleDate`): the view then hides the
    /// answer buttons. The server sets the end itself; Plain converts it with its server-to-wall
    /// offset.
    var staleWall: Int
    /// Ghost: the wall offset when `staleWall` was last written (what a later hand-set clock moves).
    var wallAtWrite = 0
    /// Ghost: with C14 (f) failing, a push-to-start that arrived after newer content was published
    /// never gets that content (§13.5 step 3).
    var missedContent = false
    /// A pushed card for a countdown this phone never holds (another key, §13.4 row 8, L9).
    var stray = false
    /// The local sequence number current when Plain first saw this card (§13.4). A queue read whose
    /// start lc is at least this began after it (row 8).
    var seenLc: Int?
    /// Ghost: the oracle's own copy of `seenLc`.
    var traceSeenLc: Int?
    /// Ghosts. `verifiedAtStart`: at the start's read-back, the verification write's stamp was the
    /// card's (§13.4 Stamps). `endIssued`: Plain issued its end, so its leaving is never "gone"
    /// (G13).
    var verifiedAtStart = false
    var endIssued = false
    /// Ghost: Plain's end call for it has been issued (`pushA`).
    var endCallIssued = false
    /// Ghost: a running Plain has seen this card since ActivityKit applied its start. False is the
    /// witness of residual R5 (§13.9).
    var checked = true
    /// Ghost: the server time `checked` became true, and the time the card appeared.
    var checkedAt = 0
    var appearedAt = 0
}

/// A notification call Plain made, waiting in iOS's queue (applied in the order made).
enum NCall: Hashable, Sendable {
    /// An add. iOS counts the interval from when it applies the add, so one applied late fires
    /// late. `by`: the continuation waiting for its callback (nil once its process died). `atStop`
    /// (ghost): on its way when the current stop was taken.
    case add(interval: Int, redacted: Bool, by: Holder?, at: Int, end: Int, atStop: Bool)
    /// A removal of the request (pending), submitted at server time `at`.
    case remove(at: Int)
}

/// A card call Plain made, waiting in ActivityKit's queue (applied in the order made).
enum ACall: Hashable, Sendable {
    /// A local card's request, with its values as Plain computed them at the call; the start stamp
    /// is the wall clock when ActivityKit takes it.
    case start(id: Int, w: Int, e: Int, staleWall: Int, wall: Int, by: Holder?)
    case end(id: Int, by: Holder?)
    /// A redraw (§13.4): the content and stamp read at the start; the view reads the App Group
    /// record when the call lands (C14 a, c).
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

/// The NSE's run (§13.3), one step at a time; it can be killed between any two. The mark comes
/// first, so an NSE killed after its removal has left the mark that stops a later add of Plain's.
enum NSEStage: Hashable, Sendable { case received, marked, removed }

/// A tap that arrived while a local card start was in flight, with the moment Plain's clock gave it
/// at arrival.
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
    /// That first removal took the delivered reminder's row (it rang, G8).
    var rang = false
    /// Made on the delivered reminder's row, not in the app.
    var fromRow = false
}

/// What the drain (or the promotion of an unread action) read when it judged a tap, for the answer
/// oracle: facts, never its decision.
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
        /// How its read-back is recorded. `stop`: a local stop's removal. `delivered`: also remove
        /// the delivered row.
        case remRemove(Readback, stop: Bool, delivered: Bool, andThen: Then?)
        case cardEnd(Int, stop: Bool)
        case cardStart(id: Int, w: Int)
        /// As `ACall.redraw`.
        case redraw(id: Int, content: Content, stamp: Int, staleWall: Int, wall: Int)
        /// Removal of the delivered reminder row only (§13.3 "Delivered rows").
        case rowRemove
    }
    var kind: Kind
    /// 0: intent written, lock held, call not made. 1: call made, waiting for its callback. 2:
    /// callback received (or none: a removal), result not recorded.
    var phase: UInt8 = 0
    /// The request fired while this op was in flight (its read-back sees the delivered row).
    var sawFire = false
    /// The call failed (an error, or authorization off).
    var failed = false
    /// Ghost: this op had begun when the stop was taken.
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
    /// The system's queues of Plain's calls: they outlive the process that made them.
    var nCalls: [NCall] = []
    var aCalls: [ACall] = []
    /// The server time each card call in `aCalls` was made (same order): each lands within one
    /// tick.
    var aCallsAt: [Int] = []
    /// Ghosts: Plain's process ran after the last event, and since when without a break.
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
    /// The account's Hide, mute and block as this phone knows them: the latest of each among its
    /// stored events, written only by `store`.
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
    var request: Request?
    var deliveredRow: Words?
    /// A notification action on the row answered nothing, so the row goes (§13.7).
    var rowAnsweredNothing = false
    /// The system refused a local card start; no new one until Plain next comes to the foreground.
    var startRefused = false
    var cards: [Card] = []
    var nextCardId = 1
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
    /// Ghost: rings for a change this phone could not know (offline, before the first unlock, or
    /// the NSE did not run): residual R2 (§13.8).
    var unknownChangeRings = 0
    /// Ghost: every answer tap, with the moment this phone recorded, for the answer oracle.
    var tapLog: [TapRecord] = []
    /// Ghost: the `lc` of every chat cut this phone journaled (a block, a leave), for the oracle.
    var cutLcs: [Int] = []
    /// Ghost: the outbox actions the server refused (the event, not the reducer's decision).
    var refused: [Int] = []
    /// The queue read in flight: the lc it took at its start and the log's head then. A crash or a
    /// timeout ends it.
    var readInFlight: ReadInFlight?
    /// `readLc`: the highest start lc of a queue read that finished or timed out; a journal tap is
    /// validated only when this is above its lc (§13.7). `fullReadLc`: the same for reads that
    /// reached their head; an unmatched pushed card goes once this is at least its `seenLc` (§13.4
    /// row 8).
    var readLc = -1
    var fullReadLc = -1
    var trace = Trace()
    /// Ghosts for `noCardAfterCant`: how a card appeared while a Can't's stop held, and the cards
    /// live when the stop was taken.
    var cardAfterCant: String?
    /// Taps that arrived while a local card start was in flight, behind a Can't, in arrival order
    /// (memory only: a killed process loses them).
    var waiting: [WaitingTap] = []
    /// Ghost: every action lc that reached the server's log from this phone (never rewritten).
    var sentLcs: [Int] = []
    /// Ghosts: every tap as it arrived, the lcs Plain took in the order taken, and the waiting taps
    /// a killed process lost.
    var arrivals: [WaitingTap] = []
    var taken: [Int] = []
    var lostTaps: [Int] = []
    /// Ghost: the NSE wrote its mark and was killed before its first removal, with no Plain process
    /// running since (R1 (4)).
    var nseOrphaned = false
    /// The person opened the chat since the delivered row appeared (§13.3 "Delivered rows").
    var chatOpened = false
    /// Ghosts for the residuals: rings with a witness of R1 ordering (1), and R4, a card still
    /// drawing the words of a hidden message because Plain died before the redraw.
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
    /// Ghosts for the answer oracle, recorded by the event: server time at the tap, the account
    /// signed in, the history known incomplete.
    var at = 0
    var acct = Acct.r
    var gap = false
    /// The facts the drain read (nil until drained). When the tap was unread at intake and the
    /// drain still held no countdown, the action waits to be promoted (it reads `promoted`).
    var drained: Judge?
    var promoted: Judge?
    /// Ghost, written at intake: the countdown was not held, so the tap is an unread action
    /// (§13.2).
    var unreadAtTap = false
    /// What the outbox read when it dispatched the action: this phone's server now and stored events.
    var dispatchNow: Int?
    var dispatchStored: UInt64 = 0
    /// Ghost: the tap was not yet drained when sign-out opened.
    var lostAtSignOut = false
    /// Ghost: made on the delivered reminder's row.
    var fromRow = false
    /// Ghost: the server time Plain took the tap; for a Can't, the stop's moment.
    var takenAt = 0
    /// Ghost: when it was validated, a queue read that began after it had finished or timed out, or
    /// none was owed. False is a failure of `tapValidatedAfterItsRead`.
    var readFirst = true
}

/// The oracle's own trace of a phone, kept apart from the reducer's fields so a check never
/// compares the reducer with itself. Written only by ghost code at the events. Maxima and flags,
/// not lists, so states the reducer cannot tell apart stay equal for the search's dedup.
struct Trace: Hashable, Sendable {
    /// The lc the queue read in flight took at its start.
    var readStart: Int?
    /// The highest start lc of a read that finished or timed out: a tap with a lower lc may be
    /// validated.
    var readDone = -1
    /// The highest start lc of a read that reached its head (row 8).
    var fullReadDone = -1
    /// The reminder's record was written consumed (G8), and later written as something else.
    var consumed = false
    var leftConsumed = false
    /// An add was issued after the record was written consumed.
    var addAfterConsumed = false
    /// Plain ended an unmatched pushed card before a qualifying read, other than by row 8a, a stop
    /// or sign-out (§13.4 row 8).
    var unmatchedEndedEarly = false
    // The facts a consumed reminder (G8) may rest on. `fired`: iOS fired R's request; `rang`: with
    // notifications on.
    var fired = false
    var rang = false
    /// iOS dropped the pending request without anyone's removal.
    var requestDropped = false
    /// A Can't's first removal took a pending request, and its record died with it (R1b).
    var unrecordedRemoval = false
    /// Why the record was first written consumed, judged at that write (`World.consumeCause`). Nil
    /// with `consumed` set is a failure of `consumedStaysConsumed`.
    var consumedWhy: ConsumeCause?
    /// The cause when Plain recorded its intent to remove: the write that resolves it may come
    /// after a restart without a clock sample.
    var intentCause: ConsumeCause?
    /// The boot session in which a card Plain had seen left without Plain's end (G8, "gone for this
    /// boot").
    var goneBoot: Int?
    /// The system refused a local card start, and Plain has not come to the foreground since.
    var startRefused = false
    /// R1 (1): removal calls issued (Plain's or the NSE's) that iOS has not applied yet.
    var removalsOut = 0
    /// R5: the local card starts on their way when a Can't was taken, by card id.
    var startsOutAtStop: Set<Int> = []
}

/// Why a reminder may be recorded consumed (§13.3 step 1, G8, R1b, R34).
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
    /// No ring can come within the late grace any more (§13.3 step 4).
    case pastGrace
}

extension Phone {
    /// The trace's view of a record write, called by the three writers of `rem`. `cause` is the
    /// oracle's own judgement, taken before the write; the first consumed write keeps it.
    mutating func traceRem(_ new: Rem, cause: ConsumeCause?) {
        if new == .consumed {
            if !trace.consumed { trace.consumedWhy = cause }
            trace.consumed = true
        } else if trace.consumed {
            trace.leftConsumed = true
        }
    }
}

/// S's sending phone: skew 0, always sampled, no Hide or sign-out (R's phones cover those). It runs
/// Plain's queue for the sender's side.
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
    var rings = 0
    var badRing: String?
}

struct SenderCard: Hashable, Sendable {
    var e: Int
    var provisional: Bool
    /// R's answer as the faces count shows it.
    var faces = Ans.none
}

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
    /// The server time the call was made.
    var at: Int {
        switch self {
        case .add(_, _, _, let a, _, _), .remove(let a): a
        }
    }
    /// An add out when a stop is taken is on its way at the stop.
    func markedAtStop() -> NCall {
        if case .add(let i, let r, let b, let at, let e, _) = self { return .add(interval: i, redacted: r, by: b, at: at, end: e, atStop: true) }
        return self
    }
    func orphaned() -> NCall {
        if case .add(let i, let r, _, let at, let e, let s) = self { return .add(interval: i, redacted: r, by: nil, at: at, end: e, atStop: s) }
        return self
    }
}
