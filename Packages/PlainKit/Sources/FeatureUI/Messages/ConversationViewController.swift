#if os(iOS)
import BrowserCore
import DesignSystem
import MessagesCore
import Observation
import PerfSignposts
import QuickLook
import UIKit
import os

/// The messages a conversation watches the transfers of (`ConversationViewController.updateTransfers`):
/// those on screen that move. A cell reads its ring when it is filled in, so one scrolled into
/// view needs no watch before it shows.
@Observable
final class TransferWatch {
    var ids: Set<UUID> = []
}

/// What a conversation asks of whoever shows it (the shell).
@MainActor
protocol ConversationHost: AnyObject {
    /// A card was tapped: its post opens in a tab that grows out of the card.
    func conversation(_ conversation: ConversationViewController, openPost message: ChatMessage)
    /// A link in a message, or "Open on <platform>": a plain new tab.
    func conversation(_ conversation: ConversationViewController, openLink url: URL)
    func conversationShowInfo(_ conversation: ConversationViewController)
    func conversationGoBack(_ conversation: ConversationViewController)
    /// One quiet line for a moment (a quote whose original is gone).
    func conversation(_ conversation: ConversationViewController, say text: String)
    func conversation(_ conversation: ConversationViewController, show toast: Toast)
    /// A message the user sent from this screen has left, with the conversation still on screen.
    func conversationDidDeliverSend(_ conversation: ConversationViewController)
    /// More items for a message's menu (Report, Block), from whoever shows Messages.
    func conversation(_ conversation: ConversationViewController, menuItemsFor message: ChatMessage) -> [UIMenuElement]
    /// Report… and Block for someone else's reaction, on its row in the who-reacted card.
    var conversationOffersReactionMenu: Bool { get }
    func conversation(
        _ conversation: ConversationViewController, menuItemsForReaction emoji: String, by person: ChatPerson, on message: ChatMessage
    ) -> [UIMenuElement]
    /// A key change row's Check Code can open the Passport's scanner.
    var conversationCanCheckCode: Bool { get }
    func conversation(_ conversation: ConversationViewController, checkCodeOf person: ChatPerson)
    /// The visit's hidden messages covered again (Hide Again, leaving, the background): a post
    /// opened from one of them closes (docs/state-rules.md, "Messages: hidden messages").
    func conversation(_ conversation: ConversationViewController, coveredAgain messages: Set<UUID>)
    /// A mention in a bubble was tapped (group mentions): that person's card, or the user's own
    /// Passport.
    func conversation(_ conversation: ConversationViewController, openPerson mention: ChatMention)
    /// A saved package's glyph tapped, or Show Package: its detail (Packages).
    func conversation(_ conversation: ConversationViewController, showPackage key: String)
}

extension ConversationHost {
    func conversation(_ conversation: ConversationViewController, show toast: Toast) { self.conversation(conversation, say: toast.text) }
    var conversationOffersReactionMenu: Bool { false }
    func conversation(
        _ conversation: ConversationViewController, menuItemsForReaction emoji: String, by person: ChatPerson, on message: ChatMessage
    ) -> [UIMenuElement] { [] }
    func conversation(_ conversation: ConversationViewController, coveredAgain messages: Set<UUID>) {}
    func conversation(_ conversation: ConversationViewController, openPerson mention: ChatMention) {}
    func conversation(_ conversation: ConversationViewController, showPackage key: String) {}
}

/// One conversation: the history as bubbles and cards, the composer riding the keyboard, and the
/// gestures on a message (swipe to reply, pull for the times, hold for reactions and actions).
/// UIKit throughout (AGENTS.md, hot paths): rows are measured off the main thread and laid out
/// by `ChatCollectionLayout`, so scrolling assigns frames and nothing else.
final class ConversationViewController: UIViewController, UICollectionViewDataSource, UICollectionViewDelegate,
    UIGestureRecognizerDelegate, SwipeBackContent {
    let conversationID: UUID
    let model: any MessagesUIModel
    weak var host: (any ConversationHost)?
    private let showsBack: Bool

    let header = ChatHeaderView()
    private let titleButton = ConversationTitleButton()
    let layout = ChatCollectionLayout()
    private(set) lazy var collectionView = UICollectionView(frame: .zero, collectionViewLayout: layout)
    let composer = ChatComposerView()
    let jumpButton = JumpToLatestButton()
    private let pictures = ChatPictures()
    /// Photos' decoded pictures, the stacks' top cards, the stacks opened as grids and the
    /// messages whose earlier versions show.
    private let mediaPictures = ChatMediaPictures()
    private var stackTops: [UUID: Int] = [:]
    /// This screen's hold on the conversation's window (`MessagesUIModel.setLease`): the oldest
    /// message it shows stays loaded, whatever another screen on the chat cuts.
    let leaseID = UUID()
    private var leaseEnded = false

    /// The messages this screen holds the window by: its first row's, and the first row's of the
    /// rows a menu holds back. Every row names a message (a day's line, the one under it; a
    /// notice or a key change, its own), so the first row is the oldest shown, whatever it is
    /// (Codex review on 72a3e659d: the first bubble in eight rows left a run of notices out). The
    /// window orders them; no date does here.
    private func updateLease() {
        guard !leaseEnded else { return }
        var anchors: [UUID] = []
        if let first = rows.first?.id.message { anchors.append(first) }
        if let first = rowsAfterMenu?.first?.id.message, first != anchors.first { anchors.append(first) }
        model.setLease(in: conversationID, screen: leaseID, anchors: anchors)
    }

    /// The screen closed (its navigation let it go, or it was dismissed): its pages go, unless
    /// another screen shows them. Its deinit does it too, should it go another way.
    private func endLease() {
        guard !leaseEnded else { return }
        leaseEnded = true
        model.endLease(in: conversationID, screen: leaseID)
    }

    isolated deinit {
        endLease()
        // UIKit never said it left: a screen that is gone shows nothing.
        if toldVisible { model.setVisible(false, conversation: conversationID, screen: leaseID) }
        #if DEBUG
        stopStillWatch()
        stopSendWatch(publish: false)
        #endif
    }

    /// Who a held message waits for ("Sends when Ana accepts"): an input of the rows, so a
    /// rename voids a measure under way (Codex review on 120de01ff).
    private var acceptName: String? {
        didSet { if acceptName != oldValue { inputsVersion &+= 1 } }
    }
    private var expandedStacks: Set<UUID> = [] {
        didSet { if expandedStacks != oldValue { inputsVersion &+= 1 } }
    }
    private var editsShown: Set<UUID> = [] {
        didSet { if editsShown != oldValue { inputsVersion &+= 1 } }
    }
    /// The next measure's change in place glides (a stack opening, edits showing) rather than jumps.
    var animateNextLayout = false
    /// A Plain Team card folds in the next layout (a device card's choice): its cell's own
    /// frames move with the rows, on the same spring.
    var teamFolds = false
    /// The AI card its folded line was asked to open: the layout it opens in shows it (`settle`),
    /// unless the person took the history since (`intents`).
    private var teamOpens: (card: UUID, intents: Int)?
    /// The AI card last opened that way while the view followed: taller than the view, it stands at its top, where it
    /// says what it asks (`followOffset`).
    private var teamOpened: UUID?
    /// Moves the visible countdowns' times once a second while one counts (`updateCountdownTicker`).
    var countdownTicker: Timer?
    /// Countdowns from the last history loaded on screen, so `updateCountdownTicker` never
    /// re-reads `model.messages(in:)` on appearance or surface visibility changes.
    var latestCountdowns: [ChatCountdown]?
    /// The one-time moment over the first countdown this account can answer (owner, 2026-12-16):
    /// due until the account has it (`taught` in its settings record); the message it shows on in
    /// this visit; whether it showed on screen and its sweep played.
    var countdownIntroDue = false
    /// Answers tapped on a countdown that the bubble has not shown yet (countdown-answer-pending):
    /// the answer, its signpost interval, and the limit after which it goes back.
    var countdownAnswersWaiting: [UUID: CountdownAnswerWait] = [:]
    /// The open menu's countdown, waiting for its zero to take the answers out (`watchCountdownMenu`).
    var countdownMenuWatch: Task<Void, Never>?
    /// Answers that went back while their row was off screen: its Coral edge shows at its next draw.
    var countdownAnswersRefused: [UUID: CountdownAnswer] = [:]
    var countdownIntroMessage: UUID?
    var countdownIntroShown = false
    var countdownIntroSwept = false
    /// The moment ended in this visit (an answer, the chat closing), or was found had elsewhere: a
    /// read of "due" still on its way changes nothing, and no later countdown takes it.
    var countdownIntroEnded = false
    /// A countdown was picked for the line in this visit: it is never moved to a later one.
    var countdownIntroPicked = false
    /// When "due" was last read again while the line could show (another phone may have had it).
    var countdownIntroCheckedAt: Date?
    private let picking = ChatAttachmentPicking()
    private let doubleTap = UITapGestureRecognizer()
    private var tapback: ChatTapbackView?
    /// Who reacted with what, while it shows (`showReactions`).
    var reactionsCard: ChatReactionsCard?
    var quickLookFile: URL?
    /// The item a tap asked for, which opens once it is here; `began` once its load was seen.
    private var openWhenHere: (message: UUID, index: Int, began: Bool)?
    /// The message whose file is being looked at, before it opens.
    private var openingFile: UUID?
    /// A scroll by the finger, from the drag to rest (`messages.mediaScroll`; the scroll test reads it).
    private var scrollInterval: OSSignpostIntervalState?

    var rows: [ChatRowLayout] = []
    /// Counts every change to `rows` (a plan worked out against older rows is worked out again).
    var rowsVersion = 0
    var indexByMessage: [UUID: Int] = [:]
    private var fonts = ChatFonts(category: .large)
    private(set) var measuredWidth: CGFloat = 0
    private(set) var measuredMessages: [ChatMessage] = []
    /// How the rows of `measuredMessages` that show otherwise show (`hiddenModelChanged`): every
    /// measure of them applies these, so a hidden message is never measured as it is.
    private(set) var measuredPatches: [UUID: HiddenPatch] = [:]
    private var measureGeneration = 0
    /// The newest measure whose rows show: an older one that comes back later never shows over
    /// them.
    private var shownGeneration = 0
    /// A long history's measure under way off the main thread, and whether a newer change waits
    /// for it: one measure at a time, and each one that comes back shows (when nothing it was
    /// measured for, the width or the text size, changed since), so a busy chat on a slow phone,
    /// whose messages come faster than a measure, still moves on rather than measuring again and
    /// again and never showing (chat-send-scroll lane: a package test caught it on a loaded Mac).
    private(set) var measureInFlight = false
    private var measureQueued = false
    /// Counts changes of what rows are laid out for (the width, the text size): a measure made for
    /// another never shows.
    private var layoutEpoch = 0
    /// The `layoutEpoch` and `inputsVersion` of the rows currently shown: the send-tail fast path
    /// runs only when nothing about width, text size, or row inputs changed since those rows.
    private var shownLayoutEpoch = -1
    var shownInputsVersion = -1
    /// The messages currently showing a `.delivery` footer or a `.waitingForAccept` line in `rows`
    /// (`ChatRowsPlan`), so the send-tail fast path includes them when a new send clears them.
    private var lastDeliveryMessage: UUID?
    /// The user's messages on their way, as the rows shown have them.
    private var sending = ChatRowsPlan.Sending()
    private var lastHeldLineMessage: UUID?
    /// Counts changes of the state a measure was told how to show the history with: the hidden
    /// visit (a show, Hide Again, the visit's end), a quote's message covered, a Retry's state,
    /// the piles opened as grids, the edits shown. A measure takes the version as it begins with
    /// the history it measures, and its rows show only while the version is still that one: any
    /// change to that state, wherever it is made, voids every measure under way, and a new one is
    /// made from the history as it shows now (Codex reviews on 3ed2fb811, aa347c39c, a73b766ea:
    /// each input had its own check, and each new one was a new hole).
    private(set) var inputsVersion = 0
    /// The messages covered since the measure under way began (a Hide here or elsewhere, Hide
    /// Media): its rows show only if none of them shows uncovered there. Judged by id through the
    /// answer's own index, not by a version: a photo that comes in covered under Hide Media was
    /// never measured uncovered, and voiding every measure for it starved a busy chat of rows
    /// (Codex review on 9819fc7a6).
    private var coveredUnderWay: Set<UUID> = []
    #if DEBUG
    /// Holds a measure's answer before it is judged (tests: a change lands while it is under way).
    var measureBarrierForTests: (@MainActor () async -> Void)?
    #endif

    /// Messages covered now (`revoke`), and messages whose quotes cover: a measure under way
    /// that shows one of them uncovered, or a reply quoting one, never shows, and a new one
    /// follows.
    func coveredWhileMeasuring(_ ids: Set<UUID>, quoting: Set<UUID>) {
        guard measureInFlight else { return }
        coveredUnderWay.formUnion(ids)
        coveredUnderWay.formUnion(quoting)
    }
    private var hasShownFirstRows = false
    /// The messages whose rings move, as the last rows shown have them: `updateTransfers` watches
    /// these only, so a message that comes in does not make it look at the whole history.
    private(set) var transferWatch = TransferWatch()
    private var openInterval: OSSignpostIntervalState?
    private var sendInterval: OSSignpostIntervalState?
    /// The message the send under way made: `messages.send` ends when its row shows, whatever
    /// shape the rows' change takes.
    private var sendIntervalMessage: UUID?
    /// Messages that arrived while the newest was out of view.
    private var newBelow = 0
    private var lastBoundsHeight: CGFloat = 0
    /// Where the history stands, and who moves it: the one owner of the scroll position. Every
    /// change (rows, room, the typing bubble) asks `settle`, and only the transitions below change
    /// `place`, `hold` or `glide` (chat-send-scroll lane: the owner's sent message stayed under
    /// the field; seven review rounds of flags set from ten places did not converge, then six more
    /// on who moved it under a finger, docs/decisions.md).
    private enum Place: Equatable {
        /// The view follows the newest message: it stands at the end, or at `shown`'s top when what
        /// comes after it (the user's messages still waiting to be stored, which stay last) is
        /// taller than the view, so the newest message is never pushed above the header. Set at
        /// the open, by a send or the user's own message from another device, by Jump to Latest,
        /// and by a scroll that rests at the end.
        case newest(shown: UUID?)
        /// The person reads further up: the row under the eye stays put through every change, and
        /// Jump to Latest counts what arrives below. Set by a scroll that rests away from the end,
        /// a jump to a quoted message, a grid opened above the view.
        case reading
    }
    /// The person's hold on the history: from the finger's touch (`ChatTouchWatch`) or UIKit's
    /// drag, through the drag and its throw, until all of them are over (`releaseIfOver`). Nothing
    /// moves the history under it; rows that change keep the row under the eye where it is. The
    /// release decides `place`.
    private struct Hold {
        var drag: Drag
        /// UIKit's drag runs (begun some way into the finger's move).
        var dragging = false
        /// The throw coasts after the finger left.
        var coasting = false
    }
    private struct Drag {
        /// Whether the view followed when the drag began, the row that was last then, how far its
        /// top was under the view's bottom (`under`), and the view's distance from the resting end
        /// then (`startDistance`, fallback if that row is gone by the release): `decidePlace`
        /// measures how far the drag moved away from the end against these.
        var followed: Bool
        var lastRow: ChatTimeline.RowID?
        var under: CGFloat
        var startDistance: CGFloat
        /// The user sent during the drag: the release follows, to it.
        var sent: UUID?
        /// The newest message that came in below during the drag: a release that follows keeps it
        /// in sight.
        var newest: UUID?
    }
    private enum Glide: Equatable {
        case newest
        /// A message centered (a quote's original), or a grid's top under the header.
        case message(UUID, top: Bool)
        /// Back inside the content bounds after a still finger held the history past an end.
        case inBounds
    }
    private var place = Place.newest(shown: nil)
    /// The person holds the history (`Hold`).
    private var hold: Hold?
    /// This screen's own animated move. To the newest message: a change on the way lands it there
    /// at once. To a message: a change on the way sends it on to where that message is. A finger
    /// that comes down ends it (`fingerDown`): the screen never moves the history under a finger.
    private var glide: Glide?
    /// A finger is on the history. Only `ChatTouchWatch` sets it (`fingerDown`, `fingerUp`).
    private var fingerOn = false
    /// The one rule every move of this screen's own reads: it moves the history only while the
    /// person holds nothing (no finger, no drag, no throw) and no move of its own runs. A move
    /// asked for meanwhile waits (`waiting`) and runs when this turns true (`runWaiting`).
    private var mayMove: Bool { hold == nil && glide == nil }
    /// The view follows the newest message (tests read it).
    var followsNewest: Bool { if case .newest = place { true } else { false } }
    /// The finger is on the history, or its throw still runs.
    var userScrolls: Bool { hold != nil }
    /// This screen is stopping or restarting a move of its own: UIKit reports the stopped
    /// animation's end from inside the call, and that end is not the move's (package tests showed
    /// it: a quote's jump that rows came above ended there, and the view followed the end).
    private var replacingOwnMove = false
    /// A move this screen animates is under way (tests read it).
    var scrollAnimates: Bool { glide != nil }
    /// This screen's own move to a message (a quote's original) is under way.
    private var glidesToMessage: Bool { if case .message? = glide { true } else { false } }
    /// Each newer wish of the person's (a drag, a send, Jump to Latest, another jump): a quote
    /// looked for further back does not jump once one came after its tap.
    private var intents = 0
    /// The quote (or key change) looked for further back, page by page, and whether one is under
    /// way: the pages it reads stay (`arrivedAtNewest`).
    private var search: Task<Void, Never>?
    private var searching = 0
    /// Times the rule was found broken after a change (`messages.followBroken`), for tests.
    private(set) var followBreaks = 0
    /// Where the newest message last stood under the view's bottom, from the last scroll or
    /// change (not from a resize): under the finger near the end, a keyboard or composer that
    /// gives or takes room keeps it there, and the history rides the composer without a jump.
    private var lastSeenDistance: CGFloat = 0
    /// The one queue of moves this screen waits to make: for their rows (measured off the main
    /// thread in a long chat) and for `mayMove` (a finger on the history, a throw). A quote's
    /// original read from further back, or any message to go to (`jump`); a pile of photos opened
    /// as a grid whose top comes into sight (`reveal`); Jump to Latest asked for under a finger
    /// (`newest`). Any newer wish of the person's (a drag, a send, Jump to Latest, another jump
    /// or grid) replaces it. The earlier pages' cut runs from the same place once nothing waits
    /// (`runWaiting`).
    private enum WaitingMove: Equatable {
        case jump(UUID, flash: Bool)
        case find(UUID, flash: Bool, announceIfGone: Bool)
        case reveal(UUID)
        case newest
    }
    private var pending: WaitingMove?
    /// The piles of photos the rows last shown were measured open with (`runWaiting`'s reveal).
    private var shownExpanded: Set<UUID> = []
    #if DEBUG
    /// Tests: plans for a history past `FixedChoices.messagesMeasureOnMainLimit` worked out on
    /// the main thread after the first rows. None should be: they are made with the measure, off it.
    private(set) var longPlansMadeHereForTests = 0
    /// Tests: measures back from off the main thread that never showed, and why (`voided`: what
    /// may show changed; `replanned`: other rows showed since its plan; `stale`: a newer one
    /// showed, or the width changed).
    private(set) var measuresNotShownForTests: [String] = []
    /// Tests: arrivals that rose into place (the appended rows' motion started).
    private(set) var risesForTests = 0
    /// When the last rise of new rows began (the still-finger report says how long before each
    /// touch).
    private var lastRiseAt: ContinuousClock.Instant?
    /// Tests: the main thread's time for the last rows shown (`apply`) and the last model change.
    private(set) var lastApply: Duration = .zero
    private(set) var lastModelChange: Duration = .zero
    /// Tests: the main thread's time for the last measure's return (its cache put in place and its
    /// rows shown).
    private(set) var lastContinuation: Duration = .zero
    /// Tests: the main thread's time for the last look at uploads and downloads (`updateTransfers`).
    private(set) var lastTransfers: Duration = .zero
    /// Tests: when the last rows were shown, and an override for
    /// `FixedChoices.messagesMeasureOnMainLimit` (forcing arrivals onto or off the main thread
    /// while keeping the first-rows window on open at `FixedChoices.messagesMeasureWindow`).
    private(set) var lastShownAt: ContinuousClock.Instant?
    var measureWindowForTests: Int?
    /// Tests: how many measures ran on the main thread vs off it (`measure`), and how many
    /// own-send tails were measured on the main thread before the window's measure returned.
    private(set) var onMainMeasuresForTests = 0
    private(set) var offMainMeasuresForTests = 0
    private(set) var sendTailMeasuresForTests = 0
    /// Tests: whether the last completed measure actually ran on the main thread (recorded inside
    /// the measure work itself rather than when picking the branch).
    private(set) var lastMeasureRanOnMainForTests: Bool?
    /// Tests: called after each set of rows shows.
    var onRowsShownForTests: ((ConversationViewController) -> Void)?
    /// Tests: called on the main actor whenever a measure ends with nothing queued.
    var onMeasureSettledForTests: (() -> Void)?
    /// Tests: where the last animated scroll of this screen was sent (a package test has no display
    /// to run UIKit's animation, so it lands the scroll itself).
    private(set) var lastScrollTarget: CGFloat?
    /// Tests: the last message `scroll(to:flash:)` revealed, and whether it flashed.
    private(set) var lastScrolledMessageForTests: (id: UUID, flash: Bool)?
    /// Tests: `messages.send` is open (a send whose row has not shown).
    var sendSignpostOpen: Bool { sendInterval != nil }
    /// Tests: whether this screen may move the history now (no hold and no glide).
    var mayMoveForTests: Bool { mayMove }
    /// Tests: where the history stands while following the newest message (`followOffset`).
    var followOffsetForTests: CGFloat { followOffset() }
    /// Tests: rows stopped mid-glide under a finger, until it lifts.
    var frozenRowsForTests: [ChatTimeline.RowID: CGAffineTransform] { frozenRows }
    /// Tests: whether a newer measure waits for the one off the main thread (`measure`).
    var measureQueuedForTests: Bool { measureQueued }
    /// Tests: counts changes of what rows are laid out for (width, text size).
    var layoutEpochForTests: Int { layoutEpoch }
    /// Tests: whether an earlier-page search (`findEarlier`) is currently running.
    var isSearchingForTests: Bool { searching > 0 }
    /// Tests: diagnostic lines recorded each time `checkFollow(_:)` counts a break.
    private(set) var followBreakLogForTests: [String] = []
    /// Tests: typing-bubble animations on this screen run immediately without UIKit animations,
    /// so tests never toggle process-global `UIView.setAnimationsEnabled` across `await`s.
    var animationsOffForTests = false
    #endif
    var replyingTo: ChatMessage?
    var editingMessage: ChatMessage?
    /// The keyboard was up when a message's menu opened: it went down for the menu, as in
    /// Messages, and comes back when the menu closes, unless its action left the conversation.
    private var keyboardBeforeMenu = false
    /// The composer had the keyboard when the press began: by the time the menu shows, its window
    /// holds the focus and the field no longer reads as first responder, though the keys stay up.
    private var focusedAtPress = false
    /// The menu's action took the user away from the composer (a card opened in the page).
    var menuLeftConversation = false
    /// Behind a lifted message the conversation blurs, as in Messages: the system moves the lifted
    /// message to make room for its menu, often over its neighbours (a photo's caption over the
    /// file below it, design round 2026-12-07), and the blur keeps them from reading as one.
    private var menuBackdrop: UIVisualEffectView?
    /// A message's menu is up, or closing: rows that come or go wait (`rowsAfterMenu`). A message
    /// that arrives then reloads the list, which would hand the lifted message's row to another
    /// message under the menu and drop the message onto the wrong place.
    private var menuHoldsRows: Bool { menuPhase != .none }
    /// Where a hold stands: the press that lifts the message, its menu up, its menu closing.
    private enum MenuPhase { case none, pressing, shown, closing }
    private var menuPhase = MenuPhase.none
    /// The newest rows measured while a menu, or a cover's move, held them back: shown when the
    /// message has landed and the move has ended. Hide covers them too (`revoke`), so they never
    /// bring back what was just covered.
    var rowsAfterMenu: [ChatRowLayout]?
    /// How many messages `rowsAfterMenu` holds (`worksHere`).
    private var rowsAfterMenuMessages = 0
    /// Which press holds the rows: a menu opened before the last one's drop ended keeps its hold.
    private var menuHold = 0
    /// The hold's signposts (`messages.menu.lift`, `messages.menu.drop`).
    private var menuLiftInterval: OSSignpostIntervalState?
    private var menuDropInterval: OSSignpostIntervalState?
    private var draftTask: Task<Void, Never>?
    private var loadingEarlier = false
    /// The rows measured last, so the next measure measures only what changed.
    private var measureCache = ChatMeasureCache()

    /// Apple answered on weak package codes: rows measured before it are measured again.
    func remeasureAfterPackageAgreements() {
        measureCache.dropPackageAgreementPending()
        measure(shownMessages(), width: columnWidth)
    }
    /// An earlier page's signpost, until its rows show.
    private var earlierInterval: OSSignpostIntervalState?
    private var isVisible = false
    #if DEBUG
    /// This conversation's `plainHiddenState` element and its count of menus whose close the
    /// system reported over (`publishHiddenState`).
    var hiddenStateMark: UIView?
    var menuLandings = 0
    /// The held countdown's probe (`-PlainHoldProbe`, `publishHoldProbe`): its elements, the
    /// message it reads, that message's row as the menu took it, and the ticks that reached it.
    var holdProbeMarks: [UIView] = []
    var holdProbeMessage: UUID?
    weak var holdProbeCell: ChatMessageCell?
    var holdProbeTicks = 0
    #endif
    /// The card picture the zoom has taken the place of.
    private var hiddenPicture: UUID?
    /// Messages sent from this screen that have not left yet.
    var sendsInFlight: Set<UUID> = []
    /// Retry, answered at once (owner 2026-12-07: "the ui for retry needs to feel more
    /// responsive"): messages whose Retry was tapped show "Sending…" until the send settles
    /// (`sawSending`: the engine took it up), and those that failed again say so.
    private var retrying: [UUID: Date] = [:] {
        didSet { if retrying != oldValue { inputsVersion &+= 1 } }
    }
    /// A tap on a message that did not go offers what can be done about it, on the message.
    lazy var failedMenu = UIEditMenuInteraction(delegate: self)
    private var retrySawSending: Set<UUID> = []
    private var failedAgain: Set<UUID> = [] {
        didSet { if failedAgain != oldValue { inputsVersion &+= 1 } }
    }

    // The typing bubble (docs/decisions.md, "Messages: typing indicators").
    private let typingView = ChatTypingView()
    /// Who the model says is typing, and whether the bubble has its room under the rows.
    private var typingPeople: [ChatPerson] = []
    private var typingShown = false
    /// The bubble ended and holds its place a moment for its person's message (`messagesTypingHandoff`).
    private var typingLeave: Task<Void, Never>?
    /// Counts the bubble's arrivals and leaves: a finished one never undoes a newer one.
    private var typingMoves = 0

    // The swipe in progress. A reply or a pile holds its message's id, not its row: a row above
    // deleted, or the window sliding as a message arrives, moves the rows under a held swipe, and
    // the row it started on may then hold another message (bug audit W2).
    enum Swipe: Equatable { case reply(UUID), times, stack(UUID) }
    private(set) var swipe: Swipe?
    /// Key changes accepted here, waiting for the engine to settle them: their `success` plays
    /// then, not on the tap.
    private var keyAccepts = KeyChangeAccepts<UUID>()
    private var replyLatch = ThresholdLatch(threshold: CGFloat(FixedChoices.messagesReplySwipeArm), hysteresis: FixedChoices.hapticThresholdHysteresis)
    private let pan = UIPanGestureRecognizer()
    /// The finger on the history before UIKit calls it a drag (`fingerDown`).
    private let touchWatch = ChatTouchWatch()

    init(conversation: UUID, model: any MessagesUIModel, host: any ConversationHost, showsBack: Bool = true) {
        conversationID = conversation
        self.model = model
        self.host = host
        self.showsBack = showsBack
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// This screen's visit to the chat's hidden messages (`HiddenVisit`). Every change is mirrored
    /// in `hiddenState`, which others read, and voids the measures under way (`inputsVersion`).
    var hiddenVisit = HiddenVisit() {
        didSet {
            if hiddenVisit != oldValue { inputsVersion &+= 1 }
            hiddenState.record(hiddenVisit, hidesMedia: hidesMedia, end: endingVisit)
        }
    }
    /// The visit as the chat's gallery (or anything else over the conversation) reads it: what is
    /// covered, what shows, one signal for each change (docs/state-rules.md).
    let hiddenState = HiddenVisitState()
    /// The hidden items the chat's gallery last told it has loaded (`noteGalleryItems`), and how
    /// each was hidden: what a Show All from there may show when its ask is answered.
    var galleryHidden: [UUID: (marked: Bool, byChat: Bool)] = [:]
    /// Cached message and quote ids of the loaded history, invalidated on every model change,
    /// so incremental gallery notes judge `loadedHere` and quote impact via O(1) lookups instead
    /// of building `Set(model.messages(in:))` on every landing.
    var galleryHistoryCache: (loaded: Set<UUID>, quoted: Set<UUID>)?
    /// Why the visit is ending, while `endHiddenVisit` ends it.
    var endingVisit: HiddenVisitState.End?
    /// The device's owner is being asked: a second tap waits for that answer.
    var hiddenAsking = false
    /// Over the window while the app is not active and the visit may show (the app switcher).
    var switcherCover: UIView?
    /// Messages whose content is open over the conversation (the viewer's items, Quick Look, a
    /// post): it closes when one of them covers.
    var openedHidden: Set<UUID> = []
    /// The messages covered at the last look: one covered since is revoked (`revoke`).
    var lastCovered: Set<UUID> = [] {
        didSet { hiddenIndexStale = true }
    }
    /// The messages whose quotes said only "Hidden message" at the last look, by the quoted
    /// message: a quote covered since (its message hidden outside what is loaded) is revoked too.
    var lastCoveredQuotes: Set<UUID> = [] {
        didSet { hiddenIndexStale = true }
    }
    /// What the visit judged of the loaded history, kept per message, so a model change in a chat
    /// with something hidden costs what changed, not the history loaded (`hiddenModelChanged`).
    var hiddenIndex = HiddenIndex()
    /// The index did not see the last history, or the covered sets above changed outside it (a
    /// Hide, Show All, Hide Again): its next update judges the history whole.
    var hiddenIndexStale = true
    /// The message whose menu is open: it closes if the message covers.
    var menuMessage: UUID?
    /// The message a hold lifted, from the press until it has landed (or the press was let go):
    /// the system shows it cut to its outline all that time (`heldMessage`).
    private var menuHeldMessage: UUID?
    /// The message the system holds lifted now, from the press until it has landed.
    var heldMessage: UUID? { menuHoldsRows ? menuHeldMessage : nil }
    /// A countdown reached a new phase (zero, settle) while a message was held: its rows are
    /// measured once the message has landed, so the held row never changes shape under its
    /// menu (`releaseRows`).
    var countdownMeasureWaits = false
    /// Rows whose cover moves with the next layout: closing over the message (true), or opening
    /// off it (false).
    var coverMoves: [UUID: Bool] = [:]
    /// The message a Show, Hide or Unhide acted on: the next change in place keeps its top where
    /// it is on screen, so it opens or closes in place and nothing above it moves
    /// (docs/research/hidden-rework.md). Nil: the history keeps its place as for any change.
    var hiddenAnchor: UUID?
    /// VoiceOver as hidden messages use it: whether it runs, what it is on, and what it is told.
    /// The tests replace it (`HiddenVoiceOverTests`).
    struct VoiceOver {
        var isRunning: () -> Bool = { UIAccessibility.isVoiceOverRunning }
        var focused: () -> Any? = { UIAccessibility.focusedElement(using: .notificationVoiceOver) }
        var post: (UIAccessibility.Notification, Any?) -> Void = { UIAccessibility.post(notification: $0, argument: $1) }
    }
    /// This screen's own, so a test's stand-in never hears another screen (Codex round 58).
    var voiceOver = VoiceOver()
    /// The header's word for hidden messages now (`updateHiddenHeader`).
    var hiddenHeader: HiddenVisit.HeaderAction = .none
    /// Counts the covers' moves, so each move's end touches only its own rows.
    var coverMoveCount = 0
    /// Moves of this history's hidden covers under way (`apply`, settle).
    var coverMovesRunning = 0
    /// Read-receipt face moves under way (`ConversationViewController+Seen`), counted apart from
    /// hidden cover moves so arrivals during a face glide stay on the normal off-main plan path.
    var seenMovesRunning = 0
    var sceneObservers: [any NSObjectProtocol] = []

    var summary: ChatSummary? { model.summary(conversationID) }
    /// Where a help card opens its place, and what it shows: the window's shell, handed down by
    /// `MessagesViewController` (design §6).
    weak var helpPlaces: (any HelpPlaceOpening)?
    /// The profile's saved packages (tracking-codes §7.2): the strips' glyphs and the naming card's
    /// save. Handed down by `MessagesViewController`; nil shows strips that cannot save.
    weak var packages: PackagesModel? {
        didSet {
            guard packages !== oldValue else { return }
            // Another profile's packages: follow the new model, and the strips show its state now.
            packagesObserved = false
            observePackages()
            if isViewLoaded { refreshPackageStrips(animated: false) }
        }
    }
    var packagesObserved = false
    /// Apple's word asked for rows measured without it (`PackageAgreements`), one ask at a time.
    var packageAgreementsInFlight = false
    /// What a menu item asked to show once the message has landed (Save Package…'s card hangs
    /// on the strip, which the lifted message covers until then).
    var afterMenuLanded: (() -> Void)?
    /// Counts Plain Team card actions and departures: an Open still checking its key goes only
    /// if nothing came after it (`teamAction`).
    var teamActions = 0
    /// What Plain Team's cards on screen showed when last checked (`helpPlacesMayHaveChanged`).
    var teamShown: TeamCardsShown?
    var teamContextCheckPending = false
    /// What this screen's Plain Team cards read their places from (`teamCardPlaces`).
    var teamPlacesBridge: TeamPlacesBridge?
    /// Plain Team's picture in its chat while the chat holds nothing (`showTeamEmpty`).
    var teamEmptyView: ChatAvatarView?
    /// Plain Team's help chat, when this is the chat with Plain Team (design §2). Asked again until
    /// found: at a cold launch the screen can open before the list knows its conversation.
    var team: TeamChat? {
        if let resolvedTeam, !resolvedTeam.isClosed { return resolvedTeam }
        // None yet, or the one held ended (a delete, a sign-out): asked again, so a question never
        // goes to a chat that drops it. One that ended stays while no other can be made.
        guard let found = model.team(in: conversationID) else { return resolvedTeam }
        resolvedTeam = found
        if isViewLoaded { composer.setHelpChat() }
        // A failed message there offers no Retry (`takesRetries`): the rows change.
        inputsVersion &+= 1
        return found
    }
    private var resolvedTeam: TeamChat?

    /// Whether a failed message can go again here: never in the chat with Plain Team, which
    /// refuses every message for good (the outbox's `plain_team`); Delete alone is offered.
    var takesRetries: Bool { team == nil }

    /// What the conversation shows: the model's messages, and in Plain Team's chat the help log
    /// on this phone between them, in time order.
    func chatMessages() -> [ChatMessage] {
        let raw = model.messages(in: conversationID)
        guard let team else { return raw }
        return team.merged(raw, me: model.me, plainTeam: summary?.people.first)
    }
    var isGroup: Bool { summary?.isGroup ?? false }
    /// The faces' move under way (`ConversationViewController+Seen`).
    var activeSeenGlide: SeenGlide?

    // MARK: View

    override func loadView() {
        view = ConversationRootView()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        openInterval = Signposts.signposter.beginInterval(Signposts.messagesOpenConversation)
        Paper.apply(to: view)
        view.accessibilityIdentifier = "chat.conversation"
        loadCountdownIntro()
        fonts = ChatFonts(category: traitCollection.preferredContentSizeCategory)

        collectionView.backgroundColor = .clear
        collectionView.dataSource = self
        collectionView.delegate = self
        collectionView.alwaysBounceVertical = true
        collectionView.keyboardDismissMode = .interactive
        collectionView.contentInsetAdjustmentBehavior = .never
        collectionView.register(ChatMessageCell.self, forCellWithReuseIdentifier: ChatMessageCell.reuseID)
        collectionView.register(ChatKeyChangeCell.self, forCellWithReuseIdentifier: ChatKeyChangeCell.reuseID)
        collectionView.accessibilityIdentifier = "chat.messages"
        #if DEBUG
        // A UI test's still press at the history's right edge would grab UIKit's scroll indicator,
        // which then moves the history itself (ChatSendScrollTests).
        if ProcessInfo.processInfo.arguments.contains("-PlainHideScrollIndicator") { collectionView.showsVerticalScrollIndicator = false }
        if Self.reportsHoldDrift || Self.reportsSendRise {
            Self.watchAnimatedScrolls()
        }
        if Self.reportsSendRise {
            Self.watchSendScrolls()
        }
        if Self.reportsHoldDrift {
            Self.stillScreen = self
        }
        #endif
        // Rows a little past the screen are ready before they scroll in.
        collectionView.isPrefetchingEnabled = true
        NotificationCenter.default.addObserver(
            self, selector: #selector(dropCardPictures), name: UIApplication.didReceiveMemoryWarningNotification, object: nil
        )
        typingView.isHidden = true
        collectionView.addSubview(typingView)

        if showsBack {
            header.setLeading(symbol: "chevron.backward", label: MessagesWording.back, identifier: "chat.back") { [weak self] in
                guard let self else { return }
                self.host?.conversationGoBack(self)
            }
        }
        titleButton.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            self.host?.conversationShowInfo(self)
        }, for: .touchUpInside)
        header.setTitleView(titleButton)
        // Show All or Hide Again: there while the chat holds hidden messages (`updateHiddenHeader`).
        // Words, not the cover's glyph: the glyph would read as a state (design review 1).
        header.setTrailing(title: MessagesWording.hideAgain, identifier: "chat.hideAgain") { [weak self] in
            self?.endHiddenVisit("hideAgain")
        }
        header.setTrailingShown(false, animated: false)
        startHiddenObservers()

        composer.onSend = { [weak self] message, card in self?.send(message, card: card) }
        if team != nil { composer.setHelpChat() }
        composer.onSendCountdown = { [weak self] message, card, seconds in self?.send(message, card: card, countdown: seconds) }
        composer.onSendAttachments = { [weak self] message, attachments in self?.send(message, attachments: attachments) }
        // The suggestions take a share of what the conversation shows between its header and
        // the keyboard (design §3.2).
        composer.mentionRoom = { [weak self] in
            guard let self else { return .greatestFiniteMagnitude }
            return max(0, self.composer.frame.maxY - self.collectionView.frame.minY - self.collectionView.adjustedContentInset.top)
        }
        composer.onAttach = { [weak self] source in
            guard let self else { return }
            self.view.endEditing(true)
            self.picking.present(source, limit: self.composer.mediaSlotsLeft, from: self)
        }
        composer.onMedia = { [weak self] providers, source in
            guard let self else { return }
            self.picking.take(providers, limit: self.composer.mediaSlotsLeft, source: source)
        }
        composer.onOpenPicked = { [weak self] draft in self?.openPicked(draft) }
        composer.onRemoveAttachment = { [weak self] draft in
            self?.picking.cancel(draft.id)
            Task.detached(priority: .background) { try? FileManager.default.removeItem(at: draft.file.deletingLastPathComponent()) }
        }
        picking.onPlaces = { [weak self] places in
            guard let self else { return }
            self.composer.addAttachments(places)
            // What the tray did not take (full, or nothing can be sent here now) is not read.
            let kept = Set(self.composer.attachments.map(\.id))
            let out = places.filter { !kept.contains($0.id) }
            for place in out { self.picking.cancel(place.id) }
            if !out.isEmpty, !self.composer.isReadOnly, !self.composer.isEditingMessage { self.host?.conversation(self, say: MessagesWording.tooMany) }
        }
        picking.onProgress = { [weak self] id, done in self?.composer.setReadProgress(done, of: id) }
        picking.onRead = { [weak self] draft, picture in self?.composer.fillAttachment(draft, picture: picture) }
        picking.onLeftOut = { [weak self] id in self?.composer.removeAttachment(id) }
        picking.onClosed = { [weak self] in
            guard let self, self.isSurfaceShown, !self.composer.attachments.isEmpty else { return }
            self.composer.textView.becomeFirstResponder()
        }
        picking.onRefused = { [weak self] line in
            guard let self else { return }
            Haptic.nothingThere.play(in: self.view)
            self.host?.conversation(self, say: line)
        }
        composer.onTextChange = { [weak self] text in self?.draftChanged(text) }
        composer.onCancelContext = { [weak self] in self?.cancelContext() }
        composer.cardProvider = { [weak self] url, textReady in
            // Plain Team's chat takes words only: a link stays text (design §2.1).
            guard self?.team == nil else { return nil }
            return await self?.model.card(for: url, textReady: textReady)
        }
        updateMentionPeople()
        composer.setText(model.draft(in: conversationID), mentions: model.draftMentions(in: conversationID), people: composer.mentionPeople)

        jumpButton.addAction(UIAction { [weak self] _ in self?.jumpToLatest() }, for: .touchUpInside)
        jumpButton.alpha = 0

        for subview in [collectionView, composer, header, jumpButton] {
            subview.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(subview)
        }
        // VoiceOver reads the header (back, the chat's name, its word) before the history, the way
        // it is seen; the header stays last among the subviews so it draws and takes touches over
        // the history it floats on (hidden-rework, docs/research/hidden-rework.md section 5).
        (view as? ConversationRootView)?.readFirst = header
        (view as? ConversationRootView)?.readLast = composer
        let composerWidth = composer.widthAnchor.constraint(equalTo: view.widthAnchor)
        composerWidth.priority = .defaultHigh
        // On a phone on its side with the keyboard up, the header and a tray leave the history no
        // room. A list is never less than nothing high, and a required top pushed the composer
        // under the keyboard: the list gives way, and the field stays in sight. Well under required:
        // at 999 the keyboard guide itself sometimes gave way instead (test `theFaceFollowsTheRoom`).
        let listTop = collectionView.topAnchor.constraint(equalTo: header.bottomAnchor)
        listTop.priority = .defaultHigh
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: view.topAnchor),
            header.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            listTop,
            collectionView.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
            collectionView.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
            collectionView.bottomAnchor.constraint(equalTo: composer.topAnchor),
            composer.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            composer.widthAnchor.constraint(lessThanOrEqualToConstant: CGFloat(FixedChoices.messagesColumnMaxWidth)),
            // Never wider than the conversation: a reply's quote or a card's caption on one long
            // line held its width over the preferred one (a tie at 750), and Send went past the
            // side pane's edge on the Duo's inner screen (ui-polish-2, 2026-12-06).
            composer.widthAnchor.constraint(lessThanOrEqualTo: view.widthAnchor),
            composerWidth,
            composer.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor),
            jumpButton.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -Spacing.m),
            jumpButton.bottomAnchor.constraint(equalTo: composer.topAnchor, constant: -Spacing.m),
        ])

        // A double tap on a message's text opens its quick reactions (Messages' tapback). The
        // single tap waits for it only there (`shouldRequireFailureOf`), so a photo, a card or a
        // link opens at once.
        doubleTap.numberOfTapsRequired = 2
        doubleTap.addTarget(self, action: #selector(doubleTapped(_:)))
        doubleTap.delegate = self
        collectionView.addGestureRecognizer(doubleTap)
        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
        tap.delegate = self
        collectionView.addGestureRecognizer(tap)
        collectionView.addInteraction(failedMenu)
        pan.addTarget(self, action: #selector(panned(_:)))
        // One finger: its touch-down point decides reply or Back (`panStart`).
        pan.maximumNumberOfTouches = 1
        pan.delegate = self
        collectionView.addGestureRecognizer(pan)
        touchWatch.onDown = { [weak self] in self?.fingerDown() }
        touchWatch.onUp = { [weak self] in self?.fingerUp() }
        collectionView.addGestureRecognizer(touchWatch)

        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (controller: ConversationViewController, _) in
            controller.fonts = ChatFonts(category: controller.traitCollection.preferredContentSizeCategory)
            controller.measureCache = ChatMeasureCache()
            controller.layoutEpoch += 1
            controller.dropLeavingRows()
            controller.measuredWidth = 0
            controller.view.setNeedsLayout()
        }
        MessagesObservation.track(self) { [weak self] in self?.modelChanged() }
        // Uploads and downloads move their rings only: nothing is measured again.
        MessagesObservation.track(self) { [weak self] in self?.updateTransfers() }
        watchWindow()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        header.crossfade(with: transitionCoordinator, appearing: true)
        isInNavigation = true
        awayScene = nil
        updateVisibility()
        reloadDraft()
        // Plain Team: its key and the kill switch are read again when the chat shows (§8.6).
        if let team {
            team.update(facts: deviceFacts())
            Task { await team.refresh() }
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        tellVisible()
        // Back from a place (Settings, a sheet): the cards show its value and state as they are
        // now (a value is not part of the context, so they redraw whatever it says).
        helpPlacesMayHaveChanged(force: true)
        noteTeamNotice()
        team?.update(facts: deviceFacts())
        updateCountdownTicker()
        countdownIntroOnScreen()
        #if DEBUG
        startMediaWalkIfAsked()
        startHiddenWalkIfAsked()
        publishHiddenState()
        #endif
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        // Not only once it is gone: an item could come in while the chat slides away.
        composer.endWaitingSend()
        openWhenHere = nil
        openingFile = nil
        teamActions += 1
        header.crossfade(with: transitionCoordinator, appearing: false)
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        stopCountdownTicker()
        // A menu cut off by leaving: nothing waits on it any longer.
        endMenuLift()
        endMenuDrop()
        releaseRows(heldBy: menuHold)
        isInNavigation = false
        updateVisibility()
        // Off screen, no finger still holds the history and no frozen row stays off its place
        // even if the screen was already hidden before disappearing.
        fingerOn = false
        if hold != nil {
            endHoldAway()
        } else {
            thawRowMotion()
        }
        // With Messages out of sight the draft was kept as it went (`isSurfaceShown`), and may have
        // been written elsewhere since (the Duo's other screen): the older text stays here.
        if isSurfaceShown || draftTask != nil { saveDraftNow() }
        // The person moved on: the first-time line has done its work (once per account).
        endCountdownIntro()
        if isMovingFromParent || isBeingDismissed || navigationController?.isBeingDismissed == true { endLease() }
    }

    /// Whether Messages itself is on screen: the shell hides it under a post's tab or a page
    /// without taking it out of the view tree.
    var isSurfaceShown = true {
        didSet {
            guard isSurfaceShown != oldValue else { return }
            updateVisibility()
            if isSurfaceShown { reloadDraft() } else { saveDraftNow() }
            // Hidden (the surface kept, not removed): an Open still checking Plain Team's key is
            // outdated, even if the chat shows again before the check ends.
            if !isSurfaceShown { teamActions += 1 } else { noteTeamNotice() }
            updateCountdownTicker()
            // Back on screen: a row that got the first-time line while hidden is seen now.
            if isSurfaceShown { countdownIntroOnScreen() }
        }
    }

    /// A post fills the window over the conversation: it reads nothing and lets its notices come,
    /// but nobody left it. Hidden messages shown on this visit stay shown. The draft is kept as the
    /// post comes and read again as it goes: the chat's own notice, held, may write it meanwhile.
    var isCovered = false {
        // Out of sight (the pane has Messages) its text was kept as it left, and may be the older one.
        willSet { if newValue, !isCovered, isVisible { saveDraftNow() } }
        didSet {
            guard isCovered != oldValue else { return }
            tellVisible()
            if !isCovered { reloadDraft() }
        }
    }

    /// The conversation comes on screen: its field shows the saved draft. The same conversation
    /// may have been written in elsewhere meanwhile (the Duo's other screen after a fold, the
    /// side pane), and this screen's older text must not come back over it.
    private func reloadDraft() {
        guard isViewLoaded, editingMessage == nil, draftTask == nil else { return }
        if summary?.isReadOnly == true { return dropDraft() }
        let saved = model.draft(in: conversationID), mentions = model.draftMentions(in: conversationID)
        // The same words may name someone else now.
        if composer.text != saved || composer.mentions != mentions {
            composer.setText(saved, mentions: mentions, people: composer.mentionPeople)
        }
    }

    private var isInNavigation = false
    /// The window went to the background: with two, the other keeps Plain active, and nobody reads
    /// this one.
    private var isWindowAway: Bool { awayScene != nil && awayScene === viewIfLoaded?.window?.windowScene }
    /// The scene that went, kept by name: its return counts also while a fold has this view in no window.
    private weak var awayScene: UIScene?
    private var toldVisible = false
    private var hasLeftNavigation = false

    #if DEBUG
    private static let placeLog = Logger(subsystem: Signposts.subsystem, category: "chatScreens")
    #endif

    /// In a window, and in front in its navigation.
    private var isInPlace: Bool {
        !hasLeftNavigation && viewIfLoaded?.window != nil
            && ((parent as? UINavigationController).map { $0.topViewController === self } ?? true)
    }

    /// What the model hears: on screen by UIKit's word and in fact. A screen that UIKit never told
    /// it left is in no window, or no longer the one its navigation shows: it reads nothing, and
    /// no receipt goes out for it.
    private func tellVisible() {
        let shows = isVisible && !isCovered && !isWindowAway && isInPlace
        guard shows != toldVisible else { return }
        toldVisible = shows
        model.setVisible(shows, conversation: conversationID, screen: leaseID)
    }

    /// Both ways back count: a missed one would leave the chat unread on screen.
    private func watchWindow() {
        (view as? ConversationRootView)?.onWindow = { [weak self] in self?.placeMoved() }
        for name in [UIScene.didEnterBackgroundNotification, UIScene.willEnterForegroundNotification, UIScene.didActivateNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(windowMoved), name: name, object: nil)
        }
    }

    override func didMove(toParent parent: UIViewController?) {
        super.didMove(toParent: parent)
        hasLeftNavigation = parent == nil
        placeMoved()
    }

    /// It came into its window or its navigation, or left one. A fold or a turn may take the screen
    /// out and put it back in one pass: leaving counts once that pass is over, so the server hears
    /// nothing and nothing is read twice.
    private func placeMoved() {
        guard !isInPlace else { return tellVisible() }
        guard toldVisible else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.toldVisible, !self.isInPlace else { return }
            #if DEBUG
            // UIKit said it came and never that it left: the next one names its way here.
            if self.isVisible {
                Self.placeLog.notice("chat screen dropped: window \(self.viewIfLoaded?.window != nil), parent \(self.parent != nil), left \(self.hasLeftNavigation), surface \(self.isSurfaceShown)")
            }
            #endif
            self.tellVisible()
        }
    }

    @objc private func windowMoved(_ notification: Notification) {
        guard let scene = notification.object as? UIScene, scene === awayScene || scene === viewIfLoaded?.window?.windowScene else { return }
        awayScene = notification.name == UIScene.didEnterBackgroundNotification ? scene : nil
        tellVisible()
    }

    /// The model reads what arrives at once only while the conversation really shows.
    private func updateVisibility() {
        let visible = isInNavigation && isSurfaceShown
        guard visible != isVisible else { return }
        isVisible = visible
        tellVisible()
        // Off screen, a scroll is over (UIKit may never report its end). Back on screen, one whose
        // end UIKit never reported is over too. Where it rests decides the place.
        if !visible {
            fingerOn = false
            composer.endWaitingSend()
        }
        if hold != nil, !visible || (!collectionView.isDragging && !collectionView.isDecelerating && !fingerOn) {
            endHoldAway()
        }
        if !visible, let glide {
            // A move cut off by leaving is where it was going: UIKit may stop it and never say so.
            stopScrollAnimation()
            setOffset(offset(for: glide))
            glideEnded(glide)
        }
        // Leaving the screen ends the visit to its hidden messages.
        if !visible { endHiddenVisit("leave") }
        #if DEBUG
        publishHiddenState()
        #endif
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let room = composer.frame.maxY - header.frame.maxY
        if room > 0 { composer.setRoom(room) }
        placeTeamEmpty()
        let width = columnWidth
        if width > 0, width != measuredWidth {
            measure(shownMessages(), width: width)
            // A device card made from now on says this window's kind of device.
            resolvedTeam?.update(facts: deviceFacts())
        }
        let height = collectionView.bounds.height
        let taken = lastBoundsHeight > 0 ? lastBoundsHeight - height : 0
        // Nothing took or gave room: the rows' own changes place the view (`apply`). Otherwise the
        // keyboard, the composer growing or emptying, the suggestions or a reply's line did.
        var paused: Glide?
        if taken > 0 { carryOut() }
        #if DEBUG
        if taken != 0 { noteStill("h\(Int(lastBoundsHeight.rounded()))>\(Int(height.rounded()))") }
        #endif
        if taken != 0, hasShownFirstRows {
            paused = pauseGlide()
            let maxOffset = max(0, layout.contentHeight - height)
            // Each is set where it belongs, not moved by the change: UIKit may already have pulled
            // the offset in as the room grew.
            if let viewerLeavesAt, !followsNewest {
                setOffset(min(maxOffset, viewerLeavesAt))
            } else if hold?.dragging == true, lastSeenDistance < CGFloat(FixedChoices.messagesFollowDistance) {
                // The keyboard dragged down with the finger near the end, springing back: the
                // newest message rides the composer as far under it as it was.
                setOffset(min(maxOffset, max(0, layout.contentHeight - height - lastSeenDistance)))
            } else if hold != nil {
                // Under a finger (still, or dragging further up): what is under it stays put, the
                // room comes and goes at the bottom. UIKit may have pulled the offset in as the
                // room grew: it goes back, past the end if need be, and the release brings the
                // history back as any rubber band (Codex review on 9819fc7a6: a still finger near
                // the end rode the composer as it grew with typing).
                setOffset(layout.contentHeight - lastBoundsHeight - lastSeenDistance)
            } else if mayMove, followsNewest, taken < 0, awaitsSentRow {
                // Send emptied the composer, and the message's row is still being measured: the
                // history stays where the eye has it, and rises once, with the message. Following
                // the room down first made it drop by the tray's height and come back up.
                setOffset(layout.contentHeight - lastBoundsHeight - lastSeenDistance)
                cancelAutomaticOffsetAnimation()
            } else if mayMove, followsNewest {
                // Following: the newest message stays over the composer.
                setOffset(followOffset())
            } else if taken > 0 {
                // Reading further up, or a jump to a message on its way: room taken from below
                // leaves what was at the bottom of the view there. Room given back leaves the view
                // where it is.
                setOffset(min(maxOffset, max(0, collectionView.contentOffset.y + taken)))
            }
        }
        lastBoundsHeight = height
        lastSeenDistance = distanceFromEnd
        // Jump to Latest cut short by the room: at the newest message now. A jump to a message
        // goes on to where that message is now.
        if paused == .newest { runWaiting() }
        if let glide, taken != 0 { startGlide(glide) }
        if taken != 0 { endSendIntervalIfShown() }
        updateEdges()
    }

    /// The picture `carryOut` moves, while it does.
    private weak var ridingRows: UIView?

    /// The keyboard leaves the history no room (a phone on its side with a tray): the list drops
    /// its rows at once, a frame into the keyboard's rise. A picture of them rides up with the
    /// composer instead, in the keyboard's own move, and goes under the header.
    private func carryOut() {
        guard hasShownFirstRows, UIView.inheritedAnimationDuration > 0, collectionView.bounds.height < Metrics.tapTarget else { return }
        let list = collectionView.frame, top = header.frame.maxY
        // Down to the composer as it stands on screen: a tray that just grew has taken room the
        // list has not told of yet.
        let foot = composer.layer.presentation()?.frame.minY ?? top + lastBoundsHeight
        let was = CGRect(x: list.minX, y: top, width: list.width, height: min(lastBoundsHeight, foot - top)), up = was.height - list.height
        guard up > 0 else { return }
        guard let rows = view.resizableSnapshotView(from: was, afterScreenUpdates: false, withCapInsets: .zero) else { return }
        ridingRows?.removeFromSuperview()
        let window = UIView(frame: was)
        ridingRows = window
        window.clipsToBounds = true
        window.isUserInteractionEnabled = false
        window.accessibilityElementsHidden = true
        UIView.performWithoutAnimation {
            rows.frame = window.bounds
            window.addSubview(rows)
            view.insertSubview(window, aboveSubview: collectionView)
        }
        UIView.animate(withDuration: UIView.inheritedAnimationDuration, animations: {
            window.frame.size.height = list.height
            if Motion.prefersCrossfade { rows.alpha = 0 } else { rows.frame.origin.y = -up }
        }, completion: { _ in window.removeFromSuperview() })
    }

    /// Sets the offset only when it differs (a set re-lays the visible cells).
    private func setOffset(_ y: CGFloat) {
        if collectionView.contentOffset.y != y { collectionView.contentOffset.y = y }
    }

    /// A change comes while this screen's own move runs: the move stops where it is. Jump to
    /// Latest is over then (the change places the view at the newest message: `place` already
    /// says so); a jump to a message is held and goes on after the change (`startGlide`).
    /// Returns the move that was running.
    @discardableResult
    private func pauseGlide() -> Glide? {
        guard let paused = glide else { return nil }
        stopScrollAnimation()
        if paused == .newest { glide = nil }
        return paused
    }

    /// Stops whatever animates the offset (this screen's glide, a throw), where it is.
    private func stopScrollAnimation() {
        replacingOwnMove = true
        collectionView.setContentOffset(collectionView.contentOffset, animated: false)
        replacingOwnMove = false
    }

    /// Stops UIKit's animated offset clamp when layout makes the content shorter (`_adjustContentOffsetIfNecessary`,
    /// 2026-12-13 trace): left running, it keeps moving the history after this screen places the offset.
    /// Runs only with no glide under way, when idle or under a still finger, and only when the current offset
    /// still sits past the scrollable range (UIKit only starts the clamp then and has not moved it yet, so
    /// in-range layouts skip `stopScrollAnimation()` in O(1)).
    private func cancelAutomaticOffsetAnimation() {
        guard glide == nil else { return }
        let stillFinger = hold.map { !$0.dragging && !$0.coasting && fingerOn } ?? false
        let idle = hold == nil && !collectionView.isDecelerating && !collectionView.isDragging && !collectionView.isTracking
        guard idle || stillFinger else { return }
        let insets = collectionView.adjustedContentInset
        let minOffset = -insets.top
        let maxOffset = max(minOffset, collectionView.contentSize.height + insets.bottom - collectionView.bounds.height)
        let y = collectionView.contentOffset.y
        guard y < minOffset - 0.5 || y > maxOffset + 0.5 else { return }
        stopScrollAnimation()
    }

    /// After a change: following, the newest message must be at the bottom of the view. When it
    /// is not, the signpost says so (Instruments, the logs) and tests count it.
    private func checkFollow(_ change: String) {
        guard hasShownFirstRows, followsNewest, mayMove else { return }
        let off = abs(collectionView.contentOffset.y - followOffset())
        // A history shorter than the view has nothing below it.
        guard off > 0.5, layout.contentHeight > collectionView.bounds.height else { return }
        followBreaks += 1
        #if DEBUG
        let animKeys = collectionView.layer.animationKeys() ?? []
        let stack = Thread.callStackSymbols.prefix(12).joined(separator: " | ")
        followBreakLogForTests.append(
            "change=\(change) off=\(Int(off.rounded())) y=\(collectionView.contentOffset.y) follow=\(followOffset()) contentH=\(layout.contentHeight) boundsH=\(collectionView.bounds.height) place=\(String(describing: place)) glide=\(String(describing: glide)) mayMove=\(mayMove) coverMovesRunning=\(coverMovesRunning) coverMoves=\(coverMoves.count) tracking=\(collectionView.isTracking) decelerating=\(collectionView.isDecelerating) hasAnim=\(!animKeys.isEmpty) animKeys=\(animKeys.joined(separator: ",")) stack=\(stack)"
        )
        #endif
        Signposts.signposter.emitEvent(Signposts.messagesFollowBroken, "\(change, privacy: .public) \(Int(off.rounded()))")
    }

    // MARK: Model

    func refreshComposerCountdowns(for summary: ChatSummary? = nil) {
        guard let summary = summary ?? self.summary else { return }
        // Plain Team's chat takes questions only: no countdown (its send would drop it).
        let start: CountdownStart = team != nil || summary.isReadOnly || summary.isWaitingForAccept
            ? .unavailable : model.countdownStart(in: conversationID)
        if composer.countdownStart != start { composer.countdownStart = start }
    }

    private func modelChanged() {
        // A turn later: opening is not this change's work.
        if openWhenHere != nil { DispatchQueue.main.async { [weak self] in self?.openIfHere() } }
        #if DEBUG
        let started = ContinuousClock.now
        defer { lastModelChange = ContinuousClock.now - started }
        #endif
        guard let summary else {
            // The conversation is gone (deleted, left): back to the list.
            latestCountdowns = []
            stopCountdownTicker()
            if viewIfLoaded?.window != nil { host?.conversationGoBack(self) }
            return
        }
        titleButton.show(summary, animated: viewIfLoaded?.window != nil, helpLine: team?.label)
        composer.setReadOnly(summary.isReadOnly, reason: summary.readOnlyReason)
        if summary.isReadOnly { dropDraft() }
        // Countdowns only in a chat that can take them: not a request, not read-only; dimmed with
        // whose and the time left while someone else's runs (owner, 2026-12-14, 2026-12-15).
        refreshComposerCountdowns(for: summary)
        // A DM whose other side's key change waits: what is sent waits too, and the field says
        // for what. A group sends to everyone else meanwhile (its row and the bubbles say so).
        composer.setWaiting(!summary.isGroup ? summary.keyChanged.first.map { MessagesWording.waitingForKey($0.name) } : nil)
        if team == nil { typingChanged(summary.isReadOnly ? [] : summary.typing) }
        let (messages, patches) = hiddenModelChanged()
        if let team {
            // An empty Plain Team chat (got into before its welcome came): the welcome's place
            // shows as loading, the typing dots, for a while (lead, 2026-12-16).
            #if DEBUG
            DebugTouchLog.note("team dots writing=\(team.isWriting) awaits=\(team.awaitsWelcome) empty=\(messages.isEmpty) blocked=\(team.isBlockedNow)")
            #endif
            typingChanged(team.isWriting || (messages.isEmpty && team.awaitsWelcome && !team.isBlockedNow) ? summary.people : [])
            showTeamEmpty(messages.isEmpty ? summary.people.first : nil)
        }
        // A cover keeps who wrote it and its kind: the model's own messages answer for mentions.
        updateMentionPeople(messages)
        // Who a held message waits for: a DM's other person, by first name (the header has the
        // whole one), as the notifications line names them. A rename is an input of the rows.
        let name = summary.isGroup ? nil : summary.title.split(separator: " ").first.map(String.init) ?? summary.title
        let renamed = name != acceptName
        acceptName = name
        // Sends under way and Retries settle when the rows of this change show (`settleWatched`):
        // the measure finds them, so no arrival walks the history for them here.
        // By storage: the model hands the same array while nothing changed, and a compare of a long
        // history that changed near its end would walk all of it.
        guard isViewLoaded, collectionView.bounds.width > 0 else {
            latestCountdowns = nil
            stopCountdownTicker()
            return
        }
        guard renamed || !sameStorage(messages, measuredMessages) || patches != measuredPatches else {
            updateCountdownTicker()
            return
        }
        measure(messages, patches: patches, width: columnWidth)
    }

    /// A message this screen watches, as a history has it.
    nonisolated enum Watched: Equatable, Sendable {
        /// The history does not hold it (deleted, cancelled, cut away with the earlier pages).
        case missing
        case here(ChatDelivery?)

        var delivery: ChatDelivery? {
            switch self {
            case .here(let delivery): delivery
            case .missing: nil
            }
        }
    }

    /// The messages this screen watches (sends under way, Retries, those that failed again), as a
    /// history has them: found from its newest back, with the measure (off the main thread past
    /// `FixedChoices.messagesMeasureOnMainLimit`; on it for the first rows on open).
    nonisolated static func watched(_ ids: Set<UUID>, in messages: [ChatMessage]) -> [UUID: Watched] {
        guard !ids.isEmpty else { return [:] }
        var found: [UUID: Watched] = [:]
        for id in ids { found[id] = .missing }
        var left = ids.count
        for message in messages.reversed() where found[message.id] == .missing {
            found[message.id] = .here(message.delivery)
            left -= 1
            if left == 0 { break }
        }
        return found
    }

    /// The watched messages as the rows just shown have them (`watched`). A send under way that
    /// left (sent, delivered, read) tells the host; one the loaded history no longer holds (deleted,
    /// cancelled, cut away with the earlier pages) is no longer watched. True when a Retry
    /// settled: its footer changes, so the rows are measured again (Codex review on 3ed2fb811: a
    /// send deleted after it failed, or a message that failed again, made every arrival walk the
    /// history).
    /// A Retry tapped, or one that failed again, after the measure began voids it
    /// (`inputsVersion`), so an older look never undoes it (Codex review on aa347c39c: a measure
    /// begun while the Retry was "Sending" came back after its settle wait had said "Couldn't
    /// send", and took that away).
    private func settleWatched(_ found: [UUID: Watched]) -> Bool {
        guard !found.isEmpty else { return false }
        if !sendsInFlight.isEmpty {
            var left: [UUID] = [], gone: [UUID] = []
            for id in sendsInFlight {
                switch found[id] {
                case .missing?: gone.append(id)
                case .here(let delivery?)? where [.sent, .delivered, .read].contains(delivery): left.append(id)
                default: break
                }
            }
            sendsInFlight.subtract(gone)
            if !left.isEmpty {
                sendsInFlight.subtract(left)
                if isVisible { host?.conversationDidDeliverSend(self) }
            }
        }
        return settleRetries(found)
    }

    /// Where each Retry stands now: sent (done), on its way (seen), or failed again after it was
    /// on its way. True when a footer changes. A measure whose rows show began with the Retries as
    /// they stand (any change since voids it: `inputsVersion`), so each is judged as it is.
    private func settleRetries(_ found: [UUID: Watched]) -> Bool {
        guard !retrying.isEmpty || !failedAgain.isEmpty else { return false }
        var moved = false
        for id in Array(retrying.keys) {
            guard let since = retrying[id], let entry = found[id] else { continue }
            switch entry.delivery {
            case .sending?, .waitingForAccept?:
                retrySawSending.insert(id)
            case .failed?:
                // "Sending…" stays readable: a failure that comes back at once shows when the
                // settle wait ends (`retry`), never as a flicker.
                guard retrySawSending.contains(id), Date().timeIntervalSince(since) >= FixedChoices.messagesRetrySettle else { continue }
                endRetry(id, failed: true)
                moved = true
            default:
                endRetry(id, failed: false)
                moved = true
            }
        }
        // A message that left "Not sent" by any way loses its "Couldn't send".
        for id in failedAgain where found[id].map({ $0.delivery != .failed }) == true {
            failedAgain.remove(id)
            moved = true
        }
        return moved
    }

    private func endRetry(_ id: UUID, failed: Bool) {
        retrying[id] = nil
        retrySawSending.remove(id)
        if failed {
            failedAgain.insert(id)
            Haptic.failed.play(in: view)
        }
    }

    /// The notifications' second chance (`PassportNotificationsAsk.takeLine`): one line over the
    /// composer, named for the other person in a one-to-one conversation.
    /// The conversation is on screen (in the navigation, and Messages itself shows).
    var isShowing: Bool { isVisible }

    func showNotificationsLine(onTurnOn: @escaping () -> Void, onClose: @escaping () -> Void) {
        guard isViewLoaded, let summary else { return }
        // The first name, as people say it: "Know when Ana replies."
        let first = summary.title.split(separator: " ").first.map(String.init) ?? summary.title
        composer.showNotificationsLine(name: summary.isGroup ? nil : first, onTurnOn: onTurnOn, onClose: onClose)
    }

    /// Measures the history and shows it. The first time, the newest window is measured here and
    /// now so the conversation opens on its bubbles; everything else is measured off the main
    /// thread and swapped in when ready.
    /// The messages' column: the view's width, capped on a wide screen.
    var columnWidth: CGFloat { min(collectionView.bounds.width, CGFloat(FixedChoices.messagesColumnMaxWidth)) }

    /// The longest history whose arrivals are measured and planned on the main thread
    /// (`FixedChoices.messagesMeasureOnMainLimit`, or a test's override).
    private var measureOnMainLimit: Int {
        #if DEBUG
        if let measureWindowForTests { return measureWindowForTests }
        #endif
        return FixedChoices.messagesMeasureOnMainLimit
    }

    /// Whether an arrival or update may be measured and planned here, on the main thread: only
    /// when both what shows now and what will show are within `measureOnMainLimit`. A plan walks
    /// the old rows as well as the new, and the measure's cache lets go of the old rows' layouts,
    /// so anything past the limit on either side is worked out off the main thread with the
    /// measure (lead, 2026-12-11, class A; 2026-12-13: limit 0, so every arrival measures off it).
    private func worksHere(_ newMessages: Int) -> Bool {
        newMessages <= measureOnMainLimit && indexByMessage.count <= measureOnMainLimit && rowsAfterMenuMessages <= measureOnMainLimit
    }

    /// The one place a history-sized value this screen holds is replaced (rows, messages, the
    /// measure's cache, rows held under a menu): the old one is let go off the main thread, so
    /// freeing thousands of rows or messages never costs a frame, wherever the change comes from.
    private static func swap<T: Sendable>(_ slot: inout T, _ new: T) {
        #if DEBUG
        ReleaseOffMainStats.recordSwap()
        #endif
        let old = slot
        slot = new
        retire(old)
    }

    /// - Parameter patches: how the rows of `messages` that show otherwise show (covers, quotes
    ///   that read "Hidden message"): applied to the rows made here on the main thread, and to the
    ///   whole history off it, so a long chat with something hidden is never copied here.
    func measure(_ messages: [ChatMessage], patches: [UUID: HiddenPatch] = [:], width: CGFloat) {
        if width != measuredWidth {
            layoutEpoch += 1
            dropLeavingRows()
        }
        measuredWidth = width
        Self.swap(&measuredMessages, messages)
        measuredPatches = patches
        measureGeneration += 1
        let generation = measureGeneration
        let group = isGroup
        let fonts = fonts
        let now = Date()
        let retrying = Set(self.retrying.keys), failedAgain = self.failedAgain
        let watchedIDs = sendsInFlight.union(retrying).union(failedAgain)
        let acceptName = acceptName
        let takesRetries = takesRetries
        // Nothing closes under the person's finger, nor while the history moves: `runWaiting`.
        let keepsRow = keptBarRows, waited = sending.waiting
        let firstWindow = FixedChoices.messagesMeasureWindow
        let expanded = expandedStacks, editsShown = editsShown
        pickCountdownIntro(in: messages, patches: patches)
        let introMessage = countdownIntroMessage
        if !hasShownFirstRows {
            #if DEBUG
            onMainMeasuresForTests += 1
            lastMeasureRanOnMainForTests = true
            #endif
            let recent = Self.withCountdownIntro(HiddenPatch.apply(patches, to: messages.suffix(firstWindow)), on: countdownIntroMessage)
            latestCountdowns = recent.compactMap(\.countdown)
            updateCountdownTicker()
            let timeline = ChatTimeline(messages: recent, isGroup: group, now: now, retrying: retrying, failedAgain: failedAgain, acceptName: acceptName, takesRetries: takesRetries, keepsRow: keepsRow, waited: waited)
            apply(ChatMeasurer.measure(
                timeline.rows, width: width, isGroup: group, fonts: fonts, expanded: expanded, editsShown: editsShown, cache: &measureCache
            ), expanded: expanded, epoch: layoutEpoch, inputs: inputsVersion)
            // The first rows of a history longer than `messagesMeasureWindow` are its newest
            // window only: the whole history follows off the main thread.
            guard messages.count > firstWindow else {
                shownGeneration = generation
                if settleWatched(Self.watched(watchedIDs, in: messages)) {
                    measure(measuredMessages, patches: measuredPatches, width: measuredWidth)
                } else {
                    #if DEBUG
                    if !measureInFlight, !measureQueued { onMeasureSettledForTests?() }
                    #endif
                }
                return
            }
        } else if worksHere(messages.count) {
            #if DEBUG
            onMainMeasuresForTests += 1
            lastMeasureRanOnMainForTests = true
            #endif
            let shownHere = Self.withCountdownIntro(HiddenPatch.apply(patches, to: messages), on: countdownIntroMessage)
            latestCountdowns = shownHere.compactMap(\.countdown)
            updateCountdownTicker()
            let timeline = ChatTimeline(messages: shownHere, isGroup: group, now: now, retrying: retrying, failedAgain: failedAgain, acceptName: acceptName, takesRetries: takesRetries, keepsRow: keepsRow, waited: waited)
            apply(ChatMeasurer.measure(
                timeline.rows, width: width, isGroup: group, fonts: fonts, expanded: expanded, editsShown: editsShown, cache: &measureCache
            ), expanded: expanded, epoch: layoutEpoch, inputs: inputsVersion)
            shownGeneration = generation
            if settleWatched(Self.watched(watchedIDs, in: messages)) {
                measure(measuredMessages, patches: measuredPatches, width: measuredWidth)
            } else {
                #if DEBUG
                if !measureInFlight, !measureQueued { onMeasureSettledForTests?() }
                #endif
            }
            return
        } else if let splice = measureSendTail(
            messages, patches: patches, width: width, isGroup: group, now: now, retrying: retrying, failedAgain: failedAgain,
            acceptName: acceptName, expanded: expanded, editsShown: editsShown
        ) {
            // The user's own new send(s) at the end show in the same frame from a short tail
            // measure; the whole-window measure still runs off the main thread below and lands
            // with the same shape (`shownGeneration` stays for that measure so it is never stale).
            #if DEBUG
            sendTailMeasuresForTests += 1
            #endif
            let tailCountdowns = HiddenPatch.apply(patches, to: messages.suffix(splice.freshCount)).compactMap(\.countdown)
            if !tailCountdowns.isEmpty {
                latestCountdowns = (latestCountdowns ?? []) + tailCountdowns
                updateCountdownTicker()
            }
            apply(splice)
        }
        // One at a time: a newer change measures when this one is back (`measureQueued`).
        guard !measureInFlight else {
            measureQueued = true
            return
        }
        measureInFlight = true
        #if DEBUG
        offMainMeasuresForTests += 1
        #endif
        coveredUnderWay = []
        let epoch = layoutEpoch, inputs = inputsVersion
        let cache = measureCache
        // The rows shown now: the plan for showing the new ones is worked out against them, off
        // the main thread with the measure (`ChatRowsPlan`).
        let shown = rows, basis = rowsVersion
        Task { [weak self] in
            let measured = await Task.detached(priority: .userInitiated) {
                #if DEBUG
                let ranOnMain = ConversationViewController.isRunningOnMainThread()
                #endif
                let interval = Signposts.signposter.beginInterval(Signposts.messagesMeasure, "\(messages.count)")
                defer { Signposts.signposter.endInterval(Signposts.messagesMeasure, interval) }
                // Covers and covered quotes put in place here, off the main thread.
                let shownAll = ConversationViewController.withCountdownIntro(HiddenPatch.apply(patches, to: messages), on: introMessage)
                let timeline = ChatTimeline(messages: shownAll, isGroup: group, now: now, retrying: retrying, failedAgain: failedAgain, acceptName: acceptName, takesRetries: takesRetries, keepsRow: keepsRow, waited: waited)
                var cache = cache
                let rows = ChatMeasurer.measure(
                    timeline.rows, width: width, isGroup: group, fonts: fonts, expanded: expanded, editsShown: editsShown, cache: &cache
                )
                var plan = ChatRowsPlan.make(old: shown, new: rows, basis: basis)
                plan.expanded = expanded
                // The messages its replies quote, for a cover put on meanwhile.
                let quoted = Set(shownAll.lazy.compactMap { $0.quote?.messageID })
                let countdowns = shownAll.compactMap(\.countdown)
                let watched = ConversationViewController.watched(watchedIDs, in: messages)
                #if DEBUG
                return (plan: plan, cache: cache, found: watched, quoted: quoted, countdowns: countdowns, ranOnMain: ranOnMain)
                #else
                return (plan: plan, cache: cache, found: watched, quoted: quoted, countdowns: countdowns)
                #endif
            }.value
            let (plan, cache, found, quoted, countdowns) = (measured.plan, measured.cache, measured.found, measured.quoted, measured.countdowns)
            #if DEBUG
            if let barrier = self?.measureBarrierForTests { await barrier() }
            #endif
            guard let self else { return Self.retire((plan.rows, cache)) }
            #if DEBUG
            self.lastMeasureRanOnMainForTests = measured.ranOnMain
            #endif
            self.measureInFlight = false
            // Made before what may show changed: never shown, and made again below from the
            // history as it shows now.
            let covered = self.coveredUnderWay
            self.coveredUnderWay = []
            let inputsChanged = inputs != self.inputsVersion || covered.contains { id in
                quoted.contains(id) || plan.indexByMessage[id].map { plan.rows[$0].cover == nil } ?? false
            }
            if generation > self.shownGeneration, epoch == self.layoutEpoch, !inputsChanged {
                #if DEBUG
                let resumed = ContinuousClock.now
                defer { self.lastContinuation = ContinuousClock.now - resumed }
                #endif
                // The last measure's cache, as long as the history, is freed off the main thread too.
                Self.swap(&self.measureCache, cache)
                if plan.basis != self.rowsVersion, !self.worksHere(plan.indexByMessage.count) {
                    // Other rows showed since this plan was made against those before them: it is
                    // made again with a measure from the cache just kept, off the main thread, never
                    // here, where it would walk the history (Codex review on d01f5bc30).
                    #if DEBUG
                    self.measuresNotShownForTests.append("replanned")
                    #endif
                    Self.retire(plan)
                    self.measureQueued = true
                } else if plan.closesSendRow, !self.mayMove {
                    // The person took the history since: the row an upload leaves stays until they
                    // let go. Measured again with it, off the main thread too.
                    #if DEBUG
                    self.measuresNotShownForTests.append("row kept")
                    #endif
                    Self.retire(plan)
                    self.measureQueued = true
                } else {
                    self.shownGeneration = generation
                    self.latestCountdowns = countdowns
                    self.updateCountdownTicker()
                    self.apply(plan, epoch: epoch, inputs: inputs)
                    // A Retry that settled changes its footer: measured again below. Judged only
                    // while what this measure began with still stands: a Retry's wait that ended
                    // as its rows showed made "Couldn't send" since, and a "Sending" seen before it
                    // would take that away (the suites at 186360876).
                    if inputs == self.inputsVersion, self.settleWatched(found) { self.measureQueued = true }
                }
            } else {
                #if DEBUG
                self.measuresNotShownForTests.append(inputsChanged ? "voided" : "stale")
                #endif
                Self.retire((plan.rows, cache))
            }
            // What changed meanwhile measures now, from the rows just shown. After a change to
            // what may show, from the history as it shows now: the messages last asked for may be
            // from before it.
            if inputsChanged || inputs != self.inputsVersion {
                self.measureQueued = false
                self.measure(self.shownMessages(), width: self.measuredWidth)
            } else if self.measureQueued || generation != self.measureGeneration {
                self.measureQueued = false
                self.measure(self.measuredMessages, patches: self.measuredPatches, width: self.measuredWidth)
            } else {
                #if DEBUG
                if !self.measureInFlight, !self.measureQueued { self.onMeasureSettledForTests?() }
                #endif
            }
        }
    }

    /// A long history let go of: its last reference goes on a background thread, so freeing
    /// thousands of rows or messages never costs the main thread a frame. It is held a moment, so
    /// the caller's own reference (still in use) goes first.
    nonisolated static func retire<T: Sendable>(_ value: T) {
        #if DEBUG
        ReleaseOffMainStats.recordRetire()
        #endif
        releaseOffMain(value)
    }

    #if DEBUG
    /// Synchronous helper so the detached measure closure can read `Thread.isMainThread` under
    /// Swift 6 strict concurrency without hopping to the main actor.
    nonisolated private static func isRunningOnMainThread() -> Bool {
        Thread.isMainThread
    }
    #endif

    /// Rows measured on the main thread for the user's own new send(s) at the end of `messages`:
    /// replaces `rows[from...]` in place while the whole-window measure runs off the main thread.
    private struct TailSplice {
        /// First index in `rows` replaced (existing tail + any leading separator of its first
        /// message, plus the brand-new send rows).
        let from: Int
        /// First index of the brand-new rows (`rows.count` before the splice), so `.appended`
        /// rises only the new message(s).
        let appendedFrom: Int
        let rows: [ChatRowLayout]
        let heights: [CGFloat]
        let freshCount: Int
        let freshNewest: UUID
        let freshOwn: UUID
        let expanded: Set<UUID>
    }

    /// Either a full measured plan (`ChatRowsPlan`) or a send-tail splice applied in place.
    private enum ApplyChange {
        case plan(ChatRowsPlan)
        case tail(TailSplice)
    }

    private static func matchesShownMessage(_ row: ChatRowLayout, _ message: ChatMessage) -> Bool {
        switch row.row {
        case .bubble(_, let bubble): bubble.message == message
        case .keyChange(_, let shown): shown == message
        case .notice(_, let text): message.kind == .notice && text == message.text
        case .separator: false
        }
    }

    /// When `messages` is exactly the user's own new send(s) added at the end of what is already
    /// shown, measures only the affected tail on the main thread and returns the splice to apply
    /// before the off-main whole-window measure finishes. Returns nil whenever the change cannot
    /// be decided cheaply or matched to the whole-window measure's rows.
    private func measureSendTail(
        _ messages: [ChatMessage], patches: [UUID: HiddenPatch], width: CGFloat, isGroup: Bool, now: Date, retrying: Set<UUID>, failedAgain: Set<UUID>,
        acceptName: String?, expanded: Set<UUID>, editsShown: Set<UUID>
    ) -> TailSplice? {
        guard !sendsInFlight.isEmpty, !messages.isEmpty,
              !measureInFlight, !measureQueued, shownGeneration == measureGeneration - 1,
              layoutEpoch == shownLayoutEpoch, inputsVersion == shownInputsVersion,
              !menuHoldsRows, coverMovesRunning == 0, rowsAfterMenu == nil,
              coverMoves.isEmpty, hiddenAnchor == nil, !animateNextLayout else { return nil }

        let limit = FixedChoices.messagesSendTailLimit
        // Count the brand-new own send(s) at the end: each is in `sendsInFlight`, not yet in
        // `indexByMessage`, and an ordinary own message (so `lastOwn` moves to the end).
        var addedCount = 0
        var addedIDs: Set<UUID> = []
        var addsHeld = false
        var scan = messages.count - 1
        while scan >= 0 {
            let message = messages[scan]
            guard sendsInFlight.contains(message.id), indexByMessage[message.id] == nil else { break }
            guard message.isOwn, message.kind == .message else { return nil }
            addedCount += 1
            guard addedCount <= limit else { return nil }
            addedIDs.insert(message.id)
            if message.delivery == .waitingForAccept && message.notDeliveredTo.isEmpty { addsHeld = true }
            scan -= 1
        }
        guard addedCount > 0, addedIDs.count == addedCount else { return nil }

        let oldCount = messages.count - addedCount
        // Every earlier message must already be shown (O(1) count + boundary spot checks; no walk
        // of the history).
        guard oldCount == indexByMessage.count else { return nil }

        let tailStart: Int
        let contextStart: Int
        let spliceFrom: Int
        if oldCount == 0 {
            guard rows.isEmpty else { return nil }
            tailStart = 0
            contextStart = 0
            spliceFrom = 0
        } else {
            guard !rows.isEmpty,
                  let firstMessage = messages.first, rows.first?.id.message == firstMessage.id,
                  let firstRow = indexByMessage[firstMessage.id], rows.indices.contains(firstRow),
                  let lastShownRow = rows.last, lastShownRow.id.part == .message,
                  lastShownRow.id.message == messages[oldCount - 1].id,
                  indexByMessage[messages[oldCount - 1].id] == rows.count - 1 else { return nil }
            if oldCount > 2 {
                let mid = oldCount / 2
                guard let midRow = indexByMessage[messages[mid].id], midRow > firstRow, midRow < rows.count - 1 else { return nil }
            }

            // Room for existing messages in the suffix (keeping one context message before
            // `tailStart` when `tailStart > 0` so `ChatTimeline` sees the exact `previous`).
            let maxExisting = limit - addedCount - (oldCount > 1 ? 1 : 0)
            guard maxExisting >= 1 else { return nil }
            let earliestExisting = max(0, oldCount - maxExisting)

            // Re-measure at least the last shown message (its run-end tail/avatar can change),
            // plus any nearby message whose `.delivery` or `.waitingForAccept` footer will clear.
            var start = oldCount - 1
            if let prevDelivery = lastDeliveryMessage, indexByMessage[prevDelivery] != nil {
                guard let found = (earliestExisting..<oldCount).reversed().first(where: { messages[$0].id == prevDelivery }) else {
                    return nil
                }
                start = min(start, found)
            }
            if addsHeld, let prevHeld = lastHeldLineMessage, indexByMessage[prevHeld] != nil {
                guard let found = (earliestExisting..<oldCount).reversed().first(where: { messages[$0].id == prevHeld }) else {
                    return nil
                }
                start = min(start, found)
            }
            tailStart = start
            contextStart = max(0, tailStart - 1)
            guard messages.count - contextStart <= limit else { return nil }

            guard let tailMsgRow = indexByMessage[messages[tailStart].id], rows.indices.contains(tailMsgRow) else { return nil }
            let hasLeadingSeparator = tailMsgRow > 0
                && rows[tailMsgRow - 1].id == ChatTimeline.RowID(message: messages[tailStart].id, part: .separator)
            spliceFrom = hasLeadingSeparator ? tailMsgRow - 1 : tailMsgRow

            // Confirm every message in `contextStart..<oldCount` stands in the same order in `rows`,
            // and `messages[contextStart]` (whose rows are kept untouched) matches what is shown.
            var previousRow = -1
            for index in contextStart..<oldCount {
                let message = messages[index]
                guard let rowIndex = indexByMessage[message.id], rows.indices.contains(rowIndex), rowIndex > previousRow else { return nil }
                if index == contextStart, contextStart < tailStart {
                    guard rowIndex == spliceFrom - 1, Self.matchesShownMessage(rows[rowIndex], patches[message.id]?.apply(to: message) ?? message) else { return nil }
                }
                previousRow = rowIndex
            }
        }

        let interval = Signposts.signposter.beginInterval(Signposts.messagesMeasure, "tail \(messages.count - tailStart)")
        defer { Signposts.signposter.endInterval(Signposts.messagesMeasure, interval) }

        // An upload before the tail holds the new message back (a chat keeps its order).
        let firstMeasured = oldCount == 0 ? 0 : indexByMessage[messages[contextStart].id] ?? 0
        let uploadAhead = sending.uploads.contains { (indexByMessage[$0] ?? .max) < firstMeasured }
        let suffix = Self.withCountdownIntro(HiddenPatch.apply(patches, to: messages[contextStart..<messages.count]), on: countdownIntroMessage)
        let timeline = ChatTimeline(
            messages: suffix, isGroup: isGroup, now: now, retrying: retrying, failedAgain: failedAgain, acceptName: acceptName,
            takesRetries: takesRetries, uploadAhead: uploadAhead, keepsRow: keptBarRows, waited: sending.waiting
        )
        let firstTailMessage = messages[tailStart].id
        guard let timelineStart = timeline.rows.firstIndex(where: { $0.id.message == firstTailMessage }) else { return nil }
        let tailTimelineRows = timeline.rows[timelineStart...]

        // The re-measured existing rows must keep the exact same row ids (including whether
        // `messages[tailStart]` has a leading separator), and every extra row must belong to the
        // new send(s). If a leading separator would appear or disappear, skip the fast path.
        let replacedCount = rows.count - spliceFrom
        guard tailTimelineRows.count > replacedCount else { return nil }
        for offset in 0..<replacedCount {
            let row = tailTimelineRows[tailTimelineRows.index(tailTimelineRows.startIndex, offsetBy: offset)]
            guard row.id == rows[spliceFrom + offset].id else { return nil }
        }
        let appendedSliceStart = tailTimelineRows.index(tailTimelineRows.startIndex, offsetBy: replacedCount)
        for row in tailTimelineRows[appendedSliceStart...] {
            guard addedIDs.contains(row.id.message) else { return nil }
        }
        guard let newest = messages.last?.id else { return nil }

        let afterBubble = spliceFrom > 0 ? rows[spliceFrom - 1].row.isBubble : false
        let measured = ChatMeasurer.measureTail(
            tailTimelineRows, startsAtFirstRow: spliceFrom == 0, afterBubble: afterBubble, width: width, isGroup: isGroup, fonts: fonts,
            expanded: expanded, editsShown: editsShown, cache: &measureCache, updateCache: !measureInFlight
        )
        return TailSplice(
            from: spliceFrom, appendedFrom: rows.count, rows: measured, heights: measured.map(\.height),
            freshCount: addedCount, freshNewest: newest, freshOwn: newest, expanded: expanded
        )
    }

    /// Shows rows measured here and now (a short history, the first rows, rows a menu held): the
    /// plan is worked out on the main thread.
    /// - Parameter expanded: the piles of photos measured open (none known: rows a menu held).
    private func apply(_ new: [ChatRowLayout], expanded: Set<UUID> = [], epoch: Int? = nil, inputs: Int? = nil) {
        var plan = ChatRowsPlan.make(old: rows, new: new, basis: rowsVersion)
        #if DEBUG
        if hasShownFirstRows, !worksHere(plan.indexByMessage.count) { longPlansMadeHereForTests += 1 }
        #endif
        plan.expanded = expanded
        apply(plan, epoch: epoch, inputs: inputs)
    }

    private func apply(_ plan: ChatRowsPlan, epoch: Int? = nil, inputs: Int? = nil) {
        apply(.plan(plan), epoch: epoch, inputs: inputs)
    }

    private func apply(_ splice: TailSplice) {
        apply(.tail(splice))
    }

    /// Shows newly measured rows, keeping what is on screen where it is: rows added at the end
    /// arrive from below (and the view follows them when it follows the newest message), rows
    /// added above leave the view on the same message, and a change in place only updates the rows
    /// on screen. Where the view goes is `place`'s and `mover`'s (`settle`).
    private func apply(_ initialChange: ApplyChange, epoch: Int? = nil, inputs: Int? = nil) {
        let change: ApplyChange
        let newCount: Int
        let shape: ChatRowsPlan.Shape
        let freshCount: Int
        let freshNewest: UUID?
        let freshOwn: UUID?
        let expanded: Set<UUID>
        let resolvedPlan: ChatRowsPlan?
        switch initialChange {
        case .plan(var plan):
            // Worked out against rows that changed since (a cover put in place): worked out again.
            if plan.basis != rowsVersion {
                #if DEBUG
                if !worksHere(plan.indexByMessage.count) { longPlansMadeHereForTests += 1 }
                #endif
                let planExpanded = plan.expanded
                plan = ChatRowsPlan.make(old: rows, new: plan.rows, basis: rowsVersion)
                plan.expanded = planExpanded
            }
            change = .plan(plan)
            newCount = plan.rows.count
            shape = plan.shape
            freshCount = plan.freshCount
            freshNewest = plan.freshNewest
            freshOwn = plan.freshOwn
            expanded = plan.expanded
            resolvedPlan = plan
        case .tail(let splice):
            change = .tail(splice)
            newCount = splice.from + splice.rows.count
            shape = .appended(from: splice.appendedFrom)
            freshCount = splice.freshCount
            freshNewest = splice.freshNewest
            freshOwn = splice.freshOwn
            expanded = splice.expanded
            resolvedPlan = nil
        }
        // The person took the history since these rows were measured: the row an upload leaves
        // stays until they let go.
        if let plan = resolvedPlan, plan.closesSendRow, !mayMove {
            Self.retire(plan)
            return measure(measuredMessages, patches: measuredPatches, width: measuredWidth)
        }
        #if DEBUG
        // Under the person's hold, the row at the eye must stay where it is through the change.
        let heldRow = hold != nil ? rowAtTheEye() : nil
        defer { if let heldRow { noteHoldDrift(from: heldRow) } }
        #endif
        let interval = Signposts.signposter.beginInterval(Signposts.messagesApply, "\(newCount)")
        #if DEBUG
        let started = ContinuousClock.now
        #endif
        defer {
            updateLease()
            askPackageAgreements()
            Signposts.signposter.endInterval(Signposts.messagesApply, interval)
            #if DEBUG
            lastApply = ContinuousClock.now - started
            lastShownAt = ContinuousClock.now
            onRowsShownForTests?(self)
            #endif
        }
        // Under a message's menu no row comes or goes: those rows show when the message has
        // landed. A change in place (a reaction, an edit, who read it) shows at once: it fills
        // the rows that are there and reloads nothing.
        // While a cover moves no row comes or goes either: a reload would hand its cell to another
        // row and snap the move to its end (Codex round 54); they come when it has ended.
        if let plan = resolvedPlan, menuHoldsRows || coverMovesRunning > 0, hasShownFirstRows, shape != .same {
            let new = plan.rows
            // Under a move, not a menu: the rows that stay take their change now, inside the
            // move (an edit, Hide Again: carried, `carryMove`); only rows that come or go wait
            // (Codex round 55). A cover's move lasts a moment and comes from a tap: this walk of
            // the rows is not per arrival.
            if !menuHoldsRows {
                var byID: [ChatTimeline.RowID: ChatRowLayout] = [:]
                for row in new { byID[row.id] = byID[row.id] ?? row }
                apply(rows.map { byID[$0.id] ?? $0 })
            }
            // The rows held before these, as long as the history, are let go off the main thread
            // (Codex review on aa347c39c: each arrival under an open menu freed them here).
            Self.swap(&rowsAfterMenu, new)
            rowsAfterMenuMessages = plan.indexByMessage.count
            // The loaded window let go of a message on screen (it slid as messages came in, with
            // the person at the top of what is loaded): its row must go, since nothing tells the
            // screen any more whether it was hidden since. The menu closes, and the rows show.
            let onScreen = collectionView.visibleCells.compactMap { ($0 as? ChatMessageCell)?.message?.id } + [menuMessage].compactMap { $0 }
            if menuHoldsRows, onScreen.contains(where: { plan.indexByMessage[$0] == nil }) { collectionView.contextMenuInteraction?.dismissMenu() }
            return
        }
        if rowsAfterMenu != nil {
            Self.swap(&rowsAfterMenu, nil)
            rowsAfterMenuMessages = 0
        }
        let oldFirstRow = rows.first?.id
        #if DEBUG
        let oldRowCount = rows.count
        #endif
        // Covers that move with this layout (Hide, Show): only a change in place animates them.
        let moves = coverMoves
        coverMoves = [:]
        // This screen's own move gives way to the change: Jump to Latest is over (the change
        // places the view at the newest message), a jump to a message goes on after it.
        if hasShownFirstRows { pauseGlide() }
        // A group's faces where they stand now, before the rows change: those that move glide
        // from here (group-seen).
        let facesBefore = hasShownFirstRows && isGroup ? seenFaces(rows) : [:]
        // The rows on screen and how far each top is above the view's: what the eye is on stays
        // put whatever changes above it. The first of them still there after the change holds the
        // place (the top one may be the oldest message, gone as the window slid).
        // By message: a message's row is found again by the index, in a step.
        var anchors: [(message: UUID, offset: CGFloat)] = []
        if hasShownFirstRows {
            let top = collectionView.contentOffset.y, bottom = top + collectionView.bounds.height
            if var index = layout.firstIndex(below: top) {
                while index < rows.count, let frame = layout.frame(at: index), frame.minY < bottom {
                    if rows[index].id.part == .message { anchors.append((rows[index].id.message, top - frame.minY)) }
                    index += 1
                }
            }
        }
        // A message the user just showed or hid, on screen: it keeps its top where it is, at the
        // end of the history too (the end used to stay put, so a message opening above it pushed
        // everything up: the owner's "weird scroll up"). Also when a message arrives in the same
        // change: the new one waits below, under the jump button.
        var pinned: (id: ChatTimeline.RowID, offset: CGFloat)?
        if let id = hiddenAnchor, freshOwn == nil, hasShownFirstRows, let index = indexByMessage[id], rows.indices.contains(index),
           let frame = layout.frame(at: index) {
            // Where the eye sees it: mid-way through another row's move the drawn place is not
            // the model's yet.
            var top = collectionView.contentOffset.y, rowTop = frame.minY, rowHeight = frame.height
            if let cell = collectionView.cellForItem(at: IndexPath(item: index, section: 0)),
               let drawn = cell.layer.presentation(), let view = collectionView.layer.presentation() {
                top = view.bounds.minY
                rowTop = drawn.frame.minY
                rowHeight = drawn.frame.height
            }
            if rowTop + rowHeight > top, rowTop < top + collectionView.bounds.height {
                pinned = (rows[index].id, top - rowTop)
            }
        }
        hiddenAnchor = nil
        // A move asked for (Show, Hide) is this change's only: rows that come or go reload instead.
        let animates = animateNextLayout
        animateNextLayout = false
        // A Plain Team card's fold is this change's only, as the move it rides on.
        let teamCardFolds = teamFolds
        teamFolds = false
        // Someone's message comes in while the message the user just showed or hid stays where
        // it is: the view reads on from there, and Jump to Latest counts it. The user's own
        // message is followed.
        if pinned != nil, hold == nil, followsNewest, freshNewest != nil, freshOwn == nil { place = .reading }
        // The AI card its folded line opens in this change.
        var opened: UUID?
        /// Where the first anchored row still there was, as an offset now.
        func anchoredOffset() -> CGFloat? {
            for anchor in anchors {
                guard let index = indexByMessage[anchor.message], let frame = layout.frame(at: index) else { continue }
                return frame.minY + anchor.offset
            }
            return nil
        }
        /// Puts the message the user just showed or hid where the eye saw it; otherwise the first
        /// anchored row still there back where it was. Under the finger the offset is kept as it
        /// is, past an end too (a rubber band): only what changed above moves it.
        func restoreAnchor() {
            let limit = max(0, layout.contentHeight - collectionView.bounds.height)
            if let pinned, let index = indexByMessage[pinned.id.message], rows.indices.contains(index), rows[index].id == pinned.id,
               let frame = layout.frame(at: index) {
                setOffset(Self.pinnedOffset(
                    rowTop: frame.minY, rowHeight: frame.height, offset: pinned.offset, visible: collectionView.bounds.height, limit: limit
                ))
                return
            }
            if let kept = anchoredOffset() { setOffset(userScrolls ? kept : min(limit, max(0, kept))) }
        }
        /// The AI card its folded line opened shows whole, or from its top when it is taller than
        /// the view: the nearest place to where the view would stand. Nil when it shows there anyway.
        func openedOffset() -> CGFloat? {
            guard let opened, mayMove, pinned == nil, let index = indexByMessage[opened], let frame = layout.frame(at: index) else { return nil }
            let height = collectionView.bounds.height, limit = max(0, layout.contentHeight - height)
            let stands = followsNewest ? followOffset() : min(limit, max(0, anchoredOffset() ?? collectionView.contentOffset.y))
            guard frame.minY < stands || frame.maxY > stands + height else { return nil }
            return min(limit, max(0, frame.height > height || frame.minY < stands ? frame.minY : frame.maxY - height))
        }
        /// The view where `place` and `mover` say: following and free, at the newest message;
        /// otherwise the row under the eye stays put. A message the user just showed or hid stays
        /// where the eye saw it, at the end too; still near the end, the view settles to the newest
        /// message so it stays following; left above the end, the view reads on from there.
        func settle() {
            if let opened, let y = openedOffset() {
                // Following, the view stands by the card through what changes the room (the
                // keyboard leaving) until something newer comes in.
                guard followsNewest else { return setOffset(y) }
                teamOpened = opened
                place = .newest(shown: opened)
                return setOffset(followOffset())
            }
            if mayMove, followsNewest, pinned == nil { return setOffset(followOffset()) }
            restoreAnchor()
            if pinned != nil, mayMove, followsNewest {
                if isNearEnd { setOffset(followOffset()) } else { place = .reading }
            }
        }
        switch change {
        case .plan(let plan):
            Self.swap(&rows, plan.rows)
            rowsVersion += 1
            // Accept worked once the engine shows its row settled: the haptic says so then.
            if keyAccepts.confirm(plan.keyChanges) {
                Haptic.success.play(in: view)
            }
            indexByMessage = plan.indexByMessage
            // The messages that move, worked out with the rows (off the main thread in a long
            // history): only those on screen are watched, so a message coming in costs the rows in
            // view here, not every photo still on its way (Codex review on 4e1ca7328).
            moving = plan.moving
            lastDeliveryMessage = plan.lastDeliveryMessage
            lastHeldLineMessage = plan.lastHeldLineMessage
            sending = plan.sending
            if let epoch { shownLayoutEpoch = epoch }
            if let inputs { shownInputsVersion = inputs }
        case .tail(let splice):
            for index in splice.from..<rows.count {
                guard rows[index].id.part == .message else { continue }
                let id = rows[index].id.message
                indexByMessage.removeValue(forKey: id)
                moving.remove(id)
                sending.forget(id)
                if lastDeliveryMessage == id { lastDeliveryMessage = nil }
                if lastHeldLineMessage == id { lastHeldLineMessage = nil }
            }
            rows.removeSubrange(splice.from..<rows.count)
            rows.append(contentsOf: splice.rows)
            for (offset, row) in splice.rows.enumerated() {
                let index = splice.from + offset
                if row.id.part == .message { indexByMessage[row.id.message] = index }
                if case .bubble(_, let bubble) = row.row {
                    if Self.moves(bubble.message) { moving.insert(bubble.message.id) }
                    sending.note(bubble)
                    switch bubble.status {
                    case .delivery, .waitingTurn: lastDeliveryMessage = bubble.message.id
                    case .waitingForAccept(_, showsLine: true): lastHeldLineMessage = bubble.message.id
                    default: break
                    }
                }
            }
            rowsVersion += 1
        }
        #if DEBUG
        if sendWatch != nil, let oldFirstRow, rows.first?.id != oldFirstRow, rows.count < oldRowCount {
            sendSawDrop = true
        }
        #endif
        if let asked = teamOpens, let index = indexByMessage[asked.card], case .bubble(_, let bubble) = rows[index].row,
           let card = bubble.message.team?.aiCard, card.answer == nil {
            teamOpens = nil
            if asked.intents == intents { opened = asked.card }
            DispatchQueue.main.async { [weak self] in self?.teamAICardMayNeedTheRoom(asked.card) }
        }
        // The rows' places before this change serve only this change's own move.
        defer { layout.forgetBefore() }
        watchVisibleTransfers()
        // Messages that came in below what stayed (a send, someone's, the user's own from another
        // device), wherever the rows put them (an earlier page comes in above the first kept row).
        if hasShownFirstRows, let newest = freshNewest {
            arrived(freshCount, newest: newest, own: freshOwn)
            teamAICardMayNeedTheRoom(newest)
        }
        // Whether the view follows the newest message with nothing else moving it.
        let follows = mayMove && followsNewest
        let width = measuredWidth
        /// The rows' heights and tops, worked out with the plan (or spliced in place for a send's
        /// tail).
        func setRowsLayout() {
            switch change {
            case .plan(let plan):
                layout.setLayout(heights: plan.heights, tops: plan.tops, rowsHeight: plan.rowsHeight, width: width)
            case .tail(let splice):
                layout.replaceTail(from: splice.from, heights: splice.heights, width: width)
            }
            dropOutdatedLeavingRows()
        }

        if !hasShownFirstRows {
            hasShownFirstRows = true
            // Someone already typing when the conversation opens: the bubble is simply there.
            if !typingPeople.isEmpty {
                typingShown = true
                typingView.isHidden = false
                typingView.show(typingPeople, isGroup: isGroup, fonts: fonts, animated: false)
            }
            layout.footer = typingShown ? ChatTypingView.height(fonts: fonts) : 0
            setRowsLayout()
            #if DEBUG
            DebugTouchLog.note("chat reload 1871")
            #endif
            collectionView.reloadData()
            collectionView.layoutIfNeeded()
            cancelAutomaticOffsetAnimation()
            setOffset(followOffset())
            updateJump()
            if let openInterval {
                Signposts.signposter.endInterval(Signposts.messagesOpenConversation, openInterval)
                self.openInterval = nil
            }
        } else if let plan = resolvedPlan, shape == .same {
            setRowsLayout()
            // Rows that changed shape (a cover closing or opening) in cells UIKit keeps off
            // screen take the new one before a scroll brings them back (`reconfigureKept`).
            let reshaped = plan.changedInPlace
            // Someone read on: their face leaves one message for another, and the rows make and
            // close its room in the same move.
            let seenMoved = isGroup && plan.seenMoved
            // A key change accepted: its card folds into one line and what is below follows it.
            // The same for an accepted request: what waited goes, its clocks leave and the rows
            // close up.
            // "Sent" arriving lifts the chat by its line the same way, not in one frame. With Reduce
            // Motion it is there at once: a crossfade of the history for every message is no better.
            let lineGlides = plan.lineArrives && !Motion.prefersCrossfade
            let settles = plan.settles || animates || seenMoved || coverMovesRunning > 0 || lineGlides
            // A reconfigure lays every visible row out in its new place at once, so a move does
            // it after its own layout pass (Hide Again jumped in one frame, docs/research/hidden-rework.md).
            if !settles || Motion.prefersCrossfade { reconfigureKept(reshaped) }
            let folds = teamCardFolds && moves.isEmpty
            if settles, Motion.prefersCrossfade, moves.values.contains(true) {
                // Reduce Motion: Hide covers in one frame, nothing fades (with a show in the
                // same change too: no crossfade ever draws a covered message).
                collectionView.layoutIfNeeded()
                cancelAutomaticOffsetAnimation()
                settle()
                reconfigureVisible()
            } else if settles, Motion.prefersCrossfade {
                // Reduce Motion: the new shape in a crossfade of the history, nothing moves: the
                // block runs inside the transition's animation, so its layout is kept out of it.
                Motion.crossfade(collectionView) {
                    UIView.performWithoutAnimation {
                        self.reconfigureVisible()
                        self.collectionView.layoutIfNeeded()
                        self.cancelAutomaticOffsetAnimation()
                        settle()
                    }
                }
            } else if settles, folds {
                // A Plain Team card folding (a device card's choice): the bubble and the card
                // shrink in the same spring as the rows close up, so no edge jumps.
                Motion.animate(Motion.content) {
                    self.reconfigureVisible()
                    self.collectionView.layoutIfNeeded()
                    self.cancelAutomaticOffsetAnimation()
                    settle()
                }
                // Kept cells off screen take their new shape too (a report folded while scrolled
                // away never comes back with its buttons).
                reconfigureKept(reshaped)
            } else if settles {
                // A cover closing over its message, or opening off it (docs/ui-reference.md,
                // "Hidden messages"), from the row's shape before this layout.
                let moving = coverCells(moves)
                // Rows whose cover is still on its way from an earlier move and that this change
                // does not move anew (an edit, a picture's size, another row's Show): their move
                // goes on from where it is drawn to their new shape, in this move, which ends it.
                // Left to the earlier move, an outline kept its old target until that move's end,
                // then the message popped out of it (independent Codex review, round 24).
                let carried = collectionView.visibleCells.compactMap { $0 as? ChatMessageCell }.filter { cell in
                    cell.coverMoving && !moving.contains { $0.0 === cell }
                }
                coverMoveCount += 1
                let move = coverMoveCount
                for (cell, covering) in moving {
                    if covering { cell.beginCover() } else { cell.beginReveal() }
                    cell.moveID = move
                }
                for cell in carried {
                    cell.carryMove()
                    cell.moveID = move
                }
                reconfigureVisible(settlingCovers: false)
                // Each moving row starts from its shape before this layout: the parts around the
                // message (its footer, time, faces) where they stood, and a lifting cover's
                // content seen only through the opening cover.
                for (cell, _) in moving { cell.holdShapeForMove() }
                for cell in carried { cell.holdShapeForMove(carried: true) }
                let rowsMoving = moving.map(\.0) + carried
                // The faces' copies start where the faces were, before the rows move.
                let glide = seenMoved ? startSeenGlide(from: facesBefore, shift: 0) : nil
                let reveals = moves.values.contains(false), covers = moves.values.contains(true)
                let coverMove = !rowsMoving.isEmpty || reveals || covers
                let interval = reveals || covers
                    ? Signposts.signposter.beginInterval(reveals ? Signposts.messagesHiddenRevealMove : Signposts.messagesHiddenCoverMove)
                    : nil
                // While a cover moves, any other change of these rows (a file's state, a photo's
                // size coming in) joins the move from where it is drawn instead of snapping it.
                // A read face's glide is not a cover move: counting it apart keeps arrivals during
                // it on the off-main plan path instead of walking the whole history here.
                if coverMove { coverMovesRunning += 1 }
                if glide != nil { seenMovesRunning += 1 }
                // A Core Animation spring: the render server draws every frame of it at the
                // screen's rate. UIKit's own stepping of a SwiftUI animation ran at 60 Hz on a
                // 120 Hz screen (docs/research/tab-gallery-feel.md, docs/research/hidden-rework.md).
                Motion.animate(spring: Motion.contentSpring) {
                    // The history's new place first, then one layout pass there. Laid out at the
                    // old place first, a row that is on screen at the new one lost its cell (it
                    // was off screen in between), and a second cell slid in for it beside the
                    // leaving one: the message drawn twice (Hide Again, Duo inner screen).
                    settle()
                    self.collectionView.layoutIfNeeded()
                    if self.mayMove, self.followsNewest { self.setOffset(self.followOffset()) }
                    for cell in rowsMoving { cell.settleCover() }
                    // Cells the scroll brought in are there before the faces wait in them.
                    if glide != nil { self.collectionView.layoutIfNeeded() }
                    glide?.land()
                } completion: {
                    if coverMove {
                        self.coverMovesRunning -= 1
                        // Rows that came or went during the move come now (a menu still up keeps them).
                        // Measured again from the history as it is now, not the rows held back then.
                        if self.coverMovesRunning == 0, !self.menuHoldsRows, self.rowsAfterMenu != nil {
                            Self.swap(&self.rowsAfterMenu, nil)
                            self.rowsAfterMenuMessages = 0
                            self.measure(self.shownMessages(), width: self.columnWidth)
                        }
                    }
                    if let glide {
                        self.seenMovesRunning -= 1
                        glide.finish()
                        if self.activeSeenGlide === glide { self.activeSeenGlide = nil }
                    }
                    // This move's rows, on screen or scrolled off meanwhile (a reused one has
                    // left it); any other held cover takes its place at once.
                    for cell in rowsMoving where cell.moveID == move { cell.endCoverTransition() }
                    for case let cell as ChatMessageCell in self.collectionView.visibleCells { cell.endCoverNow() }
                    if let interval {
                        Signposts.signposter.endInterval(reveals ? Signposts.messagesHiddenRevealMove : Signposts.messagesHiddenCoverMove, interval)
                    }
                }
                // The rows are in their moving layout now: kept cells off screen take their shape.
                reconfigureKept(reshaped)
            } else {
                collectionView.layoutIfNeeded()
                cancelAutomaticOffsetAnimation()
                settle()
                reconfigureVisible()
            }
        } else if case .appended(let from) = shape {
            // Appended: new messages at the end.
            let added = (from..<rows.count).map { IndexPath(item: $0, section: 0) }
            // No batch update: the rows are placed at once, then what is on screen glides from
            // where it was and the new rows rise in from the composer. (UIKit's own insert
            // animation left rows behind when a reload followed it within the same moment, as
            // the engine's answer to a send does.)
            let before = collectionView.contentOffset.y
            // The bubble ended a moment ago and someone's message is here: it becomes the message.
            let senders = Set(added.compactMap { index -> UUID? in
                if case .bubble(_, let bubble) = rows[index.item].row, !bubble.message.isOwn { bubble.message.sender.id } else { nil }
            })
            // Its typing ended just before (the usual order), or everyone still shown as typing
            // is who just wrote (the message came first).
            let handoff = typingShown && !senders.isEmpty && typingPeople.allSatisfy { senders.contains($0.id) }
            if handoff {
                typingLeave?.cancel()
                typingLeave = nil
                typingMoves += 1
                typingShown = false
                layout.footer = 0
            }
            setRowsLayout()
            let leaving = follows && !Motion.prefersCrossfade ? standInsForLeavingRows(newOffset: followOffset()) : []
            #if DEBUG
            DebugTouchLog.note("chat reload 2036")
            #endif
            collectionView.reloadData()
            collectionView.layoutIfNeeded()
            cancelAutomaticOffsetAnimation()
            if follows {
                setOffset(followOffset())
                collectionView.layoutIfNeeded()
                updateJump()
                let shift = collectionView.contentOffset.y - before
                let fresh = Set(added)
                let cells = collectionView.visibleCells
                // A message that takes the typing bubble's place arrives where the bubble was: it
                // does not rise from the composer, and the bubble fades into it (ui-motion §4.2,
                // a crossfade when the place does not change).
                let rise = handoff ? 0 : Motion.rowRise
                #if DEBUG
                risesForTests += 1
                lastRiseAt = .now
                #endif
                for cell in cells {
                    let isNew = collectionView.indexPath(for: cell).map(fresh.contains) ?? false
                    if isNew { cell.alpha = 0 }
                    if !Motion.prefersCrossfade { cell.transform = CGAffineTransform(translationX: 0, y: shift + (isNew ? rise : 0)) }
                }
                // Stand-ins still on their way out go on from where they are drawn.
                for old in leavingRows.values {
                    _ = Self.stopTransformMotion(old.view)
                    old.view.transform = old.view.transform.translatedBy(x: 0, y: shift)
                }
                for (id, picture) in leaving {
                    leavingRows[id]?.view.removeFromSuperview()
                    collectionView.insertSubview(picture.view, at: 0)
                    picture.view.transform = CGAffineTransform(translationX: 0, y: shift)
                    leavingRows[id] = picture
                }
                leavingMove += 1
                let leavingMove = leavingMove
                if handoff, !Motion.prefersCrossfade {
                    // The bubble keeps its frame, which is now the new row's place, and moves
                    // with the history from where it was on screen.
                    typingView.transform = CGAffineTransform(translationX: 0, y: shift)
                }
                let move = typingMoves
                let interval = handoff ? Signposts.signposter.beginInterval(Signposts.messagesTypingBubble, "message") : nil
                // A face that moved with the new rows (someone wrote, so their face left the
                // message it stood under) leaves from where it was on screen.
                let glide = isGroup ? startSeenGlide(from: facesBefore, shift: shift) : nil
                if glide != nil { seenMovesRunning += 1 }
                // No bounce: nothing threw the new message (docs/ui-motion.md §3). A Core Animation
                // spring (`Motion.content`'s curve): a finger that comes down stops the rows where
                // they are drawn (`freezeRowMotion`). Stepped by UIKit as a SwiftUI animation, a
                // value set over it did not stop it, and rising rows went on 7.7 pt under a still
                // finger (UI test at 073293dc2).
                Motion.animate(spring: Motion.contentSpring) {
                    for cell in cells {
                        cell.alpha = 1
                        cell.transform = .identity
                    }
                    for picture in self.leavingRows.values { picture.view.transform = .identity }
                    if handoff {
                        self.typingView.alpha = 0
                        self.typingView.transform = .identity
                    }
                    glide?.land()
                } completion: {
                    if leavingMove == self.leavingMove { self.dropLeavingRows() }
                    if let glide {
                        self.seenMovesRunning -= 1
                        glide.finish()
                        if self.activeSeenGlide === glide { self.activeSeenGlide = nil }
                    }
                    if let interval { Signposts.signposter.endInterval(Signposts.messagesTypingBubble, interval) }
                    guard handoff, move == self.typingMoves else { return }
                    self.typingView.isHidden = true
                    self.typingView.alpha = 1
                }
            } else {
                settle()
                if isGroup, let glide = startSeenGlide(from: facesBefore, shift: 0, rebase: true) {
                    seenMovesRunning += 1
                    Motion.animate(Motion.content, changes: { glide.land() }, completion: Motion.ensured(Motion.contentSpring) {
                        self.seenMovesRunning -= 1
                        glide.finish()
                        if self.activeSeenGlide === glide { self.activeSeenGlide = nil }
                    })
                }
                updateJump()
                if handoff {
                    typingView.isHidden = true
                    typingView.alpha = 1
                }
            }
        } else {
            dropLeavingRows()
            // A read-receipt glide still flying over the old frames finishes now so its copies do
            // not land on shifted rows after the reload.
            activeSeenGlide?.finish()
            activeSeenGlide = nil
            setRowsLayout()
            #if DEBUG
            DebugTouchLog.note("chat reload 2118")
            #endif
            collectionView.reloadData()
            collectionView.layoutIfNeeded()
            cancelAutomaticOffsetAnimation()
            // Older messages came in above, one went away, the window slid as one came in (a long
            // chat's every new message), or the server set the order. Following, the newest message
            // stays over the composer; reading further up (or under the finger), the same message
            // stays under the eye and Jump to Latest counts what arrived below (`arrived`).
            settle()
            updateJump()
        }
        // The message the user showed or hid: VoiceOver reads it as it is now (what it holds, or
        // "Hidden message"), in a crossfade or with a message arriving in the same change too, so
        // the answer to the double tap is heard.
        if !moves.isEmpty, voiceOver.isRunning(), let id = pinned?.id.message,
           let cell = collectionView.visibleCells.lazy.compactMap({ $0 as? ChatMessageCell })
            .first(where: { $0.message?.id == id && ($0.layout?.cover == nil) != (moves[id] ?? false) }) {
            voiceOver.post(.layoutChanged, cell)
        }
        if let hiddenPicture { setPostPictureHidden(hiddenPicture) }
        placeTyping()
        updateEdges()
        checkFollow("rows")
        lastSeenDistance = distanceFromEnd
        endSendIntervalIfShown()
        if let earlierInterval, rows.first?.id != oldFirstRow {
            self.earlierInterval = nil
            Signposts.signposter.endInterval(Signposts.messagesLoadEarlier, earlierInterval)
        }
        shownExpanded = expanded
        // Under a still finger nothing moves the history: an animation of the offset UIKit runs
        // after the change stops where it is (the busy group at 073293dc2: after each change of
        // rows under a still press, UIKit's scroll animation moved the offset 1 to 22 pt a frame,
        // the row at the eye up to 102 pt).
        if let held = hold, !held.dragging, !held.coasting, fingerOn { stopScrollAnimation() }
        if let glide {
            // A jump to a message the change held: on to where its message is now.
            startGlide(glide)
        } else {
            // What waited for these rows, or for nothing to move the history (a jump, a grid's
            // reveal); with nothing waiting, at the newest message (a send shown, a Jump to
            // Latest the rows cut short), the earlier pages go.
            runWaiting()
        }
    }

    /// Where the history scrolls so a row the user showed or hid stays where it was: its top
    /// `offset` below (negative) or above the view's top, as before the change. A row that opens
    /// past the view's bottom rises just enough to show whole, never past the view's top; one
    /// taller than the view keeps its top at the top. `limit` is the furthest the history scrolls.
    nonisolated static func pinnedOffset(rowTop: CGFloat, rowHeight: CGFloat, offset: CGFloat, visible: CGFloat, limit: CGFloat) -> CGFloat {
        var y = rowTop + offset
        let overflow = rowTop + rowHeight - (y + visible)
        if overflow > 0 { y += min(overflow, max(0, rowTop - y)) }
        return min(max(0, limit), max(0, y))
    }

    // MARK: Typing

    /// The bubble's frame is the layout's footer: under the last row, in the messages' column.
    private func placeTyping() {
        guard typingShown, typingView.transform.isIdentity else { return }
        let frame = layout.footerFrame
        if typingView.frame != frame { typingView.frame = frame }
    }

    /// Who is typing changed. One arrives: the bubble grows in and the history makes room in the
    /// same move. All stopped: the bubble holds its place a moment for the message that may
    /// follow, then fades and its room closes.
    private func typingChanged(_ people: [ChatPerson]) {
        guard people != typingPeople else { return }
        typingPeople = people
        typingLeave?.cancel()
        typingLeave = nil
        // Before the first rows, `apply` shows it with them.
        guard isViewLoaded, hasShownFirstRows else { return }
        if people.isEmpty {
            guard typingShown else { return }
            typingLeave = Task { [weak self] in
                try? await Task.sleep(for: .seconds(FixedChoices.messagesTypingHandoff))
                guard !Task.isCancelled, let self else { return }
                self.typingLeave = nil
                self.hideTyping()
            }
        } else if typingShown {
            // Someone joined or stopped while others write: only the faces change.
            #if DEBUG
            let animated = !animationsOffForTests
            #else
            let animated = true
            #endif
            typingView.show(people, isGroup: isGroup, fonts: fonts, animated: animated)
        } else {
            showTyping(people)
        }
    }

    private func showTyping(_ people: [ChatPerson]) {
        typingMoves += 1
        // A Jump to Latest still moving ends here, at the newest message. A jump to a message
        // goes on: the bubble's room is below it.
        let jumpCut = cutGlideToNewest()
        let follows = mayMove && followsNewest
        typingShown = true
        // A leave or a handoff still fading: the bubble starts over from here.
        typingView.layer.removeAllAnimations()
        typingView.bubbleView.layer.removeAllAnimations()
        typingView.transform = .identity
        typingView.bubbleView.transform = .identity
        typingView.alpha = 1
        typingView.bubbleView.alpha = 1
        typingView.isHidden = false
        let before = collectionView.contentOffset.y
        layout.footer = ChatTypingView.height(fonts: fonts)
        typingView.frame = layout.footerFrame
        typingView.show(people, isGroup: isGroup, fonts: fonts, animated: false)
        typingView.layoutIfNeeded()
        collectionView.layoutIfNeeded()
        // Reading further up (or under the finger): the bubble takes its room below, and nothing
        // on screen moves.
        guard follows, view.window != nil else {
            if jumpCut { runWaiting() }
            // The newest message is further under the view now: a keyboard dragged on keeps it so.
            lastSeenDistance = distanceFromEnd
            updateJump()
            updateEdges()
            return
        }
        setOffset(followOffset())
        collectionView.layoutIfNeeded()
        if jumpCut { runWaiting() }
        endSendIntervalIfShown()
        let shift = collectionView.contentOffset.y - before
        let cells = collectionView.visibleCells
        #if DEBUG
        if animationsOffForTests {
            let interval = Signposts.signposter.beginInterval(Signposts.messagesTypingBubble, "in")
            UIView.performWithoutAnimation {
                for cell in cells { cell.transform = .identity }
                typingView.alpha = 1
                typingView.transform = .identity
                typingView.bubbleView.transform = .identity
            }
            Signposts.signposter.endInterval(Signposts.messagesTypingBubble, interval)
            lastSeenDistance = distanceFromEnd
            updateEdges()
            return
        }
        #endif
        typingView.alpha = 0
        if !Motion.prefersCrossfade {
            // Everything starts where it was; the bubble starts small at the avatar's side.
            for cell in cells { cell.transform = CGAffineTransform(translationX: 0, y: shift) }
            typingView.transform = CGAffineTransform(translationX: 0, y: shift)
            typingView.bubbleView.transform = typingView.foldedTransform()
        }
        let interval = Signposts.signposter.beginInterval(Signposts.messagesTypingBubble, "in")
        Motion.animate(spring: Motion.contentSpring) {
            for cell in cells { cell.transform = .identity }
            self.typingView.alpha = 1
            self.typingView.transform = .identity
            self.typingView.bubbleView.transform = .identity
        } completion: {
            Signposts.signposter.endInterval(Signposts.messagesTypingBubble, interval)
        }
        lastSeenDistance = distanceFromEnd
        updateEdges()
    }

    /// The bubble leaves: its ink goes first and it folds toward the edge it came from
    /// (`stepFadeOut`), then its room closes (`Motion.content`).
    private func hideTyping() {
        guard typingShown else { return }
        typingMoves += 1
        let move = typingMoves
        typingShown = false
        let interval = Signposts.signposter.beginInterval(Signposts.messagesTypingBubble, "out")
        let folds = !Motion.prefersCrossfade && view.window != nil
        let finish = {
            // The bubble came back meanwhile: this leave is over.
            guard move == self.typingMoves else {
                Signposts.signposter.endInterval(Signposts.messagesTypingBubble, interval)
                return
            }
            self.typingView.isHidden = true
            self.typingView.alpha = 1
            self.typingView.bubbleView.transform = .identity
            let before = self.collectionView.contentOffset.y
            // A jump to a message still moving goes on to it, and under the finger nothing moves:
            // the bubble's room leaves below (past the end under the finger, the release brings
            // the history back as any rubber band).
            if self.userScrolls || self.glidesToMessage {
                self.layout.footer = 0
                self.collectionView.layoutIfNeeded()
                self.cancelAutomaticOffsetAnimation()
                // UIKit pulls the offset into the shorter content: under the person's hold it goes
                // back, past the end if need be (Codex review on 9819fc7a6).
                if self.userScrolls { self.setOffset(before) }
                self.lastSeenDistance = self.distanceFromEnd
                self.updateJump()
                self.updateEdges()
                Signposts.signposter.endInterval(Signposts.messagesTypingBubble, interval)
                return
            }
            // A Jump to Latest still moving ends here, at the newest message. A corrective glide
            // back inside bounds pauses across the footer's removal and resumes against the new end.
            let jumpCut = self.cutGlideToNewest()
            let pausedInBounds = self.glide == .inBounds ? self.pauseGlide() : nil
            let follows = self.mayMove && self.followsNewest
            // The offset moves inside the shorter content before the content shrinks. Left past
            // the end, the scroll view brings it back itself, in its own animation and on top
            // of this one: the history then came to rest a bubble too low.
            let limit = max(0, self.layout.contentHeight - self.layout.footer - self.collectionView.bounds.height)
            let follow = self.followOffset(contentHeight: self.layout.contentHeight - self.layout.footer)
            let target = follows ? follow : min(before, limit)
            if target != before { self.collectionView.setContentOffset(CGPoint(x: 0, y: target), animated: false) }
            self.layout.footer = 0
            self.collectionView.layoutIfNeeded()
            self.cancelAutomaticOffsetAnimation()
            if pausedInBounds != nil { self.startGlide(.inBounds) }
            if jumpCut { self.runWaiting() }
            self.endSendIntervalIfShown()
            let shift = self.collectionView.contentOffset.y - before
            let cells = self.collectionView.visibleCells
            #if DEBUG
            if self.animationsOffForTests {
                UIView.performWithoutAnimation {
                    for cell in cells { cell.transform = .identity }
                }
                Signposts.signposter.endInterval(Signposts.messagesTypingBubble, interval)
                self.lastSeenDistance = self.distanceFromEnd
                self.updateJump()
                self.updateEdges()
                return
            }
            #endif
            if shift != 0, !Motion.prefersCrossfade {
                for cell in cells { cell.transform = CGAffineTransform(translationX: 0, y: shift) }
            }
            Motion.animate(spring: Motion.contentSpring) {
                for cell in cells { cell.transform = .identity }
            } completion: {
                Signposts.signposter.endInterval(Signposts.messagesTypingBubble, interval)
            }
            self.lastSeenDistance = self.distanceFromEnd
            self.updateJump()
            self.updateEdges()
        }
        #if DEBUG
        if animationsOffForTests {
            UIView.performWithoutAnimation {
                self.typingView.alpha = 0
                if folds { self.typingView.bubbleView.transform = self.typingView.foldedTransform() }
            }
            finish()
            return
        }
        #endif
        UIView.animate(withDuration: view.window == nil ? 0 : Motion.stepFadeOut, delay: 0, options: [.curveLinear, .beginFromCurrentState]) {
            self.typingView.alpha = 0
            if folds { self.typingView.bubbleView.transform = self.typingView.foldedTransform() }
        } completion: { _ in
            finish()
        }
    }

    /// The visible cells whose cover moves, and which way.
    private func coverCells(_ moves: [UUID: Bool]) -> [(ChatMessageCell, Bool)] {
        guard !moves.isEmpty else { return [] }
        return collectionView.visibleCells.compactMap { cell in
            guard let cell = cell as? ChatMessageCell, let id = cell.message?.id, let covering = moves[id] else { return nil }
            return (cell, covering)
        }
    }

    /// - Parameter settlingCovers: a cover held by Hide or Show takes its place at once (false:
    ///   the caller animates it).
    func reconfigureVisible(settlingCovers: Bool = true) {
        for cell in collectionView.visibleCells {
            guard let indexPath = collectionView.indexPath(for: cell), rows.indices.contains(indexPath.item) else { continue }
            if let cell = cell as? ChatKeyChangeCell {
                cell.configure(rows[indexPath.item], fonts: fonts)
                continue
            }
            guard let cell = cell as? ChatMessageCell else { continue }
            cell.configure(rows[indexPath.item], fonts: fonts, pictures: pictures, media: mediaContext)
            if settlingCovers { cell.endCoverNow() }
        }
    }

    /// Rows changed in place that are not on screen. UIKit may still hold a cell for one (a
    /// prefetched cell, or one that just left the screen) and bring it back as it was, without
    /// asking for it again: after Hide Again, a shown message, or a cover the size of one. The
    /// visible cells are the caller's. Visible means a cell in `visibleCells`: a row whose index
    /// path shows but whose cell is not there (the lifted message under its menu) is kept, so it
    /// takes its new shape too (independent Codex review, round 22).
    func reconfigureKept(_ indices: some Sequence<Int>) {
        let visible = Set(collectionView.visibleCells.compactMap { collectionView.indexPath(for: $0) })
        let kept = indices.compactMap { index -> IndexPath? in
            let path = IndexPath(item: index, section: 0)
            return rows.indices.contains(index) && !visible.contains(path) ? path : nil
        }
        guard !kept.isEmpty else { return }
        #if DEBUG
        DebugTouchLog.note("chat reconfigure \(kept.count)")
        #endif
        UIView.performWithoutAnimation { collectionView.reconfigureItems(at: kept) }
    }

    /// A cell UIKit kept off screen comes back drawn for the column's last width: the layout pass
    /// for a new one drops the rows at the end before the view is back on them (`apply`), and a
    /// row's height says nothing of it (one line is as tall at both). Left as it was, the user's
    /// own bubble stood at the wide column's edge, out of the narrow pane, with empty room in its
    /// place. Judged as it comes on screen: nothing here walks the history.
    private func takeColumnWidth(_ cell: UICollectionViewCell, at indexPath: IndexPath) {
        guard rows.indices.contains(indexPath.item) else { return }
        let width = rows[indexPath.item].width
        if let cell = cell as? ChatMessageCell, let shown = cell.layout?.width, shown != width {
            UIView.performWithoutAnimation {
                cell.configure(rows[indexPath.item], fonts: fonts, pictures: pictures, media: mediaContext)
            }
        } else if let cell = cell as? ChatKeyChangeCell, let shown = cell.layout?.width, shown != width {
            UIView.performWithoutAnimation { cell.configure(rows[indexPath.item], fonts: fonts) }
        }
    }

    private var mediaContext: ChatMediaContext {
        ChatMediaContext(
            pictures: mediaPictures, stackTop: { [weak self] id in self?.stackTops[id] ?? 0 },
            transfer: { [weak self] id in self?.model.transfer(of: id) }
        )
    }

    /// The messages that move (`moves`), as the last rows shown have them.
    private var moving: Set<UUID> = []

    /// Watches the transfers of the messages on screen that move, by the cells' own messages:
    /// after rows show, and as cells come into view (`willDisplay`). Costs the rows in view.
    private func watchVisibleTransfers() {
        var ids = Set<UUID>()
        if !moving.isEmpty {
            for case let cell as ChatMessageCell in collectionView.visibleCells {
                if let id = cell.message?.id, moving.contains(id) { ids.insert(id) }
            }
        }
        if transferWatch.ids != ids { transferWatch.ids = ids }
    }

    func collectionView(_ collectionView: UICollectionView, willDisplay cell: UICollectionViewCell, forItemAt indexPath: IndexPath) {
        takeColumnWidth(cell, at: indexPath)
        if team != nil { teamNoticeWillDisplay(cell) }
        // A drag brought back a row that was on its way out: the row itself shows, where its
        // picture stood.
        if !leavingRows.isEmpty, rows.indices.contains(indexPath.item), let picture = leavingRows[rows[indexPath.item].id] {
            picture.view.isHidden = true
            cell.transform = frozenRows[rows[indexPath.item].id] ?? .identity
        }
        // A row a glide's copy flies to, scrolled in mid-glide: its answer face waits too.
        if let cell = cell as? ChatMessageCell {
            remeasureIfCountdownMovedOn(cell)
            countdownIntroWillDisplay(cell)
        }
        guard !moving.isEmpty, let cell = cell as? ChatMessageCell, let id = cell.message?.id, moving.contains(id) else { return }
        // Its × is where it stays before the row is first drawn: it does not slide there.
        if let frame = layout.frame(at: indexPath.item) {
            UIView.performWithoutAnimation { cell.keepCancelInSight(below: collectionView.contentOffset.y - frame.minY) }
        }
        guard !transferWatch.ids.contains(id) else { return }
        transferWatch.ids.insert(id)
    }

    /// The × of a send whose top is under the header stays in sight (`ChatMediaView.keepCancelInSight`).
    /// Looks only at the messages on screen that move: none, and a scroll costs nothing here.
    private func keepCancelsInSight() {
        guard !transferWatch.ids.isEmpty else { return }
        for id in transferWatch.ids {
            guard let index = indexByMessage[id], let frame = layout.frame(at: index),
                  let cell = collectionView.cellForItem(at: IndexPath(item: index, section: 0)) as? ChatMessageCell, cell.message?.id == id
            else { continue }
            cell.keepCancelInSight(below: collectionView.contentOffset.y - frame.minY)
        }
    }

    func collectionView(_ collectionView: UICollectionView, didEndDisplaying cell: UICollectionViewCell, forItemAt indexPath: IndexPath) {
        if !leavingRows.isEmpty, rows.indices.contains(indexPath.item) { leavingRows[rows[indexPath.item].id]?.view.isHidden = false }
        guard let id = (cell as? ChatMessageCell)?.message?.id, transferWatch.ids.contains(id) else { return }
        transferWatch.ids.remove(id)
    }

    /// The messages whose bar's row stays when their photos or video are up or here.
    private var keptBarRows: Set<UUID> { mayMove ? sending.received : sending.rows.union(sending.received) }

    /// The bars of messages on their way up or down, and a file's ring, follow `transfer(of:)`. Reads each watched
    /// message's (so a change to any of them, or to which are watched, runs this again), and
    /// touches only visible cells.
    private func updateTransfers() {
        #if DEBUG
        let started = ContinuousClock.now
        defer { lastTransfers = ContinuousClock.now - started }
        #endif
        var fractions: [UUID: Double?] = [:]
        // Only the messages on screen that move (`watchVisibleTransfers`); reading the watch makes
        // a new set run this again.
        for id in transferWatch.ids {
            fractions[id] = model.transfer(of: id)
        }
        guard isViewLoaded, !fractions.isEmpty else { return }
        for case let cell as ChatMessageCell in collectionView.visibleCells {
            guard let id = cell.message?.id, let fraction = fractions[id] else { continue }
            cell.setTransfer(fraction)
        }
    }

    /// A message whose photos or file are going up (the user's own, sending) or coming down.
    nonisolated static func moves(_ message: ChatMessage) -> Bool {
        guard !message.media.isEmpty || message.file != nil else { return false }
        if message.isOwn, message.delivery == .sending { return true }
        return message.media.contains { $0.state == .loading } || message.file?.state == .loading
    }

    /// A key change row: its Accept and Check Code act on its person.
    private func keyChangeCell(at indexPath: IndexPath) -> UICollectionViewCell {
        let cell = collectionView.dequeueReusableCell(withReuseIdentifier: ChatKeyChangeCell.reuseID, for: indexPath)
        guard let cell = cell as? ChatKeyChangeCell else { return cell }
        if let frame = layout.frame(at: indexPath.item) { cell.bounds.size = frame.size }
        let message = rows[indexPath.item].id.message
        cell.onAccept = { [weak self] person, change in self?.acceptKeyChange(of: person, change: change, message: message) }
        cell.onCheckCode = host?.conversationCanCheckCode == true ? { [weak self] person in self?.checkCode(of: person) } : nil
        cell.configure(rows[indexPath.item], fonts: fonts)
        return cell
    }

    func acceptKeyChange(of person: ChatPerson, change: ChatKeyChange, message: UUID) {
        Signposts.signposter.emitEvent(Signposts.messagesAcceptKey)
        keyAccepts.accept(message)
        model.acceptKeyChange(of: person.id, change: change, in: conversationID)
    }

    private func checkCode(of person: ChatPerson) {
        Signposts.signposter.emitEvent(Signposts.messagesCheckCode)
        view.endEditing(true)
        host?.conversation(self, checkCodeOf: person)
    }

    // MARK: Collection

    func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int { rows.count }

    func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
        if rows.indices.contains(indexPath.item), case .keyChange = rows[indexPath.item].row { return frozen(keyChangeCell(at: indexPath), at: indexPath) }
        let cell = collectionView.dequeueReusableCell(withReuseIdentifier: ChatMessageCell.reuseID, for: indexPath)
        if let cell = cell as? ChatMessageCell, rows.indices.contains(indexPath.item) {
            // The frame comes from the layout before the row is filled in.
            if let frame = layout.frame(at: indexPath.item) { cell.bounds.size = frame.size }
            if team != nil {
                cell.teamPlaces = teamCardPlaces
                cell.onTeamAction = { [weak self] message, action in self?.teamAction(action, on: message) }
            }
            cell.packageState = { [weak self] key in self?.packageState(key) ?? (saved: false, name: nil) }
            // Before the row is filled in: it draws an answer being taken (countdown-answer-pending).
            cell.countdownWaiting = { [weak self] message in self?.countdownAnswerWaiting(on: message) }
            cell.countdownRefused = { [weak self] id in self?.takeCountdownRefusal(on: id) }
            cell.configure(rows[indexPath.item], fonts: fonts, pictures: pictures, media: mediaContext)
            cell.onActivateCover = { [weak self, weak cell] in
                guard let self, let message = cell?.message, message.isCovered else { return false }
                self.showHidden(message.id)
                return true
            }
            // A countdown scrolled onto the screen starts the ticker again.
            if countdownTicker == nil, let countdown = cell.countdown { startCountdownTickerIfNeeded(for: countdown) }
            cell.accessibilityActionsProvider = { [weak self, weak cell] in
                guard let self, let cell, let message = cell.message else { return [] }
                return self.accessibilityActions(for: message, links: cell.links)
            }
            cell.onOpenMention = { [weak self] mention in self?.openPerson(mention) }
            cell.onCountdownAnswer = { [weak self] message, answer in self?.answerCountdown(answer, on: message) }
            cell.onCountdownIntroShown = { [weak self] cell in self?.countdownIntroWillDisplay(cell) }
            if case .times = swipe { cell.setSwipe(reply: 0, armed: false, times: timesReveal) }
            if hiddenPicture != nil, cell.message?.id == hiddenPicture { cell.cardView.pictureView.alpha = 0 }
        }
        return frozen(cell, at: indexPath)
    }

    /// A row stopped mid-glide under a finger shows where it stopped in whichever cell shows it
    /// now: a change of rows under the hold reloads them into other cells, and a reused cell
    /// starts in its place (Codex review on 72a3e659d: the rows jumped under the finger). Once the
    /// hold ends, any reused cell that left the screen while frozen returns to `.identity`.
    private func frozen(_ cell: UICollectionViewCell, at indexPath: IndexPath) -> UICollectionViewCell {
        guard rows.indices.contains(indexPath.item) else { return cell }
        var target = frozenRows[rows[indexPath.item].id] ?? .identity
        if let tail = frozenTail, let last = indexByMessage[tail.message], indexPath.item > last { target = tail.transform }
        if cell.transform != target { cell.transform = target }
        return cell
    }

    func collectionView(_ collectionView: UICollectionView, shouldSelectItemAt indexPath: IndexPath) -> Bool { false }

    #if DEBUG
    /// The farthest a row at the eye moved through a change of rows while the person held the
    /// history, and how many changes came then (tests; the UI test reads them from the history's
    /// accessibility value with `-PlainReportHoldDrift`).
    private(set) var holdDrift: CGFloat = 0
    private(set) var changesUnderHold = 0
    private static let reportsHoldDrift = ProcessInfo.processInfo.arguments.contains("-PlainReportHoldDrift")

    private func rowAtTheEye() -> (UUID, CGFloat)? {
        let point = CGPoint(x: collectionView.bounds.midX, y: collectionView.contentOffset.y + collectionView.bounds.height / 2)
        guard let item = collectionView.indexPathForItem(at: point)?.item, rows.indices.contains(item) else { return nil }
        // Judged by the message's own row (`indexByMessage`), the one looked up after the change.
        let id = rows[item].id.message
        guard let index = indexByMessage[id], let frame = layout.frame(at: index) else { return nil }
        return (id, frame.minY - collectionView.contentOffset.y)
    }

    private func noteHoldDrift(from held: (UUID, CGFloat)) {
        guard hold != nil, let index = indexByMessage[held.0], let frame = layout.frame(at: index) else { return }
        changesUnderHold += 1
        holdDrift = max(holdDrift, abs(frame.minY - collectionView.contentOffset.y - held.1))
        reportHold()
    }

    private func reportHold() {
        guard Self.reportsHoldDrift || (Self.reportsSendRise && publishedSendReport != nil) else { return }
        var parts: [String] = []
        if Self.reportsHoldDrift {
            parts.append(
                "drift=\(holdDrift) changes=\(changesUnderHold) seen=\(stillDrift) rows=\(stillRowsDrift)"
                    + " moving=\(stillMovingFrames) skipped=\(stillSkipped) caught=\(motionsCaught) frames=\(stillFrames)"
                    + " cellLag=\(stillWorst.cell) offsetLag=\(stillWorst.offset) modelMove=\(stillWorst.model) eyeIndexFromEnd=\(stillWorst.fromEnd)"
                    + " events=\(stillEvents.isEmpty ? "none" : stillEvents.joined(separator: ";"))"
            )
        }
        if Self.reportsSendRise, let send = publishedSendReport {
            parts.append(send)
        }
        collectionView.accessibilityValue = parts.joined(separator: " ")
    }

    /// Per-frame measure of where the person's just-sent bubble is drawn relative to the composer's
    /// text field over the two seconds after a send (`-PlainReportSendRise`). The owner reported
    /// (2026-12-10) that "the message I just sent would go under the text field", and the drag-then-
    /// send UI test saw the sent bubble still for 150 ms at 54 pt behind the field on iPhone 18 Pro
    /// Max (2026-12-13); XCUITest's frame reads are slow snapshots, so this samples every display
    /// frame itself from the presentation layers (running animations, cell transforms and the scroll
    /// offset as drawn). What is seen is clipped to the history (`collectionView`'s drawn bottom)
    /// and needs presentation opacity of at least 0.05: the entrance's first frames sit under the
    /// field at alpha 0 by design (docs/ui-motion.md, "A new message rising from the composer"),
    /// and frames under that opacity or clipped wholly below the history are counted in `sendHidden`
    /// rather than `sendSeen`. Positive `sendBelow` is how far below the text field's top the cell's
    /// visible bottom was drawn at its worst seen frame (`sendAt` ms since the send); `sendRawBelow`
    /// and `sendRawAt` keep the unclipped worst at any opacity. The entrance is over once the bubble
    /// is fully opaque (`opacity >= 0.99`) and whole above the history's bottom; after that any
    /// frame with its bottom under the history's bottom or the field's top (`sendLateBelow` at
    /// `sendLateAt` ms), or the cell gone (`sendLateMissing`), is the bug (2026-12-13, Pro Max:
    /// hidden near 1 s after the send). `sendTrail` holds up to 60 frames where a tracked value
    /// changed by more than 0.5 pt, the cell appeared or disappeared, or `rows.count` changed.
    /// A late missing sample while `collectionView` still needs layout (in a window) is skipped;
    /// any other counts only if followed by a miss, >= 8 ms later (wall clock), or the watch ends.
    /// `sendCoveredMs` is the ms since the send of the last sample taken after `sendEntered`
    /// (0 if none); `sendSawDrop` is true when `apply` removed rows from the start of the history
    /// during the watch (earlier pages dropping).
    private(set) var sendBelow: CGFloat = 0
    private(set) var sendAt = 0
    private(set) var sendRawBelow: CGFloat = 0
    private(set) var sendRawAt = 0
    private(set) var sendLateBelow: CGFloat = 0
    private(set) var sendLateAt = 0
    private(set) var sendLateMissing = 0
    private(set) var sendLateFrames = 0
    private(set) var sendCoveredMs = 0
    private(set) var sendSawDrop = false
    private(set) var sendFrames = 0
    private(set) var sendSeen = 0
    private(set) var sendHidden = 0
    private(set) var sendMissing = 0
    private(set) var sendTrail: [String] = []
    /// `sendMoves` holds up to 16 callers that moved `contentOffset.y` by more than 0.5 pt during
    /// the watch, plus any animated scroll (`setContentOffset(_:animated:)`,
    /// `scrollRectToVisible(_:animated:)`, `scrollToItem(at:at:animated:)`) even past the cap.
    private(set) var sendMoves: [String] = []
    private static let reportsSendRise = ProcessInfo.processInfo.arguments.contains("-PlainReportSendRise")
    private struct SendTrailSample {
        var cellMaxY: CGFloat?
        var offsetY: CGFloat
        var contentHeight: CGFloat
        var historyBottom: CGFloat?
        var opacity: Float?
        var rows: Int
    }
    private var sendWatch: CADisplayLink?
    private var sendWatchMessage: UUID?
    private var sendWatchStart: ContinuousClock.Instant?
    private var sendWatchNumber = 0
    private var sendEntered = false
    private var sendLateSeen = false
    private var sendLatePendingMissAt: CFTimeInterval?
    private var lastSendTrail: SendTrailSample?
    private var publishedSendReport: String?

    /// A layer's drawn frame in `window` space from the presentation tree, falling back through
    /// `container`'s presentation layer (for a newly added cell before its first commit) and then
    /// the model tree when no presentation layer exists.
    private static func drawnFrame(of layer: CALayer, in window: UIWindow, via container: CALayer? = nil) -> CGRect {
        if let drawn = layer.presentation(), drawn.superlayer != nil, let target = window.layer.presentation() {
            return drawn.convert(drawn.bounds, to: target)
        }
        if let container, let drawnContainer = container.presentation(), drawnContainer.superlayer != nil,
           let target = window.layer.presentation() {
            let inContainer = layer.convert(layer.bounds, to: container)
            return drawnContainer.convert(inContainer, to: target)
        }
        return layer.convert(layer.bounds, to: window.layer)
    }

    private static func sanitizeSendToken(_ text: String) -> String {
        text.replacingOccurrences(of: " ", with: "_")
            .replacingOccurrences(of: ",", with: "_")
            .replacingOccurrences(of: "=", with: "_")
            .replacingOccurrences(of: ";", with: "_")
    }

    private func sendTrailFlags() -> String {
        var flags = ""
        if collectionView.isDecelerating { flags += "d" }
        if collectionView.isTracking { flags += "t" }
        if glide != nil { flags += "g" }
        if hold != nil { flags += "h" }
        if let pending {
            switch pending {
            case .jump: flags += "pjump"
            case .reveal: flags += "preveal"
            case .newest: flags += "pnewest"
            case .find: flags += "pfind"
            }
        }
        if let keys = collectionView.layer.animationKeys(), !keys.isEmpty {
            flags += "k" + keys.joined(separator: "+")
        }
        return Self.sanitizeSendToken(flags)
    }

    private func startSendWatch(for id: UUID) {
        guard Self.reportsSendRise else { return }
        if sendWatch != nil { stopSendWatch(publish: true) }
        sendWatchNumber += 1
        sendBelow = 0
        sendAt = 0
        sendRawBelow = 0
        sendRawAt = 0
        sendLateBelow = 0
        sendLateAt = 0
        sendLateMissing = 0
        sendLateFrames = 0
        sendCoveredMs = 0
        sendSawDrop = false
        sendFrames = 0
        sendSeen = 0
        sendHidden = 0
        sendMissing = 0
        sendTrail = []
        sendMoves = []
        sendEntered = false
        sendLateSeen = false
        sendLatePendingMissAt = nil
        lastSendTrail = nil
        sendWatchMessage = id
        sendWatchStart = .now
        Self.watchAnimatedScrolls()
        Self.watchSendScrolls()
        Self.sendScreen = self
        let watch = CADisplayLink(target: self, selector: #selector(lookSend(_:)))
        watch.add(to: .main, forMode: .common)
        sendWatch = watch
    }

    private func shouldRecordSendTrail(_ sample: SendTrailSample) -> Bool {
        guard let last = lastSendTrail else { return true }
        if (sample.cellMaxY == nil) != (last.cellMaxY == nil) { return true }
        if (sample.historyBottom == nil) != (last.historyBottom == nil) { return true }
        if sample.rows != last.rows { return true }
        if let now = sample.cellMaxY, let prev = last.cellMaxY, abs(now - prev) > 0.5 { return true }
        if abs(sample.offsetY - last.offsetY) > 0.5 { return true }
        if abs(sample.contentHeight - last.contentHeight) > 0.5 { return true }
        if let now = sample.historyBottom, let prev = last.historyBottom, abs(now - prev) > 0.5 { return true }
        return false
    }

    @objc private func lookSend(_ link: CADisplayLink) {
        guard let start = sendWatchStart else { return stopSendWatch(publish: false) }
        let now = CACurrentMediaTime()
        let elapsed = ContinuousClock.now - start
        let elapsedMs = Int(elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000)
        let offsetY = collectionView.contentOffset.y
        let contentHeight = collectionView.contentSize.height
        let window = viewIfLoaded?.window
        let historyBottom = window.map { Self.drawnFrame(of: collectionView.layer, in: $0).maxY }
        let trailSample: SendTrailSample
        if let id = sendWatchMessage, let window, let historyBottom, let index = indexByMessage[id],
           let cell = collectionView.cellForItem(at: IndexPath(item: index, section: 0)) {
            sendFrames += 1
            let cellFrame = Self.drawnFrame(of: cell.layer, in: window, via: collectionView.layer)
            let fieldTop = Self.drawnFrame(of: composer.textView.layer, in: window, via: composer.layer).minY
            let opacity = (cell.layer.presentation() ?? cell.layer).opacity
            let visibleBottom = min(cellFrame.maxY, historyBottom)
            let rawBelow = cellFrame.maxY - fieldTop
            if sendSeen + sendHidden == 0 || rawBelow > sendRawBelow {
                sendRawBelow = rawBelow
                sendRawAt = elapsedMs
            }
            if opacity < 0.05 || cellFrame.minY >= historyBottom {
                sendHidden += 1
            } else {
                let below = visibleBottom - fieldTop
                if sendSeen == 0 || below > sendBelow {
                    sendBelow = below
                    sendAt = elapsedMs
                }
                sendSeen += 1
            }
            if !sendEntered, opacity >= 0.99, cellFrame.maxY <= historyBottom {
                sendEntered = true
            }
            if sendEntered {
                if let pendingAt = sendLatePendingMissAt {
                    if now - pendingAt >= 0.008 {
                        sendLateMissing += 1
                    }
                    sendLatePendingMissAt = nil
                }
                sendLateFrames += 1
                sendCoveredMs = elapsedMs
                let late = cellFrame.maxY - min(historyBottom, fieldTop)
                if !sendLateSeen || late > sendLateBelow {
                    sendLateBelow = late
                    sendLateAt = elapsedMs
                    sendLateSeen = true
                }
            }
            trailSample = SendTrailSample(
                cellMaxY: cellFrame.maxY, offsetY: offsetY, contentHeight: contentHeight,
                historyBottom: historyBottom, opacity: opacity, rows: rows.count
            )
        } else {
            if sendEntered, collectionView.window != nil, collectionView.layer.needsLayout() {
                if elapsed >= .seconds(2) {
                    stopSendWatch(publish: true)
                }
                return
            }
            sendFrames += 1
            sendMissing += 1
            if sendEntered {
                sendLateFrames += 1
                sendCoveredMs = elapsedMs
                if sendLatePendingMissAt != nil {
                    sendLateMissing += 1
                }
                sendLatePendingMissAt = now
            }
            trailSample = SendTrailSample(
                cellMaxY: nil, offsetY: offsetY, contentHeight: contentHeight,
                historyBottom: historyBottom, opacity: nil, rows: rows.count
            )
        }
        if sendTrail.count < 60, shouldRecordSendTrail(trailSample) {
            lastSendTrail = trailSample
            let cellText = trailSample.cellMaxY.map { "\(Int($0.rounded()))" } ?? "-"
            let historyText = trailSample.historyBottom.map { "\(Int($0.rounded()))" } ?? "-"
            let opacityText = trailSample.opacity.map { String(format: "%.2f", Double($0)) } ?? "-"
            let flags = sendTrailFlags()
            sendTrail.append(
                "\(elapsedMs):\(cellText)/\(Int(trailSample.offsetY.rounded()))/\(Int(trailSample.contentHeight.rounded()))/\(historyText)/\(opacityText)/\(trailSample.rows)/\(flags)"
            )
        }
        if elapsed >= .seconds(2) {
            stopSendWatch(publish: true)
        }
    }

    private func stopSendWatch(publish: Bool) {
        let wasRunning = sendWatch != nil
        sendWatch?.invalidate()
        sendWatch = nil
        sendWatchMessage = nil
        sendWatchStart = nil
        if Self.sendScreen === self { Self.sendScreen = nil }
        if wasRunning, sendLatePendingMissAt != nil {
            sendLateMissing += 1
        }
        sendLatePendingMissAt = nil
        guard publish, wasRunning else { return }
        let below = abs(sendBelow) < 0.05 ? 0 : Double(sendBelow)
        let rawBelow = abs(sendRawBelow) < 0.05 ? 0 : Double(sendRawBelow)
        let lateBelow = abs(sendLateBelow) < 0.05 ? 0 : Double(sendLateBelow)
        let trail = sendTrail.isEmpty ? "none" : sendTrail.joined(separator: ",")
        let moves = sendMoves.isEmpty ? "none" : sendMoves.joined(separator: ",")
        publishedSendReport =
            "sendWatchNumber=\(sendWatchNumber)"
            + " sendBelow=\(String(format: "%.1f", below)) sendAt=\(sendAt)"
            + " sendRawBelow=\(String(format: "%.1f", rawBelow)) sendRawAt=\(sendRawAt)"
            + " sendEntered=\(sendEntered ? 1 : 0) sendLateFrames=\(sendLateFrames)"
            + " sendCoveredMs=\(sendCoveredMs) sendSawDrop=\(sendSawDrop ? 1 : 0)"
            + " sendLateBelow=\(String(format: "%.1f", lateBelow)) sendLateAt=\(sendLateAt) sendLateMissing=\(sendLateMissing)"
            + " sendFrames=\(sendFrames) sendSeen=\(sendSeen) sendHidden=\(sendHidden) sendMissing=\(sendMissing)"
            + " sendTrail=\(trail) sendMoves=\(moves)"
        reportHold()
    }

    /// Under a still finger, in order (at most 60, each with its frame count): each move of the
    /// offset with who made it (`o`: the first frame of this class in the stack, else UIKit's),
    /// each change of the history's height (`h`), each change of rows (`v`), and each frame the
    /// row at the eye stood elsewhere than the frame before (`m`). The busy group at 02839fc1c and
    /// ba2ba95e9: the row at the eye went 7 to 215 pt with no change of rows and no move from
    /// UIKit, the indicator hidden.
    private var stillEvents: [String] = []
    private var lastSeenOffset: CGFloat?
    private var lastEyeTop: CGFloat?
    private var stillPressEvents = 0

    private func noteStill(_ event: String) {
        guard stillWatch != nil, stillEvents.count < 60 else { return }
        stillEvents.append("\(event)@\(stillFrames + stillSkipped)")
        reportHold()
    }

    /// The screen the still-finger report watches, for the animated scrolls below.
    private nonisolated(unsafe) static weak var stillScreen: ConversationViewController?
    /// The screen whose send watch is running, for offset moves below.
    private nonisolated(unsafe) static weak var sendScreen: ConversationViewController?
    private nonisolated(unsafe) static var scrollsWatched = false
    private nonisolated(unsafe) static var sendScrollsWatched = false
    /// Avoids recording the inner `setContentOffset:` call UIKit makes from `setContentOffset(_:animated:)`.
    private nonisolated(unsafe) static var suppressedOffsetMove: (view: ObjectIdentifier, y: CGFloat)?
    /// Avoids recording a `UIScrollView` animated scroll twice when `UICollectionView`'s override forwards to `super`.
    private nonisolated(unsafe) static var suppressedAnimatedCall: (view: ObjectIdentifier, selector: Selector)?
    /// The last animated scroll asked of the history (`setContentOffset(_:animated:)`,
    /// `scrollRectToVisible(_:animated:)` with animation), when and from where: under a still
    /// finger its start is an event (`A`), and each touch says how long before it the last began.
    private var lastAnimatedScroll: (at: ContinuousClock.Instant, from: String)?

    /// `-PlainReportHoldDrift` and `-PlainReportSendRise` only: UIScrollView's animated scroll
    /// methods (`setContentOffset(_:animated:)` and `scrollRectToVisible(_:animated:)`) report who
    /// asked for them.
    private static func watchAnimatedScrolls() {
        guard !scrollsWatched else { return }
        scrollsWatched = true
        let offset = #selector(UIScrollView.setContentOffset(_:animated:))
        if let method = class_getInstanceMethod(UIScrollView.self, offset) {
            typealias Original = @convention(c) (UIScrollView, Selector, CGPoint, Bool) -> Void
            let original = unsafeBitCast(method_getImplementation(method), to: Original.self)
            let replaced: @convention(block) (UIScrollView, CGPoint, Bool) -> Void = { view, point, animated in
                let alreadyNoted: Bool
                if animated, let suppressed = suppressedAnimatedCall, suppressed.view == ObjectIdentifier(view), suppressed.selector == offset {
                    alreadyNoted = true
                } else {
                    alreadyNoted = false
                }
                let suppress: Bool = (animated || sendScreen != nil) ? MainActor.assumeIsolated {
                    if animated { noteAnimatedScroll(view, "setContentOffset") }
                    guard !alreadyNoted, sendScreen != nil else { return false }
                    if animated {
                        return noteSendAnimated(view, "sco", target: "\(roundedSendCoord(view.contentOffset.y))->\(roundedSendCoord(point.y))")
                    }
                    return noteSendMove(view, from: view.contentOffset.y, to: point.y, animated: false)
                } : false
                if suppress {
                    let previous = suppressedOffsetMove
                    suppressedOffsetMove = (ObjectIdentifier(view), point.y)
                    defer { suppressedOffsetMove = previous }
                    original(view, offset, point, animated)
                } else {
                    original(view, offset, point, animated)
                }
            }
            method_setImplementation(method, imp_implementationWithBlock(replaced))
        }
        let rect = #selector(UIScrollView.scrollRectToVisible(_:animated:))
        if let method = class_getInstanceMethod(UIScrollView.self, rect) {
            typealias Original = @convention(c) (UIScrollView, Selector, CGRect, Bool) -> Void
            let original = unsafeBitCast(method_getImplementation(method), to: Original.self)
            let replaced: @convention(block) (UIScrollView, CGRect, Bool) -> Void = { view, target, animated in
                if animated {
                    let alreadyNoted: Bool
                    if let suppressed = suppressedAnimatedCall, suppressed.view == ObjectIdentifier(view), suppressed.selector == rect {
                        alreadyNoted = true
                    } else {
                        alreadyNoted = false
                    }
                    MainActor.assumeIsolated {
                        noteAnimatedScroll(view, "scrollRectToVisible")
                        if !alreadyNoted, sendScreen != nil {
                            _ = noteSendAnimated(view, "srv", target: "\(roundedSendCoord(target.minY))/\(roundedSendCoord(target.maxY))")
                        }
                    }
                }
                original(view, rect, target, animated)
            }
            method_setImplementation(method, imp_implementationWithBlock(replaced))
        }
    }

    /// `-PlainReportSendRise` only: UIScrollView's plain `contentOffset` setter and
    /// UICollectionView's animated scroll methods report who asked for them.
    private static func watchSendScrolls() {
        guard reportsSendRise, !sendScrollsWatched else { return }
        sendScrollsWatched = true
        let plainOffset = #selector(setter: UIScrollView.contentOffset)
        if let method = class_getInstanceMethod(UIScrollView.self, plainOffset) {
            typealias Original = @convention(c) (UIScrollView, Selector, CGPoint) -> Void
            let original = unsafeBitCast(method_getImplementation(method), to: Original.self)
            let replaced: @convention(block) (UIScrollView, CGPoint) -> Void = { view, point in
                if sendScreen != nil {
                    if let pending = suppressedOffsetMove, pending.view == ObjectIdentifier(view), pending.y == point.y {
                        suppressedOffsetMove = nil
                    } else {
                        MainActor.assumeIsolated {
                            _ = noteSendMove(view, from: view.contentOffset.y, to: point.y, animated: false)
                        }
                    }
                }
                original(view, plainOffset, point)
            }
            method_setImplementation(method, imp_implementationWithBlock(replaced))
        }
        let offset = #selector(UIScrollView.setContentOffset(_:animated:))
        let rect = #selector(UIScrollView.scrollRectToVisible(_:animated:))
        func swizzleCollectionView(_ selector: Selector, makeIMP: (IMP) -> IMP) {
            guard let method = class_getInstanceMethod(UICollectionView.self, selector) else { return }
            let originalIMP = method_getImplementation(method)
            if let superMethod = class_getInstanceMethod(UIScrollView.self, selector),
               method_getImplementation(superMethod) == originalIMP {
                return
            }
            let imp = makeIMP(originalIMP)
            if !class_addMethod(UICollectionView.self, selector, imp, method_getTypeEncoding(method)) {
                method_setImplementation(method, imp)
            }
        }
        swizzleCollectionView(offset) { originalIMP in
            typealias Original = @convention(c) (UICollectionView, Selector, CGPoint, Bool) -> Void
            let original = unsafeBitCast(originalIMP, to: Original.self)
            let replaced: @convention(block) (UICollectionView, CGPoint, Bool) -> Void = { view, point, animated in
                let recorded: Bool = (animated && sendScreen != nil) ? MainActor.assumeIsolated {
                    noteSendAnimated(view, "sco", target: "\(roundedSendCoord(view.contentOffset.y))->\(roundedSendCoord(point.y))")
                } : false
                if recorded {
                    let previousAnimated = suppressedAnimatedCall
                    let previousOffset = suppressedOffsetMove
                    suppressedAnimatedCall = (ObjectIdentifier(view), offset)
                    suppressedOffsetMove = (ObjectIdentifier(view), point.y)
                    defer {
                        suppressedAnimatedCall = previousAnimated
                        suppressedOffsetMove = previousOffset
                    }
                    original(view, offset, point, animated)
                } else {
                    original(view, offset, point, animated)
                }
            }
            return imp_implementationWithBlock(replaced)
        }
        swizzleCollectionView(rect) { originalIMP in
            typealias Original = @convention(c) (UICollectionView, Selector, CGRect, Bool) -> Void
            let original = unsafeBitCast(originalIMP, to: Original.self)
            let replaced: @convention(block) (UICollectionView, CGRect, Bool) -> Void = { view, target, animated in
                let recorded: Bool = (animated && sendScreen != nil) ? MainActor.assumeIsolated {
                    noteSendAnimated(view, "srv", target: "\(roundedSendCoord(target.minY))/\(roundedSendCoord(target.maxY))")
                } : false
                if recorded {
                    let previous = suppressedAnimatedCall
                    suppressedAnimatedCall = (ObjectIdentifier(view), rect)
                    defer { suppressedAnimatedCall = previous }
                    original(view, rect, target, animated)
                } else {
                    original(view, rect, target, animated)
                }
            }
            return imp_implementationWithBlock(replaced)
        }
        let scrollToItem = #selector(UICollectionView.scrollToItem(at:at:animated:))
        swizzleCollectionView(scrollToItem) { originalIMP in
            typealias Original = @convention(c) (UICollectionView, Selector, NSIndexPath?, UInt, Bool) -> Void
            let original = unsafeBitCast(originalIMP, to: Original.self)
            let replaced: @convention(block) (UICollectionView, NSIndexPath?, UInt, Bool) -> Void = { view, indexPath, position, animated in
                if animated, sendScreen != nil {
                    let target: String
                    if let indexPath, indexPath.length >= 2 {
                        target = "\(indexPath.index(atPosition: 1))"
                    } else {
                        target = "nil"
                    }
                    MainActor.assumeIsolated {
                        _ = noteSendAnimated(view, "sti", target: target)
                    }
                }
                original(view, scrollToItem, indexPath, position, animated)
            }
            return imp_implementationWithBlock(replaced)
        }
    }

    private static func roundedSendCoord(_ value: CGFloat) -> String {
        value.isFinite ? "\(Int(value.rounded()))" : "nan"
    }

    private static func noteSendMove(_ view: UIScrollView, from: CGFloat, to: CGFloat, animated: Bool) -> Bool {
        guard from.isFinite, to.isFinite, abs(to - from) > 0.5 else { return false }
        return recordSendMove(
            view,
            prefix: animated ? "Asco" : "P",
            detail: "\(Int(from.rounded()))->\(Int(to.rounded()))",
            uncapped: animated
        )
    }

    private static func noteSendAnimated(_ view: UIScrollView, _ short: String, target: String) -> Bool {
        recordSendMove(view, prefix: "A\(short)", detail: target, uncapped: true)
    }

    private static func recordSendMove(_ view: UIScrollView, prefix: String, detail: String, uncapped: Bool) -> Bool {
        guard let screen = sendScreen, view === screen.collectionView,
              screen.sendWatch != nil, let start = screen.sendWatchStart else { return false }
        guard uncapped || screen.sendMoves.count < 16 else { return false }
        let elapsed = ContinuousClock.now - start
        let elapsedMs = Int(elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000)
        let skipped = ["watchAnimatedScrolls", "watchSendScrolls", "swizzleCollectionView", "noteSendMove", "noteSendAnimated", "recordSendMove", "assumeIsolated", "Sendable", "TRTA", "ScM14"]
        let frames = Thread.callStackSymbols.dropFirst(1).map { line -> String in
            guard let address = line.range(of: " 0x") else { return line }
            let rest = line[address.upperBound...].drop { $0 != " " }.dropFirst()
            return String(rest.split(separator: " + ").first ?? "")
        }.filter { name in
            !skipped.contains { name.contains($0) }
        }.prefix(10).map { name -> String in
            name.hasPrefix("$s") ? String(name.suffix(70)) : String(name.prefix(70))
        }
        let stack = sanitizeSendToken(frames.joined(separator: "|"))
        screen.sendMoves.append("\(prefix)\(elapsedMs):\(detail):\(stack)")
        return true
    }

    private static func noteAnimatedScroll(_ view: UIScrollView, _ kind: String) {
        guard let screen = stillScreen, view === screen.collectionView else { return }
        let frames = Thread.callStackSymbols.dropFirst(3).prefix(6).map { line -> String in
            guard let address = line.range(of: " 0x") else { return line }
            let rest = line[address.upperBound...].drop { $0 != " " }.dropFirst()
            return String(String(rest.split(separator: " + ").first ?? "").prefix(60))
        }
        let from = (kind + "," + frames.joined(separator: ","))
            .replacingOccurrences(of: " ", with: "_").replacingOccurrences(of: ";", with: ",").replacingOccurrences(of: "=", with: "~")
        screen.lastAnimatedScroll = (.now, from)
        screen.noteStill("A/\(from)")
    }

    private func noteOffsetMove() {
        guard Self.reportsHoldDrift else { return }
        let y = collectionView.contentOffset.y
        defer { lastSeenOffset = y }
        guard stillWatch != nil, let last = lastSeenOffset, abs(y - last) > 0.01 else { return }
        let frames = Thread.callStackSymbols.dropFirst(2).map { line -> String in
            // "3   UIKitCore   0x… -[UIScrollView _smoothScrollWithUpdateTime:] + 123"
            guard let address = line.range(of: " 0x") else { return line }
            let rest = line[address.upperBound...].drop { $0 != " " }.dropFirst()
            return String(rest.split(separator: " + ").first ?? "")
        }
        // After this screen's own `scrollViewDidScroll` (and its Objective-C thunk): who set the
        // offset. A frame of this class further down names this screen's code; else UIKit's.
        let skipped = [
            "watchAnimatedScrolls", "watchSendScrolls", "noteSendMove", "assumeIsolated",
            "IeggyAbDIeyByy_TR", "IeggyyAbDSbIeyByyy_TR",
        ]
        let below = frames
            .drop { $0.contains("DidScroll") || $0.contains("noteOffsetMove") }
            .filter { name in !skipped.contains { name.contains($0) } }
        let own = below.prefix(30).first { $0.contains("ConversationViewController") }.flatMap { name in
            name.range(of: "ConversationViewController").map { String(name[$0.upperBound...].prefix(40)) }
        }
        let uikit = below.prefix(4).map { String($0.prefix(60)) }.joined(separator: ",")
        let caller = (own.map { "own:" + $0 + "," } ?? "") + uikit
        let pastEnd = Int((y - (layout.contentHeight - collectionView.bounds.height)).rounded())
        let flags = (collectionView.isTracking ? "T" : "") + (collectionView.isDragging ? "D" : "") + (collectionView.isDecelerating ? "E" : "")
        let named = caller.replacingOccurrences(of: " ", with: "_").replacingOccurrences(of: ";", with: ",").replacingOccurrences(of: "=", with: "~")
        noteStill("o\(Int((y - last).rounded()))/p\(pastEnd)/\(flags)/\(named)")
    }

    /// Under a still finger, where the rows on screen at the touch show, frame by frame, as the
    /// eye sees them (their presentation, and the offset's), from the moment of the touch, before
    /// anything is stopped: the farthest the row at the eye went (`stillDrift`), the farthest any
    /// of them went (`stillRowsDrift`) and in how many frames one was off its place, the frames
    /// looked at, and the presses that came while a row or the offset was still on its way
    /// (`motionsCaught`, seen apart from the code that stops them). A frame right after a change
    /// of rows is not looked at: its cells and offset are set but not yet drawn, so their
    /// presentation is the frame before (`stillSkipped`). XCUITest cannot look during a press:
    /// the UI test reads these after.
    private(set) var stillDrift: CGFloat = 0
    private(set) var stillRowsDrift: CGFloat = 0
    private(set) var motionsCaught = 0
    private var stillFrames = 0
    private var stillMovingFrames = 0
    private var stillSkipped = 0
    private var stillWatch: CADisplayLink?
    private var stillTops: [UUID: CGFloat] = [:]
    private var stillEye: UUID?
    private var stillEyeModelTop: CGFloat = 0
    private var stillVersion = 0
    /// At the frame the row at the eye was farthest off: how far its cell's drawing lagged its
    /// place, the offset's drawing lagged the offset, and its place itself moved (all on screen).
    private var stillWorst: (cell: CGFloat, offset: CGFloat, model: CGFloat, fromEnd: Int) = (0, 0, 0, 0)

    private func seenTop(of message: UUID) -> CGFloat? {
        guard let index = indexByMessage[message], let cell = collectionView.cellForItem(at: IndexPath(item: index, section: 0)) else { return nil }
        let frame = cell.layer.presentation()?.frame ?? cell.frame
        let top = collectionView.layer.presentation()?.bounds.minY ?? collectionView.contentOffset.y
        return frame.minY - top
    }

    private func startStillWatch() {
        guard Self.reportsHoldDrift, stillWatch == nil else { return }
        let offset = collectionView.layer.presentation()?.bounds.minY ?? collectionView.contentOffset.y
        var moving = abs(offset - collectionView.contentOffset.y) > 0.5
        for index in collectionView.indexPathsForVisibleItems.map(\.item) where rows.indices.contains(index) {
            let id = rows[index].id.message
            stillTops[id] = seenTop(of: id)
            if let cell = collectionView.cellForItem(at: IndexPath(item: index, section: 0)), let seen = cell.layer.presentation()?.frame,
               abs(seen.minY - cell.frame.minY) > 0.5 || Self.transformMoves(cell) {
                moving = true
            }
        }
        let riseAge = lastRiseAt.map { ContinuousClock.now - $0 }.map { Int($0.components.seconds * 1000 + $0.components.attoseconds / 1_000_000_000_000_000) }
        let scrollAge = lastAnimatedScroll.map { ContinuousClock.now - $0.at }.map { Int($0.components.seconds * 1000 + $0.components.attoseconds / 1_000_000_000_000_000) }
        if stillEvents.count < 40 {
            stillEvents.append("t\(riseAge.map(String.init) ?? "-")/\(moving ? 1 : 0)/a\(scrollAge.map(String.init) ?? "-")\(scrollAge.map { $0 < 3000 } == true ? "/" + String((lastAnimatedScroll?.from ?? "").prefix(160)) : "")@\(stillFrames + stillSkipped)")
        }
        if moving { motionsCaught += 1 }
        stillEye = rowAtTheEye()?.0
        if let eye = stillEye, let index = indexByMessage[eye], let frame = layout.frame(at: index) {
            stillEyeModelTop = frame.minY - collectionView.contentOffset.y
        }
        stillVersion = rowsVersion
        guard !stillTops.isEmpty else { return }
        let watch = CADisplayLink(target: self, selector: #selector(lookStill))
        watch.add(to: .main, forMode: .common)
        stillWatch = watch
        stillPressEvents = stillEvents.count
        lastSeenOffset = collectionView.contentOffset.y
    }

    @objc private func lookStill() {
        guard fingerOn, hold?.dragging != true else { return stopStillWatch() }
        guard stillVersion == rowsVersion else {
            stillVersion = rowsVersion
            noteStill("v\(rows.count)")
            stillSkipped += 1
            return
        }
        stillFrames += 1
        if let eye = stillEye, let index = indexByMessage[eye], let frame = layout.frame(at: index) {
            let top = frame.minY - collectionView.contentOffset.y
            if let last = lastEyeTop, abs(top - last) > 0.25 { noteStill("m\(Int((top - last).rounded()))") }
            lastEyeTop = top
        }
        var farthest: CGFloat = 0
        for (id, start) in stillTops {
            guard let top = seenTop(of: id) else { continue }
            let moved = abs(top - start)
            farthest = max(farthest, moved)
            if id == stillEye, moved > stillDrift {
                stillDrift = moved
                if let index = indexByMessage[id], let cell = collectionView.cellForItem(at: IndexPath(item: index, section: 0)) {
                    stillWorst = (
                        (cell.layer.presentation()?.frame.minY ?? cell.frame.minY) - cell.frame.minY,
                        (collectionView.layer.presentation()?.bounds.minY ?? collectionView.contentOffset.y) - collectionView.contentOffset.y,
                        (layout.frame(at: index)?.minY ?? 0) - collectionView.contentOffset.y - stillEyeModelTop,
                        rows.count - 1 - index
                    )
                }
            }
        }
        stillRowsDrift = max(stillRowsDrift, farthest)
        if farthest > 0.5 { stillMovingFrames += 1 }
        reportHold()
    }

    private func stopStillWatch() {
        // Only the presses under which the row at the eye moved keep their events.
        if stillWatch != nil, !stillEvents[stillPressEvents...].contains(where: { $0.hasPrefix("m") }) {
            stillEvents.removeSubrange(stillPressEvents...)
        }
        lastEyeTop = nil
        stillWatch?.invalidate()
        stillWatch = nil
        stillTops = [:]
        stillEye = nil
    }
    #endif

    /// A finger came down on the history (`ChatTouchWatch`): from the touch on, the person holds
    /// it, still or not (UIKit's drag begins only some way into the move; Codex review on
    /// 32adceb57: a message coming in meanwhile moved the history under the finger). A move of
    /// this screen's own stops where it is: the screen never moves the history under a finger
    /// (Codex reviews on 6f6f4909e, a73b766ea: a glide that ended or was cut short under a still
    /// finger left the history free). A throw the finger stops is decided where it was caught, and
    /// held afresh. Moves asked for meanwhile wait for the release (`pending`).
    func fingerDown() {
        fingerOn = true
        guard hasShownFirstRows else { return }
        if var held = hold {
            if held.coasting {
                decidePlace(after: held.drag)
                held = Hold(drag: newDrag(followed: followsNewest))
                hold = held
            }
            return
        }
        // A Jump to Latest caught on its way, still away from the end, did not follow yet.
        let followed = glide == nil ? followsNewest : followsNewest && isNearEnd
        // Whatever of this screen's own animates the offset stops where it is: a glide, the
        // spring back of the last release; and rows still gliding to their places.
        #if DEBUG
        startStillWatch()
        #endif
        stopScrollAnimation()
        freezeRowMotion()
        // After it: it reads what is drawn, which a place stopped here is not yet part of.
        freezeRowPlaces()
        if let glide {
            self.glide = nil
            if case .message = glide { place = isNearEnd ? .newest(shown: nil) : .reading }
        }
        hold = Hold(drag: newDrag(followed: followed))
    }

    /// The last finger lifted (or UIKit took the touch for a menu).
    func fingerUp() {
        fingerOn = false
        #if DEBUG
        stopStillWatch()
        #endif
        releaseIfOver()
    }

    /// The hold as it begins: where the newest row and the resting end stand now (`decidePlace`).
    private func newDrag(followed: Bool) -> Drag {
        var drag = Drag(followed: followed, lastRow: rows.last?.id, under: 0, startDistance: scrollableDistanceFromEnd)
        drag.under = lastRowUnder(drag) ?? 0
        return drag
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        tapback?.dismiss(animated: true)
        // Rows a still finger froze stay frozen while any finger is on the history; they thaw once
        // the hold ends (`release` / `dropHold`), never under the dragging finger.
        if var held = hold {
            // The finger catches its own throw (UIKit's drag without the watch's touch first, as
            // the status bar's or a test's): that throw is over, and where it was caught decides
            // the place (a send during it included) before this drag begins afresh.
            if held.coasting {
                decidePlace(after: held.drag)
                held = Hold(drag: newDrag(followed: followsNewest))
            }
            held.dragging = true
            held.coasting = false
            hold = held
        } else {
            // The finger takes the history, also from a move of this screen's own still running.
            // A Jump to Latest caught on its way, still away from the end, did not follow yet.
            let followed = glide == nil ? followsNewest : followsNewest && isNearEnd
            // UIKit's drag stops its own animation of the offset; this screen's stops here too.
            stopScrollAnimation()
            glide = nil
            hold = Hold(drag: newDrag(followed: followed), dragging: true)
        }
        intents += 1
        // What waited to move the view (a grid's reveal, a quote looked for further back) gives
        // way to the person's own scroll.
        pending = nil
        if scrollInterval == nil { scrollInterval = Signposts.signposter.beginInterval(Signposts.messagesMediaScroll) }
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate { noteTeamNotice() }
        guard var held = hold else { return }
        held.dragging = false
        held.coasting = decelerate
        hold = held
        releaseIfOver()
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        noteTeamNotice()
        guard var held = hold else { return }
        held.coasting = false
        hold = held
        releaseIfOver()
    }

    /// The status bar's tap takes the history to its top: the person's own move, as a throw is,
    /// so the page it loads or a message coming in meanwhile never takes the view back to the end
    /// (Codex review on aa347c39c: it left the screen following the newest message). Already at
    /// the top, nothing moves and UIKit says nothing more.
    func scrollViewShouldScrollToTop(_ scrollView: UIScrollView) -> Bool {
        guard scrollView.contentOffset.y > -scrollView.adjustedContentInset.top + 1 else { return false }
        scrollViewWillBeginDragging(scrollView)
        // UIKit's own glide to the top, asked for by the person: a throw, not a drag. A finger
        // that stops it catches it as any throw, and the lift releases it (Codex review on
        // 120de01ff: held as a drag, a touch that stopped it left the hold for good).
        if var held = hold {
            held.dragging = false
            held.coasting = true
            hold = held
        }
        return true
    }

    func scrollViewDidScrollToTop(_ scrollView: UIScrollView) {
        guard var held = hold else { return }
        held.dragging = false
        held.coasting = false
        hold = held
        releaseIfOver()
    }

    /// Rows (and the typing bubble) still gliding to their places when the person takes the
    /// history (an arrival's rise, the room the typing bubble takes or gives back) stop where the
    /// eye sees them, and glide the rest of the way when the hold ends: the screen moves nothing
    /// under a finger, the rows' own motion included (Codex review on 120de01ff: they went on
    /// under a still finger). They stay frozen through a drag until the hold ends (`release` /
    /// `dropHold`), so starting to drag never springs rows under the finger.
    /// By row, not by cell: cells are reused (`frozen(_:at:)`).
    private var frozenRows: [ChatTimeline.RowID: CGAffineTransform] = [:]
    /// The last row on screen when `freezeRowPlaces` stopped it short of its place: the rows after
    /// it stand off by as much, so none a drag brings in lies over it.
    private var frozenTail: (message: UUID, transform: CGAffineTransform)?
    private var typingFrozen = false

    /// Pictures of rows that a tall new message pushes off screen in one step (a photo or a video
    /// just sent): the list has no cell for them any longer, so the chat went blank until the
    /// message arrived. They leave with the rows, then go (owner, 2026-12-22: "kind of buggy and
    /// stuttery"). In the history's own coordinates, so a scroll carries them.
    private var leavingRows: [ChatTimeline.RowID: LeavingRow] = [:]
    /// A row's picture, and the message it shows: it goes the moment the row says something else.
    private struct LeavingRow {
        let view: UIView
        /// Nil for a date or a notice.
        let message: ChatMessage?
    }
    /// Bumped by every move that carries them: an older move's end leaves a newer one's alone.
    private var leavingMove = 0
    #if DEBUG
    var leavingRowsForTests: [ChatTimeline.RowID: UIView] { leavingRows.mapValues(\.view) }
    #endif

    private func standInsForLeavingRows(newOffset: CGFloat) -> [(id: ChatTimeline.RowID, picture: LeavingRow)] {
        // Only what the eye sees now: a picture costs a few milliseconds in the step of the send,
        // and the list keeps cells past its edges too.
        let seen = collectionView.bounds
        return collectionView.visibleCells.compactMap { cell in
            // Only a message drawn as its row says it now: one unsent, edited or covered in the
            // same change is still drawn as it was.
            guard let index = collectionView.indexPath(for: cell)?.item, rows.indices.contains(index), let frame = layout.frame(at: index),
                  frame.maxY <= newOffset, frame.maxY > seen.minY, frame.minY < seen.maxY else { return nil }
            let message = (cell as? ChatMessageCell)?.message
            guard message == rows[index].shownMessage, let view = cell.snapshotView(afterScreenUpdates: false) else { return nil }
            view.isUserInteractionEnabled = false
            view.accessibilityElementsHidden = true
            view.frame = frame
            return (rows[index].id, LeavingRow(view: view, message: message))
        }
    }

    /// They go at once when a message is covered, or the history takes another width or text size.
    func dropLeavingRows() {
        ridingRows?.removeFromSuperview()
        leavingMove += 1
        for picture in leavingRows.values { picture.view.removeFromSuperview() }
        leavingRows = [:]
    }

    /// Rows changed: a picture stays only while its row is there, in its place, with its message.
    private func dropOutdatedLeavingRows() {
        for (id, picture) in leavingRows {
            // A date stands right above its message.
            if let index = indexByMessage[id.message].map({ id.part == .separator ? $0 - 1 : $0 }), rows.indices.contains(index),
               rows[index].id == id, rows[index].shownMessage == picture.message,
               let frame = layout.frame(at: index), frame.size == picture.view.bounds.size,
               abs(frame.midY - picture.view.center.y) < 0.5 { continue }
            picture.view.removeFromSuperview()
            leavingRows[id] = nil
        }
    }

    /// A change that glides the whole history ("Sent" arriving, a card folding into a line) moves
    /// the offset and the rows' places in a Core Animation spring: the values are already where
    /// they go, so stopping UIKit's own scroll stops nothing, and the rows went on up to 3.9 pt
    /// under a still finger (UI test, from 23bdcdec9). Each stops where it is drawn: the offset in
    /// itself, a row's place as a frozen transform. A cover or a read face on its way has parts
    /// that fly to the rows' new places, so those moves run to their end.
    private func freezeRowPlaces() {
        guard coverMovesRunning == 0, seenMovesRunning == 0 else { return }
        let last = collectionView.indexPathsForVisibleItems.map(\.item).max()
        for cell in collectionView.visibleCells {
            let places = Self.animations(of: cell.layer, on: "position")
            guard !places.isEmpty, let seen = cell.layer.presentation(),
                  let index = collectionView.indexPath(for: cell)?.item, rows.indices.contains(index) else { continue }
            // Its top alone: the row's new height is there at once. A row whose top stands still
            // (its line comes in below) goes on.
            let shift = seen.frame.minY - (cell.center.y - cell.bounds.height / 2)
            guard abs(shift - seen.affineTransform().ty) > 0.01 else { continue }
            for key in places + Self.animations(of: cell.layer, on: "bounds.size") { cell.layer.removeAnimation(forKey: key) }
            UIView.performWithoutAnimation { cell.transform = CGAffineTransform(translationX: 0, y: shift) }
            frozenRows[rows[index].id] = cell.transform
            if index == last { frozenTail = (rows[index].id.message, cell.transform) }
        }
        let moves = Self.animations(of: collectionView.layer, on: "bounds.origin")
        guard !moves.isEmpty, let seen = collectionView.layer.presentation()?.bounds.minY else { return }
        for key in moves { collectionView.layer.removeAnimation(forKey: key) }
        replacingOwnMove = true
        UIView.performWithoutAnimation { setOffset(seen) }
        replacingOwnMove = false
    }

    private static func animations(of layer: CALayer, on path: String) -> [String] {
        (layer.animationKeys() ?? []).filter { (layer.animation(forKey: $0) as? CAPropertyAnimation)?.keyPath?.hasPrefix(path) == true }
    }

    private func freezeRowMotion() {
        for (id, picture) in leavingRows where Self.stopTransformMotion(picture.view) {
            leavingMove += 1
            // Its own row, if a drag brings it back, stands in the same place.
            frozenRows[id] = picture.view.transform
        }
        for cell in collectionView.visibleCells where Self.stopTransformMotion(cell) {
            if !cell.transform.isIdentity, let index = collectionView.indexPath(for: cell)?.item, rows.indices.contains(index) {
                frozenRows[rows[index].id] = cell.transform
            }
        }
        if Self.stopTransformMotion(typingView) { typingFrozen = typingFrozen || !typingView.transform.isIdentity }
    }

    /// Stops the view's transform where the eye sees it. UIKit's `animate(_:changes:)` (a
    /// SwiftUI animation) may run it with no Core Animation key at all (the suites at 186360876
    /// found none): a glide is told by the presentation differing from the view's own value, and
    /// a value set without animation is where it stops. True when one ran.
    static func stopTransformMotion(_ view: UIView) -> Bool {
        let keyed = animations(of: view.layer, on: "transform")
        let seen = view.layer.presentation()?.affineTransform() ?? view.transform
        guard !keyed.isEmpty || seen != view.transform else { return false }
        for key in keyed { view.layer.removeAnimation(forKey: key) }
        UIView.performWithoutAnimation { view.transform = seen }
        return true
    }

    /// Whether the view's transform is gliding: a keyed animation, or a presentation that is not
    /// yet where the view is going (tests).
    static func transformMoves(_ view: UIView) -> Bool {
        !animations(of: view.layer, on: "transform").isEmpty || (view.layer.presentation()?.affineTransform()).map { $0 != view.transform } == true
    }

    private func thawRowMotion() {
        guard !frozenRows.isEmpty || typingFrozen else { return }
        let ids = frozenRows
        frozenRows = [:]
        frozenTail = nil
        let typing = typingFrozen
        typingFrozen = false
        let cells = collectionView.visibleCells.filter { cell in
            !cell.transform.isIdentity
                || (collectionView.indexPath(for: cell).map { rows.indices.contains($0.item) && ids[rows[$0.item].id] != nil } ?? false)
        }
        leavingMove += 1
        let leavingMove = leavingMove
        Motion.animate(spring: Motion.contentSpring) {
            for cell in cells { cell.transform = .identity }
            for picture in self.leavingRows.values { picture.view.transform = .identity }
            if typing { self.typingView.transform = .identity }
        } completion: {
            if leavingMove == self.leavingMove { self.dropLeavingRows() }
        }
    }

    /// The hold is over once no finger is on the history, UIKit's drag ended and no throw coasts,
    /// in whichever order UIKit and the watch report them.
    private func releaseIfOver() {
        guard let held = hold, !fingerOn, !held.dragging, !held.coasting else { return }
        release(held)
    }

    /// The person let the history go: where it rests decides the place (`decidePlace`). A move
    /// asked for under the finger (a tap's jump, a grid) is their newest wish and runs first;
    /// otherwise, when `decidePlace` leaves the view following, it glides to the newest message
    /// (what came in under the finger shows whole over the composer), while a drag that moved away
    /// past `FixedChoices.messagesDragSlop` rests where it was let go; then what waited runs
    /// (`runWaiting`).
    private func release(_ held: Hold) {
        hold = nil
        thawRowMotion()
        endScrollInterval()
        decidePlace(after: held.drag)
        if followsNewest { newBelow = 0 }
        if pending != nil {
            runWaiting()
            guard mayMove else { return }
        }
        if followsNewest, abs(collectionView.contentOffset.y - followOffset()) > 0.5 { return startGlide(.newest) }
        // Under a still finger the history kept its place even where the content shrank below it
        // (Codex review on 565049aa6); UIKit springs back only from a drag, so this does, through
        // the screen's own glide so scroll ownership stays held while it runs.
        let limit = max(0, layout.contentHeight - collectionView.bounds.height)
        let offset = collectionView.contentOffset.y
        if offset > limit + 0.5 || offset < -0.5 { return startGlide(.inBounds) }
        updateJump()
        endSendIntervalIfShown()
        runWaiting()
    }

    /// Where a drag that is over leaves the place. A send during the drag keeps following, to it.
    /// Otherwise, upward movement away from the end of no more than `FixedChoices.messagesDragSlop`
    /// counts as a still press (a resting thumb's jitter): a drag that started following keeps
    /// following, to the newest that came in, the send, or what it kept in sight before. Past the
    /// slop away from the end, the release rests where it was let go (`.reading`), even within
    /// `FixedChoices.messagesFollowDistance` of the end. A drag that started reading and moved
    /// toward the end (or stayed within the slop) follows if it rests near the end (`isNearEnd`).
    private func decidePlace(after drag: Drag) {
        // Measure travel against the row that was last when the drag began (`lastRowUnder` minus
        // `drag.under`, in points, positive when scrolled up toward older messages): arrivals or
        // the typing bubble below leave that row's top unchanged, and rows coming or leaving above
        // shift that row and the anchored offset equally, so neither reads as a drag. Fall back to
        // the resting-end distance change only if that row is gone (deleted or evicted).
        let away = lastRowUnder(drag).map { $0 - drag.under } ?? (scrollableDistanceFromEnd - drag.startDistance)
        let slop = CGFloat(FixedChoices.messagesDragSlop)
        let kept: UUID? = if case .newest(let shown) = place { shown } else { nil }
        // Scrolled on from the top of an AI card taller than the view, to its buttons: the
        // release does not take the person back.
        let readsOn = kept != nil && kept == teamOpened && drag.sent == nil && away < -slop
        if !readsOn, drag.sent != nil || (drag.followed && away <= slop) {
            place = .newest(shown: drag.newest ?? drag.sent ?? kept)
        } else if away > slop {
            place = .reading
        } else {
            place = isNearEnd ? .newest(shown: nil) : .reading
        }
    }

    /// A move this screen makes on the person's wish (a tap, Jump to Latest) while their throw
    /// still coasts: the throw is over, and the move decides the place. With a finger on the
    /// history, or UIKit's drag running, it may not: false, and the move waits for the release
    /// (`pending`).
    private func takeOver() -> Bool {
        guard let held = hold else { return true }
        guard !fingerOn, !held.dragging else { return false }
        dropHold()
        return true
    }

    /// The hold ends without a release's decision (the screen left, a card's zoom needs it): the
    /// caller decides the place.
    private func dropHold() {
        guard hold != nil else { return }
        hold = nil
        thawRowMotion()
        stopScrollAnimation()
        endScrollInterval()
    }

    /// The hold ends with the screen away: where the history rests decides the place, and one that
    /// follows stands there at once. The room the keyboard gave back under the finger (a link
    /// tapped while typing) left it past its end.
    private func endHoldAway() {
        dropHold()
        place = isNearEnd ? .newest(shown: nil) : .reading
        if followsNewest, hasShownFirstRows { setOffset(followOffset()) }
        closeKeptRows()
    }

    /// Uploads that ended under the person's hold: their rows close once it is over, or the screen
    /// left.
    private func closeKeptRows() {
        guard mayMove, hasShownFirstRows, !sending.kept.isEmpty else { return }
        measure(measuredMessages, patches: measuredPatches, width: measuredWidth)
    }

    /// The moves that waited run once this screen may move the history (`mayMove`): a jump once
    /// its message's row is in, a grid's reveal once its rows were measured open, Jump to Latest.
    /// With nothing waiting, at the newest message, the earlier pages go (`arrivedAtNewest`).
    private func runWaiting() {
        guard mayMove, hasShownFirstRows else { return }
        closeKeptRows()
        switch pending {
        case .jump(let id, let flash)? where indexByMessage[id] != nil:
            pending = nil
            return scroll(to: id, flash: flash)
        case .find(let id, let flash, let announceIfGone)? where !rows.isEmpty:
            pending = nil
            return reveal(fromGallery: id, flash: flash, announceIfGone: announceIfGone)
        case .reveal(let id)? where shownExpanded.contains(id):
            pending = nil
            reveal(id)
        case .newest?:
            pending = nil
            place = .newest(shown: nil)
            newBelow = 0
            updateJump()
            return startGlide(.newest)
        default:
            break
        }
        arrivedAtNewest()
    }

    /// Messages came in below what stayed: `count` of them, `newest` last, `own` the last of the
    /// user's own among them (a send, or one from their other device). The user's own message
    /// brings the view back to the newest and is the one kept in sight: what came with it, taller
    /// than the view, never pushes it away before it was seen. Otherwise, following, the view
    /// keeps the newest in sight. Under the finger they are noted for the release (a send made
    /// during the drag stays the one kept); reading further up, Jump to Latest counts them.
    private func arrived(_ count: Int, newest: UUID, own: UUID?) {
        if var held = hold {
            if let own {
                // The user's own message (from another device): the release follows it, as it
                // would with nothing held (Codex review on 120de01ff).
                held.drag.newest = own
                held.drag.sent = own
            } else if held.drag.sent == nil || held.drag.newest != held.drag.sent {
                held.drag.newest = newest
            }
            hold = held
            newBelow += count
            return
        }
        // A jump to a message gives way to the user's own message.
        if own != nil, glide != nil { glide = nil }
        if let own {
            place = .newest(shown: own)
            newBelow = 0
        } else if followsNewest {
            place = .newest(shown: newest)
            newBelow = 0
        } else {
            newBelow += count
        }
    }

    /// The person is at the newest message with nothing moving the history (a scroll came to rest
    /// there, Jump to Latest arrived, a send): the pages read on the way up are let go, so a long
    /// chat's next change costs one page, not the whole way up. The rows above leave out of sight.
    private func arrivedAtNewest() {
        // Not while a quoted message is being looked for further up, or waits for its rows.
        // Not while the view stands above the end (a send kept in sight over what came after it):
        // the cut would take the message it shows.
        // Not off screen (under a tab, another window in front): the thread is shared with any
        // other screen on this chat, which may be reading those pages (Codex review on 7e097947e).
        guard isVisible, followsNewest, hasShownFirstRows, mayMove, pending == nil, searching == 0, isNearEnd else { return }
        model.dropEarlier(in: conversationID, screen: leaseID)
    }

    /// A move this screen animated has ended (Jump to Latest, a quote's original).
    func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
        guard !replacingOwnMove, let glide else { return }
        glideEnded(glide)
    }

    private func glideEnded(_ ended: Glide) {
        glide = nil
        // At the newest message, Jump to Latest follows (`place` says so since the tap); a jump
        // to a message follows only if it ended at the end.
        if case .message = ended { place = isNearEnd ? .newest(shown: nil) : .reading }
        if followsNewest { newBelow = 0 }
        updateJump()
        endSendIntervalIfShown()
        runWaiting()
    }

    private func endScrollInterval() {
        guard let scrollInterval else { return }
        Signposts.signposter.endInterval(Signposts.messagesMediaScroll, scrollInterval)
        self.scrollInterval = nil
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        #if DEBUG
        noteOffsetMove()
        #endif
        // The sent message comes into sight by any scroll (a glide, the finger): its signpost ends.
        if sendInterval != nil { endSendIntervalIfShown() }
        // A resize moves the offset too (UIKit pulls it in as the room grows): not a place seen.
        if collectionView.bounds.height == lastBoundsHeight { lastSeenDistance = distanceFromEnd }
        updateEdges()
        keepCancelsInSight()
        if isNearEnd, newBelow > 0 {
            newBelow = 0
        }
        updateJump()
        // Near the top of what is loaded: the next page of older messages.
        if scrollView.contentOffset.y < CGFloat(FixedChoices.messagesLoadEarlierDistance), !loadingEarlier,
           hasShownFirstRows, model.hasEarlier(in: conversationID) {
            loadingEarlier = true
            let interval = Signposts.signposter.beginInterval(Signposts.messagesLoadEarlier)
            let before = measuredMessages.first?.id
            let firstRow = rows.first?.id
            Task { [weak self] in
                guard let self else { return Signposts.signposter.endInterval(Signposts.messagesLoadEarlier, interval) }
                await self.model.loadEarlier(in: self.conversationID)
                self.galleryHistoryCache = nil
                self.loadingEarlier = false
                // The page's rows show once measured (`apply` ends the interval then); a page that
                // brought nothing, or whose rows are already in, ends it now.
                let nothingCame = self.shownMessages().first?.id == before
                if nothingCame || self.rows.first?.id != firstRow {
                    // Nothing came, or it shows already.
                    Signposts.signposter.endInterval(Signposts.messagesLoadEarlier, interval)
                } else {
                    self.earlierInterval.map { Signposts.signposter.endInterval(Signposts.messagesLoadEarlier, $0) }
                    self.earlierInterval = interval
                }
            }
        }
    }

    // MARK: Scrolling

    private var distanceFromEnd: CGFloat {
        layout.contentHeight - collectionView.contentOffset.y - collectionView.bounds.height
    }

    /// How far the scroll offset sits above the resting end of the history (0 for a history
    /// shorter than the view at offset 0): matches `distanceFromEnd` once the history fills the
    /// view, without treating a short history growing as movement away from the end.
    private var scrollableDistanceFromEnd: CGFloat {
        max(0, layout.contentHeight - collectionView.bounds.height) - collectionView.contentOffset.y
    }

    private var isNearEnd: Bool { distanceFromEnd < CGFloat(FixedChoices.messagesFollowDistance) }

    /// How far the top of the row that was last when the drag began is under the view's bottom
    /// (nil once it is gone). Measured from `minY` rather than `maxY` so a reaction, edit, footer
    /// or seen-face strip changing that row's height under the finger never reads as a scroll.
    private func lastRowUnder(_ drag: Drag) -> CGFloat? {
        guard let lastRow = drag.lastRow, lastRow.part == .message, let index = indexByMessage[lastRow.message],
              let frame = layout.frame(at: index) else { return nil }
        return frame.minY - (collectionView.contentOffset.y + collectionView.bounds.height)
    }

    /// Where the view stands while it follows the newest message: the end, or the shown message's
    /// top when the rows after it are taller than the view. `contentHeight`: the history's height
    /// about to be (a typing bubble leaving).
    private func followOffset(contentHeight: CGFloat? = nil) -> CGFloat {
        let end = max(0, (contentHeight ?? layout.contentHeight) - collectionView.bounds.height)
        guard case .newest(let shown?) = place, let index = indexByMessage[shown], let frame = layout.frame(at: index) else { return end }
        let height = collectionView.bounds.height
        if frame.height <= height {
            // Whole: its top at the view's top when what follows would push it up.
            return min(end, max(0, frame.minY))
        }
        // An AI card opened from its folded line: its top, where it says what it asks.
        if shown == teamOpened { return min(end, max(0, frame.minY)) }
        // Taller than the view: at the end while some of it shows there, else its end at the
        // view's bottom.
        return frame.maxY > end + 0.5 ? end : max(0, frame.maxY - height)
    }

    /// Where a move of this screen's own goes now.
    private func offset(for glide: Glide) -> CGFloat {
        switch glide {
        case .newest:
            return followOffset()
        case .message(let id, let top):
            guard let index = indexByMessage[id], let frame = layout.frame(at: index) else { return collectionView.contentOffset.y }
            let height = collectionView.bounds.height
            let limit = max(0, layout.contentHeight - height)
            // A grid's top under the header; a quote's original centered, as far as the history
            // allows.
            return min(limit, max(0, top ? frame.minY - Spacing.s : (frame.midY - height / 2).rounded()))
        case .inBounds:
            let limit = max(0, layout.contentHeight - collectionView.bounds.height)
            return min(limit, max(0, collectionView.contentOffset.y))
        }
    }

    /// Moves the history where `glide` goes: animated (a crossfade with Reduce Motion,
    /// docs/ui-motion.md). Started again, it goes on from where the history stands to where the
    /// target is now. A move to where the view already is ends at once (UIKit reports no end for
    /// it).
    private func startGlide(_ glide: Glide) {
        // Never under the person's hold: what asks waits for its release (`pending`).
        guard hold == nil else { return }
        let target = offset(for: glide)
        guard abs(collectionView.contentOffset.y - target) > 0.5 else { return glideEnded(glide) }
        if Motion.prefersCrossfade {
            Motion.crossfade(collectionView) { self.collectionView.contentOffset.y = target }
            glideEnded(glide)
        } else {
            self.glide = glide
            #if DEBUG
            lastScrollTarget = target
            #endif
            replacingOwnMove = true
            collectionView.setContentOffset(CGPoint(x: 0, y: target), animated: true)
            replacingOwnMove = false
        }
    }

    /// Jump to Latest stops where it is when a change comes: the change places the view at the
    /// newest message. True when one was running.
    private func cutGlideToNewest() -> Bool {
        guard glide == .newest else { return false }
        pauseGlide()
        return true
    }

    private func jumpToLatest() {
        Signposts.signposter.emitEvent(Signposts.messagesJumpToLatest)
        intents += 1
        // Asked for under a finger on the history (another finger): it goes on the release.
        guard takeOver() else {
            pending = .newest
            return
        }
        pending = nil
        // The very end, asked for.
        place = .newest(shown: nil)
        newBelow = 0
        startGlide(.newest)
    }

    /// The folded line was tapped: the card shows in the layout it opens in (`settle`).
    func showTeamCard(_ id: UUID) {
        teamOpens = (id, intents)
    }

    /// The card was answered: where it opened with the view following, the view follows again (it
    /// may have been scrolled on to the buttons), so the answer that comes shows.
    func teamCardAnswered(_ id: UUID) {
        if id == teamOpened, mayMove { place = .newest(shown: id) }
    }

    private func updateJump() {
        let shows = jumpShows
        jumpButton.setCount(newBelow)
        guard shows != (jumpButton.alpha > 0.5) else { return }
        jumpButton.isUserInteractionEnabled = shows
        Motion.animate(Motion.quick) {
            self.jumpButton.alpha = shows ? 1 : 0
            self.jumpButton.transform = shows || Motion.prefersCrossfade ? .identity : CGAffineTransform(translationX: 0, y: 12)
        }
    }

    /// Jump to Latest: the newest message is far below, or messages arrived below while the person
    /// reads further up (they would otherwise sit unseen under the composer).
    private var jumpShows: Bool {
        hasShownFirstRows && (distanceFromEnd > CGFloat(FixedChoices.messagesJumpThreshold) || (newBelow > 0 && !followsNewest))
    }

    /// Hairlines under the header and over the composer while messages run beneath them.
    private func updateEdges() {
        header.setSeparated(collectionView.contentOffset.y > 1)
        composer.setSeparated(distanceFromEnd > 1)
    }

    func scroll(to message: UUID, flash: Bool) {
        intents += 1
        // A tap's jump whose finger is still on the history (UIKit reports the tap before the
        // lift), or one found under a finger: it goes on the release.
        guard takeOver() else {
            pending = .jump(message, flash: flash)
            return
        }
        pending = nil
        guard let index = indexByMessage[message] else { return }
        #if DEBUG
        lastScrolledMessageForTests = (message, flash)
        #endif
        let indexPath = IndexPath(item: index, section: 0)
        // Centered, as far as the history allows. The view follows the newest message again only
        // if that is where the jump ends (`glideEnded`).
        pauseGlide()
        place = .reading
        startGlide(.message(message, top: false))
        updateJump()
        guard flash else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            (self?.collectionView.cellForItem(at: indexPath) as? ChatMessageCell)?.flash()
        }
    }

    /// The gallery's Show in Chat (chat-gallery design §6.1) and a deep link to a specific message
    /// (such as a countdown Live Activity tap): the message comes on screen, earlier pages read
    /// until it is there, and flashes. `then` runs once it is in the history. `finally` runs once
    /// whatever happened (found, gone, or a search already under way). When `announceIfGone` is
    /// false, a missing message leaves the chat open where it is without a notice toast.
    func reveal(
        fromGallery message: UUID, flash: Bool = true, announceIfGone: Bool = true,
        then: (() -> Void)? = nil, finally: (() -> Void)? = nil
    ) {
        if indexByMessage[message] != nil {
            scroll(to: message, flash: flash)
            then?()
            finally?()
            return
        }
        // In the history but not laid out yet (its rows are being measured): the jump waits
        // for them, as a found quote's does (review, indep-5).
        let loaded = model.messages(in: conversationID)
        if loaded.contains(where: { $0.id == message }) {
            intents += 1
            pending = .jump(message, flash: flash)
            then?()
            finally?()
            return
        }
        // Cold open of a chat whose first page has not come back from storage yet: wait for the
        // first rows to arrive before deciding whether earlier pages hold the message.
        if loaded.isEmpty, rows.isEmpty, then == nil, finally == nil {
            intents += 1
            pending = .find(message, flash: flash, announceIfGone: announceIfGone)
            return
        }
        findEarlier(pages: .max, flash: flash, where: { $0.id == message }) { [weak self] in
            defer { finally?() }
            guard let self, announceIfGone else { return }
            self.host?.conversation(self, say: MessagesWording.originalGone)
        } found: {
            then?()
            finally?()
        } superseded: {
            finally?()
        }
    }

    /// An address from the gallery, as its tap in the bubble opens it: a post card's Post View out
    /// of its card (on screen first), any other link in a tab, through `opener` captured at the tap.
    func open(fromGallery link: ChatGalleryLink, message id: UUID, opener: MessagesLateOpener, finally: (() -> Void)? = nil) {
        guard link.isCard else {
            opener.openLink(link.url)
            finally?()
            return
        }
        reveal(fromGallery: id, flash: false, then: { [weak self] in
            // Covered while earlier pages came in (a Hide, the visit's end): nothing opens.
            guard let self, let message = self.message(id), !self.hiddenState.isCovered(message), let card = message.card else { return }
            self.noteOpened(message)
            opener.openPost(MessagesPost(conversation: self.conversationID, message: message.id, card: card))
        }, finally: finally)
    }

    /// A quote of a message older than what is loaded: earlier pages come in until it is there
    /// (a bounded number), then the view goes to it as for any quote.
    private func findEarlier(_ message: UUID) {
        findEarlier(pages: FixedChoices.messagesQuoteSearchPages, flash: true, where: { $0.id == message }) { [weak self] in
            guard let self else { return }
            self.host?.conversation(self, say: MessagesWording.originalGone)
        }
    }

    /// Earlier pages come in until a message `matches` (at most `pages` of them), then the view
    /// goes to it; `notFound` when the history ends first.
    private func findEarlier(
        pages: Int, flash: Bool, where matches: @escaping (ChatMessage) -> Bool, notFound: @escaping () -> Void, found foundThen: (() -> Void)? = nil,
        superseded supersededThen: (() -> Void)? = nil
    ) {
        // This tap is the newest wish: a search still under way stops at its next step, and a move
        // still waiting for its rows (an older quote found, a grid) gives way.
        intents += 1
        pending = nil
        let intentsAtTap = intents
        let previous = search
        searching += 1
        search = Task { [weak self] in
            await previous?.value
            guard let self else { supersededThen?(); return }
            defer { self.searching -= 1 }
            // The person scrolled, sent or jumped since the tap (or tapped another quote): that is
            // where they are now. The search stops reading pages then, and neither jumps nor says
            // it found nothing.
            var superseded: Bool { self.intents != intentsAtTap }
            // A page the scroll asked for is still being read: this search reads after it.
            while self.loadingEarlier, !superseded { try? await Task.sleep(for: FixedChoices.messagesSearchWaitStep) }
            guard !superseded else { supersededThen?(); return }
            self.loadingEarlier = true
            // What is loaded first (an older search's pages may hold it), then a page at a time.
            var found = self.shownMessages().last(where: matches)?.id
            for _ in 0..<pages {
                if found != nil { break }
                guard !superseded, self.model.hasEarlier(in: self.conversationID) else { break }
                let before = self.model.messages(in: self.conversationID)
                await self.model.loadEarlier(in: self.conversationID)
                self.galleryHistoryCache = nil
                found = self.shownMessages().last(where: matches)?.id
                // A page that brought nothing (the window is at its cap while the store still
                // has more): reading on would never end, so the search stops here. Nothing means
                // the same oldest message and no more of them (a page of edits or of photos
                // folded into one bubble still moves the oldest one back).
                let after = self.model.messages(in: self.conversationID)
                if found == nil, after.count <= before.count, after.first?.id == before.first?.id { break }
            }
            self.loadingEarlier = false
            guard !superseded else { supersededThen?(); return }
            guard let found else { return notFound() }
            // The rows are measured off the main thread: the jump lands once they are in.
            if self.indexByMessage[found] != nil { self.scroll(to: found, flash: flash) } else { self.pending = .jump(found, flash: flash) }
            foundThen?()
        }
    }

    /// "Not delivered to Leo · Review" (review N6): the key change row whose Accept lets the
    /// message through, however far back it is. Earlier pages come in until it is loaded.
    /// - Parameter names: who the message has not reached ("Not delivered to Leo"): their row,
    ///   not another person's that also waits.
    private func showPendingKeyChange(of names: [String]) {
        Signposts.signposter.emitEvent(Signposts.messagesJumpToKeyChange)
        let isPending: (ChatMessage) -> Bool = { $0.kind == .keyChange && $0.keyChange?.isPending == true }
        let isTheirs: (ChatMessage) -> Bool = { isPending($0) && names.contains($0.sender.name) }
        let loaded = shownMessages()
        if let id = loaded.last(where: isTheirs)?.id, indexByMessage[id] != nil {
            return scroll(to: id, flash: false)
        }
        findEarlier(pages: FixedChoices.messagesKeyChangeSearchPages, flash: false, where: isTheirs) { [weak self] in
            guard let self else { return }
            // A waiting row under another name (a name changed meanwhile): that one has Accept.
            if let id = self.shownMessages().last(where: isPending)?.id, self.indexByMessage[id] != nil {
                return self.scroll(to: id, flash: false)
            }
            // Still more history: the row is further back. None: it was accepted meanwhile (on
            // another device), and the footer follows shortly.
            let more = self.model.hasEarlier(in: self.conversationID)
            guard more else { self.host?.conversation(self, say: MessagesWording.keyChangeSettled); return }
            self.host?.conversation(self, show: Toast(MessagesWording.keyChangeFarBack, stay: .timed(FixedChoices.toastInstructionDuration)))
        }
    }

    // MARK: Sending

    /// A chat that became read-only (left, removed, can't verify) keeps no draft (review N11): the
    /// reason shows in the field, and nothing typed earlier comes back over it on any device.
    private func dropDraft() {
        draftTask?.cancel()
        draftTask = nil
        replyingTo = nil
        editingMessage = nil
        composer.clearContext()
        if !model.draft(in: conversationID).isEmpty { model.setDraft("", in: conversationID) }
    }

    private func send(_ message: ComposerMessage, card: PostCard?, countdown: Int? = nil) {
        // The chat turned read-only between the tap and here: nothing goes (review N11).
        guard summary?.isReadOnly != true else { return dropDraft() }
        let text = message.trimmed
        // Plain Team's chat: a question, answered on this phone (or, after a yes, by the cloud).
        // It is not a message: nothing is sent until Send to Abe (design §2.1).
        if let team {
            draftTask?.cancel()
            draftTask = nil
            composer.reset()
            model.setDraft("", in: conversationID)
            team.update(facts: deviceFacts())
            // The welcome on screen while this was written counts as shown (TeamChat+Log.swift).
            noteTeamNotice()
            team.ask(text)
            return
        }
        if let editingMessage {
            Signposts.signposter.emitEvent(Signposts.messagesEdit)
            // The field empties, then the draft that waited behind the edit comes back.
            composer.reset()
            cancelContext()
            let before = editingMessage.shownComposerText
            guard text != before.text.trimmingCharacters(in: .whitespacesAndNewlines) || message.mentions != before.mentions else { return }
            let draft = composer.text
            let visit = hiddenVisit.generation
            Task { [weak self] in
                guard let self, await !self.model.edit(editingMessage.id, text: message.text, mentions: message.mentions, in: self.conversationID)
                else { return }
                // Refused (too late, too long): the new text is not lost. The edit comes back
                // with it, unless the field has moved on meanwhile; the failure line says why.
                guard self.editingMessage == nil, self.replyingTo == nil, self.composer.text == draft else { return }
                // Not if the message covered meanwhile (Hide Again, the background, a Hide):
                // neither its words nor the edit's come back.
                guard visit == self.hiddenVisit.generation,
                      self.shownMessages().first(where: { $0.id == editingMessage.id }).map({ !$0.isCovered }) ?? false else { return }
                self.editingMessage = editingMessage
                self.composer.showEditing(editingMessage.shownText)
                self.composer.setText(message.raw, mentions: message.rawMentions, people: self.composer.mentionPeople)
            }
            return
        }
        // A draft save still waiting would write the sent text back.
        draftTask?.cancel()
        draftTask = nil
        beginSendInterval()
        // A link that became a card goes as the card alone when the text is only the link.
        var body = message.text
        var mentions = message.mentions
        if card != nil, let link = ChatMeasurer.links(in: text).first, link.range.length == (text as NSString).length {
            body = ""
            mentions = []
        }
        if !mentions.isEmpty { Signposts.signposter.emitEvent(Signposts.messagesMentionPick, "sent \(mentions.count)") }
        let sent = if let countdown {
            model.send(text: body, mentions: mentions, card: card, replyingTo: replyingTo?.id, countdown: countdown, in: conversationID)
        } else {
            model.send(text: body, mentions: mentions, card: card, replyingTo: replyingTo?.id, in: conversationID)
        }
        sendsInFlight.insert(sent)
        followSend(sent)
        if hiddenVisit.mayShow || hiddenVisit.showsAny || hidesMedia {
            // `sentHere` governs only the new send itself (never an already-shown row), so keep
            // `shownInputsVersion` aligned when no earlier input change is still unmeasured.
            let synced = shownInputsVersion == inputsVersion
            hiddenVisit.sent([sent])
            if synced { shownInputsVersion = inputsVersion }
        }
        replyingTo = nil
        composer.clearContext()
        composer.reset()
        // The room it gives back is there before the message's row, never in the middle of its rise.
        view.layoutIfNeeded()
        model.setDraft("", in: conversationID)
    }

    /// A send from this screen: the view goes to it, wherever its row lands (after messages still
    /// waiting to be stored, say), and follows the newest message from here. Back at the newest
    /// message, the earlier pages read on the way up go. Under the finger the release follows
    /// (`release`).
    private func followSend(_ id: UUID) {
        sendIntervalMessage = id
        #if DEBUG
        startSendWatch(for: id)
        #endif
        // A quote still looked for further back, and any pending hide/show anchor, give way to the
        // send: the user's own message wins as the one kept in sight.
        intents += 1
        pending = nil
        hiddenAnchor = nil
        if var held = hold {
            held.drag.sent = id
            hold = held
            return
        }
        // A jump still moving is over: the send is where the view goes.
        pauseGlide()
        glide = nil
        place = .newest(shown: id)
        newBelow = 0
        updateJump()
        // The earlier pages go once the view stands at the newest message (`apply`), not before:
        // a drag that begins first keeps what is under the finger.
    }

    /// A message just sent from here has no row yet.
    private var awaitsSentRow: Bool { sendIntervalMessage.map { indexByMessage[$0] == nil } ?? false }

    /// `messages.send` ends when the sent message's row is in sight, whatever shape the rows'
    /// change took (an append, a window that slid), or once a release or a glide brings it there.
    private func endSendIntervalIfShown() {
        guard let sendInterval, let sent = sendIntervalMessage, let index = indexByMessage[sent],
              let frame = layout.frame(at: index), frame.intersects(collectionView.bounds) else { return }
        Signposts.signposter.endInterval(Signposts.messagesSend, sendInterval)
        self.sendInterval = nil
        sendIntervalMessage = nil
    }

    /// `messages.send`, from the tap until the sent message's row is in sight. A send before the
    /// last one showed ends that one's interval: one is open at a time.
    private func beginSendInterval() {
        if let sendInterval { Signposts.signposter.endInterval(Signposts.messagesSend, sendInterval) }
        sendIntervalMessage = nil
        sendInterval = Signposts.signposter.beginInterval(Signposts.messagesSend)
    }

    /// Photos and videos go as one message with the text as its caption; each file as its own.
    private func send(_ message: ComposerMessage, attachments: [ChatAttachmentDraft]) {
        guard summary?.isReadOnly != true else { return dropDraft() }
        draftTask?.cancel()
        draftTask = nil
        Signposts.signposter.emitEvent(Signposts.messagesSendMedia, "\(attachments.count)")
        beginSendInterval()
        let ids = model.send(text: message.text, mentions: message.mentions, attachments: attachments, replyingTo: replyingTo?.id, in: conversationID)
        sendsInFlight.formUnion(ids)
        // The bubble's first frame has the tray's picture. Under Hide Media nothing is kept of it.
        if !hidesMedia, let id = ids.first {
            for (index, draft) in attachments.filter({ $0.kind != .file }).enumerated() {
                if let picture = composer.trayPicture(of: draft.id) { mediaPictures.keepStandIn(picture, for: ChatMedia.id(of: id, index: index)) }
            }
        }
        if let last = ids.last { followSend(last) }
        if hiddenVisit.mayShow || hiddenVisit.showsAny || hidesMedia {
            let synced = shownInputsVersion == inputsVersion
            hiddenVisit.sent(ids)
            if synced { shownInputsVersion = inputsVersion }
        }
        replyingTo = nil
        composer.clearContext()
        composer.reset()
        // The room it gives back is there before the message's row, never in the middle of its rise.
        view.layoutIfNeeded()
        model.setDraft("", in: conversationID)
    }

    private func draftChanged(_ text: String) {
        // Writing now: what loads stays ready for a tap.
        openWhenHere = nil
        openingFile = nil
        guard editingMessage == nil, summary?.isReadOnly != true else { return }
        // Writing a message (not editing a sent one): the other side may be told. Plain Team is
        // never told: what is typed there goes nowhere (design §2.1).
        if team == nil { model.setTyping(!text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, in: conversationID) }
        draftTask?.cancel()
        draftTask = Task { [weak self] in
            try? await Task.sleep(for: FixedChoices.messagesDraftSaveDelay)
            guard !Task.isCancelled, let self else { return }
            self.model.setDraft(self.composer.text, mentions: self.composer.mentions, in: self.conversationID)
            self.draftTask = nil
        }
    }

    private func saveDraftNow() {
        let isWaiting = draftTask != nil
        draftTask?.cancel()
        draftTask = nil
        // Covered, it was kept already, and this text may be the older one, unless it changed here
        // since (the keyboard's last word, as the post took it away).
        guard editingMessage == nil, isViewLoaded, !isCovered || isWaiting, summary?.isReadOnly != true else { return }
        model.setDraft(composer.text, mentions: composer.mentions, in: conversationID)
    }

    // MARK: Mentions (docs/research/group-mentions-design.md)

    /// The people `@` offers here: a group's members but the user and anyone blocked, those who
    /// wrote last first. None in a DM.
    /// - Parameter messages: the history as shown, when the caller has it already.
    private func updateMentionPeople(_ messages: [ChatMessage]? = nil) {
        guard summary?.isGroup == true else {
            composer.mentionPeopleKnown = true
            if !composer.mentionPeople.isEmpty { composer.mentionPeople = [] }
            return
        }
        let all = model.members(of: conversationID)
        // A group's members include the user: none yet means they have not loaded.
        composer.mentionPeopleKnown = !all.isEmpty
        let members = all.filter { !$0.isMe && !$0.isBlocked }.map(\.person)
        var writers: [UUID] = []
        // Who wrote last, among the newest messages only: a member who never wrote does not make
        // a long history be walked to its start.
        let recent = (messages ?? shownMessages()).suffix(FixedChoices.messagesMentionRecentMessages)
        for message in recent.reversed() where !message.isOwn && message.kind == .message && !writers.contains(message.sender.id) {
            writers.append(message.sender.id)
            if writers.count >= members.count { break }
        }
        let ordered = MentionSuggestions.ordered(members, recentWriters: writers)
        if composer.mentionPeople != ordered { composer.mentionPeople = ordered }
    }

    /// A mention tapped (or VoiceOver's action): that person's card, the user's own Passport.
    private func openPerson(_ mention: ChatMention) {
        Signposts.signposter.emitEvent(Signposts.messagesMentionOpen, "\(mention.isMe ? "own" : "card")")
        host?.conversation(self, openPerson: mention)
    }

    // MARK: Reply, edit, the rest of a message's actions

    private func startReply(to message: ChatMessage, by how: String) {
        Signposts.signposter.emitEvent(Signposts.messagesReply, "\(how)")
        if editingMessage != nil {
            // The reply takes the field back from the edit: the draft behind it returns.
            editingMessage = nil
            composer.clearContext()
            composer.setText(model.draft(in: conversationID), mentions: model.draftMentions(in: conversationID), people: composer.mentionPeople)
        }
        replyingTo = message
        let quote = ChatQuote(of: message)
        composer.showReply(to: quote.author, text: quote.text ?? "")
        composer.textView.becomeFirstResponder()
    }

    private func startEdit(_ message: ChatMessage) {
        replyingTo = nil
        // The draft is kept before the edit takes the field.
        saveDraftNow()
        editingMessage = message
        // As shown: the people's current names, each a name again in the field (design §3.3).
        let shown = message.shownComposerText
        composer.showEditing(shown.text)
        composer.setText(shown.text, mentions: shown.mentions, people: composer.mentionPeople)
        composer.textView.becomeFirstResponder()
    }

    /// A reply to `message` or an edit of it under way has nothing left to point at once it is
    /// deleted (Delete for Me, from the chat's menu or the gallery's).
    func endContext(about message: UUID) {
        if replyingTo?.id == message || editingMessage?.id == message { cancelContext() }
    }

    func cancelContext() {
        let wasEditing = editingMessage != nil
        replyingTo = nil
        editingMessage = nil
        composer.clearContext()
        if wasEditing {
            composer.setText(model.draft(in: conversationID), mentions: model.draftMentions(in: conversationID), people: composer.mentionPeople)
        }
    }

    private func react(_ emoji: String, to message: ChatMessage) {
        Signposts.signposter.emitEvent(Signposts.messagesReact, "\(emoji)")
        // On someone else's countdown that runs, 👍, ⏳ and 👎 are the vote (owner, 2026-12-15:
        // "a reaction of the message can also count as a vote"): sent as the answer, so it counts
        // at once everywhere; the same one again takes the vote back.
        if let c = message.countdown, !c.isMine, c.isRunning(at: Date()),
           let answer = CountdownAnswer.allCases.first(where: { $0.emoji == emoji }) {
            answerCountdown(c.myAnswer == answer ? nil : answer, on: message)
            return
        }
        model.toggleReaction(emoji, on: message.id, in: conversationID)
    }

    private func copy(_ message: ChatMessage) {
        Signposts.signposter.emitEvent(Signposts.messagesCopy)
        if message.text.isEmpty, let url = message.card?.url {
            UIPasteboard.plain.url = url
        } else {
            // The words as the bubble shows them (group mentions: current names).
            UIPasteboard.plain.string = message.shownText
        }
        Haptic.success.play(in: view)
    }

    func retry(_ message: ChatMessage) {
        let id = message.id
        // A second tap while it goes again does nothing more; a chat that never takes it, none.
        guard retrying[id] == nil, takesRetries else { return }
        Signposts.signposter.emitEvent(Signposts.messagesRetry)
        // Answered at once: a light tap and "Sending…", before the engine says anything.
        Haptic.tap.play(in: view)
        retrying[id] = Date()
        failedAgain.remove(id)
        measure(shownMessages(), width: columnWidth)
        model.retry(id, in: conversationID)
        // "Sending…" shows at least this long; a message still "Not sent" then failed again and
        // says so (a send refused on the phone itself may never publish "Sending" at all).
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(FixedChoices.messagesRetrySettle))
            self?.retrySettleWaitEnded(id)
        }
    }

    /// A Retry's settle wait is over: a message still "Not sent" failed again and says so.
    func retrySettleWaitEnded(_ id: UUID) {
        guard retrying[id] != nil else { return }
        let messages = shownMessages()
        guard messages.first(where: { $0.id == id })?.delivery == .failed else { return }
        endRetry(id, failed: true)
        measure(messages, width: columnWidth)
    }

    /// VoiceOver's actions on a message (review M31): every link in its text, then each item of
    /// the long-press menu (react, reply, copy, edit, retry, unsend, report), in the menu's order.
    private func accessibilityActions(for message: ChatMessage, links: [URL]) -> [UIAccessibilityCustomAction] {
        guard message.kind != .notice else { return [] }
        // Plain Team's chat: Copy only, as its menu (nothing else may send to it).
        if team != nil {
            return [UIAccessibilityCustomAction(name: MessagesWording.copy, image: UIImage(glyph: .copy)) { [weak self] _ in
                self?.copy(message)
                return true
            }]
        }
        var out: [UIAccessibilityCustomAction] = countdownAccessibilityActions(for: message) + links.map { url in
            UIAccessibilityCustomAction(name: MessagesWording.openLink(url.host() ?? url.absoluteString), image: UIImage(systemName: "safari")) { [weak self] _ in
                guard let self else { return false }
                self.host?.conversation(self, openLink: url)
                return true
            }
        }
        // Who reacted: the card a tap on the pill opens.
        if message.reactions.contains(where: { $0.count > 0 }), !message.isCovered {
            let id = message.id
            out.append(UIAccessibilityCustomAction(name: MessagesWording.reactionsTitle) { [weak self] _ in
                guard let self, let index = self.indexByMessage[id],
                      let cell = self.collectionView.cellForItem(at: IndexPath(item: index, section: 0)) as? ChatMessageCell,
                      let shown = cell.message, shown.id == id, let pill = cell.reactionsView, let focus = cell.focusFrame
                else { return false }
                self.showReactions(for: shown, pill: pill.convert(pill.bounds, to: self.view), focus: cell.convert(focus, to: self.view))
                return true
            })
        }
        // Photos and files: what a tap on them does, for VoiceOver.
        if message.isOwn, message.delivery == .sending, !message.media.isEmpty || message.file != nil {
            out.append(UIAccessibilityCustomAction(name: MessagesWording.cancelUpload, image: UIImage(systemName: "xmark")) { [weak self] _ in
                guard let self else { return false }
                self.cancelUpload(message.id)
                return true
            })
        }
        if message.file?.state == .remote || message.media.contains(where: { $0.state == .remote }) {
            out.append(UIAccessibilityCustomAction(name: MessagesWording.tapToLoad, image: UIImage(systemName: "arrow.down.circle")) { [weak self] _ in
                guard let self else { return false }
                let index = message.media.firstIndex { $0.state == .remote } ?? 0
                self.load(message.id, item: index)
                return true
            })
        }
        if message.media.contains(where: { $0.state == .ready }) || message.file?.state == .ready {
            out.append(UIAccessibilityCustomAction(name: MessagesWording.open, image: UIImage(systemName: "arrow.up.left.and.arrow.down.right")) { [weak self] _ in
                guard let self, let cell = self.indexByMessage[message.id].flatMap({ self.collectionView.cellForItem(at: IndexPath(item: $0, section: 0)) as? ChatMessageCell })
                else { return false }
                if message.file != nil {
                    self.tappedMedia(.file, of: message, cell: cell)
                } else if let index = message.media.firstIndex(where: { $0.state == .ready }) {
                    self.openViewer(message: message, index: index)
                }
                return true
            })
        }
        if message.isEdited, !message.editHistory.isEmpty {
            out.append(UIAccessibilityCustomAction(name: editsShown.contains(message.id) ? MessagesWording.hideEdits : MessagesWording.earlierVersions(message.editHistory.count)) { [weak self] _ in
                self?.toggleEdits(of: message)
                return true
            })
        }
        if !message.notDeliveredTo.isEmpty {
            out.append(UIAccessibilityCustomAction(name: MessagesWording.review, image: UIImage(systemName: "person.badge.key")) { [weak self] _ in
                self?.showPendingKeyChange(of: message.notDeliveredTo)
                return true
            })
        }
        // The countdown's own actions come first; the menu's copies of them are not said twice.
        let countdownNames = Set(out.map(\.name))
        // On someone else's countdown that runs, 👍, ⏳ and 👎 are the answers, said by name above.
        let answerReacts: Set<String> = if let c = message.countdown, !c.isMine, c.isRunning(at: Date()) {
            Set(CountdownAnswer.allCases.map { "chat.react.\($0.emoji)" })
        } else {
            []
        }
        for action in ChatInfoView.leaves([menu(for: message)]) where !countdownNames.contains(action.title) {
            if let id = action.accessibilityIdentifier, answerReacts.contains(id) { continue }
            var name = action.title
            if let id = action.accessibilityIdentifier, id.hasPrefix("chat.react."), id != "chat.react.more" {
                name = action.state == .on ? MessagesWording.removeReaction(action.title) : MessagesWording.react(action.title)
            }
            // The menu's second line goes with it (Show All, until you leave; Unhide, on all your
            // devices): a control that loses its words keeps their meaning (docs/ui-reference.md).
            if let subtitle = action.subtitle, !subtitle.isEmpty { name += ", " + subtitle }
            out.append(UIAccessibilityCustomAction(name: name, image: action.image) { _ in
                action.performWithSender(nil, target: nil)
                return true
            })
        }
        // VoiceOver may hold on to these: an action of a shown message runs only while the
        // message still shows, so after Hide Again or a Hide from elsewhere it opens, copies or
        // reads nothing of it (Codex code round 3). A cover's own actions always run.
        guard !message.isCovered else { return out }
        let id = message.id
        for action in out {
            let run = action.actionHandler
            action.actionHandler = { [weak self] action in
                guard let self, self.showsNow(id) else { return false }
                return run?(action) ?? false
            }
        }
        return out
    }

    /// The message is in the history now and not covered.
    func showsNow(_ id: UUID) -> Bool {
        guard let index = indexByMessage[id], rows.indices.contains(index), case .bubble(_, let bubble) = rows[index].row else { return false }
        return !bubble.message.isCovered
    }

    /// What the footer of a failed message calls its action: Retry, and Try Again after a Retry
    /// that failed too. A menu says the same word.
    func retryTitle(for message: ChatMessage) -> String {
        failedAgain.contains(message.id) ? MessagesWording.tryAgain : MessagesWording.retry
    }

    private func showFailedMenu(for message: ChatMessage, at point: CGPoint) {
        // Going again already (Retry was just tapped): nothing to offer until it settles.
        guard retrying[message.id] == nil else { return }
        Signposts.signposter.emitEvent(Signposts.messagesFailedMenu)
        failedMenu.presentEditMenu(with: UIEditMenuConfiguration(identifier: message.id, sourcePoint: point))
    }

    private func menu(for message: ChatMessage) -> UIMenu {
        if message.isCovered { return coverMenu(for: message) }
        // Plain Team's chat: Copy only. A reply, a reaction or a forward would send to Plain Team
        // by another door (design §2.1); the text alone is copied, never the card.
        if team != nil {
            let copy = UIAction(title: MessagesWording.copy, image: UIImage(glyph: .copy)) { [weak self] _ in self?.copy(message) }
            // Plain Team's own messages can be reported like anyone's (§11); the help log's cannot.
            let more = message.team?.isLocal == true || message.isOwn ? [] : host?.conversation(self, menuItemsFor: message) ?? []
            return UIMenu(children: [copy] + (more.isEmpty ? [] : [UIMenu(options: .displayInline, children: more)]))
        }
        var sections: [UIMenuElement] = []
        let failed = message.delivery == .failed
        if message.kind == .message, !failed {
            let mine = message.reactions.first { $0.isMine }?.emoji
            // The account's row (it learns the emoji the person uses), with the user's own reaction
            // in it however it was made, then the emoji button (any-emoji-reactions).
            // As many as the menu holds in one row with the emoji button (its width shrinks in a
            // narrow pane), the lowest-ranked left out first.
            let count = FixedChoices.messagesMenuReactionCount(width: Double(collectionView.bounds.width))
            var quick = ReactionUses.row(model.quickReactions.menu(fitting: count), showing: mine).map { emoji in
                let action = UIAction(title: emoji) { [weak self] _ in self?.react(emoji, to: message) }
                action.state = emoji == mine ? .on : .off
                action.accessibilityIdentifier = "chat.react.\(emoji)"
                return action
            }
            let more = UIAction(title: MessagesWording.moreEmoji, image: UIImage(systemName: ChatTapbackView.anyEmojiSymbol)) { [weak self] _ in
                self?.pickAnyEmoji(for: message)
            }
            more.accessibilityIdentifier = "chat.react.more"
            quick.append(more)
            let palette = UIMenu(options: [.displayInline, .displayAsPalette], children: quick)
            palette.preferredElementSize = .small
            sections.append(palette)
        }
        var actions: [UIMenuElement] = []
        if failed {
            actions.append(UIAction(title: retryTitle(for: message), image: UIImage(glyph: .retry)) { [weak self] _ in
                self?.retry(message)
            })
        }
        if let card = message.card {
            actions.append(UIAction(title: MessagesWording.open, image: UIImage(glyph: .open)) { [weak self] _ in
                guard let self else { return }
                self.menuLeftConversation = true
                self.noteOpened(message)
                self.host?.conversation(self, openPost: message)
            })
            if let platform = card.platform {
                actions.append(UIAction(title: MessagesWording.openOn(platform.displayName), image: UIImage(systemName: "safari")) { [weak self] _ in
                    guard let self else { return }
                    self.menuLeftConversation = true
                    self.host?.conversation(self, openLink: card.url)
                })
            }
            actions.append(UIAction(title: MessagesWording.copyLink, image: UIImage(glyph: .copyLink)) { [weak self] _ in
                UIPasteboard.plain.url = LinkTracking.cleaned(card.url, for: .sharing)
                Signposts.signposter.emitEvent(Signposts.messagesCopy)
                Haptic.success.play(in: self?.view)
            })
        }
        actions += packageMenuItems(for: message)
        if message.kind == .message, !failed {
            let reply = UIAction(title: MessagesWording.reply, image: UIImage(glyph: .reply)) { [weak self] _ in
                self?.startReply(to: message, by: "menu")
            }
            reply.accessibilityIdentifier = "chat.menu.reply"
            actions.append(reply)
        }
        if !message.text.isEmpty {
            actions.append(UIAction(title: MessagesWording.copy, image: UIImage(glyph: .copy)) { [weak self] _ in
                self?.copy(message)
            })
        }
        if let save = saveAction(for: message) { actions.append(save) }
        if message.canEdit, Date().timeIntervalSince(message.date) < FixedChoices.messagesEditWindow {
            let edit = UIAction(title: MessagesWording.edit, image: UIImage(glyph: .edit)) { [weak self] _ in
                self?.startEdit(message)
            }
            edit.accessibilityIdentifier = "chat.menu.edit"
            actions.append(edit)
        }
        if let hide = hideAction(for: message) { actions.append(hide) }
        if let remove = removeMyNameAction(for: message) { actions.append(remove) }
        sections.append(UIMenu(options: .displayInline, children: actions))
        sections += countdownMenuItems(for: message)
        if !message.isOwn, let more = host?.conversation(self, menuItemsFor: message), !more.isEmpty {
            sections.append(UIMenu(options: .displayInline, children: more))
        }
        // What takes the message away is last, after Report (destructive last, docs/ui-reference.md).
        if let send = sendActions(for: message) { sections.append(send) }
        return UIMenu(children: sections)
    }

    /// Remove My Name on an incoming mention card (comment mentions, design §1.4): never on a
    /// sent one (the writer's name is not in the mention). The item leaves the menu once the
    /// server has it; a failure says so, with OK, and the item stays.
    func removeMyNameAction(for message: ChatMessage) -> UIAction? {
        guard !message.isOwn, let mention = message.commentMention, !mention.nameRemoved else { return nil }
        let action = UIAction(title: SiteCommentsWording.removeMyName, image: UIImage(systemName: SiteCommentsWording.removeMyNameGlyph)) { [weak self] _ in
            guard let self else { return }
            // `MessagesEngine.removeMyName` owns the single `comments.mention.remove` signpost
            // across all three entry points (Codex round 48, item 5).
            // The account whose card was tapped, read in the tap's own turn (a banned one too):
            // the request goes only while it is still the one signed in.
            let account = self.model.removalAccount
            Task { [weak self] in
                guard let self else { return }
                let removed = await self.model.removeMyName(fromComment: mention.comment, as: account)
                guard !removed, self.view.window != nil else { return }
                let alert = UIAlertController(title: SiteCommentsWording.couldNotRemoveName, message: nil, preferredStyle: .alert)
                alert.addAction(UIAlertAction(title: SiteCommentsWording.ok, style: .cancel))
                self.present(alert, animated: true)
            }
        }
        action.accessibilityIdentifier = "chat.menu.removeMyName"
        return action
    }

    /// The menu's last section, what takes the message away (`ChatMessageMenuRules.removals`):
    /// Delete on one that never left; Undo Send and Delete for Me on one that did.
    func sendActions(for message: ChatMessage) -> UIMenu? {
        let children: [UIMenuElement] = ChatMessageMenuRules.removals(for: message).map { removal in
            switch removal {
            case .delete:
                return UIAction(title: MessagesWording.delete, image: UIImage(glyph: .delete), attributes: .destructive) { [weak self] _ in
                    guard let self else { return }
                    Signposts.signposter.emitEvent(Signposts.messagesDiscard)
                    self.model.discard(message.id, in: self.conversationID)
                }
            case .cancelUpload:
                return UIAction(title: MessagesWording.cancelUpload, image: UIImage(glyph: .close), attributes: .destructive) { [weak self] _ in
                    self?.cancelUpload(message.id)
                }
            case .undoSend:
                let unsend = UIAction(
                    title: MessagesWording.unsend, subtitle: nil, image: UIImage(glyph: .unsend), attributes: .destructive
                ) { [weak self] _ in
                    guard let self else { return }
                    Signposts.signposter.emitEvent(Signposts.messagesUnsend)
                    self.model.unsend(message.id, in: self.conversationID)
                }
                unsend.accessibilityIdentifier = "chat.menu.unsend"
                return unsend
            case .deleteForMe:
                let delete = UIAction(title: MessagesWording.deleteForMe, image: UIImage(glyph: .delete), attributes: .destructive) { [weak self] _ in
                    guard let self else { return }
                    Signposts.signposter.emitEvent(Signposts.messagesDeleteForMe, "chat")
                    // The account signed in at the tap, read in this turn: a switch meanwhile deletes nothing.
                    let account = self.model.removalAccount
                    let id = message.id
                    Task { [weak self] in
                        guard let self, await self.model.deleteForMe(id, in: self.conversationID, as: account) else { return }
                        self.endContext(about: id)
                    }
                }
                delete.accessibilityIdentifier = "chat.menu.deleteForMe"
                return delete
            }
        }
        return children.isEmpty ? nil : UIMenu(options: .displayInline, children: children)
    }

    /// Save on one photo or video that is here (a stack saves from the viewer, one at a time).
    private func saveAction(for message: ChatMessage) -> UIAction? {
        guard message.media.count == 1, let item = message.media.first, item.state == .ready, let file = item.file else { return nil }
        let action = UIAction(title: MessagesWording.save, image: UIImage(systemName: "square.and.arrow.down")) { [weak self] _ in
            Signposts.signposter.emitEvent(Signposts.messagesViewerAction, "save")
            let id = message.id
            Task { [weak self] in
                // Covered meanwhile (Hide, the visit's end): nothing is saved.
                let saved = await MediaSaving.save(file, video: item.kind == .video) { [weak self] in
                    self?.shownMessages().first { $0.id == id }.map { !$0.isCovered } ?? false
                }
                guard let self else { return }
                (saved ? Haptic.success : Haptic.failed).play(in: self.view)
                self.host?.conversation(self, show: MediaSaving.toast(saved: saved))
            }
        }
        action.accessibilityIdentifier = "chat.menu.save"
        return action
    }

    func collectionView(
        _ collectionView: UICollectionView, contextMenuConfigurationForItemsAt indexPaths: [IndexPath], point: CGPoint
    ) -> UIContextMenuConfiguration? {
        guard let indexPath = indexPaths.first, let cell = collectionView.cellForItem(at: indexPath) as? ChatMessageCell,
              let message = cell.message, message.kind != .notice else { return nil }
        // Only a touch on the message itself lifts it, not the empty half of its row.
        switch cell.part(at: collectionView.convert(point, to: cell)) {
        case .none, .footer: return nil
        default: break
        }
        focusedAtPress = composer.textView.isFirstResponder
        menuMessage = message.id
        menuHeldMessage = message.id
        #if DEBUG
        holdProbeMessage = message.id
        holdProbeTicks = 0
        #endif
        // A press before the last menu's close was reported: that hold's intervals end here.
        endMenuLift()
        endMenuDrop()
        menuLiftInterval = Signposts.signposter.beginInterval(Signposts.messagesMenuLift)
        // The rows wait from the press on: the message is already lifting. A press let go
        // before its menu shows is never reported, so the wait ends by itself then; once the
        // menu is up or closing, only the close's own report ends it.
        menuHold += 1
        menuPhase = .pressing
        let hold = menuHold
        DispatchQueue.main.asyncAfter(deadline: .now() + FixedChoices.messagesMenuPressWait) { [weak self] in
            guard let self, hold == self.menuHold, self.menuPhase == .pressing else { return }
            self.endMenuLift()
            self.releaseRows(heldBy: hold)
        }
        let configuration = UIContextMenuConfiguration(identifier: message.id as NSUUID, previewProvider: nil) { [weak self] _ in
            self?.menu(for: message)
        }
        return configuration
    }

    /// The keyboard steps aside for a message's menu, as in Messages: the menu and the lifted
    /// message get the screen, never the keys behind the dimming (design round, 2026-12-06).
    func collectionView(
        _ collectionView: UICollectionView, willDisplayContextMenu configuration: UIContextMenuConfiguration,
        animator: (any UIContextMenuInteractionAnimating)?
    ) {
        menuLeftConversation = false
        menuPhase = .shown
        showMenuBackdrop(animator)
        if let id = configuration.identifier as? UUID, let held = self.message(id) { watchCountdownMenu(for: held) }
        #if DEBUG
        publishHoldProbe()
        #endif
        let hold = menuHold
        if let animator {
            animator.addCompletion { [weak self] in
                guard let self, hold == self.menuHold else { return }
                self.endMenuLift()
            }
        } else {
            endMenuLift()
        }
        guard focusedAtPress || composer.textView.isFirstResponder else { return }
        focusedAtPress = false
        keyboardBeforeMenu = true
        composer.textView.resignFirstResponder()
        view.window?.endEditing(true)
    }

    /// The menu closed: the keyboard comes back where it was up before, unless the action took
    /// the field itself (Reply, Edit), opened something over the conversation or left it.
    func collectionView(
        _ collectionView: UICollectionView, willEndContextMenuInteraction configuration: UIContextMenuConfiguration,
        animator: (any UIContextMenuInteractionAnimating)?
    ) {
        hideMenuBackdrop(animator)
        menuMessage = nil
        countdownMenuWatch?.cancel()
        countdownMenuWatch = nil
        endMenuLift()
        endMenuDrop()
        menuDropInterval = Signposts.signposter.beginInterval(Signposts.messagesMenuDrop)
        menuPhase = .closing
        // The message lands in the row it left; then what arrived meanwhile comes in. The
        // system keeps the lifted message until it reports the close over, so the rows wait for
        // that report, however long the blur has been gone.
        let hold = menuHold
        let landed = { [weak self] in
            guard let self, hold == self.menuHold else { return }
            self.endMenuDrop()
            self.releaseRows(heldBy: hold)
            // The rows' fallback below may have released them before the message was back: what
            // it applied meanwhile reaches the landed cell now.
            self.reconcileLandedCells()
            if let after = self.afterMenuLanded {
                self.afterMenuLanded = nil
                after()
            }
            #if DEBUG
            self.menuLandings += 1
            self.publishHiddenState()
            self.publishHoldProbe()
            #endif
        }
        if let animator {
            animator.addCompletion(landed)
            // Should the system never report it, the conversation still catches up.
            DispatchQueue.main.asyncAfter(deadline: .now() + FixedChoices.messagesMenuRowsHold) { [weak self] in
                guard let self, hold == self.menuHold else { return }
                self.endMenuDrop()
                self.releaseRows(heldBy: hold)
            }
        } else {
            landed()
        }
        guard keyboardBeforeMenu else { return }
        keyboardBeforeMenu = false
        let restore = { [weak self] in
            // A turn later: an action's own work (a sheet, Reply's focus) has run by then.
            DispatchQueue.main.async { [weak self] in self?.restoreKeyboardAfterMenu(tries: 3) }
        }
        if let animator { animator.addCompletion(restore) } else { restore() }
    }

    private func endMenuLift() {
        guard let interval = menuLiftInterval else { return }
        menuLiftInterval = nil
        Signposts.signposter.endInterval(Signposts.messagesMenuLift, interval)
    }

    private func endMenuDrop() {
        guard let interval = menuDropInterval else { return }
        menuDropInterval = nil
        Signposts.signposter.endInterval(Signposts.messagesMenuDrop, interval)
    }

    /// The press that held the rows is over: the newest rows measured meanwhile show now.
    private func releaseRows(heldBy hold: Int) {
        guard menuHoldsRows, hold == menuHold else { return }
        menuPhase = .none
        defer {
            if countdownMeasureWaits {
                countdownMeasureWaits = false
                animateNextLayout = true
                measure(shownMessages(), width: columnWidth)
            }
        }
        guard let held = rowsAfterMenu else {
            // A change in place applied under the menu (Show All from a cover's menu, the visit
            // already open) may have missed the lifted message's cell: it takes its row now.
            reconcileLandedCells()
            return
        }
        let heldMessages = rowsAfterMenuMessages
        rowsAfterMenu = nil
        rowsAfterMenuMessages = 0
        // A long history's rows (held, or shown now) are measured again off the main thread, from
        // the cache, against the rows shown now: a plan for the held ones made here would walk the
        // history on the main thread, and a measure under way would find its own out of date and
        // make it again (Codex review on d01f5bc30).
        if !worksHere(heldMessages) {
            Self.retire(held)
            measure(shownMessages(), width: columnWidth)
        } else {
            apply(held)
        }
    }

    /// Visible message cells that show another row, another cover or another column's width than
    /// theirs take it now, with no motion. A cell mid-move already has its row and is left alone.
    private func reconcileLandedCells() {
        for case let cell as ChatMessageCell in collectionView.visibleCells {
            guard let indexPath = collectionView.indexPath(for: cell), rows.indices.contains(indexPath.item),
                  let shown = cell.layout, shown.id != rows[indexPath.item].id || shown.cover != rows[indexPath.item].cover
                    || shown.width != rows[indexPath.item].width else { continue }
            cell.configure(rows[indexPath.item], fonts: fonts, pictures: pictures, media: mediaContext)
            cell.endCoverNow()
        }
    }

    /// The blur rides the system's own lift and drop (ui-motion: system menus keep their motion).
    private func showMenuBackdrop(_ animator: (any UIContextMenuInteractionAnimating)?) {
        let backdrop = menuBackdrop ?? UIVisualEffectView(effect: nil)
        menuBackdrop = backdrop
        backdrop.frame = view.bounds
        backdrop.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        backdrop.isUserInteractionEnabled = false
        backdrop.accessibilityElementsHidden = true
        view.addSubview(backdrop)
        let blur = { backdrop.effect = UIBlurEffect(style: .systemUltraThinMaterial) }
        if let animator { animator.addAnimations(blur) } else { blur() }
    }

    private func hideMenuBackdrop(_ animator: (any UIContextMenuInteractionAnimating)?) {
        guard let backdrop = menuBackdrop else { return }
        let clear = { backdrop.effect = nil }
        // A menu opened again before this one's drop ended keeps the backdrop it put back.
        let remove = { [weak self, weak backdrop] in
            guard let backdrop, backdrop.effect == nil, self?.menuBackdrop === backdrop else { return }
            backdrop.removeFromSuperview()
        }
        if let animator {
            animator.addAnimations(clear)
            animator.addCompletion(remove)
        } else {
            clear()
            remove()
        }
    }

    /// The field takes the keyboard back. Should the menu's window still hold the focus at that
    /// moment, the field can't take it yet: a few short tries, then it stays down.
    private func restoreKeyboardAfterMenu(tries: Int) {
        guard !menuLeftConversation, isSurfaceShown, view.window != nil, presentedViewController == nil,
              composer.textView.isEditable, !composer.textView.isFirstResponder else { return }
        if composer.textView.becomeFirstResponder() || tries <= 1 { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            self?.restoreKeyboardAfterMenu(tries: tries - 1)
        }
    }

    func collectionView(
        _ collectionView: UICollectionView, contextMenuConfiguration configuration: UIContextMenuConfiguration,
        highlightPreviewForItemAt indexPath: IndexPath
    ) -> UITargetedPreview? {
        preview(for: configuration, at: indexPath)
    }

    func collectionView(
        _ collectionView: UICollectionView, contextMenuConfiguration configuration: UIContextMenuConfiguration,
        dismissalPreviewForItemAt indexPath: IndexPath
    ) -> UITargetedPreview? {
        preview(for: configuration, at: indexPath)
    }

    /// The message lifts by itself, in its own shape, out of the row and back into it: the
    /// sender's face and name, the footer and who has read it stay where they are behind the
    /// menu (the whole row used to lift, cut to the bubble, so they vanished: owner, 2026-12-09).
    /// The row is the message's own, wherever it is by now, never whatever sits at the index path
    /// the menu opened on.
    private func preview(for configuration: UIContextMenuConfiguration, at indexPath: IndexPath) -> UITargetedPreview? {
        var path = indexPath
        if let id = configuration.identifier as? UUID {
            guard let index = indexByMessage[id] else { return nil }
            path = IndexPath(item: index, section: 0)
        }
        guard let cell = collectionView.cellForItem(at: path) as? ChatMessageCell, let shape = cell.liftPath(),
              cell.liftView.window != nil else { return nil }
        let parameters = UIPreviewParameters()
        parameters.backgroundColor = .clear
        parameters.visiblePath = shape.path
        // Text with no bubble (emoji alone) casts no box of shadow around itself.
        if !shape.hasPlate { parameters.shadowPath = UIBezierPath() }
        #if DEBUG
        holdProbeCell = cell
        #endif
        return UITargetedPreview(view: cell.liftView, parameters: parameters)
    }

    // MARK: Taps and swipes

    @objc private func tapped(_ tap: UITapGestureRecognizer) {
        let point = tap.location(in: collectionView)
        guard let indexPath = collectionView.indexPathForItem(at: point),
              let cell = collectionView.cellForItem(at: indexPath) as? ChatMessageCell, let message = cell.message else { return }
        let part = cell.part(at: collectionView.convert(point, to: cell))
        // A cover: a tap shows its message, whatever its send's state.
        if case .cover = part { return showHidden(message.id) }
        // A message that did not go: a tap anywhere on it offers Retry and Delete, whatever it
        // holds (a card, a photo, a link). Its footer's Retry stays one tap.
        if message.isOwn, message.delivery == .failed {
            switch part {
            // A chat that never takes it again: its footer has no Retry, so the footer opens the
            // menu too (Delete).
            case .footer where !takesRetries: return showFailedMenu(for: message, at: point)
            case .footer, .none: break
            // The user's own picture or video opens whatever its send's state; the footer has
            // Retry, the menu both.
            case .media(.item), .media(.collapse): break
            default: return showFailedMenu(for: message, at: point)
            }
        }
        switch part {
        case .card:
            noteOpened(message)
            host?.conversation(self, openPost: message)
        case .quote:
            guard let quote = message.quote else { return }
            Signposts.signposter.emitEvent(Signposts.messagesJumpToQuote)
            if indexByMessage[quote.messageID] != nil {
                scroll(to: quote.messageID, flash: true)
            } else if quote.text != nil, model.hasEarlier(in: conversationID) {
                findEarlier(quote.messageID)
            } else {
                host?.conversation(self, say: MessagesWording.originalGone)
            }
        case .footer:
            if message.delivery == .failed {
                retry(message)
            } else if !message.notDeliveredTo.isEmpty {
                showPendingKeyChange(of: message.notDeliveredTo)
            } else if cell.layout?.footerEdits == true {
                toggleEdits(of: message)
            }
        case .media(let part):
            tappedMedia(part, of: message, cell: cell)
        case .link(let url):
            host?.conversation(self, openLink: url)
        case .countdownAnswer(let answer):
            answerCountdown(answer, on: message)
        case .reactions:
            guard let pill = cell.reactionsView, let focus = cell.focusFrame else { return }
            showReactions(for: message, pill: pill.convert(pill.bounds, to: view), focus: cell.convert(focus, to: view))
        case .mention(let mention):
            openPerson(mention)
        case .packageTrack(let code):
            trackPackage(code, from: "tap")
        case .packageSave(let code):
            savePackage(code, of: message)
        case .bubble, .cover, .none:
            break
        }
    }

    /// "Edited" opens a message's earlier versions above it; "Hide Edits" closes them.
    private func toggleEdits(of message: ChatMessage) {
        Signposts.signposter.emitEvent(Signposts.messagesEditHistory)
        if editsShown.contains(message.id) { editsShown.remove(message.id) } else { editsShown.insert(message.id) }
        animateNextLayout = true
        measure(shownMessages(), width: columnWidth)
    }

    func tappedMedia(_ part: ChatMediaView.Part, of message: ChatMessage, cell: ChatMessageCell) {
        switch part {
        case .cancel:
            cancelUpload(message.id)
        case .collapse:
            Signposts.signposter.emitEvent(Signposts.messagesStack, "collapse")
            expandedStacks.remove(message.id)
            animateNextLayout = true
            measure(shownMessages(), width: columnWidth)
        case .file:
            guard let file = message.file else { return }
            switch file.state {
            case .ready:
                openFile(message)
            case .remote:
                Signposts.signposter.emitEvent(Signposts.messagesLoadMedia, "file")
                load(message.id, item: 0)
            case .loading:
                // Its ring shows the way; it opens once here.
                openWhenHere = (message.id, 0, true)
            case .unavailable:
                Haptic.nothingThere.play(in: view)
            }
        case .item(let index):
            guard message.media.indices.contains(index) else { return }
            let item = message.media[index]
            // A pile of photos opens as a grid first, as in Messages.
            if message.media.count > 1, !expandedStacks.contains(message.id) {
                openStack(message.id)
                return
            }
            switch item.state {
            case .remote:
                Signposts.signposter.emitEvent(Signposts.messagesLoadMedia, "media")
                load(message.id, item: index)
            case .unavailable:
                Haptic.nothingThere.play(in: view)
                host?.conversation(self, say: MessagesWording.noLongerAvailable)
            case .ready:
                openViewer(message: message, index: index)
            case .loading:
                // Its bar shows the way; it opens once here. One that loads by itself is the
                // person's own from now on: leaving the chat no longer stops it.
                openWhenHere = (message.id, index, true)
                model.load(message.id, item: index, in: conversationID)
            }
        case .none:
            break
        }
    }

    /// The upload stops and the message goes: it never left.
    private func cancelUpload(_ id: UUID) {
        Signposts.signposter.emitEvent(Signposts.messagesCancelUpload)
        model.discard(id, in: conversationID)
    }

    /// A tap on what is still on the server: it loads, and opens once here (`openIfHere`).
    private func load(_ id: UUID, item index: Int) {
        openWhenHere = (id, index, false)
        model.load(id, item: index, in: conversationID)
    }

    /// What a tap asked for has loaded: it opens, if the person is still looking at that message
    /// with nothing else going on. Else it stays, ready for a tap.
    private func openIfHere() {
        guard let wish = openWhenHere else { return }
        guard let message = shownMessages().last(where: { $0.id == wish.message }), !message.isCovered,
              let state = message.file?.state ?? (message.media.indices.contains(wish.index) ? message.media[wish.index].state : nil)
        else { return openWhenHere = nil }
        switch state {
        case .remote:
            // It failed: a later try by itself opens nothing.
            if wish.began { openWhenHere = nil }
        case .loading:
            openWhenHere?.began = true
        case .unavailable:
            openWhenHere = nil
        case .ready:
            openWhenHere = nil
            guard isLooking(at: message.id) else { return }
            if message.file != nil { openFile(message, loaded: true) } else { openViewer(message: message, index: wish.index) }
        }
    }

    /// The message is on screen and nothing is open over it, no menu, no typing, Plain in front.
    private func isLooking(at id: UUID) -> Bool {
        guard isShowing, view.window != nil, presentedViewController == nil, menuPhase == .none, tapback == nil,
              UIApplication.shared.applicationState == .active,
              let index = indexByMessage[id], let frame = layout.frame(at: index) else { return false }
        let seen = CGRect(origin: collectionView.contentOffset, size: collectionView.bounds.size).inset(by: collectionView.adjustedContentInset)
        return seen.intersects(frame)
    }

    /// A file: a photo or video Plain can show opens in the viewer as any other does (an older
    /// Plain sent every pick from Files as a file); the rest in Quick Look.
    /// - Parameter loaded: opened by its load's end, not by a tap: only while the person still looks.
    private func openFile(_ message: ChatMessage, loaded: Bool = false) {
        guard let file = message.file, let url = file.file, openingFile == nil else { return }
        guard ChatAttachmentPicking.mediaKind(of: url) != nil else { return quickLook(url, of: message) }
        let id = message.id
        openingFile = id
        Task { [weak self] in
            let media = await file.shown(in: id)
            guard let self, self.openingFile == id else { return }
            self.openingFile = nil
            guard !loaded || self.isLooking(at: id) else { return }
            // Looked at off the main thread: still here, uncovered, and nothing opened meanwhile.
            guard self.isShowing, self.view.window != nil, self.presentedViewController == nil,
                  let now = self.shownMessages().last(where: { $0.id == id }), !now.isCovered, now.file?.file == url else { return }
            guard let media else { return self.quickLook(url, of: now) }
            self.present([self.viewerItem(media, of: now)], at: 0)
        }
    }

    private func quickLook(_ url: URL, of message: ChatMessage) {
        Signposts.signposter.emitEvent(Signposts.messagesLoadMedia, "quicklook")
        noteOpened(message)
        quickLookFile = url
        let preview = QLPreviewController()
        preview.dataSource = self
        present(preview, animated: true)
    }

    /// A pile of photos opens as a grid, in full view.
    private func openStack(_ id: UUID) {
        Signposts.signposter.emitEvent(Signposts.messagesStack, "expand")
        // Under a finger still on the history (UIKit reports the tap before the lift) the grid
        // opens and its reveal waits for the release (`runWaiting`).
        _ = takeOver()
        // A jump still on its way is over: the grid is the newer wish.
        pauseGlide()
        glide = nil
        expandedStacks.insert(id)
        animateNextLayout = true
        // Revealed when its grid's rows show: here and now in a short chat, a moment later in a
        // long one (`apply`).
        intents += 1
        pending = .reveal(id)
        measure(shownMessages(), width: columnWidth)
    }

    #if DEBUG
    /// Tests: this screen's glide reaches its target and UIKit reports its end there, as at the
    /// end of the real animation. Package tests run no scroll animation, and a jump of the offset
    /// alone stops it with UIKit reporting the end from inside the call, before the offset moved
    /// (the suites at 931a2b80c: a reveal's glide "ended" at the newest message it left).
    func landGlideForTests() {
        guard glide != nil, let target = lastScrollTarget else { return }
        replacingOwnMove = true
        collectionView.setContentOffset(CGPoint(x: 0, y: target), animated: false)
        replacingOwnMove = false
        scrollViewDidEndScrollingAnimation(collectionView)
    }

    /// Tests: a tap on a pile of photos, and on a quote (a jump to its message).
    func openStackForTests(_ id: UUID) { openStack(id) }
    func openViewerForTests(message: ChatMessage, index: Int) { openViewer(message: message, index: index) }
    func jumpForTests(to message: UUID) { scroll(to: message, flash: false) }
    func findEarlierForTests(_ message: UUID) { findEarlier(message) }
    /// A message's menu open: the rows wait under it, as from a press.
    func holdRowsForTests() { menuPhase = .shown }
    func toggleEditsForTests(_ id: UUID) {
        guard let message = shownMessages().first(where: { $0.id == id }) else { return }
        toggleEdits(of: message)
    }
    #endif

    /// The grid that just opened in full view, when its top went under the header.
    private func reveal(_ message: UUID) {
        guard let index = indexByMessage[message], let frame = layout.frame(at: index) else { return }
        let top = collectionView.contentOffset.y
        guard frame.minY < top + Spacing.s else { return }
        // This screen's own glide, as a quote's jump: a finger that comes down stops it, a change
        // on the way sends it on to the grid's top, and where it ends decides the place (the view
        // follows the newest message only if it is still at the end). An animation of its own
        // ran outside that, under the finger (Codex review on 9819fc7a6).
        pauseGlide()
        glide = nil
        startGlide(.message(message, top: true))
    }

    // MARK: The viewer

    /// Every photo and video of the conversation loaded here, oldest first.
    private func viewerItems() -> [MediaViewerItem] {
        // Only what is here: an item still on the server loads from its bubble (a tap) first.
        shownMessages().flatMap { message in
            message.media.filter { $0.state == .ready && $0.file != nil }.map { viewerItem($0, of: message) }
        }
    }

    private func viewerItem(_ media: ChatMedia, of message: ChatMessage) -> MediaViewerItem {
        MediaViewerItem(
            media: media, message: message.id, sender: message.isOwn ? MessagesWording.youName : message.sender.name, date: message.date,
            isHidden: message.isHidden || HiddenMessages.isHiddenByChat(message, hidesMedia: hidesMedia)
        )
    }

    private func openViewer(message: ChatMessage, index: Int) {
        let items = viewerItems()
        guard let start = items.firstIndex(where: { $0.message == message.id && $0.media.index == index }) else { return }
        present(items, at: start)
    }

    private func present(_ items: [MediaViewerItem], at start: Int) {
        openWhenHere = nil
        // The viewer closes when any message it can page to covers.
        openedHidden.formUnion(items.map(\.message))
        let viewer = MediaViewerController(items: items, index: start, source: self, pictures: mediaPictures)
        openViewer(viewer, from: viewerTile(for: items[start]))
    }

    /// Where the history stood as the viewer was taken away: for one layout UIKit's keyboard guide
    /// then says the old keyboard is up, and the history went after it and never came back.
    private var viewerLeavesAt: CGFloat?

    /// The keyboard goes with the opening and takes the history or the tray down with it: the
    /// picture leaves from where it was tapped. Once the picture is back in its place, the keyboard
    /// is too, with the cursor where it was.
    private func openViewer(_ viewer: MediaViewerController, from tile: ChatMediaTile?, closed: (() -> Void)? = nil) {
        viewer.origin = tile.map { $0.convert($0.bounds, to: nil) }
        let field = composer.textView
        let wasTyping = field.isFirstResponder, cursor = field.selectedRange, text = field.text
        viewer.onLeaving = { [weak self, weak viewer] in
            guard let self, let viewer, self.presentedViewController === viewer else { return }
            self.viewerLeavesAt = self.collectionView.contentOffset.y
        }
        viewer.onClosed = { [weak self] in
            guard let self else { return }
            self.viewerLeavesAt = nil
            if wasTyping, self.isShowing, field.isEditable, field.becomeFirstResponder(), field.text == text { field.selectedRange = cursor }
            closed?()
        }
        view.endEditing(true)
        viewer.keyboardGoes = wasTyping
        present(viewer, animated: wasTyping)
    }

    /// The photos and videos in the composer's tray, in its order, at the tapped one: the viewer a
    /// sent one opens in, from its tile and back into it (owner, 2026-12-23). Nothing is copied:
    /// it shows the picked files, which stay until they are sent or taken out.
    private func openPicked(_ id: UUID) {
        let drafts = composer.attachments.filter { $0.kind != .file && !$0.isReading }
        guard presentedViewController == nil, let start = drafts.firstIndex(where: { $0.id == id }), let tile = composer.trayTile(of: id) else { return }
        // A Send that waits for another item is over: nothing goes while someone looks at it.
        composer.endWaitingSend()
        openWhenHere = nil
        let items = drafts.map { draft in
            MediaViewerItem(
                media: ChatMedia(
                    id: "picked/\(draft.id.uuidString)", index: 0, kind: draft.kind == .video ? .video : .photo, aspect: draft.aspect ?? 1,
                    thumb: draft.thumb, file: draft.file, durationSeconds: draft.durationSeconds
                ),
                message: draft.id, sender: "", date: Date(),
                // Never in picture in picture: it would outlast the tray, whose file goes at Send.
                isHidden: true, isPicked: true
            )
        }
        let viewer = MediaViewerController(items: items, index: start, source: self, pictures: mediaPictures)
        openViewer(viewer, from: tile) { [weak self, weak viewer] in
            UIAccessibility.post(notification: .layoutChanged, argument: self?.composer.trayTile(of: viewer?.currentMessage ?? id))
        }
    }

    /// A picked photo or video is open over the chat.
    var viewsPicked: Bool { (presentedViewController as? MediaViewerController)?.showsPicked == true }

    // MARK: Double tap: the quick reactions

    @objc private func doubleTapped(_ tap: UITapGestureRecognizer) {
        let point = tap.location(in: collectionView)
        guard let indexPath = collectionView.indexPathForItem(at: point),
              let cell = collectionView.cellForItem(at: indexPath) as? ChatMessageCell, let message = cell.message,
              message.kind == .message, message.delivery != .failed, team == nil, let focus = cell.focusView else { return }
        Signposts.signposter.emitEvent(Signposts.messagesTapback)
        showTapback(for: message, over: focus)
    }

    private func showTapback(for message: ChatMessage, over focus: UIView, picking: Bool = false) {
        tapback?.dismiss(animated: false)
        // A running countdown of someone else's: the double tap offers the answers instead of the
        // reactions, so a stray emoji never wipes one (chat-timer-plan §4.1).
        // The menu's emoji button asked for any emoji: the keyboard, not the answers.
        if !picking, let c = message.countdown, !c.isMine, c.isRunning(at: Date()) {
            let answers = CountdownAnswer.allCases
            let picker = ChatTapbackView(emojis: answers.map(\.emoji), selected: c.myAnswer?.emoji)
            picker.onPick = { [weak self] emoji in
                guard let self, let answer = answers.first(where: { $0.emoji == emoji }) else { return }
                self.answerCountdown(c.myAnswer == answer ? nil : answer, on: message)
            }
            picker.onDismiss = { [weak self] in self?.tapback = nil }
            tapback = picker
            picker.show(over: focus, in: view, own: message.isOwn)
            return
        }
        let mine = message.reactions.first { $0.isMine }?.emoji
        let picker = ChatTapbackView(emojis: ReactionUses.row(model.quickReactions.row, showing: mine), selected: mine, anyEmoji: true)
        // From the keyboard the emoji already on the message stays (`ChatTapbackView` leaves it):
        // only the row's own button takes a reaction back.
        picker.onPick = { [weak self] emoji in self?.react(emoji, to: message) }
        picker.onDismiss = { [weak self] in self?.tapback = nil }
        let id = message.id
        picker.onKeyboard = { [weak self, weak picker] top in
            // After the history's own move for the keyboard (a turn later), before the card follows.
            DispatchQueue.main.async { self?.keepAboveKeyboard(id, keyboardTop: top, room: (picker?.card.bounds.height ?? 0) + 2 * Spacing.s) }
        }
        tapback = picker
        picker.show(over: focus, in: view, own: message.isOwn)
        if picking { picker.pickAny() }
    }

    /// The emoji keyboard came for a message's reaction: the message stays in view between the
    /// composer and the top, with `room` above it for the quick reactions' card. The history
    /// moves only as far as it must.
    private func keepAboveKeyboard(_ id: UUID, keyboardTop: CGFloat, room: CGFloat) {
        guard let index = indexByMessage[id],
              let attributes = collectionView.layoutAttributesForItem(at: IndexPath(item: index, section: 0)) else { return }
        collectionView.layoutIfNeeded()
        let frame = collectionView.convert(attributes.frame, to: view)
        let composerTop = composer.convert(composer.bounds, to: view).minY
        let bottom = min(keyboardTop, composerTop) - Spacing.s
        let top = view.safeAreaLayoutGuide.layoutFrame.minY + room
        var delta: CGFloat = 0
        if frame.minY < top { delta = frame.minY - top } else if frame.maxY > bottom { delta = min(frame.maxY - bottom, frame.minY - top) }
        guard abs(delta) > 0.5 else { return }
        let inset = collectionView.adjustedContentInset
        let maxY = max(-inset.top, collectionView.contentSize.height + inset.bottom - collectionView.bounds.height)
        var offset = collectionView.contentOffset
        offset.y = min(max(-inset.top, offset.y + delta), maxY)
        // A layer animation, so the card that follows a turn later reads where the message lands.
        if Motion.prefersCrossfade {
            collectionView.setContentOffset(offset, animated: false)
        } else {
            UIView.animate(springDuration: Motion.popoverOpen.duration, bounce: 0) { self.collectionView.setContentOffset(offset, animated: false) }
        }
    }

    /// The menu's emoji button: once the message has landed, the quick reactions' card stands
    /// over it with the emoji keyboard up (any-emoji-reactions). The composer's keyboard does not
    /// come back meanwhile: the keyboard is the picker's.
    private func pickAnyEmoji(for message: ChatMessage) {
        let id = message.id
        let open = { [weak self] in
            guard let self, let index = self.indexByMessage[id],
                  let cell = self.collectionView.cellForItem(at: IndexPath(item: index, section: 0)) as? ChatMessageCell,
                  let shown = cell.message, let focus = cell.focusView else { return }
            self.showTapback(for: shown, over: focus, picking: true)
        }
        // VoiceOver's action: no menu is closing, the card opens now.
        guard menuPhase != .none else { return open() }
        menuLeftConversation = true
        // A turn after the landing: the menu's window gives the focus back first.
        afterMenuLanded = { DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { open() } }
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === doubleTap {
            // Only on a message's text: a photo, a card or a link takes its tap at once.
            let point = doubleTap.location(in: collectionView)
            guard let indexPath = collectionView.indexPathForItem(at: point),
                  let cell = collectionView.cellForItem(at: indexPath) as? ChatMessageCell, cell.message?.kind == .message
            else { return false }
            if case .bubble = cell.part(at: collectionView.convert(point, to: cell)) { return true }
            return false
        }
        guard gestureRecognizer === pan else { return true }
        // Decided by where the finger came down (`panStart`), not where it is now: the pan begins
        // some way into the move. Toward the trailing edge it is a reply only on a message (or
        // through a pile of photos); off one it never begins and the navigation's full-width
        // swipe, which never waited for it there, goes back (iMessage's rule).
        let rtl = view.effectiveUserInterfaceLayoutDirection == .rightToLeft
        let velocity = pan.velocity(in: collectionView)
        panKind = ChatSwipeStart.decide(towardTrailing: velocity.x * (rtl ? -1 : 1), vertical: velocity.y, at: panStart)
        return panKind != nil
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        false
    }

    /// What lay under the pan's finger as it came down (`gestureRecognizerShouldBegin` and
    /// `panned` read it): the pan's own translation can still be zero when it asks.
    private var panStart = ChatSwipeStart.Touch(onMessage: false, onPile: false, at: nil)
    /// What the pan was let begin as (`gestureRecognizerShouldBegin`).
    private var panKind: ChatSwipeStart?
    /// The message under the pan's finger as it came down (`panStart.at` is only its row then).
    private var panStartMessage: UUID?

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        // A card's own control (Open, Send to Abe, Continue) takes its tap.
        if touch.view is UIControl, gestureRecognizer !== pan { return false }
        if gestureRecognizer === pan {
            panStart = swipeTouch(at: touch.location(in: collectionView))
            // The message itself, as the finger came down: the pan begins some way into the move.
            panStartMessage = panStart.at.flatMap { (collectionView.cellForItem(at: $0) as? ChatMessageCell)?.message?.id }
        }
        return true
    }

    /// The message under `point` (in the collection view), if a reply swipe may start there: the
    /// message itself (`ChatMessageCell.isOnMessage`), a sent or received message, not a failed one.
    private func swipeTouch(at point: CGPoint) -> ChatSwipeStart.Touch {
        guard let indexPath = collectionView.indexPathForItem(at: point),
              let cell = collectionView.cellForItem(at: indexPath) as? ChatMessageCell, let message = cell.message
        else { return .init(onMessage: false, onPile: false, at: nil) }
        let inCell = collectionView.convert(point, to: cell)
        var onPile = false
        if message.media.count > 1, !expandedStacks.contains(message.id), case .media(.item) = cell.part(at: inCell) { onPile = true }
        let onMessage = team == nil && message.kind == .message && message.delivery != .failed && !message.isCovered && cell.isOnMessage(at: inCell)
        return .init(onMessage: onMessage, onPile: onPile, at: indexPath)
    }

    /// On a message (or a pile of photos) the swipe is the conversation's: the navigation's
    /// full-width swipe back never gets that touch. Anywhere else it does, and follows the finger
    /// from the first point, with no wait for the reply's own decision (`SwipeBack`).
    func keepsContentSwipe(for touch: UITouch) -> Bool {
        ChatSwipeStart.keepsFromBack(swipeTouch(at: touch.location(in: collectionView)))
    }

    /// The leading edge belongs to Back.
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRequireFailureOf other: UIGestureRecognizer) -> Bool {
        // The navigation's own edge pop by name too: its class is UIKit's to change.
        if gestureRecognizer === pan {
            return other is UIScreenEdgePanGestureRecognizer || other === navigationController?.interactivePopGestureRecognizer
        }
        // The single tap waits for the double tap only on a message's text (asked per touch).
        if other === doubleTap, gestureRecognizer is UITapGestureRecognizer {
            let point = gestureRecognizer.location(in: collectionView)
            guard let indexPath = collectionView.indexPathForItem(at: point),
                  let cell = collectionView.cellForItem(at: indexPath) as? ChatMessageCell else { return false }
            if case .bubble = cell.part(at: collectionView.convert(point, to: cell)) { return true }
        }
        return false
    }

    private var timesReveal: CGFloat = 0

    /// Where a reply swipe holds its row for a finger `pulled` points along, and how fast the row
    /// moves per point of finger there: past the arm point it follows at a fraction, having said
    /// what it will do.
    private static func replyPull(_ pulled: CGFloat) -> (offset: CGFloat, rate: CGFloat) {
        let arm = CGFloat(FixedChoices.messagesReplySwipeArm)
        return pulled <= arm ? (pulled, 1) : (arm + (pulled - arm) * 0.25, 0.25)
    }

    /// The same for the swipe that shows the times.
    private static func timesPull(_ pulled: CGFloat) -> (offset: CGFloat, rate: CGFloat) {
        let limit = CGFloat(FixedChoices.messagesTimestampReveal)
        return pulled <= limit ? (pulled, 1) : (limit + (pulled - limit) * 0.15, 0.15)
    }

    @objc private func panned(_ pan: UIPanGestureRecognizer) {
        let rtl = view.effectiveUserInterfaceLayoutDirection == .rightToLeft
        let travel = pan.translation(in: collectionView).x * (rtl ? -1 : 1)
        switch pan.state {
        case .began:
            // As `gestureRecognizerShouldBegin` decided, from where the finger came down.
            if !beginSwipe(panKind, on: panStartMessage) { pan.state = .cancelled }
        case .changed:
            switch swipe {
            case .reply(let id):
                guard let cell = swipeCell(id) else { return }
                let pulled = max(0, travel)
                replyLatch.update(pulled)?.play(in: view)
                cell.setSwipe(reply: Self.replyPull(pulled).offset, armed: replyLatch.isArmed, times: 0)
            case .times:
                timesReveal = Self.timesPull(max(0, -travel)).offset
                for case let cell as ChatMessageCell in collectionView.visibleCells {
                    cell.setSwipe(reply: 0, armed: false, times: timesReveal)
                }
            case .stack(let id):
                guard let cell = swipeCell(id) else { return }
                cell.mediaViewIfLoaded?.setStackDrag(pan.translation(in: collectionView).x)
            case nil:
                break
            }
        case .ended, .cancelled, .failed:
            if case .stack(let id) = swipe {
                swipe = nil
                guard let cell = swipeCell(id), let message = cell.message else { return }
                let dx = pan.translation(in: collectionView).x
                let vx = pan.velocity(in: collectionView).x
                let commits = pan.state == .ended
                    && (abs(dx) > CGFloat(FixedChoices.messagesStackSwipe) || abs(vx) > CGFloat(FixedChoices.messagesStackFlick))
                let direction = commits ? ((dx + vx * 0.05) >= 0 ? 1 : -1) : nil
                if commits {
                    Signposts.signposter.emitEvent(Signposts.messagesStack, "swipe")
                    Haptic.selection.play(in: view)
                }
                cell.mediaViewIfLoaded?.endStackDrag(commit: direction, velocity: pan.state == .ended ? vx : 0, pictures: mediaPictures) { [weak self] top in
                    self?.stackTops[message.id] = top
                    cell.accessibilityLabel = nil
                }
                return
            }
            let isTimes = if case .times = swipe { true } else { false }
            let pull = isTimes ? Self.timesPull(max(0, -travel)) : Self.replyPull(max(0, travel))
            let speed = pan.velocity(in: collectionView).x * (rtl ? -1 : 1) * (isTimes ? 1 : -1)
            let pace = pan.state == .ended
                ? Motion.releaseVelocity(speed: speed * pull.rate, distance: pull.offset, spring: Motion.zoomReturnSpring) : 0
            let replyTo = endSwipe(committed: pan.state == .ended && replyLatch.isArmed)
            // The finger let go: a swipe that did not commit springs back with its slight give.
            Motion.animate(Motion.even(Motion.zoomReturnSpring, velocity: pace), crossfading: collectionView, changes: {
                for case let cell as ChatMessageCell in self.collectionView.visibleCells {
                    cell.setSwipe(reply: 0, armed: false, times: 0)
                }
            })
            if let replyTo { startReply(to: replyTo, by: "swipe") }
        default:
            break
        }
    }

    /// Starts the swipe the pan was let begin as, on the message under the finger as it came
    /// down. False when it cannot begin (a reply or a pile with no message there).
    @discardableResult
    func beginSwipe(_ kind: ChatSwipeStart?, on message: UUID?) -> Bool {
        switch (kind, message) {
        case (.stack, let id?):
            // On a pile of photos: through the pile, either way (Messages' stack).
            swipe = .stack(id)
        case (.reply, let id?):
            swipe = .reply(id)
            replyLatch.reset()
            Haptic.threshold.prepare(in: view)
        case (.times, _):
            swipe = .times
            Signposts.signposter.emitEvent(Signposts.messagesTimestamps)
        default:
            return false
        }
        return true
    }

    /// Ends a swipe that is not a pile's: the message a reply swipe that `committed` quotes, if it
    /// is still on screen. Found by its id, so rows that moved under the swipe never change it.
    func endSwipe(committed: Bool) -> ChatMessage? {
        let ended = swipe
        swipe = nil
        timesReveal = 0
        guard case .reply(let id) = ended, committed, let message = swipeCell(id)?.message, message.id == id else { return nil }
        return message
    }

    /// The row of the swiped message, if it is still in the window and on screen.
    private func swipeCell(_ id: UUID) -> ChatMessageCell? {
        guard let index = indexByMessage[id], rows.indices.contains(index) else { return nil }
        return collectionView.cellForItem(at: IndexPath(item: index, section: 0)) as? ChatMessageCell
    }

    // MARK: The post zoom (the shell's `CardZoomSource` reads these)

    fileprivate func indexByMessageForViewer(_ id: UUID) -> Int? { indexByMessage[id] }

    func message(_ id: UUID) -> ChatMessage? {
        indexByMessage[id].flatMap { index in
            if case .bubble(_, let bubble) = rows[index].row { bubble.message } else { nil }
        } ?? shownMessages().first { $0.id == id }
    }

    private func cardView(for id: UUID) -> MessageCardView? {
        guard let index = indexByMessage[id],
              let cell = collectionView.cellForItem(at: IndexPath(item: index, section: 0)) as? ChatMessageCell,
              cell.message?.card != nil else { return nil }
        return cell.cardView
    }

    /// Gets the card on screen before the zoom measures it: where the user left it when most of
    /// it still shows, else scrolled to it.
    func revealPost(_ id: UUID) {
        loadViewIfNeeded()
        view.layoutIfNeeded()
        guard let index = indexByMessage[id], let frame = layout.frame(at: index) else { return }
        let visible = collectionView.bounds
        let shown = visible.intersection(frame)
        if shown.isNull || shown.height < frame.height / 2 {
            // The card's zoom needs it on screen now, whatever holds the history.
            dropHold()
            pauseGlide()
            glide = nil
            let target = frame.midY - visible.height / 2
            collectionView.contentOffset.y = min(max(0, target), max(0, layout.contentHeight - visible.height))
            collectionView.layoutIfNeeded()
            place = isNearEnd ? .newest(shown: nil) : .reading
            updateJump()
        }
    }

    /// The card's picture (the whole card when it has none) in `target`, only when on screen.
    func postFrame(for id: UUID, in target: UIView) -> CGRect? {
        guard let card = cardView(for: id) else { return nil }
        let picture: UIView = card.showsPicture ? card.pictureView : card
        let frame = picture.convert(picture.bounds, to: target)
        let visible = collectionView.convert(collectionView.bounds, to: target)
        return frame.intersects(visible) ? frame : nil
    }

    func setPostPictureHidden(_ id: UUID?) {
        let previous = hiddenPicture
        hiddenPicture = id
        for changed in [previous, id].compactMap({ $0 }) {
            cardView(for: changed)?.pictureView.alpha = changed == id ? 0 : 1
        }
    }

    func postPicture(for id: UUID) -> UIImage? { pictures.cached(id) }

    /// A memory warning: only the cards on screen keep their pictures.
    @objc private func dropCardPictures() {
        pictures.empty(keeping: collectionView.visibleCells.compactMap { ($0 as? ChatMessageCell)?.message?.id })
    }

    func setScrollLocked(_ locked: Bool) {
        collectionView.isScrollEnabled = !locked
        // A card zoom's end shows everything it faded, Jump to Latest too (`postTransitionContent`):
        // the button goes back to what the scroll position says.
        if !locked {
            let shows = jumpShows
            jumpButton.isUserInteractionEnabled = shows
            jumpButton.alpha = shows ? 1 : 0
        }
    }

    /// What zooms with the card (the history) and what fades (the header, the composer).
    var postTransitionContent: [UIView] { [collectionView, header, composer, jumpButton] }
    var postCardWidth: CGFloat { ChatMeasurer.cardWidth(in: columnWidth) }

    /// The row count on screen, for tests.
    var rowCount: Int { rows.count }
    /// Messages that arrived below the view (Jump to Latest's count), for tests.
    var newBelowCount: Int { newBelow }
}

#if DEBUG
extension ConversationViewController {
    /// `-PlainMediaWalk`: Debug builds only. The media motions run by themselves on a schedule
    /// (XCUITest can't sample frames mid-animation), with the window's animations at
    /// `-PlainAnimationSpeed` of their speed, for the frame strips of `MessagesMediaCaptureTests`:
    /// at 2 s a stack opens as a grid, at 8 s the first single photo zooms into the viewer, at
    /// 14 s the viewer pages to the next item, at 20 s a finger's swipe down is played and the
    /// viewer closes back into the bubble, at 28 s the grid closes into its stack.
    private static let walkAsked = ProcessInfo.processInfo.arguments.contains("-PlainMediaWalk")
    private static let walkSpeed: Float? = {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: "-PlainAnimationSpeed"), index + 1 < arguments.count else { return nil }
        return Float(arguments[index + 1])
    }()
    private static var walked = false
    /// `-PlainMediaWalkLead <s>`: the walk starts this long after the conversation shows, for a
    /// runner slow to its first query (a folded Duo under Device Hub missed the whole walk).
    private static let walkLead: Double = {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: "-PlainMediaWalkLead"), index + 1 < arguments.count else { return 0 }
        return max(0, Double(arguments[index + 1]) ?? 0)
    }()

    /// `-PlainMediaTray`: Debug builds only. Two photos, a video and a file wait in the composer's
    /// tray (the system pickers run out of process, where a capture can't pick for the user).
    private static let trayAsked = ProcessInfo.processInfo.arguments.contains("-PlainMediaTray")
    private static var trayFilled = false

    fileprivate func fillTrayIfAsked() {
        guard Self.trayAsked, !Self.trayFilled else { return }
        Self.trayFilled = true
        Task { [weak self] in
            let drafts = await Task.detached { () -> [ChatAttachmentDraft] in
                var out: [ChatAttachmentDraft] = []
                for (seed, aspect) in [(1, 1.5), (3, 0.75)] {
                    if let url = FixtureMedia.photo(seed: seed, aspect: aspect, name: "tray-\(seed)"),
                       let kept = ChatAttachmentPicking.keep(url), let draft = ChatAttachmentPicking.photoDraft(kept) { out.append(draft) }
                }
                if let video = await FixtureMedia.video(), let kept = ChatAttachmentPicking.keep(video),
                   let draft = await ChatAttachmentPicking.videoDraft(kept) { out.append(draft) }
                if let doc = FixtureMedia.document(named: "Packing list.pdf"), let kept = ChatAttachmentPicking.keep(doc) {
                    out.append(ChatAttachmentPicking.fileDraft(kept))
                }
                return out
            }.value
            self?.composer.addAttachments(drafts)
        }
    }

    fileprivate func startMediaWalkIfAsked() {
        fillTrayIfAsked()
        guard Self.walkAsked, !Self.walked else { return }
        Self.walked = true
        // When the walk began, on the wall clock the test runner shares: its strips line up.
        let lead = Self.walkLead
        view.accessibilityValue = String(Date().timeIntervalSince1970 + lead)
        func at(_ seconds: Double, _ step: @escaping () -> Void) {
            DispatchQueue.main.asyncAfter(deadline: .now() + lead + seconds, execute: step)
        }
        let messages = { [weak self] in self.map { $0.shownMessages() } ?? [] }
        // Slowed only from the walk's start: before it, the runner's queries wait for the app's
        // animations to finish, which at a tenth of their speed takes minutes.
        at(0) { [weak self] in
            if let speed = Self.walkSpeed, speed > 0 { self?.view.window?.layer.speed = speed }
        }
        at(2) { [weak self] in
            guard let self, let stack = messages().first(where: { $0.media.count > 1 }) else { return }
            self.scroll(to: stack.id, flash: false)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                self.expandedStacks.insert(stack.id)
                self.animateNextLayout = true
                self.measure(self.shownMessages(), width: self.columnWidth)
            }
        }
        at(8) { [weak self] in
            guard let self, let single = messages().first(where: { $0.media.count == 1 && $0.media[0].kind == .photo && $0.media[0].state == .ready }) else { return }
            self.scroll(to: single.id, flash: false)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { self.openViewer(message: single, index: 0) }
        }
        at(14) { [weak self] in (self?.presentedViewController as? MediaViewerController)?.walkPage() }
        at(20) { [weak self] in (self?.presentedViewController as? MediaViewerController)?.walkSwipeDown() }
        at(28) { [weak self] in
            guard let self, let stack = messages().first(where: { $0.media.count > 1 }) else { return }
            self.expandedStacks.remove(stack.id)
            self.animateNextLayout = true
            self.measure(self.shownMessages(), width: self.columnWidth)
        }
    }
}

extension MediaViewerController {
    /// The carousel's next item, as a flick would bring it.
    func walkPage() {
        let next = min(index + 1, collectionViewItemCount - 1)
        pagesView.scrollToItem(at: IndexPath(item: next, section: 0), at: .centeredHorizontally, animated: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let self else { return }
            self.scrollViewDidEndDecelerating(self.pagesView)
        }
    }

    /// A finger pulling the picture down for 1.5 s, then letting go past the line.
    func walkSwipeDown() {
        guard let page = pagesView.cellForItem(at: IndexPath(item: index, section: 0)) as? MediaViewerPage else { return }
        let steps = 30
        for step in 1...steps {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5 * Double(step) / Double(steps)) { [weak self] in
                guard let self else { return }
                let y = CGFloat(step) / CGFloat(steps) * self.view.bounds.height * 0.32
                let progress = y / self.view.bounds.height
                let scale = max(CGFloat(FixedChoices.messagesViewerMinScale), 1 - progress * 0.6)
                page.content.transform = CGAffineTransform(translationX: y * 0.12, y: y).scaledBy(x: scale, y: scale)
                self.walkBackdrop(alpha: max(0, 1 - progress * 2.2))
                if step == steps { self.close(velocity: 600) }
            }
        }
    }
}
#endif

extension ConversationViewController: MediaViewerSource, QLPreviewControllerDataSource {
    func viewerTile(for item: MediaViewerItem) -> ChatMediaTile? {
        if item.isPicked { return composer.trayTile(of: item.message) }
        guard let index = indexByMessageForViewer(item.message),
              let cell = collectionView.cellForItem(at: IndexPath(item: index, section: 0)) as? ChatMessageCell,
              let tile = cell.mediaViewIfLoaded?.view(forItem: item.media.index) as? ChatMediaTile, tile.window != nil
        else { return nil }
        // Only one on screen: a tile under the composer or the header is no place to land.
        let frame = tile.convert(tile.bounds, to: collectionView)
        return collectionView.bounds.intersects(frame) ? tile : nil
    }

    func viewerHide(_ item: MediaViewerItem?) {
        composer.hideInTray(item?.isPicked == true ? item?.message : nil)
        for case let cell as ChatMessageCell in collectionView.visibleCells {
            cell.mediaViewIfLoaded?.setItemHidden(item != nil && cell.message?.id == item?.message ? item?.media.index : nil)
        }
    }

    func viewerFile(for item: MediaViewerItem) -> URL? {
        if item.isPicked { return composer.attachments.first { $0.id == item.message }?.file }
        guard let message = chatMessages().last(where: { $0.id == item.message }) else { return nil }
        return message.file?.file ?? message.media.first { $0.id == item.media.id }?.file
    }

    func viewerSetChrome(visible: Bool) {
        let alpha: CGFloat = visible ? 1 : 0
        // The picture lands in the tray: the composer is there whole before it does.
        if visible, viewsPicked { composer.alpha = 1 }
        UIView.animate(visible ? Motion.galleryChromeArrive : Motion.galleryChromeLeave, changes: {
            for view in [self.header, self.composer] { view.alpha = alpha }
            if !visible { self.jumpButton.alpha = 0 }
        }, completion: Motion.ensured(Motion.galleryChromeArriveSpring, delay: Motion.galleryChromeArriveDelay) {
            if visible { self.updateJump() }
        })
    }

    func numberOfPreviewItems(in controller: QLPreviewController) -> Int { quickLookFile == nil ? 0 : 1 }

    func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> any QLPreviewItem {
        (quickLookFile ?? URL(fileURLWithPath: "/")) as NSURL
    }
}

extension ConversationViewController: UIEditMenuInteractionDelegate {
    /// The failed message's two actions, and nothing of the system's (there is no selection).
    func editMenuInteraction(
        _ interaction: UIEditMenuInteraction, menuFor configuration: UIEditMenuConfiguration, suggestedActions: [UIMenuElement]
    ) -> UIMenu? {
        guard let id = configuration.identifier as? UUID ?? (configuration.identifier as? NSUUID).map({ $0 as UUID }),
              let message = shownMessages().first(where: { $0.id == id }), message.delivery == .failed
        else { return nil }
        let children = ChatTimeline.failedActions(takesRetries: takesRetries).map { action -> UIMenuElement in
            switch action {
            case .retry:
                let retry = UIAction(title: retryTitle(for: message), image: UIImage(glyph: .retry)) { [weak self] _ in self?.retry(message) }
                retry.accessibilityIdentifier = "chat.failed.retry"
                return retry
            case .delete:
                let delete = UIAction(title: MessagesWording.delete, image: UIImage(glyph: .delete), attributes: .destructive) { [weak self] _ in
                    guard let self else { return }
                    Signposts.signposter.emitEvent(Signposts.messagesDiscard)
                    self.model.discard(message.id, in: self.conversationID)
                }
                delete.accessibilityIdentifier = "chat.failed.delete"
                return delete
            }
        }
        return UIMenu(children: children)
    }

    /// The menu points at the message itself (its bubble, card or photos), not at the finger.
    func editMenuInteraction(_ interaction: UIEditMenuInteraction, targetRectFor configuration: UIEditMenuConfiguration) -> CGRect {
        guard let id = configuration.identifier as? UUID ?? (configuration.identifier as? NSUUID).map({ $0 as UUID }),
              let index = indexByMessage[id],
              let cell = collectionView.cellForItem(at: IndexPath(item: index, section: 0)) as? ChatMessageCell, let focus = cell.focusFrame
        else { return CGRect(origin: configuration.sourcePoint, size: .zero) }
        return cell.convert(focus, to: collectionView)
    }
}

/// The conversation's title: the avatar, the name, and for a group how many are in it. A button:
/// it opens the info sheet.
final class ConversationTitleButton: UIControl {
    private let avatar = ChatAvatarView()
    private let name = UILabel()
    private let detail = UILabel()
    private let mutedGlyph = UIImageView(image: UIImage(systemName: "bell.slash.fill"))

    override init(frame: CGRect) {
        super.init(frame: frame)
        // The header's title type (`MessagesDesign.titleFont`), as the list's "Messages" and the
        // Info sheet's name: the person is the screen's title.
        name.font = MessagesDesign.titleFont()
        name.adjustsFontForContentSizeCategory = true
        name.maximumContentSizeCategory = .accessibilityMedium
        name.textColor = Palette.ink
        detail.font = .preferredFont(forTextStyle: .caption2)
        detail.adjustsFontForContentSizeCategory = true
        detail.maximumContentSizeCategory = .extraExtraLarge
        detail.textColor = Palette.inkSecondary
        mutedGlyph.tintColor = Palette.inkSecondary
        mutedGlyph.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .caption2)
        mutedGlyph.setContentHuggingPriority(.required, for: .horizontal)
        // The bell keeps its size: the name gives way before it (Codex code round 1).
        mutedGlyph.setContentCompressionResistancePriority(.required, for: .horizontal)
        // In a narrow header the header's centring gives way first (`ChatHeaderView.centring`),
        // then the line under the name, and the name last: it is cut at its end only when no
        // width can hold it (VoiceOver reads it whole from the label below).
        name.lineBreakMode = .byTruncatingTail
        name.setContentCompressionResistancePriority(.defaultHigh + 2, for: .horizontal)
        detail.lineBreakMode = .byTruncatingTail
        detail.setContentCompressionResistancePriority(.defaultHigh + 1, for: .horizontal)
        // Never wider than its words to get closer to the centre: the muted glyph stays by the name.
        name.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        detail.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        let nameRow = UIStackView(arrangedSubviews: [name, mutedGlyph])
        nameRow.spacing = Spacing.xs
        nameRow.alignment = .center
        let text = UIStackView(arrangedSubviews: [nameRow, detail])
        text.axis = .vertical
        text.alignment = .leading
        let row = UIStackView(arrangedSubviews: [avatar, text])
        row.spacing = Spacing.s
        row.alignment = .center
        row.isUserInteractionEnabled = false
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            avatar.widthAnchor.constraint(equalToConstant: 32),
            avatar.heightAnchor.constraint(equalToConstant: 32),
            row.topAnchor.constraint(greaterThanOrEqualTo: topAnchor),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
            row.leadingAnchor.constraint(equalTo: leadingAnchor),
            row.trailingAnchor.constraint(equalTo: trailingAnchor),
            heightAnchor.constraint(greaterThanOrEqualToConstant: Metrics.tapTarget),
        ])
        isAccessibilityElement = true
        accessibilityTraits = [.button, .header]
        accessibilityIdentifier = "chat.title"
        Pointer.highlight(self, .rounded(Radius.large))
    }

    /// The name and the line under it, for tests that check what a narrow header cuts.
    var labelsForTest: (name: UILabel, detail: UILabel) { (name, detail) }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// - Parameter animated: the line under the name arrives or leaves in place (`Motion.content`;
    ///   Reduce Motion: a crossfade), as when the other person accepts while the user looks.
    /// - Parameter helpLine: Plain Team's "Automatic answers" (design §2.1), always under its name.
    func show(_ summary: ChatSummary, animated: Bool = false, helpLine: String? = nil) {
        avatar.show(summary)
        name.text = summary.title
        // A DM the other person has not accepted says so here, once: no banner, nothing to do.
        let line = helpLine ?? (summary.isGroup ? MessagesWording.memberCount(summary.memberCount) : summary.isWaitingForAccept ? MessagesWording.hasNotAccepted : nil)
        if animated, (line == nil) != detail.isHidden, window != nil {
            if line != nil { detail.text = line }
            // cosmetic completion: clears the words of a line already hidden; nothing shows or reads them.
            Motion.animate(Motion.content, crossfading: self) {
                self.detail.isHidden = line == nil
                self.detail.alpha = line == nil ? 0 : 1
                self.layoutIfNeeded()
            } completion: {
                // A newer state may have come meanwhile: only a line still gone loses its words.
                if self.detail.isHidden { self.detail.text = nil }
            }
        } else {
            detail.text = line
            detail.isHidden = line == nil
            detail.alpha = line == nil ? 0 : 1
        }
        mutedGlyph.isHidden = !summary.isMuted()
        accessibilityLabel = [summary.title, line, summary.isMuted() ? MessagesWording.muted : nil].compactMap { $0 }.joined(separator: ", ")
    }

    override var isHighlighted: Bool {
        didSet { alpha = isHighlighted ? 0.5 : 1 }
    }
}

/// Jump to the latest message: a glass circle over the history's corner, with the count of what
/// arrived below while reading further up.
final class JumpToLatestButton: UIControl {
    private let glass = Glass.makeView(shape: .capsule, interactive: true, tint: Palette.glassTintOnPaper)
    private let glyph = UIImageView(image: UIImage(systemName: "chevron.down"))
    private let count = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        glass.isUserInteractionEnabled = false
        glyph.tintColor = Palette.ink
        glyph.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold)
        glyph.contentMode = .center
        count.font = .monospacedDigitSystemFont(ofSize: 13, weight: .semibold)
        count.textColor = Palette.accentTextOnGlass
        count.isHidden = true
        let row = UIStackView(arrangedSubviews: [count, glyph])
        row.spacing = Spacing.xs
        row.alignment = .center
        row.isUserInteractionEnabled = false
        for view in [glass, row] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            glass.topAnchor.constraint(equalTo: topAnchor),
            glass.bottomAnchor.constraint(equalTo: bottomAnchor),
            glass.leadingAnchor.constraint(equalTo: leadingAnchor),
            glass.trailingAnchor.constraint(equalTo: trailingAnchor),
            heightAnchor.constraint(equalToConstant: Metrics.tapTarget),
            widthAnchor.constraint(greaterThanOrEqualToConstant: Metrics.tapTarget),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
        ])
        isAccessibilityElement = true
        accessibilityTraits = .button
        accessibilityLabel = MessagesWording.jumpToLatest
        accessibilityIdentifier = "chat.jump"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func setCount(_ value: Int) {
        let text = value > 0 ? "\(value)" : nil
        guard count.text != text else { return }
        count.text = text
        count.isHidden = text == nil
        accessibilityValue = value > 0 ? MessagesWording.newBelow(value) : nil
    }
}

/// A conversation's root view: VoiceOver reads its subviews in their order, except that the header
/// comes first and the composer last, the way they are seen (the header is the last subview so it
/// draws and takes touches over the history). Whatever else is added later (the reactions picker)
/// is read in its place among the rest.
final class ConversationRootView: UIView {
    weak var readFirst: UIView?
    weak var readLast: UIView?
    /// It came into a window, or left one.
    var onWindow: (() -> Void)?

    override func didMoveToWindow() {
        super.didMoveToWindow()
        onWindow?()
    }

    override var accessibilityElements: [Any]? {
        get {
            // A modal card over the conversation (the reactions' card, the quick reactions) is all
            // VoiceOver reaches while it shows: the explicit order here would otherwise lead past it
            // to the header and the composer.
            if let modal = subviews.last(where: { $0.accessibilityViewIsModal && !$0.isHidden && $0.alpha > 0 }) { return [modal] }
            let rest = subviews.filter { $0 !== readFirst && $0 !== readLast }
            return [readFirst].compactMap { $0 } + rest + [readLast].compactMap { $0 }
        }
        set {}
    }

    /// UI tests see the order VoiceOver reads (XCUITest otherwise takes the subviews' order).
    override var automationElements: [Any]? {
        get { accessibilityElements }
        set {}
    }
}
#endif
