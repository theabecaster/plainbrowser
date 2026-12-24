import AVFoundation
import BrowserCore
import CoreGraphics
import Foundation
import ImageIO
import Messages
import MessagesCore
import Observation
import UniformTypeIdentifiers

/// Messages on made-up data, in memory: what the interface shows under `-PlainMessagesFixtures`
/// (captures, UI tests, the design's review) until the real service is joined through its
/// adapter. It behaves like the service where the interface can tell: sends show at once and
/// then deliver, a failed one stays failed until Retry, and cards show their text first and their picture after.
@Observable
public final class MessagesFixtureModel: MessagesUIModel {
    /// Which made-up world to show.
    nonisolated public enum Scenario: String, Sendable, CaseIterable {
        /// A handful of conversations in every state the list and a conversation can show.
        case standard
        /// Signed in, nobody yet.
        case empty
        /// The standard world, offline.
        case offline
        /// The standard world with the delivery states: a group the user was removed from, the
        /// server out of reach, and drafts at and past the text limit.
        case delivery
        /// The standard world with key changes: Leo's waits for Accept (his DM and Run club),
        /// Dad's was accepted earlier. Accept releases what Leo sent meanwhile.
        case keychange
        /// A new phone waiting for its account key (review N4): nothing on it yet.
        case setupWaiting = "setup-waiting"
        /// The key did not come: the standard world restored so far, with the line to the choices.
        case setupMissing = "setup-missing"
        /// The key did not come on a phone with nothing on it yet: the ask, with Start Fresh.
        case setupFresh = "setup-fresh"
        /// As `setupFresh`, with another device that can scan: Use Another Device, Start Fresh
        /// under it (key-recovery-design §2).
        case setupJoin = "setup-join"
        /// The standard world on a signed-in device while another shows a code: the Scan Code row.
        case joinRow = "join-row"
        /// The App Store screenshots' world (`scripts/store-shots.sh`): a few friends and a group,
        /// everything delivered, no link cards (they show other companies' names) and no error.
        case store
        /// The standard world and many more friends, each with a chat: Send in Plain's grid past a
        /// screenful, long names, and a second group.
        case crowd
        /// Photos, videos and files (media-ui lane): one of each state in Ivy's conversation, and
        /// a long run of photos for the scroll test.
        case media
        /// The standard world and a request Gabriela has not accepted: its one message (a link's
        /// card, with its picture) went, and a text and a photo wait for her accept. A message
        /// that is exactly "accept" makes her accept.
        case pending
        /// One conversation whose cards are built now, by the real card builder, from live public
        /// links of every platform (`previewLinks`): what a shared link looks like today
        /// (docs/research/post-previews.md). Needs the network; a link that gives nothing shows
        /// its fallback card. Ends with the line "Previews ready".
        case previews
        /// The standard world with people typing: Ana (pinned), Mia and two of Run club in the
        /// list. Opening Ana's or Run club's conversation plays the bubble through its states
        /// (`playTyping`), for the frame strips.
        case typing
        /// Hidden messages (hidden-media lane): the media world with Hide Media on in Ivy's
        /// conversation and two of its texts marked hidden; Sam's photos as they are.
        case hidden
        /// Who has read a group message (group-seen): the standard world with faces under Run
        /// club's messages, and Trail crew, seven of nine people at its last message ("+N").
        /// Opening Run club plays people reading on (`playSeen`), for the frame strips. Leo's
        /// key change waits, so nothing reaches him and he reads nothing.
        case seen
        /// Plain Team (docs/research/team-friend-design.md): the standard world with Plain Team's
        /// chat, its welcome from Abe and a help log with every answer state: a place card, the
        /// one-question form with two cards, a report card ready, a report sent, Abe's reply.
        case team
        /// Plain Team, its AI not answered yet on this account: the first question shows the AI card
        /// and waits on it; Allow answers from the "cloud" a moment later, Not Now automatically.
        /// `-PlainFixtureTeamAccountChoice yes|no` (Debug): another device of the account answered,
        /// so no card shows.
        case teamAI = "team-ai"
        /// Plain Team whose key is not the shipped one: its labels, no cards or places, nothing
        /// sent, and the chat ends with the changed-key notice.
        case teamUntrusted = "team-untrusted"
        /// Plain Team with cloud answers offered, its trust and offer not known when the chat opens
        /// (read 1.5 s later): a question asked at once waits for them, then the consent card.
        case teamUnknown = "team-unknown"
        /// Plain Team with cloud answers on, and no network: the phone answers at once.
        case teamOffline = "team-offline"
        /// Plain Team asking for the device details (docs/research/team-assistant-next.md §2):
        /// cloud answers already on, an earlier ask answered Not Now, and every question asked
        /// gets the device card; Share or Not Now gets the answer a moment later.
        case teamDevice = "team-device"
        /// Countdowns (chat-timer-plan §4.1): Game night (a group) with Ana's countdown running
        /// (the capsules), the user's own with answers (faces, a late one, a can't), one at "Now"
        /// and a settled one; Leo's DM with a countdown about to reach zero (the flip, for the
        /// frame strip). Times are the real clock's, since the bubbles count against it.
        case countdown
        /// Countdowns on every kind of message (fix-countdown-hold-lift): the countdown world,
        /// and in Game night, above its own, and in Leo's DM, before his: a long text, a photo
        /// with a caption and a link card, running and settled, a cancelled one, a replaced one
        /// and a hidden one. For holding each of them (`CountdownHoldTests`).
        case countdownKinds
        /// Who has read a countdown (fix-seen-face-twice): the countdown world with seen faces in
        /// Game night (everyone who answered the user's countdown read on to Ana's, whose
        /// capsules still show), and Games, a group of three: the user's own running countdown
        /// with Leo's In and a reaction, read by Leo and Sam. Opening Games plays Sam answering
        /// In a moment later (`playCountdownSeen`).
        case countdownSeen
        /// A message arriving (the list's order): the standard world; once a conversation has
        /// been opened and left, Noor's conversation, the list's last row, gets "Home safe" and
        /// moves to the top (`playArrival`), for the order's UI test and its frame strip. The test
        /// opens a chat after it has seen the order before, so no launch time can race it.
        case arrival
        /// Group mentions (group-mentions): the standard world with Run club muted and unread,
        /// Ivy mentioning the user (the list's `@`) and Sam mentioning Noor; a mention
        /// of Mira, who left, reads as plain words. Opening Run club plays a mention of the user
        /// arriving (`playMention`), for the frame strips.
        case mentions
        /// A chat's gallery (chat-gallery lane): the media world, and Trail Crew, a group of six
        /// whose gallery holds 3,000 items over 18 months (2,400 photos and videos, 400 links,
        /// 200 files), some pinned, some not here yet, for the gallery's captures and its scroll.
        case gallery
        /// A long group (chat-send-scroll lane): Trail crew, 3,000 messages of text short and long,
        /// photos, cards, quotes, reactions and mentions, read from a window of 60 that grows a page
        /// at a time near the top and slides as messages come in, as the service's store does
        /// (`MessagesThread`). For the conversation's scroll measures and the send's UI test.
        case scroll
        #if DEBUG
        /// The same long group, whose arrivals stop at the person's first send, so a send's
        /// placement is checked with nothing coming in after it (chat-send-scroll, Codex r4).
        case scrollQuietAfterSend
        #endif
        /// The same long group with all 3,000 messages read, as after reading to the top: every
        /// message that comes in slides the whole window. The scroll perf test's worst case.
        case scrollDeep
        /// Package tracking codes (tracking-codes lane): the standard world, and Leo's chat with a
        /// UPS code from Leo, the user's own message with three codes (two strips and "+1 more"),
        /// and a FedEx number that is only a number (no cue word: plain text).
        case packages
    }

    public private(set) var me: ChatPerson
    public internal(set) var conversations: [ChatSummary] = []
    public private(set) var friends: [ChatPerson] = []
    /// Someone asked who has not accepted yet: a group can still invite them.
    public private(set) var requested: [ChatPerson] = []
    public private(set) var requestCount = 0
    public private(set) var connection: ChatConnection = .online
    public private(set) var setup: ChatSetup?
    public private(set) var joinAvailable = false
    public private(set) var pendingJoinIsPad: Bool?
    public let capabilities: ChatCapabilities = .all
    public private(set) var failure: ChatFailure?

    var history: [UUID: [ChatMessage]] = [:]
    /// Conversations read through a window of their newest messages, as the service's store
    /// reads them (`MessagesThread`): how many it holds now.
    private var windows: [UUID: Int] = [:]
    /// Whether each conversation's visible history holds a hidden message or a hidden quote,
    /// worked out when its history or window changes (`holdsHidden(in:)`), matching
    /// `MessagesServiceModel.hiddenHint`.
    @ObservationIgnored private var hiddenHint: [UUID: Bool] = [:]
    /// The store's page (`MessagesThread.pageSize`).
    nonisolated static let windowPage = 60
    /// The galleries' pins (oldest first) and their reads (`MessagesFixtures+Gallery.swift`).
    var galleryPins: [UUID: [String]] = [:]
    var galleryRevisions: [UUID: Int] = [:]
    /// Bounded log of messages and gallery items removed per chat, keyed by a monotonic sequence
    /// number so open galleries learn what left in O(delta) (`MessagesFixtures+Gallery.swift`).
    @ObservationIgnored var galleryRemovals: [UUID: [(seq: Int, messages: [UUID], items: [String])]] = [:]
    @ObservationIgnored var galleryRemovalSeq: [UUID: Int] = [:]
    /// Pages and pins read, for a test: a covered gallery reads none.
    @ObservationIgnored public internal(set) var galleryReads = 0
    /// One-item reads (the gallery's gate), for tests.
    @ObservationIgnored public internal(set) var galleryItemReads = 0
    #if DEBUG
    /// Gallery item ids passed to `loadGalleryItem`, in order, for tests.
    @ObservationIgnored public internal(set) var galleryItemLoadsForTest: [String] = []
    /// Tests: while true, `setGalleryPinned` refuses/fails the pin write (leaves `galleryPins`
    /// unchanged) and publishes a revision change so open galleries re-read the model's state.
    @ObservationIgnored public var refusesGalleryPinWritesForTest = false
    /// Tests: while true, gallery re-reads (`galleryPage` and `galleryPinned`, without blocking
    /// single-item gate reads in `galleryItem`) wait before answering; false releases all waiters.
    @ObservationIgnored public var holdsGalleryRereadsForTest = false {
        didSet {
            guard !holdsGalleryRereadsForTest else { return }
            let waiting = heldGalleryRereadsForTest
            heldGalleryRereadsForTest = []
            for continuation in waiting { continuation.resume() }
        }
    }
    @ObservationIgnored var heldGalleryRereadsForTest: [CheckedContinuation<Void, Never>] = []
    /// Tests: while true, single-item gate reads (`galleryItem`) wait before answering; false
    /// (or `releaseHeldGalleryItemReadsForTest()`) releases all waiters.
    @ObservationIgnored public var holdsGalleryItemReadsForTest = false {
        didSet {
            guard !holdsGalleryItemReadsForTest else { return }
            resumeHeldGalleryItemReadsForTest()
        }
    }
    @ObservationIgnored var heldGalleryItemReadsForTest: [CheckedContinuation<Void, Never>] = []
    /// Tests: releases all single-item gate reads waiting on `holdsGalleryItemReadsForTest`.
    public func releaseHeldGalleryItemReadsForTest() {
        holdsGalleryItemReadsForTest = false
        resumeHeldGalleryItemReadsForTest()
    }
    private func resumeHeldGalleryItemReadsForTest() {
        let waiting = heldGalleryItemReadsForTest
        guard !waiting.isEmpty else { return }
        heldGalleryItemReadsForTest = []
        for continuation in waiting { continuation.resume() }
    }
    /// Tests: while true, `loadEarlier` waits before reading the page; false releases all waiters.
    @ObservationIgnored public var holdsEarlierReadsForTest = false {
        didSet {
            guard !holdsEarlierReadsForTest else { return }
            let waiting = heldEarlierReadsForTest
            heldEarlierReadsForTest = []
            for continuation in waiting { continuation.resume() }
        }
    }
    @ObservationIgnored var heldEarlierReadsForTest: [CheckedContinuation<Void, Never>] = []
    @ObservationIgnored var earlierReadHeldForTest: (() -> Void)?
    #endif
    /// Tests: told when a one-item read is held (`holdsGalleryReads`).
    @ObservationIgnored var itemReadHeld: (() -> Void)?
    /// Tests: while true, each gallery read waits before it answers (a read under way a test can
    /// see); false lets every waiting one go.
    @ObservationIgnored public var holdsGalleryReads = false {
        didSet {
            guard !holdsGalleryReads else { return }
            let waiting = heldGalleryReads
            heldGalleryReads = []
            for continuation in waiting { continuation.resume() }
        }
    }
    @ObservationIgnored var heldGalleryReads: [CheckedContinuation<Void, Never>] = []
    /// Trail Crew's items, which live in its gallery only.
    @ObservationIgnored var galleryOnly: [UUID: [ChatGalleryItem]] = [:]
    /// Each of Trail Crew's own items' place in `galleryOnly`, by id.
    @ObservationIgnored var galleryOnlyPlaces: [UUID: [String: Int]] = [:]
    /// Each history message's place, by id, per chat (`historyMessage`).
    @ObservationIgnored var historyPlaces: [UUID: (count: Int, places: [UUID: Int])] = [:]
    @ObservationIgnored var galleryPhotoFiles: [URL] = []
    @ObservationIgnored var galleryVideoFile: URL?
    @ObservationIgnored var galleryFilesTask: Task<Void, Never>?
    /// Plain Team's help chat in the team scenarios.
    @ObservationIgnored private var teamChat: TeamChat?
    @ObservationIgnored private var emptyTeamChat: (@MainActor () -> TeamChat)?
    /// Uploads and downloads in progress, by message.
    var transfers: [UUID: Double] = [:]
    var membership: [UUID: [ChatMember]] = [:]
    private var drafts: [UUID: String] = [:]
    private var draftMentionList: [UUID: [ChatComposerMention]] = [:]
    /// What a person sent while their key change waited, shown on Accept, by conversation.
    private var held: [UUID: [UUID: [ChatMessage]]] = [:]
    #if DEBUG
    @ObservationIgnored private let scenario: Scenario
    #endif
    /// Fixed "now": captures do not change from run to run. Sends use the real clock.
    @ObservationIgnored let now: Date
    /// How long a made-up send takes to leave and to arrive.
    @ObservationIgnored private let sendDelay: Duration
    /// Messages whose next send fails (the "Not sent" state is reachable by hand: any text that
    /// is exactly "fail").
    @ObservationIgnored private var picturesTask: Task<Void, Never>?
    /// Tests: once the made-up pictures and files are written and put on their items (Trail
    /// Crew's gallery-only pictures too).
    func picturesWritten() async {
        await picturesTask?.value
        await galleryFilesTask?.value
    }

    public init(_ scenario: Scenario = .standard, now: Date = MessagesFixtureModel.referenceNow, sendDelay: Duration = .milliseconds(600)) {
        #if DEBUG
        self.scenario = scenario
        #endif
        self.now = now
        self.sendDelay = sendDelay
        me = ChatPerson(id: Self.id(0), name: "Abe", handle: "abe")
        setup = scenario == .setupWaiting ? .waitingForKey
            : scenario == .setupMissing || scenario == .setupFresh || scenario == .setupJoin ? .keyMissing : nil
        joinAvailable = scenario == .setupJoin
        if scenario == .joinRow { pendingJoinIsPad = false }
        defer {
            pageHistories()
            #if DEBUG
            restoreKeptPinOrderForTest()
            #endif
        }
        guard scenario != .empty, scenario != .setupWaiting, scenario != .setupFresh, scenario != .setupJoin else { return }
        if scenario == .media || scenario == .hidden || scenario == .gallery {
            buildMedia()
            if scenario == .hidden { buildHidden() }
            if scenario == .gallery { buildGallery() }
            return
        }
        connection = scenario == .offline ? .offline : scenario == .delivery ? .unreachable : .online
        if scenario == .store {
            buildStore()
            return
        }
        if scenario == .previews {
            buildPreviews()
            return
        }
        #if DEBUG
        let isScroll = scenario == .scroll || scenario == .scrollQuietAfterSend || scenario == .scrollDeep
        #else
        let isScroll = scenario == .scroll || scenario == .scrollDeep
        #endif
        if isScroll {
            keepsWholeHistory = scenario == .scrollDeep
            buildScroll(deep: scenario == .scrollDeep)
            return
        }
        build()
        if scenario == .delivery { buildDelivery() }
        if scenario == .keychange { buildKeyChange() }
        if scenario == .crowd { buildCrowd() }
        if scenario == .pending { buildPending() }
        if scenario == .typing { buildTyping() }
        if scenario == .seen { buildSeen() }
        if [.team, .teamAI, .teamUntrusted, .teamDevice, .teamUnknown, .teamOffline].contains(scenario) { buildTeam(scenario) }
        if scenario == .countdown || scenario == .countdownKinds || scenario == .countdownSeen { buildCountdowns(kinds: scenario == .countdownKinds) }
        if scenario == .countdownSeen { buildCountdownSeen() }
        if scenario == .countdown || scenario == .countdownKinds || scenario == .countdownSeen { addAnswerChips() }
        if scenario == .arrival {
            // `-PlainMessagesArrivalAfter <seconds>`: on a timer from the start instead, for the
            // Reduce Motion frame strip (a tap there waits a minute for the app to idle).
            let arguments = ProcessInfo.processInfo.arguments
            if let index = arguments.firstIndex(of: "-PlainMessagesArrivalAfter"), index + 1 < arguments.count,
               let seconds = Double(arguments[index + 1]) {
                playArrival(after: seconds)
            } else {
                arrivalPlays = true
            }
        }
        if scenario == .mentions { buildMentions() }
        if scenario == .packages { buildPackages() }
        loadPictures()
    }

    // MARK: Arrival (the `arrival` scenario)

    @ObservationIgnored private var arrivalPlays = false
    @ObservationIgnored private var arrivalPlay: Task<Void, Never>?

    /// Noor's "Home safe", a minute after the made-up now, five seconds after the first
    /// conversation opened is left (the list is back and still by then, at a quarter speed too).
    private func playArrival(after seconds: Double = 5) {
        guard let noor = friends.first(where: { $0.handle == "noor" }) else { return }
        arrivalPlay = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard let self, !Task.isCancelled else { return }
            let message = ChatMessage(id: UUID(), sender: noor, isOwn: false, text: "Home safe", date: self.now.addingTimeInterval(60))
            self.appendMessage(message, to: Conversation.studio)
            self.update(Conversation.studio) { $0.unreadCount += 1 }
            self.refreshSummary(Conversation.studio)
        }
    }

    /// Friday 5 December 2026, 9:41 in the morning, local time.
    nonisolated public static var referenceNow: Date {
        var parts = DateComponents()
        (parts.year, parts.month, parts.day, parts.hour, parts.minute) = (2026, 12, 5, 9, 41)
        return Calendar.current.date(from: parts) ?? Date(timeIntervalSince1970: 1_796_463_660)
    }

    // MARK: Reads

    public func clearFailure() { failure = nil }

    /// Who reacted (the reactions' card): a fixture's reactions name no one, so the chat's other
    /// members stand in, in the members' order, as many as each count needs.
    public func reactors(of message: ChatMessage, in conversation: UUID) async -> [ChatReaction] {
        var others = (membership[conversation] ?? []).filter { !$0.isMe && !$0.isBlocked }.map(\.person)
        // A one-to-one chat keeps no members here: its other person is the one who wrote to the user.
        if others.isEmpty {
            others = Array(Set((history[conversation] ?? []).filter { !$0.isOwn }.map(\.sender))).sorted { $0.name < $1.name }
        }
        let current = history[conversation]?.first { $0.id == message.id } ?? message
        return current.reactions.filter { $0.count > 0 }.map { reaction in
            var reaction = reaction
            if reaction.people.isEmpty {
                reaction.people = Array(others.prefix(max(0, reaction.count - (reaction.isMine ? 1 : 0))))
            }
            return reaction
        }
    }

    /// Remove My Name on a mention card (comment mentions, design §1.4): it goes through while
    /// online, and the card's menu stops offering it; offline it fails.
    public func removeMyName(fromComment comment: UUID, as account: UUID) async -> Bool {
        guard connection == .online else { return false }
        for (conversation, messages) in history {
            for message in messages where message.commentMention?.comment == comment {
                change(message.id, in: conversation) { $0.commentMention?.nameRemoved = true }
            }
        }
        return true
    }
    public func setVisible(_ visible: Bool, conversation: UUID, screen: UUID) {
        if visible { markRead(conversation) }
        if visible, typingPlays, typingPlay[conversation] == nil { playTyping(in: conversation) }
        if visible, seenPlays, conversation == Conversation.runClub, seenPlay == nil { playSeen() }
        if visible, countdownSeenPlays, conversation == Conversation.games, countdownSeenPlay == nil { playCountdownSeen() }
        if visible, mentionPlays, conversation == Conversation.runClub, mentionPlay == nil { playMention() }
        if !visible, arrivalPlays, arrivalPlay == nil { playArrival() }
        if conversation == Conversation.longGroup, windows[conversation] != nil {
            #if DEBUG
            if visible, scrollPlay == nil, !scrollArrivalsStopped { playScrollArrivals() }
            #else
            if visible, scrollPlay == nil { playScrollArrivals() }
            #endif
            if !visible { scrollPlay?.cancel(); scrollPlay = nil }
        }
    }

    // MARK: Packages (the `packages` scenario)

    private func buildPackages() {
        guard let leo = friends.first(where: { $0.handle == "leo" }) else { return }
        let date = now.addingTimeInterval(-900)
        let messages = [
            ChatMessage(id: Self.id(9500), sender: leo, isOwn: false, text: "The speakers shipped! Tracking: 1Z999AA10123456784", date: date),
            ChatMessage(
                id: Self.id(9501), sender: me, isOwn: true, text: "Nice. Mine are coming too: RB123456785US, TBA123456789012 and PQ4F6P0703673180128001A",
                date: date.addingTimeInterval(60), delivery: .read
            ),
            ChatMessage(id: Self.id(9502), sender: leo, isOwn: false, text: "Call me on 986578788855 when they land", date: date.addingTimeInterval(120)),
            // Only a code (a line break after it, as pasted): the strip alone, no text bubble.
            ChatMessage(id: Self.id(9503), sender: leo, isOwn: false, text: "RR123456785GB\n", date: date.addingTimeInterval(180)),
        ]
        for message in messages { appendMessage(message, to: Conversation.leo) }
        refreshSummary(Conversation.leo)
    }

    // MARK: Mentions (the `mentions` scenario)

    @ObservationIgnored private var mentionPlays = false
    @ObservationIgnored private var mentionPlay: Task<Void, Never>?

    private func mention(_ person: ChatPerson, in text: String, isMe: Bool = false) -> ChatMention? {
        let range = (text as NSString).range(of: person.name)
        guard range.location != NSNotFound else { return nil }
        return ChatMention(person: person.id, handle: person.handle, range: range, name: person.name, isMe: isMe)
    }

    private func buildMentions() {
        mentionPlays = true
        let people = Dictionary(friends.map { ($0.handle, $0) }, uniquingKeysWith: { first, _ in first })
        guard let sam = people["sam"], let ivy = people["ivy"], let noor = people["noor"] else { return }
        let date = now.addingTimeInterval(-600)
        var toMe = ChatMessage(id: Self.id(9400), sender: ivy, isOwn: false, text: "Abe, can you bring the map?", date: date)
        toMe.mentions = [mention(me, in: toMe.text, isMe: true)].compactMap { $0 }
        var toNoor = ChatMessage(id: Self.id(9401), sender: sam, isOwn: false, text: "Noor Haddad you in for the hills?", date: date.addingTimeInterval(60))
        toNoor.mentions = [mention(noor, in: toNoor.text)].compactMap { $0 }
        // Mira left the group: her mention is the sent words, plain.
        let left = ChatMessage(id: Self.id(9402), sender: noor, isOwn: false, text: "Mira said she'd pace us", date: date.addingTimeInterval(120))
        for message in [toMe, toNoor, left] { appendMessage(message, to: Conversation.runClub) }
        refreshSummary(Conversation.runClub)
        update(Conversation.runClub) {
            $0.unreadCount = 3
            $0.mutedUntil = .distantFuture
            $0.hasUnreadMention = true
        }
    }

    /// A mention of the user arriving in Run club once it opens (the frame strip).
    private func playMention() {
        let people = Dictionary(friends.map { ($0.handle, $0) }, uniquingKeysWith: { first, _ in first })
        guard let noor = people["noor"] else { return }
        let conversation = Conversation.runClub
        mentionPlay = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard let self, !Task.isCancelled else { return }
            var arriving = ChatMessage(id: UUID(), sender: noor, isOwn: false, text: "Abe, bring the good coffee too", date: Date())
            arriving.mentions = [self.mention(self.me, in: arriving.text, isMe: true)].compactMap { $0 }
            self.appendMessage(arriving, to: conversation)
            self.refreshSummary(conversation)
        }
    }

    // MARK: Seen (the `seen` scenario)

    @ObservationIgnored private var seenPlays = false
    @ObservationIgnored private var seenPlay: Task<Void, Never>?

    private func buildSeen() {
        seenPlays = true
        let people = Dictionary(friends.map { ($0.handle, $0) }, uniquingKeysWith: { first, _ in first })
        guard let sam = people["sam"], let ivy = people["ivy"], let noor = people["noor"], let leo = people["leo"],
              let lastOwn = history[Conversation.runClub]?.last, let late = history[Conversation.runClub]?.last(where: { $0.sender.id == leo.id })
        else { return }
        // Ivy and Sam have read everything (so the user's last message is Read); Noor stopped at
        // Leo's message; Leo, who wrote it, has not read on.
        change(lastOwn.id, in: Conversation.runClub) {
            $0.seenBy = [ivy, sam]
            $0.delivery = .read
        }
        change(late.id, in: Conversation.runClub) { $0.seenBy = [noor] }

        let crew = [
            ("Lucía Fernández", "lucia"), ("Tomás Okonkwo", "tomas"), ("Hana Sato", "hana"), ("Omar Haddad", "omar"),
            ("Grace Liu", "grace"), ("Pedro Alvarez", "pedro.a"), ("Zoe Martin", "zoe"), ("Kofi Mensah", "kofi"),
        ].enumerated().map { ChatPerson(id: Self.id(60 + $0.offset), name: $0.element.0, handle: $0.element.1) }
        let date = Calendar.current.date(byAdding: .minute, value: -50, to: now) ?? now
        add(Conversation.trailCrew, title: "Trail crew", people: crew, group: true, messages: [
            ChatMessage(id: Self.id(9300), sender: crew[0], isOwn: false, text: "Trailhead at 8?", date: date),
            { () -> ChatMessage in
                var m = ChatMessage(id: Self.id(9301), sender: me, isOwn: true, text: "8 works. I'll bring water.", date: date.addingTimeInterval(120), delivery: .read)
                m.seenBy = crew.dropFirst().sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                return m
            }(),
        ])
        conversations.sort { $0.date > $1.date }
    }

    /// People reading on in Run club, from the moment it is opened: Noor reads to the end (her
    /// face glides down), Ivy writes (her face goes: her message says she read), then Sam and
    /// Noor read it (their faces glide to it).
    private func playSeen() {
        let people = Dictionary(friends.map { ($0.handle, $0) }, uniquingKeysWith: { first, _ in first })
        guard let sam = people["sam"], let ivy = people["ivy"], let noor = people["noor"] else { return }
        let conversation = Conversation.runClub
        func seen(_ who: [ChatPerson], at message: UUID?) {
            let ids = Set(who.map(\.id))
            for item in history[conversation] ?? [] where item.seenBy.contains(where: { ids.contains($0.id) }) {
                change(item.id, in: conversation) { $0.seenBy.removeAll { ids.contains($0.id) } }
            }
            guard let message else { return }
            change(message, in: conversation) { item in
                item.seenBy = (item.seenBy + who).sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            }
        }
        let lastOwn = history[conversation]?.last?.id
        let ivysID = UUID()
        let steps: [(Double, @MainActor () -> Void)] = [
            (2, { seen([noor], at: lastOwn) }),
            (5, {
                seen([ivy], at: nil)
                self.appendMessage(
                    ChatMessage(id: ivysID, sender: ivy, isOwn: false, text: "See you at the bridge", date: self.now),
                    to: conversation
                )
                self.refreshSummary(conversation)
            }),
            (7.5, { seen([sam, noor], at: ivysID) }),
        ]
        seenPlay = Task { [weak self] in
            let start = ContinuousClock.now
            for (at, step) in steps {
                try? await Task.sleep(until: start + .seconds(at))
                guard self != nil, !Task.isCancelled else { return }
                step()
            }
        }
    }

    public func setTyping(_ typing: Bool, in conversation: UUID) {}

    // MARK: Typing (the `typing` scenario)

    @ObservationIgnored private var typingPlays = false
    @ObservationIgnored private var typingPlay: [UUID: Task<Void, Never>] = [:]

    private func buildTyping() {
        typingPlays = true
        let people = Dictionary(friends.map { ($0.handle, $0) }, uniquingKeysWith: { first, _ in first })
        update(Conversation.ana) { $0.typing = [people["ana"]].compactMap { $0 } }
        update(Conversation.mia) { $0.typing = [people["mia"]].compactMap { $0 } }
        update(Conversation.runClub) { $0.typing = [people["sam"], people["ivy"]].compactMap { $0 } }
    }

    /// The bubble through its states, once per conversation, from the moment it is opened:
    /// already there; the person's message takes its place; it arrives again; it leaves. In the
    /// group: a second person joins, the first one's message arrives while the second still
    /// writes, the second stops, then two start together and stop.
    private func playTyping(in conversation: UUID) {
        let people = Dictionary(friends.map { ($0.handle, $0) }, uniquingKeysWith: { first, _ in first })
        guard let ana = people["ana"], let sam = people["sam"], let ivy = people["ivy"] else { return }
        func said(_ person: ChatPerson, _ text: String) {
            appendMessage(ChatMessage(id: UUID(), sender: person, isOwn: false, text: text, date: self.now), to: conversation)
            refreshSummary(conversation)
        }
        var steps: [(Double, @MainActor () -> Void)] = []
        if conversation == Conversation.ana {
            steps = [
                (2.5, { self.update(conversation) { $0.typing = [] }; said(ana, "Wait for the last minute of it") }),
                (4.5, { self.update(conversation) { $0.typing = [ana] } }),
                (7.5, { self.update(conversation) { $0.typing = [] } }),
            ]
        } else if conversation == Conversation.runClub {
            steps = [
                (0, { self.update(conversation) { $0.typing = [sam] } }),
                (2.5, { self.update(conversation) { $0.typing = [sam, ivy] } }),
                (4.5, { self.update(conversation) { $0.typing = [ivy] }; said(sam, "Meet at the bridge, 7 sharp") }),
                (6.5, { self.update(conversation) { $0.typing = [] } }),
                (8.5, { self.update(conversation) { $0.typing = [ivy, sam] } }),
                (11, { self.update(conversation) { $0.typing = [] } }),
            ]
        }
        guard !steps.isEmpty else { return }
        typingPlay[conversation] = Task { [weak self] in
            let start = ContinuousClock.now
            for (at, step) in steps {
                try? await Task.sleep(until: start + .seconds(at))
                guard self != nil, !Task.isCancelled else { return }
                step()
            }
        }
    }
    /// `-PlainMessagesPaged <n>`: each history is loaded from its newest `n` messages, and
    /// earlier pages of `n` come in as the chat asks, as the engine's do (a gallery item's message
    /// may be in none yet; review indep-8). Off: the whole history at once.
    nonisolated static let pageSize: Int? = {
        let arguments = ProcessInfo.processInfo.arguments
        guard let at = arguments.firstIndex(of: "-PlainMessagesPaged"), at + 1 < arguments.count else { return nil }
        return Int(arguments[at + 1])
    }()

    /// Paged: how many of a history's oldest messages are not loaded yet.
    var unloaded: [UUID: Int] = [:]

    /// Paged: every history loaded from its newest page; what comes later is loaded as it comes.
    private func pageHistories() {
        guard let size = Self.pageSize else { return }
        for (conversation, messages) in history {
            unloaded[conversation] = max(0, messages.count - size)
            recomputeHiddenHint(for: conversation)
        }
    }

    private func notLoaded(_ conversation: UUID) -> Int {
        min(unloaded[conversation] ?? 0, history[conversation]?.count ?? 0)
    }

    public func hasEarlier(in conversation: UUID) -> Bool {
        notLoaded(conversation) > 0 || (windows[conversation].map { $0 < (history[conversation]?.count ?? 0) } ?? false)
    }

    /// A windowed conversation (the scroll scenario) reads one more page, as the store does: a
    /// moment later, the window 60 larger. With `-PlainMessagesPaged`, paged histories grow by
    /// `pageSize`.
    public func loadEarlier(in conversation: UUID) async {
        #if DEBUG
        if holdsEarlierReadsForTest {
            await withCheckedContinuation { continuation in
                heldEarlierReadsForTest.append(continuation)
                earlierReadHeldForTest?()
            }
        }
        #endif
        if let limit = windows[conversation], limit < (history[conversation]?.count ?? 0) {
            try? await Task.sleep(for: .milliseconds(15))
            setWindow(limit + Self.windowPage, for: conversation)
            return
        }
        guard let size = Self.pageSize else { return }
        // A page's read takes a moment, as the store's does.
        try? await Task.sleep(for: .milliseconds(120))
        unloaded[conversation] = max(0, notLoaded(conversation) - size)
        recomputeHiddenHint(for: conversation)
    }

    /// The messages each screen holds the window by (`setLease`), for tests: the fixture's window
    /// is cut by its own rule (`dropEarlier`).
    @ObservationIgnored public private(set) var leasesForTests: [UUID: [UUID]] = [:]
    public func setLease(in conversation: UUID, screen: UUID, anchors: [UUID]) { leasesForTests[screen] = anchors }
    public func endLease(in conversation: UUID, screen: UUID) {}

    public func dropEarlier(in conversation: UUID, screen: UUID) {
        // `scrollDeep` stands for a person who read the whole history and reads on: the perf test
        // measures that window, so it is not let go at the open (the screen opens at the newest).
        guard !keepsWholeHistory else { return }
        if let limit = windows[conversation], limit > Self.windowPage { setWindow(Self.windowPage, for: conversation) }
    }

    public func holdsHidden(in conversation: UUID) -> Bool? {
        // Hide Media on: `messages(in:)` marks quotes of media messages as hidden on the fly,
        // matching the adapter's `quotesAhead` (`MessagesServiceModel.messages(in:)`): answer
        // nil so the screen looks itself.
        guard summary(conversation)?.hidesMedia != true else { return nil }
        return hiddenHint[conversation]
    }

    public func messages(in conversation: UUID) -> [ChatMessage] {
        var messages = Array((history[conversation] ?? []).dropFirst(notLoaded(conversation)))
        if let limit = windows[conversation], messages.count > limit { messages = Array(messages.suffix(limit)) }
        let hidesMedia = summary(conversation)?.hidesMedia ?? false
        if !hidesMedia, hiddenHint[conversation] == false { return messages }
        // A quote of a hidden message says so until it is shown, as the engine's quotes do.
        let hidden = Set(messages.filter { HiddenMessages.isHidden($0, hidesMedia: hidesMedia) }.map(\.id))
        guard !hidden.isEmpty, messages.contains(where: { $0.quote.map { hidden.contains($0.messageID) } ?? false }) else { return messages }
        return messages.map { message in
            var message = message
            if let quote = message.quote, hidden.contains(quote.messageID) { message.quote?.isHidden = true }
            return message
        }
    }
    public func members(of conversation: UUID) -> [ChatMember] { membership[conversation] ?? [] }
    public func draft(in conversation: UUID) -> String { drafts[conversation] ?? "" }
    public func draftMentions(in conversation: UUID) -> [ChatComposerMention] { draftMentionList[conversation] ?? [] }

    public func setDraft(_ text: String, mentions: [ChatComposerMention], in conversation: UUID) {
        let kept = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : text
        draftMentionList[conversation] = kept == nil ? nil : mentions
        guard drafts[conversation] != kept else { return }
        drafts[conversation] = kept
        update(conversation) { $0.draft = kept }
    }

    /// The text and its names as the service would send them: trimmed, each range moved with
    /// the trim and kept only on a member's name (group mentions).
    private func mentioned(_ text: String, _ mentions: [ChatComposerMention], in conversation: UUID) -> (text: String, mentions: [ChatMention]) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let lead = (text as NSString).range(of: trimmed).location
        guard !mentions.isEmpty, lead != NSNotFound else { return (trimmed, []) }
        let people = members(of: conversation).map(\.person)
        let ns = trimmed as NSString
        let shifted = mentions.compactMap { m -> ChatMention? in
            let range = NSRange(location: m.range.location - lead, length: m.range.length)
            guard range.location >= 0, NSMaxRange(range) <= ns.length, let person = people.first(where: { $0.id == m.person }) else { return nil }
            return ChatMention(person: person.id, handle: person.handle, range: range, name: ns.substring(with: range), isMe: false)
        }
        return (trimmed, shifted)
    }

    // MARK: Messages

    @discardableResult
    public func send(text raw: String, mentions picked: [ChatComposerMention], card: PostCard?, replyingTo: UUID?, in conversation: UUID) -> UUID {
        #if DEBUG
        stopScrollArrivalsIfNeeded(in: conversation)
        #endif
        let (text, mentions) = mentioned(raw, picked, in: conversation)
        let id = UUID()
        let quote = replyingTo.flatMap { original in
            history[conversation]?.first { $0.id == original }.map { ChatQuote(of: $0) }
        }
        // After everything in the made-up world (its clock is fixed): a send is the newest message.
        let newest = conversations.map(\.date).max() ?? now
        let message = ChatMessage(
            id: id, sender: me, isOwn: true, text: text, card: card, date: max(Date(), newest.addingTimeInterval(1)), delivery: .sending, quote: quote,
            canEdit: !text.isEmpty, canUnsend: true
        )
        // A windowed conversation, as the service: the bubble joins the window at once, then the
        // store's answer is the window of the same size, its oldest message gone.
        appendMessage(message, to: conversation, growsWindow: true)
        if !mentions.isEmpty { change(id, in: conversation) { $0.mentions = mentions } }
        refreshSummary(conversation)
        if windows[conversation] != nil {
            Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(30))
                // Unless the earlier pages were let go meanwhile (`dropEarlier`): one page then.
                if let self, let limit = self.windows[conversation], limit > Self.windowPage {
                    self.setWindow(limit - 1, for: conversation)
                }
            }
        }
        // A request not accepted yet holds what is sent, as the service does.
        if summary(conversation)?.isWaitingForAccept == true {
            change(id, in: conversation) { $0.delivery = .waitingForAccept }
            if text == "accept" {
                Task { [weak self, sendDelay] in
                    try? await Task.sleep(for: sendDelay * 2)
                    self?.acceptRequest(in: conversation)
                }
            }
            return id
        }
        deliver(id, in: conversation, fails: text == "fail" || connection != .online)
        return id
    }

    // MARK: Countdowns (the `countdown` scenario, chat-timer-plan §4.1)

    public func send(text: String, mentions: [ChatComposerMention], card: PostCard?, replyingTo: UUID?, countdown seconds: Int,
                     in conversation: UUID) -> UUID {
        let empty = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && card == nil
        let words = empty ? CountdownWording.emptyText(seconds) : text
        // The user's own running one is replaced by the new one (owner, 2026-12-15).
        let replaced = (history[conversation] ?? []).filter { $0.countdown?.isMine == true && $0.countdown?.isRunning(at: Date()) == true }
        for old in replaced { change(old.id, in: conversation) { $0.countdown?.phase = .replaced } }
        let id = send(text: words, mentions: empty ? [] : mentions, card: card, replyingTo: replyingTo, in: conversation)
        let start = Date()
        change(id, in: conversation) {
            $0.countdown = ChatCountdown(key: id.uuidString, phase: .running, start: start, end: start.addingTimeInterval(TimeInterval(seconds)), isMine: true)
        }
        return id
    }

    public func countdownStart(in conversation: UUID) -> CountdownStart {
        guard summary(conversation)?.isReadOnly != true else { return .unavailable }
        let now = Date()
        // A new own one replaces the user's own running one (owner, 2026-12-15); someone else's
        // blocks (Game night's made-up history holds both: Ana's decides).
        let others = (history[conversation] ?? []).filter { $0.countdown?.isRunning(at: now) == true && $0.countdown?.isMine == false }
        guard let latest = others.max(by: { $0.countdown!.end < $1.countdown!.end }), let c = latest.countdown else { return .allowed }
        return .othersRunning(until: c.end, name: latest.sender.name)
    }

    /// The made-up account has had the countdown's one-time moment unless a test asks to see it
    /// (`-PlainCountdownIntro`), so every other test sees the buttons as people usually do.
    public private(set) var countdownIntroSeenCount = 0
    private var countdownIntroTaught = !ProcessInfo.processInfo.arguments.contains("-PlainCountdownIntro")

    public func countdownIntroDue() async -> Bool { !countdownIntroTaught }

    public func countdownIntroSeen() {
        countdownIntroSeenCount += 1
        countdownIntroTaught = true
    }

    /// How the made-up server takes an answer (countdown-answer-pending): after this many seconds
    /// (`-PlainCountdownAnswerDelay <s>`), or never (`-PlainCountdownAnswerRefuse`). At once otherwise.
    public var countdownAnswerDelay: TimeInterval = {
        let arguments = ProcessInfo.processInfo.arguments
        guard let i = arguments.firstIndex(of: "-PlainCountdownAnswerDelay"), arguments.indices.contains(i + 1) else { return 0 }
        return TimeInterval(arguments[i + 1]) ?? 0
    }()
    public var countdownAnswerRefuses = ProcessInfo.processInfo.arguments.contains("-PlainCountdownAnswerRefuse")

    public func answerCountdown(_ answer: CountdownAnswer?, on message: UUID, in conversation: UUID) {
        if countdownAnswerRefuses { return }
        if countdownAnswerDelay > 0 {
            let delay = countdownAnswerDelay
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(delay))
                self?.applyCountdownAnswer(answer, on: message, in: conversation)
            }
            return
        }
        applyCountdownAnswer(answer, on: message, in: conversation)
    }

    private func applyCountdownAnswer(_ answer: CountdownAnswer?, on message: UUID, in conversation: UUID) {
        change(message, in: conversation) { m in
            guard var c = m.countdown, !c.isMine, c.isRunning(at: Date()) else { return }
            // The answer is the user's reaction, at once (answers-as-reactions).
            if let old = c.myAnswer, let i = m.reactions.firstIndex(where: { $0.emoji == old.emoji }) {
                m.reactions[i].count -= 1
                m.reactions[i].isMine = false
                if m.reactions[i].count <= 0 { m.reactions.remove(at: i) }
            }
            if let answer {
                if let i = m.reactions.firstIndex(where: { $0.emoji == answer.emoji }) {
                    m.reactions[i].count += 1
                    m.reactions[i].isMine = true
                } else {
                    m.reactions.append(ChatReaction(emoji: answer.emoji, count: 1, isMine: true))
                }
            }
            c.myAnswer = answer
            c.answers.removeAll { $0.person.id == me.id }
            if let answer { c.answers.append(.init(person: me, answer: answer, isMe: true)) }
            c.answers.sort { (CountdownAnswer.allCases.firstIndex(of: $0.answer)!, $0.person.name) < (CountdownAnswer.allCases.firstIndex(of: $1.answer)!, $1.person.name) }
            m.countdown = c
        }
    }

    public func changeCountdown(_ change: ChatCountdownChange, on message: UUID, in conversation: UUID) {
        self.change(message, in: conversation) { m in
            guard var c = m.countdown, c.isMine, c.isRunning(at: Date()) else { return }
            switch change {
            case .extend:
                guard c.canExtend else { return }
                c.extensions += 1
                c.end = c.end.addingTimeInterval(300)
            case .cancel:
                c.phase = .cancelled
            }
            m.countdown = c
        }
        // The change's own line, as every phone shows it.
        let line = send(text: change == .extend ? CountdownWording.addedFive : CountdownWording.cancelled, card: nil, replyingTo: message, in: conversation)
        self.change(line, in: conversation) {
            $0.kind = .notice
            $0.text = change == .extend ? String(localized: "You added 5 min") : String(localized: "You cancelled the countdown")
        }
    }

    private func buildCountdowns(kinds: Bool = false) {
        let people = Dictionary(friends.map { ($0.handle, $0) }, uniquingKeysWith: { first, _ in first })
        guard let ana = people["ana"], let leo = people["leo"], let sam = people["sam"], let mia = people["mia"] else { return }
        let real = Date()
        var counter = 9000
        func next() -> UUID {
            counter += 1
            return Self.id(counter)
        }
        func message(_ from: ChatPerson, _ text: String, ago: TimeInterval, countdown: ChatCountdown? = nil) -> ChatMessage {
            var m = ChatMessage(
                id: next(), sender: from, isOwn: from.id == me.id, text: text, date: real.addingTimeInterval(-ago),
                delivery: from.id == me.id ? .read : nil
            )
            m.countdown = countdown
            return m
        }
        // Settled earlier today: the quiet record.
        let settledEnd = real.addingTimeInterval(-3 * 3600)
        let settled = ChatCountdown(
            key: "settled", phase: .ended, start: settledEnd.addingTimeInterval(-1200), end: settledEnd,
            answers: [.init(person: ana, answer: .going), .init(person: leo, answer: .going)], isMine: true
        )
        // At "Now": zero a minute ago; the sender's Nudge names who said Late or nothing.
        let nowEnd = real.addingTimeInterval(-60)
        let atNow = ChatCountdown(
            key: "now", phase: .ended, start: nowEnd.addingTimeInterval(-600), end: nowEnd,
            answers: [.init(person: ana, answer: .going), .init(person: sam, answer: .late)], isMine: true, nudgeHandles: ["leo", "mia", "sam"]
        )
        // Running, the user's own: faces, a late one, a can't.
        let mineStart = real.addingTimeInterval(-300)
        let mineRunning = ChatCountdown(
            key: "mine", phase: .running, start: mineStart, end: mineStart.addingTimeInterval(1200),
            answers: [.init(person: ana, answer: .going), .init(person: leo, answer: .going), .init(person: sam, answer: .late), .init(person: mia, answer: .out)],
            isMine: true
        )
        // Running, Ana's: the capsules for the user.
        let anaStart = real.addingTimeInterval(-120)
        let anaRunning = ChatCountdown(
            key: "ana", phase: .running, start: anaStart, end: anaStart.addingTimeInterval(600),
            answers: [.init(person: leo, answer: .going)], isMine: false
        )
        // Every kind of message with a countdown, for the holds (`countdownKinds`), older than the
        // rest: a long text, a photo with a caption, a link card; running, ended, cancelled,
        // replaced, hidden.
        func kindsOf(_ from: ChatPerson, _ other: ChatPerson, ago: TimeInterval) -> [ChatMessage] {
            func running(_ minutes: Double, mine: Bool) -> ChatCountdown {
                let start = real.addingTimeInterval(-60)
                return ChatCountdown(key: "kind-run-\(counter)", phase: .running, start: start, end: start.addingTimeInterval(minutes * 60), answers: [], isMine: mine)
            }
            func settledAs(_ phase: ChatCountdown.Phase, mine: Bool) -> ChatCountdown {
                let end = real.addingTimeInterval(-ago - 60)
                return ChatCountdown(
                    key: "kind-\(phase)-\(counter)", phase: phase, start: end.addingTimeInterval(-900), end: end,
                    answers: [.init(person: other, answer: .going)], isMine: mine
                )
            }
            var long = message(
                me, "Long one: doors at the usual place, bring the second controller and the charger, and if you are late text the group so we hold the first match for you",
                ago: ago, countdown: running(25, mine: true)
            )
            long.delivery = .read
            var photo = message(from, "Table's set", ago: ago - 60, countdown: running(15, mine: false))
            photo.media = [ChatMedia(id: "\(photo.id.uuidString)/0", index: 0, kind: .photo, aspect: 1.5, thumb: FixturePictures.jpeg(index: 3, aspect: 1.5, width: 480))]
            var trail = PostCard(
                url: URL(string: "https://www.alltrails.com/trail/us/california/mist-trail")!, platform: nil, authorName: nil,
                title: "Mist Trail to Vernal Fall", imageAspect: 1.5
            )
            trail.imageData = FixturePictures.jpeg(index: 2, aspect: 1.5)
            var link = message(me, "Meet at the trailhead", ago: ago - 120, countdown: running(30, mine: true))
            link.card = trail
            var endedPhoto = message(from, "Last round's score", ago: ago - 180, countdown: settledAs(.ended, mine: false))
            endedPhoto.media = [ChatMedia(id: "\(endedPhoto.id.uuidString)/0", index: 0, kind: .photo, aspect: 0.8, thumb: FixturePictures.jpeg(index: 4, aspect: 0.8, width: 480))]
            var endedLink = message(from, "This one instead", ago: ago - 240, countdown: settledAs(.ended, mine: false))
            endedLink.card = trail
            let cancelled = message(me, "Movie at 8", ago: ago - 300, countdown: settledAs(.cancelled, mine: true))
            let replaced = message(from, "Pizza in 20", ago: ago - 360, countdown: settledAs(.replaced, mine: false))
            var hidden = message(from, "Spoiler for the finale", ago: ago - 420, countdown: running(40, mine: false))
            hidden.isHidden = true
            return [long, photo, link, endedPhoto, endedLink, cancelled, replaced, hidden]
        }
        let groupKinds = kinds ? kindsOf(sam, leo, ago: 4 * 3600) : []
        add(
            Conversation.gameNight, title: "Game night", people: [ana, leo, sam, mia], group: true,
            messages: groupKinds + [
                message(me, "Rocket League at 9", ago: 3 * 3600 + 1300, countdown: settled),
                message(ana, "gg everyone", ago: 3 * 3600 - 600),
                message(me, "Round two?", ago: 660, countdown: atNow),
                message(me, "I'm on", ago: 300, countdown: mineRunning),
                message(ana, "Squads in 10, bring snacks", ago: 120, countdown: anaRunning),
            ],
            unread: 1, pinned: true
        )
        // Leo's DM: his countdown reaches zero a few seconds after the chat opens (the flip).
        let leoStart = real.addingTimeInterval(-40)
        let leoCountdown = ChatCountdown(
            key: "leo", phase: .running, start: leoStart, end: leoStart.addingTimeInterval(65), answers: [], isMine: false
        )
        if var leoHistory = history[Conversation.leo] {
            if kinds { leoHistory += kindsOf(leo, leo, ago: 900) }
            leoHistory.append(message(leo, "On in 1 min", ago: 40, countdown: leoCountdown))
            history[Conversation.leo] = leoHistory
            refreshSummary(Conversation.leo)
        }
    }

    /// Each countdown's answers as its reactions, as the engine reads them (answers-as-reactions):
    /// 👍 In, ⏳ Late, 👎 Can't, counted, the user's own marked.
    private func addAnswerChips() {
        for (conversation, messages) in history {
            for message in messages where message.countdown?.answers.isEmpty == false && message.reactions.isEmpty {
                change(message.id, in: conversation) { m in
                    if let c = m.countdown { m.reactions = Self.answerChips(c) }
                }
            }
        }
    }

    nonisolated static func answerChips(_ c: ChatCountdown) -> [ChatReaction] {
        CountdownAnswer.allCases.compactMap { answer in
            let people = c.answers.filter { $0.answer == answer }
            return people.isEmpty ? nil : ChatReaction(emoji: answer.emoji, count: people.count, isMine: people.contains { $0.isMe })
        }
    }

    // MARK: Who has read a countdown (the `countdownSeen` scenario)

    @ObservationIgnored private var countdownSeenPlays = false
    @ObservationIgnored private var countdownSeenPlay: Task<Void, Never>?

    private func buildCountdownSeen() {
        countdownSeenPlays = true
        let people = Dictionary(friends.map { ($0.handle, $0) }, uniquingKeysWith: { first, _ in first })
        guard let ana = people["ana"], let leo = people["leo"], let sam = people["sam"], let mia = people["mia"],
              let squads = history[Conversation.gameNight]?.last(where: { $0.sender.id == ana.id })
        else { return }
        // Leo, Sam and Mia answered the user's countdown and read on to Ana's; Ana's capsules
        // still show (the user has not answered), so Leo's In there is not shown as a face.
        change(squads.id, in: Conversation.gameNight) { $0.seenBy = [leo, mia, sam] }

        let real = Date()
        let start = real.addingTimeInterval(-70)
        var games = ChatMessage(id: Self.id(9501), sender: me, isOwn: true, text: "Games?", date: start, delivery: .read)
        games.countdown = ChatCountdown(
            key: "games", phase: .running, start: start, end: start.addingTimeInterval(3600), answers: [.init(person: leo, answer: .going)], isMine: true
        )
        games.seenBy = [leo, sam]
        // A cancelled one before it: "Cancelled" alone, no answers.
        var pizza = ChatMessage(id: Self.id(9502), sender: me, isOwn: true, text: "Pizza?", date: start.addingTimeInterval(-900), delivery: .read)
        pizza.countdown = ChatCountdown(
            key: "pizza", phase: .cancelled, start: start.addingTimeInterval(-900), end: start.addingTimeInterval(-300),
            answers: [.init(person: sam, answer: .going)], isMine: true
        )
        add(Conversation.games, title: "Games", people: [leo, sam], group: true, messages: [
            pizza,
            ChatMessage(id: Self.id(9500), sender: sam, isOwn: false, text: "Free after 9", date: start.addingTimeInterval(-300)),
            games,
        ])
        // DMs: the user's own countdowns, each answered once (In, Late, Can't), and a cancelled
        // one, as the owner's (fix-seen-face-twice).
        func own(_ id: Int, _ text: String, ago: TimeInterval, phase: ChatCountdown.Phase = .running, _ answer: ChatCountdown.Answer) -> ChatMessage {
            let at = real.addingTimeInterval(-ago)
            var m = ChatMessage(id: Self.id(id), sender: me, isOwn: true, text: text, date: at, delivery: .read)
            m.countdown = ChatCountdown(
                key: "dm-\(id)", phase: phase, start: at, end: at.addingTimeInterval(phase == .running ? 1800 : 600), answers: [answer], isMine: true
            )
            return m
        }
        if let dad = people["ramon"] {
            history[Conversation.ana, default: []] += [
                own(9510, "I'm home", ago: 1500, phase: .cancelled, .init(person: ana, answer: .going)),
                own(9511, "Dinner at 8?", ago: 60, .init(person: ana, answer: .going)),
                // The owner's second case: a message after the countdown, which Ana read.
                ChatMessage(id: Self.id(9514), sender: me, isOwn: true, text: "On my way", date: real.addingTimeInterval(-30), delivery: .read),
            ]
            history[Conversation.mia, default: []].append(own(9512, "Leaving now", ago: 50, .init(person: mia, answer: .late)))
            history[Conversation.dad, default: []].append(own(9513, "Call at 7?", ago: 40, .init(person: dad, answer: .out)))
            for conversation in [Conversation.ana, Conversation.mia, Conversation.dad] { refreshSummary(conversation) }
        }
        // Received ones the user answered: Noor's DM ("You're in"), and a group of six whose
        // countdown is Ivy's (the user In among others; Noor only saw it).
        if let ivy = people["ivy"], let noor = people["noor"] {
            func theirs(_ id: Int, from: ChatPerson, _ text: String, ago: TimeInterval, answers: [ChatCountdown.Answer], mine: CountdownAnswer) -> ChatMessage {
                let at = real.addingTimeInterval(-ago)
                var m = ChatMessage(id: Self.id(id), sender: from, isOwn: false, text: text, date: at)
                m.countdown = ChatCountdown(key: "r-\(id)", phase: .running, start: at, end: at.addingTimeInterval(1800), answers: answers, myAnswer: mine, isMine: false)
                return m
            }
            add(Conversation.noorDM, title: noor.name, people: [noor], messages: [
                theirs(9520, from: noor, "Lunch?", ago: 45, answers: [.init(person: me, answer: .going, isMe: true)], mine: .going),
            ])
            var board = theirs(9521, from: ivy, "Board games at mine", ago: 30, answers: [
                .init(person: ana, answer: .going), .init(person: leo, answer: .going), .init(person: me, answer: .going, isMe: true),
                .init(person: sam, answer: .late), .init(person: mia, answer: .out),
            ], mine: .going)
            board.seenBy = [ana, leo, noor]
            add(Conversation.boardGames, title: "Board games", people: [ivy, ana, leo, sam, mia, noor], group: true, messages: [board])
        }
        conversations.sort { $0.date > $1.date }
    }

    /// Games, from the moment it is opened: Sam answers In (his face goes from the seen row to
    /// the answers row), then Leo answers Late instead of In.
    private func playCountdownSeen() {
        let people = Dictionary(friends.map { ($0.handle, $0) }, uniquingKeysWith: { first, _ in first })
        guard let leo = people["leo"], let sam = people["sam"] else { return }
        let games = Self.id(9501)
        let steps: [(Double, @MainActor () -> Void)] = [
            (3, { self.change(games, in: Conversation.games) { m in
                m.countdown?.answers.append(.init(person: sam, answer: .going))
                if let c = m.countdown { m.reactions = Self.answerChips(c) }
            } }),
            (6, { self.change(games, in: Conversation.games) { m in
                m.countdown?.answers = [.init(person: sam, answer: .going), .init(person: leo, answer: .late)]
                if let c = m.countdown { m.reactions = Self.answerChips(c) }
            } }),
        ]
        countdownSeenPlay = Task { [weak self] in
            let start = ContinuousClock.now
            for (at, step) in steps {
                try? await Task.sleep(until: start + .seconds(at))
                guard self != nil, !Task.isCancelled else { return }
                step()
            }
        }
    }

    /// The other person accepts the user's request: what waited goes.
    public func acceptRequest(in conversation: UUID) {
        update(conversation) { $0.isWaitingForAccept = false }
        guard var messages = history[conversation] else { return }
        for index in messages.indices where messages[index].isOwn && messages[index].delivery == .waitingForAccept {
            messages[index].delivery = .delivered
        }
        history[conversation] = messages
        refreshSummary(conversation)
    }

    @discardableResult
    public func send(text: String, mentions: [ChatComposerMention], attachments: [ChatAttachmentDraft], replyingTo: UUID?, in conversation: UUID) -> [UUID] {
        #if DEBUG
        stopScrollArrivalsIfNeeded(in: conversation)
        #endif
        // The fixtures show what was picked at once; the UI lane fills uploads in (transfer).
        let media = attachments.filter { $0.kind != .file }
        var ids: [UUID] = []
        if !media.isEmpty {
            let id = send(text: text, mentions: mentions, card: nil, replyingTo: replyingTo, in: conversation)
            change(id, in: conversation) { message in
                message.media = media.enumerated().map { index, draft in
                    ChatMedia(
                        id: ChatMedia.id(of: id, index: index), index: index, kind: draft.kind == .video ? .video : .photo, aspect: draft.aspect ?? 1,
                        thumb: draft.thumb, file: draft.file, durationSeconds: draft.durationSeconds
                    )
                }
            }
            ids.append(id)
        }
        for draft in attachments where draft.kind == .file {
            let id = send(text: ids.isEmpty ? text : "", card: nil, replyingTo: ids.isEmpty ? replyingTo : nil, in: conversation)
            change(id, in: conversation) {
                $0.file = ChatFile(
                    name: draft.name, mimeType: draft.typeIdentifier.flatMap { UTType($0)?.preferredMIMEType } ?? "application/octet-stream",
                    byteSize: draft.byteSize, file: draft.file
                )
            }
            ids.append(id)
        }
        for id in ids { upload(id, in: conversation) }
        return ids
    }

    /// A made-up upload: the ring fills over a couple of seconds, then the message is sent.
    private func upload(_ id: UUID, in conversation: UUID) {
        transfers[id] = 0
        // `-PlainSlowUploads`: twelve seconds, for a test that taps while one is on its way.
        let pause = ProcessInfo.processInfo.arguments.contains("-PlainSlowUploads") ? 1_200 : 220
        Task { [weak self] in
            for step in 1...10 {
                try? await Task.sleep(for: .milliseconds(pause))
                guard let self, self.transfers[id] != nil else { return }
                self.transfers[id] = Double(step) / 10
                // As the engine does: the smaller copy is here now, and the picked file goes.
                if step == 5 { await self.replacePicked(id, in: conversation) }
            }
            self?.transfers[id] = nil
        }
    }

    private func replacePicked(_ id: UUID, in conversation: UUID) async {
        guard let media = history[conversation]?.first(where: { $0.id == id })?.media else { return }
        for (index, item) in media.enumerated() {
            guard let picked = item.file else { continue }
            let made = picked.deletingLastPathComponent().appending(path: "sent-\(index)").appendingPathExtension(picked.pathExtension)
            guard await Task.detached(operation: { (try? FileManager.default.moveItem(at: picked, to: made)) != nil }).value else { continue }
            change(id, in: conversation) { $0.media[index].file = made }
        }
    }

    public func transfer(of message: UUID) -> Double? { transfers[message] }

    /// The messages whose item was asked for, in order.
    @ObservationIgnored private(set) var loadsForTests: [UUID] = []

    public func load(_ message: UUID, item index: Int, in conversation: UUID) {
        loadsForTests.append(message)
        // On its way already.
        guard transfers[message] == nil else { return }
        // A made-up download: loading with its bar or ring, then here.
        func set(_ state: ChatMedia.State) {
            change(message, in: conversation) {
                if $0.media.indices.contains(index) { $0.media[index].state = state }
                if $0.file != nil { $0.file?.state = state }
            }
        }
        set(.loading)
        transfers[message] = 0
        Task { [weak self] in
            for step in 1...8 {
                try? await Task.sleep(for: .milliseconds(200))
                guard let self, self.transfers[message] != nil else { return }
                self.transfers[message] = Double(step) / 8
            }
            guard let self else { return }
            self.transfers[message] = nil
            set(.ready)
            // A file needs its bytes: the made-up world writes one.
            if let file = self.history[conversation]?.first(where: { $0.id == message })?.file, file.file == nil {
                let url = await Task.detached { FixtureMedia.document(named: file.name) }.value
                self.change(message, in: conversation) { $0.file?.file = url }
            }
        }
    }

    public func retry(_ message: UUID, in conversation: UUID) {
        change(message, in: conversation) { $0.delivery = .sending }
        deliver(message, in: conversation, fails: connection != .online)
    }

    public func discard(_ message: UUID, in conversation: UUID) {
        transfers[message] = nil
        recordGalleryRemoval(messages: [message], in: conversation)
        let removedHidden = history[conversation]?.contains { $0.id == message && Self.isHiddenOrQuotesHidden($0) } ?? false
        history[conversation]?.removeAll { $0.id == message }
        if windows[conversation] != nil || removedHidden { recomputeHiddenHint(for: conversation) }
        refreshSummary(conversation)
    }

    /// As the service does it: the message goes, and a reply to it quotes it as gone
    /// ("Original message not available", the engine's quote with no sender and no text).
    public func deleteForMe(_ message: UUID, in conversation: UUID, as account: UUID) async -> Bool {
        deleteForMeNow(message, in: conversation)
        return true
    }

    func deleteForMeNow(_ message: UUID, in conversation: UUID) {
        discard(message, in: conversation)
        // Trail Crew's items live in its gallery only: they go there too.
        if var only = galleryOnly[conversation], only.contains(where: { $0.message == message }) {
            let gone = only.filter { $0.message == message }.map(\.id)
            only.removeAll { $0.message == message }
            galleryOnly[conversation] = only
            galleryOnlyPlaces[conversation] = Dictionary(uniqueKeysWithValues: only.enumerated().map { ($0.element.id, $0.offset) })
            recordGalleryRemoval(messages: [message], items: gone, in: conversation)
            galleryRevisions[conversation, default: 0] += 1
        }
        guard let replies = history[conversation]?.filter({ $0.quote?.messageID == message }).map(\.id), !replies.isEmpty else { return }
        for reply in replies {
            change(reply, in: conversation) { $0.quote = ChatQuote(messageID: message, author: "", text: nil) }
        }
    }

    /// The made-up account's reaction uses, learnt as the engine learns them (in memory only).
    @ObservationIgnored private var reactionUses = ReactionUses()
    public private(set) var quickReactions = QuickReactions.defaults

    public func toggleReaction(_ emoji: String, on message: UUID, in conversation: UUID) {
        let mine = historyMessage(message, in: conversation)?.reactions.first { $0.isMine }?.emoji
        if mine != emoji {
            reactionUses.note(emoji, at: UInt64(Date().timeIntervalSince1970))
            quickReactions = reactionUses.quickReactions(now: UInt64(Date().timeIntervalSince1970))
        }
        change(message, in: conversation) { message in
            // One reaction per person: a new one replaces the user's old one.
            if let index = message.reactions.firstIndex(where: { $0.isMine }) {
                let old = message.reactions[index]
                if old.count <= 1 { message.reactions.remove(at: index) } else {
                    message.reactions[index].count -= 1
                    message.reactions[index].isMine = false
                }
                if old.emoji == emoji { return }
            }
            if let index = message.reactions.firstIndex(where: { $0.emoji == emoji }) {
                message.reactions[index].count += 1
                message.reactions[index].isMine = true
            } else {
                message.reactions.append(ChatReaction(emoji: emoji, count: 1, isMine: true))
            }
        }
    }

    public func edit(_ message: UUID, text raw: String, mentions picked: [ChatComposerMention], in conversation: UUID) async -> Bool {
        let (text, mentions) = mentioned(raw, picked, in: conversation)
        if var existing = historyMessage(message, in: conversation), existing.kind == .message {
            let before = Set(Self.galleryItems(.links, of: [existing], pins: []).map(\.id))
            if !before.isEmpty {
                existing.text = text
                existing.mentions = mentions
                existing.isEdited = true
                let after = Set(Self.galleryItems(.links, of: [existing], pins: []).map(\.id))
                let removed = Array(before.subtracting(after))
                if !removed.isEmpty {
                    recordGalleryRemoval(items: removed, in: conversation)
                }
            }
        }
        change(message, in: conversation) {
            $0.text = text
            $0.mentions = mentions
            $0.isEdited = true
        }
        refreshSummary(conversation)
        return true
    }

    public func unsend(_ message: UUID, in conversation: UUID) {
        recordGalleryRemoval(messages: [message], in: conversation)
        // As the service shows it: the message's place keeps one quiet line.
        change(message, in: conversation) {
            $0.kind = .notice
            $0.text = String(localized: "You unsent a message.")
            $0.media = []
            $0.file = nil
            $0.card = nil
            $0.reactions = []
            $0.countdown = nil
        }
        transfers[message] = nil
        refreshSummary(conversation)
    }

    // MARK: Conversations

    public func markRead(_ conversation: UUID) {
        guard summary(conversation)?.isUnread == true else { return }
        update(conversation) {
            $0.unreadCount = 0
            $0.isMarkedUnread = false
        }
    }

    public func markUnread(_ conversation: UUID) {
        update(conversation) { $0.isMarkedUnread = true }
    }

    public func setMute(_ mute: ChatMute?, for conversation: UUID) {
        update(conversation) { $0.mutedUntil = mute?.until(from: Date()) }
    }

    public func setPinned(_ pinned: Bool, for conversation: UUID) {
        guard summary(conversation)?.isPinned != pinned else { return }
        var order = pinnedInOrder()
        if pinned { order.append(conversation) } else { order.removeAll { $0 == conversation } }
        update(conversation) {
            $0.isPinned = pinned
            $0.pinOrder = nil
        }
        keepPinOrder(order)
    }

    public func setPinOrder(_ conversations: [UUID]) {
        // As the engine's `orderedPins`: the pinned chats it names, each once, take their places in its order.
        let pinned = pinnedInOrder()
        var seen = Set<UUID>()
        var named = conversations.filter { pinned.contains($0) && seen.insert($0).inserted }.makeIterator()
        keepPinOrder(pinned.map { seen.contains($0) ? (named.next() ?? $0) : $0 })
    }

    /// The pinned chats in the grid's order: the kept order, then the rest in the list's order
    /// (made-up chats start with none, so the grid shows them as it always did).
    private func pinnedInOrder() -> [UUID] {
        let pinned = conversations.enumerated().filter { $0.element.isPinned }
        return pinned.sorted { ($0.element.pinOrder ?? .max, $0.offset) < ($1.element.pinOrder ?? .max, $1.offset) }.map(\.element.id)
    }

    private func keepPinOrder(_ order: [UUID]) {
        for (i, id) in order.enumerated() { update(id) { $0.pinOrder = i } }
        #if DEBUG
        if Self.keepsPinOrderForTest {
            TestIsolation.defaults.set(order.map(\.uuidString), forKey: Self.pinOrderKeyForTest)
        }
        #endif
    }

    #if DEBUG
    /// `-PlainMessagesKeepPinOrder` (UI tests): the made-up pins and their order outlive a
    /// relaunch, as the account's do, so a test can drag, relaunch and read the order back.
    static let keepsPinOrderForTest = TestIsolation.mode == .testStore && ProcessInfo.processInfo.arguments.contains("-PlainMessagesKeepPinOrder")
    static let pinOrderKeyForTest = "PlainMessagesFixturePinOrder"

    /// Puts back the pins a test run kept (`keepsPinOrderForTest`), once the scenario is built.
    func restoreKeptPinOrderForTest() {
        guard Self.keepsPinOrderForTest, let kept = TestIsolation.defaults.stringArray(forKey: Self.pinOrderKeyForTest) else { return }
        let order = kept.compactMap(UUID.init(uuidString:)).filter { summary($0) != nil }
        for index in conversations.indices {
            conversations[index].isPinned = order.contains(conversations[index].id)
            conversations[index].pinOrder = nil
        }
        keepPinOrder(order)
    }
    #endif

    public func setHidesMedia(_ on: Bool, for conversation: UUID) {
        update(conversation) { $0.hidesMedia = on }
        refreshSummary(conversation)
    }

    public func setHidden(_ hidden: Bool, message: UUID, in conversation: UUID) {
        guard let index = history[conversation]?.lastIndex(where: { $0.id == message }) else { return }
        let before = Self.isHiddenOrQuotesHidden(history[conversation]![index])
        history[conversation]?[index].isHidden = hidden
        let after = Self.isHiddenOrQuotesHidden(history[conversation]![index])
        if before != after { updateHiddenHint(for: conversation, index: index, becameHidden: after) }
        refreshSummary(conversation)
    }

    public func delete(_ conversation: UUID) {
        if conversation == Conversation.plainTeam, let emptyTeamChat {
            teamChat?.close()
            teamChat = emptyTeamChat()
        }
        conversations.removeAll { $0.id == conversation }
        history[conversation] = nil
        windows[conversation] = nil
        hiddenHint[conversation] = nil
        membership[conversation] = nil
        drafts[conversation] = nil
        // A gallery's own items and pins go with their chat (review code-14).
        galleryOnly[conversation] = nil
        galleryOnlyPlaces[conversation] = nil
        historyPlaces[conversation] = nil
        galleryPins[conversation] = nil
        galleryRemovals[conversation] = nil
        galleryRemovalSeq[conversation] = nil
        galleryRevisions[conversation, default: 0] += 1
    }

    /// Plain Team while the made-up data trusts it.
    public private(set) var plainTeamPerson: ChatPerson?
    public private(set) var plainTeamID: UUID?

    public func startConversation(with people: [UUID], name: String?) async -> UUID? {
        // Plain Team's chat comes back as itself, empty, after a delete.
        if people.count == 1, let team = plainTeamPerson, people[0] == team.id {
            if !conversations.contains(where: { $0.id == Conversation.plainTeam }) {
                conversations.insert(ChatSummary(id: Conversation.plainTeam, title: team.name, isGroup: false, people: [team], preview: "", date: Date()), at: 0)
                conversations[0].isHelpChat = true
                setHistory([], for: Conversation.plainTeam)
            }
            return Conversation.plainTeam
        }
        let picked = friends.filter { people.contains($0.id) }
        if picked.count == 1, let existing = conversations.first(where: { !$0.isGroup && $0.people.first?.id == picked[0].id }) {
            return existing.id
        }
        let id = UUID()
        let isGroup = picked.count > 1
        let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let title = isGroup ? (trimmed.isEmpty ? picked.map(\.name).joined(separator: ", ") : trimmed) : (picked.first?.name ?? "")
        conversations.insert(
            ChatSummary(id: id, title: title, isGroup: isGroup, people: picked, preview: "", date: Date()), at: 0
        )
        setHistory([], for: id)
        membership[id] = [ChatMember(person: me, isAdmin: isGroup, isMe: true)]
            + picked.map { ChatMember(person: $0, isAdmin: false, isMe: false) }
        return id
    }

    public func rename(_ conversation: UUID, to name: String) {
        update(conversation) { $0.title = name }
    }

    public func setPhoto(_ jpeg: Data?, for conversation: UUID) async -> GroupPhotoResult {
        #if DEBUG && os(iOS)
        // `-PlainMessagesGroupPhoto crop-fails`: the failure line's capture.
        if GroupPhotoDebug.mode == "crop-fails" {
            try? await Task.sleep(for: .milliseconds(600))
            return .failed(.offline)
        }
        // `crop-pending`: the line when it is still on its way.
        if GroupPhotoDebug.mode == "crop-pending" {
            try? await Task.sleep(for: .milliseconds(600))
            return .pending
        }
        // Long enough to see the photo going.
        if GroupPhotoDebug.mode != nil { try? await Task.sleep(for: .milliseconds(600)) }
        #endif
        if let jpeg {
            let id = "fixture-group-\(jpeg.count)-\(jpeg.hashValue)"
            let url = FileManager.default.temporaryDirectory.appending(path: "plain-fixture-group-\(id).jpg")
            // Written off the main thread; a picture that could not be written is not shown.
            let written = await Task.detached { (try? jpeg.write(to: url, options: .atomic)) != nil }.value
            guard written else { return .failed(.other) }
            ProfilePhotos.shared.put(ProfilePhotoFile(url: url, id: id), forGroup: conversation.uuidString)
        } else {
            ProfilePhotos.shared.put(nil, forGroup: conversation.uuidString)
        }
        let line = jpeg == nil ? String(localized: "You removed the group photo.") : String(localized: "You changed the group photo.")
        // Several changes in a row are one line, the last.
        if let last = history[conversation]?.last, last.kind == .notice, last.isOwn, [String(localized: "You removed the group photo."), String(localized: "You changed the group photo.")].contains(last.text) {
            history[conversation]?.removeLast()
            if Self.isHiddenOrQuotesHidden(last) { recomputeHiddenHint(for: conversation) }
        }
        appendMessage(ChatMessage(id: UUID(), kind: .notice, sender: me, isOwn: true, text: line, date: Date()), to: conversation)
        return .changed
    }

    public func add(_ people: [UUID], to conversation: UUID) {
        let current = Set(membership[conversation]?.map(\.id) ?? [])
        let added = friends.filter { people.contains($0.id) && !current.contains($0.id) }
        guard !added.isEmpty else { return }
        membership[conversation, default: []].append(contentsOf: added.map { ChatMember(person: $0, isAdmin: false, isMe: false) })
        update(conversation) {
            $0.people.append(contentsOf: added)
            $0.memberCount += added.count
        }
        for person in added { note("You added \(person.name).", in: conversation) }
    }

    public func remove(_ person: UUID, from conversation: UUID) {
        guard let member = membership[conversation]?.first(where: { $0.id == person }) else { return }
        membership[conversation]?.removeAll { $0.id == person }
        update(conversation) {
            $0.people.removeAll { $0.id == person }
            $0.memberCount -= 1
        }
        note("You removed \(member.person.name).", in: conversation)
    }

    public func leave(_ conversation: UUID) {
        delete(conversation)
    }

    /// The account was removed from a group, or it can't be verified, as another device or the
    /// server would make it (tests: a read-only chat drops its draft, review N11).
    func markReadOnly(_ conversation: UUID, reason: ChatReadOnlyReason) {
        update(conversation) {
            $0.isReadOnly = true
            $0.readOnlyReason = reason
        }
    }

    public func acceptKeyChange(of person: UUID, change: ChatKeyChange, in conversation: UUID) {
        for summary in conversations where summary.keyChanged.contains(where: { $0.id == person }) {
            update(summary.id) { $0.keyChanged.removeAll { $0.id == person } }
            guard var messages = history[summary.id] else { continue }
            for index in messages.indices where messages[index].kind == .keyChange && messages[index].sender.id == person {
                messages[index].keyChange?.isPending = false
            }
            // What waited goes; what they sent meanwhile shows, in its place.
            for index in messages.indices where messages[index].isOwn && !messages[index].notDeliveredTo.isEmpty {
                messages[index].notDeliveredTo = []
                if messages[index].delivery == .waitingForAccept { messages[index].delivery = .delivered }
            }
            messages += held[person]?[summary.id] ?? []
            messages.sort { $0.date < $1.date }
            setHistory(messages, for: summary.id)
            refreshSummary(summary.id)
        }
        held[person] = nil
    }

    public func card(for url: URL, textReady: @escaping @MainActor (PostCard) -> Void) async -> PostCard? {
        guard let link = SocialLink(url) else { return nil }
        var card = PostCard(
            url: link.canonicalURL, platform: link.platform, authorName: "Plain Studio", handle: link.handle ?? "plainstudio",
            caption: "A made-up post, as its card shows it before it is sent.", imageAspect: link.isVideoByAddress ? 0.5625 : 1,
            isVideo: link.isVideoByAddress || link.platform == .youtube
        )
        try? await Task.sleep(for: .milliseconds(350))
        guard !Task.isCancelled else { return nil }
        textReady(card)
        let aspect = card.imageAspect ?? 1
        let picture = await Task.detached { FixturePictures.jpeg(index: abs(link.id.hashValue) % 6, aspect: aspect) }.value
        try? await Task.sleep(for: .milliseconds(450))
        guard !Task.isCancelled else { return nil }
        card.imageData = picture
        return card
    }

    // MARK: Scroll (the `scroll` scenario)

    @ObservationIgnored private var scrollPlay: Task<Void, Never>?
    /// The `scrollDeep` scenario: the earlier pages are never let go (`dropEarlier`).
    @ObservationIgnored private var keepsWholeHistory = false
    #if DEBUG
    /// Set once the first own send in `Conversation.longGroup` stops `scrollPlay`
    /// (`scrollQuietAfterSend`), so visibility changes do not restart arrivals.
    @ObservationIgnored private var scrollArrivalsStopped = false

    private func stopScrollArrivalsIfNeeded(in conversation: UUID) {
        guard scenario == .scrollQuietAfterSend, conversation == Conversation.longGroup else { return }
        scrollArrivalsStopped = true
        scrollPlay?.cancel()
        scrollPlay = nil
    }
    #endif

    /// A busy group: while it shows, someone writes every 1.5 s (up to 400 messages), so scrolls
    /// and sends meet messages coming in, and the window slides under them as the store's does.
    private func playScrollArrivals() {
        #if DEBUG
        guard !scrollArrivalsStopped else { return }
        #endif
        let conversation = Conversation.longGroup
        let voices = friends
        let lines = ["Coming?", "Leaving now", "Haha yes", "Look at this view, the whole valley is clear today and you can see the lake."]
        scrollPlay = Task { [weak self] in
            for index in 0..<400 {
                try? await Task.sleep(for: .milliseconds(1500))
                guard let self, !Task.isCancelled, !voices.isEmpty else { return }
                #if DEBUG
                guard !self.scrollArrivalsStopped else { return }
                #endif
                let sender = voices[index % voices.count]
                let message = ChatMessage(id: UUID(), sender: sender, isOwn: false, text: lines[index % lines.count], date: Date())
                self.appendMessage(message, to: conversation)
                self.refreshSummary(conversation)
            }
        }
    }

    private func buildScroll(deep: Bool) {
        let ivy = ChatPerson(id: Self.id(6), name: "Ivy Tran", handle: "ivy")
        let sam = ChatPerson(id: Self.id(5), name: "Sam Okafor", handle: "sam")
        let noor = ChatPerson(id: Self.id(7), name: "Noor Haddad", handle: "noor")
        let leo = ChatPerson(id: Self.id(2), name: "Leo Park", handle: "leo")
        friends = [ivy, sam, noor, leo]
        let people = [ivy, sam, noor, leo]
        let messages = Self.longGroupHistory(count: 3000, me: me, people: people, end: now)
        add(Conversation.longGroup, title: "Trail crew", people: people, group: true, messages: messages, pinned: true)
        setWindow(deep ? messages.count : Self.windowPage, for: Conversation.longGroup)
        conversations.sort { $0.date > $1.date }
    }

    /// A long group's history, oldest first, ending a minute before `end`: five voices, a message
    /// every 7 minutes and two quiet hours after every 25th (a time line), short and long lines, a photo or
    /// two every 13th, a card every 9th, a quote every 11th, reactions every 5th and a mention
    /// every 7th. The same every time, for measures that compare runs.
    static func longGroupHistory(count: Int, me: ChatPerson, people: [ChatPerson], end: Date) -> [ChatMessage] {
        let lines = [
            "On my way", "Did anyone check the weather for Sunday?", "Yes", "Not yet, tonight",
            "That makes sense. I think the second loop is better, because it keeps us off the main road until the bridge and the climb after it is shaded.",
            "Ha", "Okay", "Let me check and get back to you in a bit", "👍", "Where are you?", "Two minutes away",
            "I looked at the map again this morning and the trail after the lake is closed until spring, so we turn back at the hut.",
        ]
        let voices = [me] + people
        let thumbs = (0..<6).map { FixturePictures.jpeg(index: $0, aspect: 1.2, width: 24) }
        var messages: [ChatMessage] = []
        messages.reserveCapacity(count)
        // Two hours of quiet after every 25th message: a time line between them.
        func offset(_ index: Int) -> TimeInterval { 420 * Double(index) + 7200 * Double(index / 25) }
        let start = end.addingTimeInterval(-60 - offset(count))
        for index in 0..<count {
            let sender = voices[(index / 2 + index % 3) % voices.count]
            let own = sender == me
            let messageID = Self.id(200_000 + index)
            let card = index % 9 == 4 ? Self.cards[index / 9 % Self.cards.count] : nil
            var text = card == nil ? lines[index % lines.count] : ""
            var mention: ChatPerson?
            if index % 7 == 3, card == nil {
                mention = people[index % people.count]
                text = "\(mention!.name), " + text
            }
            var message = ChatMessage(
                id: messageID, sender: sender, isOwn: own, text: text, card: card, date: start.addingTimeInterval(offset(index)), delivery: own ? .read : nil
            )
            if index % 13 == 6 {
                let photos = index % 2 == 0 ? 2 : 1
                message.media = (0..<photos).map { item in
                    ChatMedia(id: "\(messageID.uuidString)/\(item)", index: item, kind: .photo, aspect: item == 0 ? 1.2 : 0.75, thumb: thumbs[(index + item) % 6])
                }
                message.text = index % 4 == 0 ? "From the top" : ""
            }
            if let mention { message.mentions = [ChatMention(person: mention.id, handle: mention.handle, range: NSRange(location: 0, length: (mention.name as NSString).length), name: mention.name, isMe: false)] }
            if index % 11 == 5, let quoted = messages.dropLast(2).last { message.quote = ChatQuote(of: quoted) }
            if index % 5 == 2 { message.reactions = [ChatReaction(emoji: "👍", count: 1 + index % 3, isMine: index % 2 == 0)] }
            messages.append(message)
        }
        return messages
    }

    // MARK: Internals

    /// Tests: the whole history, whatever window is read.
    func allMessagesForTests(in conversation: UUID) -> [ChatMessage] { history[conversation] ?? [] }

    /// Tests: who the conversation shows as typing.
    func setTypingForTests(_ people: [ChatPerson], in conversation: UUID) {
        update(conversation) { $0.typing = people }
    }

    /// Tests: a conversation's whole history, as the store would hand it.
    func replaceHistory(_ messages: [ChatMessage], in conversation: UUID) {
        if let previous = history[conversation], !previous.isEmpty {
            let kept = Set(messages.lazy.filter { $0.kind == .message }.map(\.id))
            let removed = previous.compactMap { ($0.kind == .message && !kept.contains($0.id)) ? $0.id : nil }
            if !removed.isEmpty { recordGalleryRemoval(messages: removed, in: conversation) }
        }
        setHistory(messages, for: conversation)
        historyPlaces[conversation] = nil
        refreshSummary(conversation)
    }

    nonisolated private static func isHiddenOrQuotesHidden(_ message: ChatMessage) -> Bool {
        message.isHidden || message.quote?.isHidden == true
    }

    private func visibleSlice(of conversation: UUID) -> ArraySlice<ChatMessage> {
        guard let all = history[conversation] else { return [] }
        let dropped = all.dropFirst(notLoaded(conversation))
        if let limit = windows[conversation], dropped.count > limit { return dropped.suffix(max(0, limit)) }
        return dropped
    }

    private func recomputeHiddenHint(for conversation: UUID) {
        guard history[conversation] != nil else {
            hiddenHint[conversation] = nil
            return
        }
        hiddenHint[conversation] = visibleSlice(of: conversation).contains(where: Self.isHiddenOrQuotesHidden)
    }

    private func setHistory(_ messages: [ChatMessage], for conversation: UUID) {
        history[conversation] = messages
        recomputeHiddenHint(for: conversation)
    }

    /// Appends one message and updates `hiddenHint` in O(1) without walking the history (unless a
    /// hidden message slid out of a windowed conversation).
    private func appendMessage(_ message: ChatMessage, to conversation: UUID, growsWindow: Bool = false) {
        let beforeCount = history[conversation]?.count ?? 0
        let dropped: ChatMessage?
        if growsWindow, let limit = windows[conversation] {
            windows[conversation] = limit + 1
            dropped = nil
        } else if let limit = windows[conversation], limit > 0, beforeCount >= limit {
            dropped = history[conversation]?[beforeCount - limit]
        } else {
            dropped = nil
        }
        history[conversation, default: []].append(message)
        if let limit = windows[conversation], limit <= 0 {
            hiddenHint[conversation] = false
            return
        }
        if Self.isHiddenOrQuotesHidden(message) {
            hiddenHint[conversation] = true
        } else if let current = hiddenHint[conversation] {
            if current, let dropped, Self.isHiddenOrQuotesHidden(dropped) {
                recomputeHiddenHint(for: conversation)
            }
        } else if beforeCount == 0 {
            hiddenHint[conversation] = false
        }
    }

    private func setWindow(_ newLimit: Int, for conversation: UUID) {
        let oldLimit = windows[conversation]
        windows[conversation] = newLimit
        guard let all = history[conversation] else { return }
        let oldStart = oldLimit.map { max(0, all.count - max(0, $0)) } ?? 0
        let newStart = max(0, all.count - max(0, newLimit))
        guard newStart != oldStart else { return }
        if newStart < oldStart {
            if hiddenHint[conversation] == true { return }
            if hiddenHint[conversation] == false {
                if all[newStart..<oldStart].contains(where: Self.isHiddenOrQuotesHidden) {
                    hiddenHint[conversation] = true
                }
            } else {
                recomputeHiddenHint(for: conversation)
            }
        } else {
            if hiddenHint[conversation] == false { return }
            if hiddenHint[conversation] == true {
                if all[oldStart..<newStart].contains(where: Self.isHiddenOrQuotesHidden) {
                    recomputeHiddenHint(for: conversation)
                }
            } else {
                recomputeHiddenHint(for: conversation)
            }
        }
    }

    private func updateHiddenHint(for conversation: UUID, index: Int, becameHidden: Bool) {
        guard let all = history[conversation] else { return }
        let start = windows[conversation].map { max(0, all.count - max(0, $0)) } ?? 0
        guard index >= start else { return }
        if becameHidden {
            hiddenHint[conversation] = true
        } else if hiddenHint[conversation] == true {
            recomputeHiddenHint(for: conversation)
        }
    }

    func update(_ conversation: UUID, _ change: (inout ChatSummary) -> Void) {
        guard let index = conversations.firstIndex(where: { $0.id == conversation }) else { return }
        change(&conversations[index])
    }

    func change(_ message: UUID, in conversation: UUID, _ mutate: (inout ChatMessage) -> Void) {
        guard let index = history[conversation]?.lastIndex(where: { $0.id == message }) else { return }
        let before = Self.isHiddenOrQuotesHidden(history[conversation]![index])
        mutate(&history[conversation]![index])
        let after = Self.isHiddenOrQuotesHidden(history[conversation]![index])
        if before != after { updateHiddenHint(for: conversation, index: index, becameHidden: after) }
        if index == (history[conversation]?.count ?? 0) - 1 {
            refreshSummary(conversation)
        } else {
            // A countdown further up (+5 Min, Cancel) still changes the row.
            let countdown = rowCountdown(conversation)
            if conversations.first(where: { $0.id == conversation })?.countdown != countdown { update(conversation) { $0.countdown = countdown } }
        }
        // An open gallery reads the change (a download, a Hide).
        galleryRevisions[conversation, default: 0] += 1
    }

    private func note(_ text: String, in conversation: UUID) {
        appendMessage(ChatMessage(id: UUID(), kind: .notice, sender: me, isOwn: true, text: text, date: Date()), to: conversation)
    }

    /// The list's row follows the conversation's last message.
    /// The row's countdown: the running one with the latest end, as the engine reads it.
    private func rowCountdown(_ conversation: UUID) -> ChatRowCountdown? {
        let now = Date()
        return (history[conversation] ?? [])
            .compactMap { m in m.countdown.flatMap { $0.isRunning(at: now) ? (m.id, $0) : nil } }
            .max { $0.1.end < $1.1.end }
            .map { ChatRowCountdown(messageID: $0.0, start: $0.1.start, end: $0.1.end) }
    }

    private func refreshSummary(_ conversation: UUID) {
        guard let last = history[conversation]?.last(where: { $0.kind != .notice }) else {
            return update(conversation) {
                $0.preview = ""
                $0.hiddenMessageIDs = []
            }
        }
        update(conversation) { summary in
            summary.preview = Self.preview(last, inGroup: summary.isGroup, hidesMedia: summary.hidesMedia)
            summary.date = last.date
            summary.isWaitingToSend = last.isOwn && last.delivery == .sending
            summary.hasFailed = last.isOwn && last.delivery == .failed
            summary.hiddenMessageIDs = self.windows[conversation] == nil && self.hiddenHint[conversation] == false
                ? []
                : Set((self.history[conversation] ?? []).filter(\.isHidden).map(\.id))
            summary.countdown = self.rowCountdown(conversation)
        }
        // The conversation with the newest message leads the list.
        conversations.sort { $0.date > $1.date }
    }

    /// As the engine's outbox: a chat keeps its order. Only among the last few messages.
    private func uploadsAhead(of message: UUID, in conversation: UUID) -> Bool {
        let recent = (history[conversation] ?? []).suffix(8)
        return recent.prefix { $0.id != message }.contains { transfers[$0.id] != nil && ChatTimeline.uploads($0) }
    }

    private func deliver(_ message: UUID, in conversation: UUID, fails: Bool) {
        Task { [weak self, sendDelay] in
            try? await Task.sleep(for: sendDelay)
            // Photos leave once their upload is done, and what was sent after them waits for them.
            while self?.transfers[message] != nil || self?.uploadsAhead(of: message, in: conversation) == true { try? await Task.sleep(for: .milliseconds(100)) }
            self?.change(message, in: conversation) { $0.delivery = fails ? .failed : .sent }
            guard !fails else { return }
            try? await Task.sleep(for: sendDelay)
            self?.change(message, in: conversation) { if $0.delivery == .sent { $0.delivery = .delivered } }
        }
    }

    nonisolated static func preview(_ message: ChatMessage, inGroup: Bool, hidesMedia: Bool = false) -> String {
        let body: String
        if message.kind == .message, message.isHidden {
            // The list says only what the engine's does (docs/state-rules.md, "Messages: hidden messages").
            body = MessagesWording.hiddenMessage
        } else if hidesMedia, HiddenMessages.carriesMedia(message) {
            body = message.card != nil ? HiddenLines.link : message.file != nil ? HiddenLines.file
                : message.media.allSatisfy { $0.kind == .video } ? HiddenLines.video : HiddenLines.photo
        } else if message.kind == .waiting {
            body = MessagesWording.waitingForMessage
        } else if !message.text.isEmpty {
            body = message.text
        } else if message.card != nil {
            body = MessagesWording.sentALink
        } else if let stand = ChatQuote.stand(for: message) {
            body = stand
        } else {
            body = ""
        }
        if message.isOwn { return MessagesWording.you(body) }
        return inGroup ? "\(message.sender.name): \(body)" : body
    }

    /// A stable id for the made-up world, so a capture and a test can name a conversation.
    nonisolated public static func id(_ number: Int) -> UUID {
        UUID(uuidString: String(format: "00000000-0000-4000-8000-%012d", number)) ?? UUID()
    }

    /// The pictures of the made-up cards, drawn off the main thread and set when they are ready,
    /// as a real card's picture lands after its text.
    private func loadPictures() {
        picturesTask = Task { [weak self] in
            let pictures = await Task.detached { (0..<6).map { FixturePictures.jpeg(index: $0, aspect: FixturePictures.aspects[$0]) } }.value
            guard let self else { return }
            for (conversation, messages) in history {
                var changed = messages
                var any = false
                for index in changed.indices {
                    guard var card = changed[index].card, card.imageAspect != nil, card.imageData == nil, !card.isFallback else { continue }
                    card.imageData = pictures[FixturePictures.index(for: card)]
                    changed[index].card = card
                    any = true
                }
                if any { history[conversation] = changed }
            }
        }
    }
}

// MARK: - The made-up world

extension MessagesFixtureModel {
    /// The conversation ids of the standard world.
    nonisolated public enum Conversation {
        public static let ana = MessagesFixtureModel.id(101)
        public static let runClub = MessagesFixtureModel.id(102)
        public static let leo = MessagesFixtureModel.id(103)
        public static let mia = MessagesFixtureModel.id(104)
        public static let dad = MessagesFixtureModel.id(105)
        /// 1,000 messages with a card every few, for the scroll test.
        public static let long = MessagesFixtureModel.id(106)
        public static let studio = MessagesFixtureModel.id(107)
        /// The delivery scenario's group the user was removed from.
        public static let bookClub = MessagesFixtureModel.id(108)
        /// The pending scenario's request Gabriela has not accepted.
        public static let gabriela = MessagesFixtureModel.id(110)
        /// The scroll scenario's long group.
        public static let longGroup = MessagesFixtureModel.id(111)
        /// The previews scenario's one conversation.
        public static let previews = MessagesFixtureModel.id(111)
        /// The seen scenario's nine-person group.
        public static let trailCrew = MessagesFixtureModel.id(112)
        /// The team scenarios' chat with Plain Team.
        public static let plainTeam = MessagesFixtureModel.id(114)
        /// The countdown scenario's group.
        public static let gameNight = MessagesFixtureModel.id(113)
        /// The countdownSeen scenario's group of three.
        public static let games = MessagesFixtureModel.id(118)
        /// The countdownSeen scenario's DM with Noor and its group of six.
        public static let noorDM = MessagesFixtureModel.id(119)
        public static let boardGames = MessagesFixtureModel.id(120)
    }

    public func team(in conversation: UUID) -> TeamChat? { conversation == Conversation.plainTeam ? teamChat : nil }

    /// A message from Plain Team with a link in it (`-PlainFixtureTeamLink`, and tests).
    func addTeamLink(_ team: ChatPerson, at date: Date, to messages: inout [ChatMessage]) {
        var link = ChatMessage(id: Self.id(1302), sender: team, isOwn: false, text: "More on that here: https://plainbrowser.com/help", date: date)
        link.team = ChatTeamMark(byline: nil, isLocal: false)
        messages.append(link)
    }

    private func buildTeam(_ scenario: Scenario) {
        let team = ChatPerson(id: Self.id(13), name: "Plain Team", handle: "plain.team")
        #if os(iOS)
        // Its picture is the app icon, as the live app's (`PlainTeamPicture`).
        PlainTeamPicture.shared.accountID = team.id
        #endif
        let trusted = scenario != .teamUntrusted
        plainTeamPerson = trusted ? team : nil
        plainTeamID = team.id
        func at(_ minutesAgo: Double) -> Date { now.addingTimeInterval(-minutesAgo * 60) }
        var welcome = ChatMessage(
            id: Self.id(1300), sender: team, isOwn: false,
            text: HelpLine.welcome.fallback,
            date: at(60 * 24)
        )
        welcome.team = trusted ? ChatTeamMark(byline: nil, isLocal: false, notice: TeamChat.readingNotice)
            : ChatTeamMark(byline: .notVerified, isLocal: false)
        var messages = [welcome]
        if !trusted {
            // An automatic line keeps its label whatever the trust; the chat ends with the app's
            // changed-key notice (as `MessagesServiceModel.untrustedNotice`).
            var automatic = ChatMessage(id: Self.id(1310), sender: team, isOwn: false, text: "Plain 1.2 is out: Reader got faster.", date: at(30))
            automatic.team = ChatTeamMark(byline: .automatic, isLocal: false)
            messages.append(automatic)
            var notice = ChatMessage(id: Self.id(1311), kind: .keyChange, sender: team, isOwn: false, text: "", date: at(29))
            notice.keyChange = ChatKeyChange(isPending: false, isQuiet: true, reason: HelpLine.cantReach.fallback)
            messages.append(notice)
        }
        var entries: [TeamEntry] = []
        if scenario == .team {
            entries = [
                TeamEntry(date: at(40), role: .me, text: "can I save my card so I don't type it every time"),
                TeamEntry(
                    date: at(40), role: .assistant,
                    text: "Yes, in Settings › AutoFill. A card stays on this iPhone and asks for Face ID, Touch ID or your passcode each time.",
                    places: [HelpPlace.settingsAutofill.id], layer: 2, ai: true
                ),
                TeamEntry(date: at(30), role: .me, text: "make plain dark"),
                TeamEntry(
                    date: at(30), role: .assistant, text: "Plain's own colors, or websites?",
                    places: [HelpPlace.settingsAppearance.id, HelpPlace.pageAppearance.id], layer: 2, ai: true
                ),
                TeamEntry(date: at(20), role: .me, text: "the page goes blank when I rotate my phone"),
                TeamEntry(
                    date: at(20), role: .assistant, text: "Ah, sorry about that. Want me to pass it to the team?",
                    report: TeamReportDraft(id: "00000000-0000-4000-8000-000000001301", subject: "The page goes blank when I rotate my phone",
                                            words: "the page goes blank when I rotate my phone"),
                    layer: 2, ai: true
                ),
                TeamEntry(date: at(10), role: .me, text: "tell the team the share sheet is slow"),
            ]
            var sent = TeamEntry(
                date: at(10), role: .assistant, text: HelpLine.passOn.fallback,
                report: TeamReportDraft(id: "00000000-0000-4000-8000-000000001302", subject: "Tell the team the share sheet is slow",
                                        words: "tell the team the share sheet is slow")
            )
            sent.reportState = .sent
            entries.append(sent)
            entries.append(TeamEntry(date: at(9.5), role: .assistant, text: HelpLine.sent.fallback))
        }
        let teamArguments = ProcessInfo.processInfo.arguments
        // `-PlainFixtureTeamLines` (team-chat-ui captures): the chat's other lines instead of the
        // answer states above: a place that can't open here, a report on its way, one that did
        // not go, and the day's limit.
        if scenario == .team, teamArguments.contains("-PlainFixtureTeamLines") {
            var sending = TeamEntry(
                date: at(30), role: .assistant, text: HelpLine.passOn.fallback,
                report: TeamReportDraft(id: "00000000-0000-4000-8000-000000001303", subject: "Tabs vanish after a restart",
                                        words: "tabs vanish after a restart")
            )
            sending.reportState = .sending
            var failed = TeamEntry(
                date: at(20), role: .assistant, text: HelpLine.passOn.fallback,
                report: TeamReportDraft(id: "00000000-0000-4000-8000-000000001304", subject: "Reader drops the pictures",
                                        words: "reader drops the pictures")
            )
            failed.reportFailed = true
            entries = [
                TeamEntry(date: at(40), role: .me, text: "where are my downloads"),
                TeamEntry(date: at(40), role: .assistant, text: "In Downloads.", places: [HelpPlace.downloads.id], layer: 2, ai: true),
                TeamEntry(date: at(30), role: .me, text: "tell the team tabs vanish after a restart"),
                sending,
                TeamEntry(date: at(20), role: .me, text: "tell the team reader drops the pictures"),
                failed,
                TeamEntry(date: at(10), role: .me, text: "tell the team the share sheet is slow"),
                TeamEntry(date: at(10), role: .assistant, text: HelpLine.tooMany.fallback),
            ]
        }
        // `-PlainFixtureTeamEmpty` (team-chat-ui captures): a chat opened before its welcome came.
        if teamArguments.contains("-PlainFixtureTeamEmpty") {
            messages = []
            entries = []
        }
        // `-PlainFixtureTeamLink`: Plain Team sent a link, so Info's gallery has Links to show
        // (its heading over them); without it the help chat's gallery is empty.
        if trusted, ProcessInfo.processInfo.arguments.contains("-PlainFixtureTeamLink") { addTeamLink(team, at: at(1), to: &messages) }
        let deviceFacts = TeamDeviceFacts(version: "1.0", build: 2612091530, ios: "27.2", device: "phone-large", lang: "en")
        let deviceModel = "iPhone 17 Pro"
        if scenario == .teamDevice {
            let question = "the video goes black in full screen"
            let details = TeamDeviceDetails(version: deviceFacts.version, build: deviceFacts.build, ios: deviceFacts.ios, model: deviceModel,
                                            device: deviceFacts.device, lang: "en")
            entries = [
                TeamEntry(date: at(20), role: .me, text: question),
                TeamEntry(
                    date: at(20), role: .assistant, text: TeamWording.deviceAsk(.problem, lang: "en"), layer: 2,
                    device: TeamDeviceCard(questionID: "00000000-0000-4000-8000-000000001310", question: question, reason: .problem,
                                           details: details, choice: .declined)
                ),
                TeamEntry(date: at(19.5), role: .assistant, text: "I can't check that without them. Want me to pass it to the team?",
                          layer: 2, ai: true),
            ]
        }
        add(Conversation.plainTeam, title: team.name, people: [team], messages: messages, unread: scenario == .team ? 1 : 0)
        if let index = conversations.firstIndex(where: { $0.id == Conversation.plainTeam }) { conversations[index].isHelpChat = true }
        // A made-up provider id: the app never names a real one (owner, 2026-12-10).
        let provider = "fixture"
        // Plain Team's AI answers in every scenario (owner, 2026-12-17); the untrusted one cannot use it.
        let offer: TeamAssistOffer? = TeamAssistOffer(assist: "on", provider: provider)
        let transport = FixtureTeamTransport(
            trusted: trusted, offer: offer, asksDevice: scenario == .teamDevice, knownAtOpen: scenario != .teamUnknown, offline: scenario == .teamOffline
        )
        // The chats with earlier AI answers had the person's Allow.
        let consent = [.team, .teamDevice, .teamOffline].contains(scenario)
            ? TeamConsent(provider: TeamChat.autoProvider, yes: true, cardVersion: FixedChoices.teamConsentCardVersion, epoch: 1) : nil
        teamChat = TeamChat(
            conversation: Conversation.plainTeam, transport: transport, facts: deviceFacts,
            logURL: nil, entries: entries, consent: consent, model: deviceModel, helpData: { TeamHelpResource.data() }
        )
        // Deleting the chat erases its help log here, as the app's service does: a chat made again
        // is empty.
        emptyTeamChat = { [deviceFacts, deviceModel] in
            let chat = TeamChat(conversation: Conversation.plainTeam, transport: transport, facts: deviceFacts, logURL: nil, entries: [],
                                consent: consent, model: deviceModel, helpData: { TeamHelpResource.data() })
            // Started again after a delete: its welcome came once.
            chat.expectsWelcome = false
            return chat
        }
        #if DEBUG
        let arguments = ProcessInfo.processInfo.arguments
        if let index = arguments.firstIndex(of: "-PlainTeamAnswerDelay"), index + 1 < arguments.count,
           let seconds = Double(arguments[index + 1]) {
            teamChat?.debugAnswerDelay = seconds
        }
        #endif
    }

    /// The previews scenario's links: public posts of every platform a card is built for.
    nonisolated public static let previewLinks: [String] = [
        "https://www.instagram.com/reel/DDmBy_zRria/?igsh=MWQ1ZGUxMzBkMA==",
        "https://www.instagram.com/p/CUyGAcRJBLx/",
        "https://www.instagram.com/natgeo/",
        "https://www.instagram.com/stories/natgeo/",
        "https://www.tiktok.com/@nba/video/7255379108241198378",
        "https://www.youtube.com/watch?v=dQw4w9WgXcQ",
        "https://youtube.com/shorts/tPEE9ZwTmy0?si=share",
        "https://x.com/NASA/status/1383221042504638464",
        "https://www.reddit.com/r/thespikegame/comments/1h8z1kd/enough_setters/",
        "https://www.facebook.com/NASA/",
        "https://www.threads.com/@zuck",
        "https://open.spotify.com/track/4PTG3Z6ehGkBFwjybzWkR8",
        "https://music.apple.com/us/album/never-gonna-give-you-up/1559885420?i=1559885421",
        "https://arstechnica.com/",
    ]

    /// The previews scenario: Mia's conversation, filled as each link's card is built.
    private func buildPreviews() {
        let mia = ChatPerson(id: Self.id(3), name: "Mia Chen", handle: "mia")
        friends = [mia]
        setHistory([], for: Conversation.previews)
        membership[Conversation.previews] = []
        conversations.append(ChatSummary(
            id: Conversation.previews, title: mia.name, isGroup: false, people: [mia], preview: "", date: now
        ))
        picturesTask = Task { [weak self] in
            let builder = CardBuilder()
            for (index, link) in Self.previewLinks.enumerated() {
                guard let url = URL(string: link) else { continue }
                let card = await builder.build(url).card
                guard let self, !Task.isCancelled else { return }
                let own = index % 2 == 0
                self.appendMessage(ChatMessage(
                    id: Self.id(9300 + index), sender: own ? self.me : mia, isOwn: own, text: "", card: card,
                    date: self.now.addingTimeInterval(Double(index) * 60), delivery: own ? .delivered : nil
                ), to: Conversation.previews)
                self.refreshSummary(Conversation.previews)
            }
            guard let self else { return }
            self.appendMessage(ChatMessage(
                id: Self.id(9399), sender: mia, isOwn: false, text: "Previews ready",
                date: self.now.addingTimeInterval(Double(Self.previewLinks.count) * 60)
            ), to: Conversation.previews)
            self.refreshSummary(Conversation.previews)
        }
    }

    private func build() {
        let ana = ChatPerson(id: Self.id(1), name: "Ana Reyes", handle: "ana")
        let leo = ChatPerson(id: Self.id(2), name: "Leo Park", handle: "leo")
        let mia = ChatPerson(id: Self.id(3), name: "Mia Chen", handle: "mia")
        let dad = ChatPerson(id: Self.id(4), name: "Dad", handle: "ramon")
        let sam = ChatPerson(id: Self.id(5), name: "Sam Okafor", handle: "sam")
        let ivy = ChatPerson(id: Self.id(6), name: "Ivy Tran", handle: "ivy")
        let noor = ChatPerson(id: Self.id(7), name: "Noor Haddad", handle: "noor")
        friends = [ana, leo, mia, dad, sam, ivy, noor]
        requested = [ChatPerson(id: Self.id(9), name: "Ben Ortiz", handle: "ben")]
        requestCount = 2

        func at(_ daysAgo: Int, _ hour: Int, _ minute: Int) -> Date {
            let day = Calendar.current.date(byAdding: .day, value: -daysAgo, to: now) ?? now
            return Calendar.current.date(bySettingHour: hour, minute: minute, second: 0, of: day) ?? day
        }
        var counter = 1000
        func next() -> UUID {
            counter += 1
            return Self.id(counter)
        }
        func theirs(_ person: ChatPerson, _ text: String, _ date: Date, card: PostCard? = nil, quote: ChatQuote? = nil,
                    reactions: [ChatReaction] = [], edited: Bool = false) -> ChatMessage {
            ChatMessage(id: next(), sender: person, isOwn: false, text: text, card: card, date: date, quote: quote,
                        reactions: reactions, isEdited: edited)
        }
        func mine(_ text: String, _ date: Date, _ delivery: ChatDelivery = .read, card: PostCard? = nil, quote: ChatQuote? = nil,
                  reactions: [ChatReaction] = [], edited: Bool = false) -> ChatMessage {
            ChatMessage(id: next(), sender: me, isOwn: true, text: text, card: card, date: date, delivery: delivery, quote: quote,
                        reactions: reactions, isEdited: edited,
                        canEdit: !text.isEmpty && delivery != .failed && now.timeIntervalSince(date) < 15 * 60,
                        canUnsend: now.timeIntervalSince(date) < 24 * 3600)
        }

        // Ana: cards of every kind, a reply, reactions, an edit, two unread.
        let reel = Self.cards[0]
        var anaMessages: [ChatMessage] = [
            ChatMessage(id: next(), kind: .notice, sender: ana, isOwn: false, text: "Earlier messages aren't on this iPhone.", date: at(2, 18, 2)),
            theirs(ana, "Are you still coming Saturday?", at(2, 18, 2)),
            mine("Yes. I'll bring the good coffee.", at(2, 18, 5)),
            theirs(ana, "Perfect", at(2, 18, 5), reactions: [ChatReaction(emoji: "❤️", count: 1, isMine: true)]),
            theirs(ana, "", at(1, 20, 14), card: reel),
            theirs(ana, "This is the place I told you about. The light in the afternoon is unreal.", at(1, 20, 14)),
            mine("Okay that looks incredible", at(1, 20, 31), reactions: [ChatReaction(emoji: "😂", count: 1, isMine: false)]),
            mine("", at(1, 20, 32), card: Self.cards[1]),
            mine("Their whole channel is like this", at(1, 20, 32), edited: true),
        ]
        let asked = theirs(ana, "Did you see what they posted this morning?", at(0, 9, 12))
        anaMessages.append(asked)
        anaMessages.append(mine("Not yet, send it", at(0, 9, 30), .read, quote: ChatQuote(of: asked)))
        anaMessages.append(theirs(ana, "", at(0, 9, 38), card: Self.cards[2]))
        anaMessages.append(theirs(ana, "The second half is the good part", at(0, 9, 38)))
        add(Conversation.ana, title: ana.name, people: [ana], messages: anaMessages, unread: 2, pinned: true)

        // Run club: a group the user made.
        let route = theirs(sam, "Route for Sunday. 14k, flat, coffee at the end.", at(0, 8, 2))
        add(
            Conversation.runClub, title: "Run club", people: [sam, ivy, noor, leo], group: true, admin: true,
            messages: [
                ChatMessage(id: next(), kind: .notice, sender: me, isOwn: true, text: "You named the group “Run club”.", date: at(6, 7, 30)),
                ChatMessage(id: next(), kind: .notice, sender: sam, isOwn: false, text: "Sam Okafor added Noor Haddad.", date: at(2, 19, 4)),
                // Three kinds of reaction: the reactions' card's filter (reaction-details).
                theirs(ivy, "Who's in for Sunday?", at(1, 7, 41), reactions: [
                    ChatReaction(emoji: "👍", count: 2, isMine: true, people: [sam]),
                    ChatReaction(emoji: "🔥", count: 1, isMine: false, people: [leo]),
                    ChatReaction(emoji: "❤️", count: 1, isMine: false, people: [noor]),
                ]),
                theirs(noor, "Me, if it isn't raining", at(1, 7, 44)),
                theirs(noor, "Okay even if it is", at(1, 7, 44), reactions: [ChatReaction(emoji: "👍", count: 3, isMine: true)]),
                // Leo's identity change waits for Accept: it has not reached him yet.
                { var m = mine("In.", at(1, 8, 10), .delivered); m.notDeliveredTo = [leo.name]; return m }(),
                route,
                theirs(sam, "", at(0, 8, 3), card: Self.cards[3]),
                theirs(leo, "I'll be late, start without me", at(0, 8, 40), quote: ChatQuote(of: route)),
                // The group's last word is the user's and ten minutes old: its menu offers Edit
                // (own text under 15 minutes), for the Edit shot (`KeyboardCaptureTests`).
                mine("We always do", at(0, 9, 31), .delivered, reactions: [ChatReaction(emoji: "😂", count: 2, isMine: false)]),
            ],
            pinned: true
        )

        add(Conversation.leo, title: leo.name, people: [leo], messages: [
            theirs(leo, "Sending you the recording now", at(0, 7, 15)),
            mine("Thanks. I'll listen on the train.", at(0, 7, 18), .delivered),
        ])

        // Mia: muted, one unread, a message that cannot be opened yet.
        add(Conversation.mia, title: mia.name, people: [mia], messages: [
            mine("Happy birthday!", at(3, 10, 0)),
            theirs(mia, "Thank you!!", at(3, 10, 4)),
            ChatMessage(id: next(), kind: .notice, sender: mia, isOwn: false, text: "Mia added a device.", date: at(1, 16, 0)),
            ChatMessage(id: next(), kind: .waiting, sender: mia, isOwn: false, text: "", date: at(1, 16, 1)),
            theirs(mia, "Look at this one", at(1, 16, 2), card: Self.cards[5]),
        ], unread: 1, mutedUntil: .distantFuture)

        // Dad: the last one failed.
        add(Conversation.dad, title: dad.name, people: [dad], messages: [
            theirs(dad, "Call me when you land", at(4, 21, 12)),
            mine("Landed. Calling in ten.", at(4, 23, 40), .read),
            mine("The printer is on the same Wi-Fi now, try it", at(2, 12, 3), .failed),
        ])

        // A conversation still waiting to leave, with a link that reads as nothing (the fallback).
        add(Conversation.studio, title: "Noor Haddad", people: [noor], messages: [
            theirs(noor, "", at(5, 14, 20), card: Self.cards[4]),
            mine("Can't open it, is it private?", at(5, 14, 26), .sending),
        ])

        // The long one: two voices, short and long lines, a card every eighth message.
        var long: [ChatMessage] = []
        long.reserveCapacity(1000)
        let lines = [
            "On my way", "Did you read the thing I sent?", "Yes", "Not yet, tonight",
            "That makes sense. I think the second option is better, because it keeps the old one working while we move.",
            "Ha", "Okay", "Let me check and get back to you in a bit",
            "I looked at it again this morning and I think we should just ship it. It isn't perfect, and nothing is.",
            "👍", "Where are you?", "Two minutes away",
        ]
        let start = at(40, 9, 0)
        for index in 0..<1000 {
            let own = (index / 3) % 2 == 1
            let date = start.addingTimeInterval(TimeInterval(index) * 3400)
            let card = index % 8 == 5 ? Self.cards[index / 8 % Self.cards.count] : nil
            let text = card == nil ? lines[index % lines.count] : ""
            long.append(own ? mine(text, date, .read, card: card) : theirs(sam, text, date, card: card))
        }
        add(Conversation.long, title: sam.name, people: [sam], messages: long)
        conversations.sort { $0.date > $1.date }
        drafts[Conversation.leo] = "Did you get home ok"
        update(Conversation.leo) { $0.draft = "Did you get home ok" }
    }

    /// The App Store screenshots' world: plain text, reactions and a reply, all delivered.
    private func buildStore() {
        let ana = ChatPerson(id: Self.id(1), name: "Ana Reyes", handle: "ana")
        let leo = ChatPerson(id: Self.id(2), name: "Leo Park", handle: "leo")
        let mia = ChatPerson(id: Self.id(3), name: "Mia Chen", handle: "mia")
        let sam = ChatPerson(id: Self.id(5), name: "Sam Okafor", handle: "sam")
        let ivy = ChatPerson(id: Self.id(6), name: "Ivy Tran", handle: "ivy")
        let noor = ChatPerson(id: Self.id(7), name: "Noor Haddad", handle: "noor")
        func at(_ daysAgo: Int, _ hour: Int, _ minute: Int) -> Date {
            let day = Calendar.current.date(byAdding: .day, value: -daysAgo, to: now) ?? now
            return Calendar.current.date(bySettingHour: hour, minute: minute, second: 0, of: day) ?? day
        }
        var counter = 2000
        func next() -> UUID {
            counter += 1
            return Self.id(counter)
        }
        func theirs(_ person: ChatPerson, _ text: String, _ date: Date, quote: ChatQuote? = nil, reactions: [ChatReaction] = []) -> ChatMessage {
            ChatMessage(id: next(), sender: person, isOwn: false, text: text, date: date, quote: quote, reactions: reactions)
        }
        func mine(_ text: String, _ date: Date, reactions: [ChatReaction] = []) -> ChatMessage {
            ChatMessage(id: next(), sender: me, isOwn: true, text: text, date: date, delivery: .read, reactions: reactions)
        }

        let route = theirs(sam, "Route for Sunday. 14k, flat, coffee at the end.", at(0, 8, 2))
        add(Conversation.runClub, title: "Run club", people: [sam, ivy, noor, leo], group: true, admin: true, messages: [
            ChatMessage(id: next(), kind: .notice, sender: me, isOwn: true, text: String(localized: "You named the group “\("Run club")”."), date: at(6, 7, 30)),
            theirs(ivy, "Who's in for Sunday?", at(1, 7, 41)),
            theirs(noor, "Me, if it isn't raining", at(1, 7, 44)),
            theirs(noor, "Okay even if it is", at(1, 7, 44), reactions: [ChatReaction(emoji: "👍", count: 3, isMine: true)]),
            mine("In.", at(1, 8, 10)),
            route,
            theirs(leo, "I'll be late, start without me", at(0, 8, 40), quote: ChatQuote(of: route)),
            mine("We always do", at(0, 9, 31), reactions: [ChatReaction(emoji: "😂", count: 2, isMine: false)]),
        ], pinned: true)
        add(Conversation.ana, title: ana.name, people: [ana], messages: [
            theirs(ana, "Are you still coming Saturday?", at(1, 18, 2)),
            mine("Yes. I'll bring the good coffee.", at(1, 18, 5)),
            theirs(ana, "Perfect", at(1, 18, 5), reactions: [ChatReaction(emoji: "❤️", count: 1, isMine: true)]),
            theirs(ana, "Found the recipe. Bringing dessert too", at(0, 9, 12)),
        ], unread: 1, pinned: true)
        add(Conversation.leo, title: leo.name, people: [leo], messages: [
            theirs(leo, "Thanks for dinner last night", at(0, 7, 15)),
            mine("Anytime. Same place next week?", at(0, 7, 18)),
        ])
        add(Conversation.mia, title: mia.name, people: [mia], messages: [
            mine("Happy birthday!", at(1, 10, 0)),
            theirs(mia, "Thank you!! Dinner Friday?", at(1, 10, 4)),
        ])
        add(Conversation.long, title: ivy.name, people: [ivy], messages: [
            theirs(ivy, "That article you sent was great", at(2, 21, 12)),
            mine("Right? Saved it to read again", at(2, 21, 30)),
        ])
        add(Conversation.studio, title: noor.name, people: [noor], messages: [
            mine("See you at the market", at(3, 11, 0)),
            theirs(noor, "Two minutes away", at(3, 11, 6)),
        ])
        conversations.sort { $0.date > $1.date }
        friends = [ana, leo, mia, sam, ivy, noor]
        requestCount = 0
    }

    /// The delivery scenario's extras, over the standard world.
    private func buildDelivery() {
        let ivy = ChatPerson(id: Self.id(6), name: "Ivy Tran", handle: "ivy")
        let noor = ChatPerson(id: Self.id(7), name: "Noor Haddad", handle: "noor")
        let day = Calendar.current.date(byAdding: .minute, value: -12, to: now) ?? now
        // A group an admin removed the user from: the history stays, the composer says why.
        add(Conversation.bookClub, title: "Book club", people: [ivy, noor], group: true, messages: [
            ChatMessage(id: Self.id(9001), kind: .notice, sender: ivy, isOwn: false, text: String(localized: "\(ivy.name) created the group."), date: day.addingTimeInterval(-3600)),
            ChatMessage(id: Self.id(9002), sender: noor, isOwn: false, text: "Next one is the lighthouse book", date: day.addingTimeInterval(-1800)),
            ChatMessage(id: Self.id(9003), kind: .notice, sender: noor, isOwn: false, text: String(localized: "\(noor.name) left the group."), date: day.addingTimeInterval(-600)),
            ChatMessage(id: Self.id(9004), kind: .notice, sender: ivy, isOwn: false, text: String(localized: "\(ivy.name) removed you."), date: day),
        ])
        update(Conversation.bookClub) {
            $0.isReadOnly = true
            $0.readOnlyReason = .removed
        }
        conversations.sort { $0.date > $1.date }
        // Drafts at the limit's edge: one with a little room left, one past it.
        let sentence = "The light in the afternoon is unreal and I keep thinking about it. "
        let near = String(String(repeating: sentence, count: 60).prefix(MessagesTextLimit.scalars - 120))
        let over = String(String(repeating: sentence, count: 61).prefix(MessagesTextLimit.scalars + 24))
        drafts[Conversation.leo] = near
        update(Conversation.leo) { $0.draft = near }
        drafts[Conversation.dad] = over
        update(Conversation.dad) { $0.draft = over }
    }

    /// The pending scenario's extras, over the standard world: Gabriela, asked and not accepted.
    private func buildPending() {
        let gabriela = ChatPerson(id: Self.id(11), name: "Gabriela Hernández", handle: "gabriela")
        requested.append(gabriela)
        let start = now.addingTimeInterval(-9 * 60)
        // The request's one message: a link's card, with its picture (owner, 2026-12-07).
        var trail = PostCard(
            url: URL(string: "https://www.alltrails.com/trail/us/california/mist-trail")!, platform: nil, authorName: nil,
            title: "Mist Trail to Vernal Fall", imageAspect: 1.5
        )
        trail.imageData = FixturePictures.jpeg(index: 2, aspect: 1.5)
        let link = ChatMessage(
            id: Self.id(9201), sender: me, isOwn: true, text: "The trail I told you about",
            card: trail,
            date: start, delivery: .delivered
        )
        let text = ChatMessage(
            id: Self.id(9202), sender: me, isOwn: true, text: "Are you free Saturday morning?", date: start.addingTimeInterval(60),
            delivery: .waitingForAccept, canEdit: true, canUnsend: true
        )
        var photo = ChatMessage(
            id: Self.id(9203), sender: me, isOwn: true, text: "", date: start.addingTimeInterval(120), delivery: .waitingForAccept, canUnsend: true
        )
        photo.media = [
            ChatMedia(
                id: "\(photo.id.uuidString)/0", index: 0, kind: .photo, aspect: 1.5,
                thumb: FixturePictures.jpeg(index: 2, aspect: 1.5, width: 24)
            ),
        ]
        setHistory([link, text, photo], for: Conversation.gabriela)
        var summary = ChatSummary(
            id: Conversation.gabriela, title: gabriela.name, isGroup: false, people: [gabriela], preview: "", date: photo.date
        )
        summary.isWaitingForAccept = true
        conversations.append(summary)
        membership[Conversation.gabriela] = []
        refreshSummary(Conversation.gabriela)
    }

    /// The key change scenario's extras, over the standard world.
    private func buildKeyChange() {
        let leo = ChatPerson(id: Self.id(2), name: "Leo Park", handle: "leo")
        let dad = ChatPerson(id: Self.id(4), name: "Dad", handle: "ramon")
        let morning = Calendar.current.date(bySettingHour: 9, minute: 2, second: 0, of: now) ?? now
        func keyRow(_ id: Int, _ person: ChatPerson, _ date: Date, pending: Bool, quiet: Bool = false) -> ChatMessage {
            var row = ChatMessage(id: Self.id(id), kind: .keyChange, sender: person, isOwn: false, text: "", date: date)
            row.keyChange = ChatKeyChange(isPending: pending, isQuiet: quiet)
            return row
        }
        // Leo's DM (a friend the user verified): the change, then the user's message that waits
        // for Accept.
        appendMessage(keyRow(9101, leo, morning, pending: true), to: Conversation.leo)
        var waiting = ChatMessage(
            id: Self.id(9102), sender: me, isOwn: true, text: "Did you get home ok", date: morning.addingTimeInterval(240),
            delivery: .waitingForAccept
        )
        waiting.notDeliveredTo = [leo.name]
        appendMessage(waiting, to: Conversation.leo)
        drafts[Conversation.leo] = nil
        update(Conversation.leo) {
            $0.draft = nil
            $0.keyChanged = [leo]
        }
        held[leo.id] = [Conversation.leo: [
            ChatMessage(id: Self.id(9103), sender: leo, isOwn: false, text: "New phone! Same me.", date: morning.addingTimeInterval(120)),
        ]]
        // Run club: the same change, as a row among the group's messages.
        // What Leo sent there since waits for Accept too.
        if var group = history[Conversation.runClub], let index = group.firstIndex(where: { $0.text == "In." }) {
            group.insert(keyRow(9104, leo, group[index].date.addingTimeInterval(-60), pending: true), at: index)
            let late = group.filter { $0.sender.id == leo.id && !$0.isOwn && $0.kind == .message }
            group.removeAll { $0.sender.id == leo.id && !$0.isOwn && $0.kind == .message }
            setHistory(group, for: Conversation.runClub)
            held[leo.id]?[Conversation.runClub] = late
        }
        update(Conversation.runClub) { $0.keyChanged = [leo] }
        // Dad, whom nobody verified, got a new phone: his key was taken by itself, and the chat
        // says so quietly ("hold only verified friends").
        if var chat = history[Conversation.dad], chat.count >= 2 {
            chat.insert(keyRow(9105, dad, chat[1].date.addingTimeInterval(-600), pending: false, quiet: true), at: 1)
            setHistory(chat, for: Conversation.dad)
        }
        refreshSummary(Conversation.leo)
    }

    /// The crowd scenario's extras, over the standard world: fourteen more friends, each with a
    /// chat a little older than the last, and a group of four.
    private func buildCrowd() {
        let names = [
            ("Lucía Fernández", "lucia"), ("Tomás Okonkwo-Bright", "tomas"), ("Hana Sato", "hana"), ("Omar Haddad", "omar"),
            ("Grace Liu", "grace"), ("Pedro Alvarez", "pedro.a"), ("Zoe Martin", "zoe"), ("Kofi Mensah", "kofi"),
            ("Ines Duarte", "ines"), ("Max Weber", "maxw"), ("Priya Raman", "priya"), ("Jon", "jon.k"),
            ("Alexandria Montgomery", "alexandria"), ("Bea", "bea"),
        ]
        let people = names.enumerated().map { ChatPerson(id: Self.id(20 + $0.offset), name: $0.element.0, handle: $0.element.1) }
        friends += people
        for (index, person) in people.enumerated() {
            let date = Calendar.current.date(byAdding: .hour, value: -(30 + index * 7), to: now) ?? now
            add(Self.id(200 + index), title: person.name, people: [person], messages: [
                ChatMessage(id: Self.id(9200 + index), sender: person, isOwn: false, text: "See you there", date: date),
            ])
        }
        let date = Calendar.current.date(byAdding: .hour, value: -40, to: now) ?? now
        add(Self.id(230), title: "Saturday football", people: Array(people.prefix(4)), group: true, messages: [
            ChatMessage(id: Self.id(9230), sender: people[1], isOwn: false, text: "Pitch 3 again?", date: date),
        ])
        conversations.sort { $0.date > $1.date }
    }

    func add(
        _ id: UUID, title: String, people: [ChatPerson], group: Bool = false, admin: Bool = false, messages: [ChatMessage],
        unread: Int = 0, pinned: Bool = false, mutedUntil: Date? = nil
    ) {
        setHistory(messages, for: id)
        membership[id] = [ChatMember(person: me, isAdmin: admin, isMe: true)]
            + people.map { ChatMember(person: $0, isAdmin: false, isMe: false) }
        let last = messages.last { $0.kind != .notice }
        conversations.append(ChatSummary(
            id: id, title: title, isGroup: group, people: people, preview: last.map { Self.preview($0, inGroup: group) } ?? "",
            date: last?.date ?? now, unreadCount: unread, mutedUntil: mutedUntil, isPinned: pinned,
            isWaitingToSend: last?.delivery == .sending, hasFailed: last?.delivery == .failed
        ))
        if let countdown = rowCountdown(id) { update(id) { $0.countdown = countdown } }
    }

    /// The made-up posts: a reel, a YouTube video, a TikTok, an X post with no picture, a link
    /// nothing could be read from, and a square photo.
    nonisolated static let cards: [PostCard] = [
        PostCard(
            url: URL(string: "https://www.instagram.com/reel/DAbc123xyz/")!, platform: .instagram, authorName: "Casa Lumen",
            handle: "casalumen", caption: "Golden hour on the terrace. Open Thursday to Sunday, no bookings, bring friends.",
            imageAspect: 0.8, isVideo: true, durationSeconds: 34
        ),
        PostCard(
            url: URL(string: "https://www.youtube.com/watch?v=dQw4w9WgXcQ")!, platform: .youtube, authorName: "Field Notes",
            title: "Building a cabin by hand, part 4: the roof goes on", imageAspect: 16.0 / 9.0, isVideo: true, durationSeconds: 1126
        ),
        PostCard(
            url: URL(string: "https://www.tiktok.com/@marlo.cooks/video/7301234567890123456")!, platform: .tiktok,
            authorName: "Marlo Cooks", handle: "marlo.cooks", caption: "Three ingredients, ten minutes, no oven. You have no excuse.",
            imageAspect: 0.5625, isVideo: true, durationSeconds: 58
        ),
        PostCard(
            url: URL(string: "https://x.com/cityrunners/status/1790000000000000001")!, platform: .x, authorName: "City Runners",
            handle: "cityrunners", caption: "Sunday long run moves to the river path while the bridge is closed. Same time, same coffee."
        ),
        PostCard(url: URL(string: "https://www.instagram.com/p/CPrivate000/")!, platform: .instagram),
        squareCard,
    ]

    /// The square photo's card. `-PlainFixturePost <address>` (captures and UI tests of the post
    /// viewer) gives it a real post's address, so its tap opens something that plays, or the
    /// local test server's stand-in for one (`http`, isolated test runs only, with
    /// `-PlainPostViewTestSite`).
    private nonisolated static let squareCard: PostCard = {
        let arguments = ProcessInfo.processInfo.arguments
        var url = URL(string: "https://www.instagram.com/p/DSquare4567/")!
        if let index = arguments.firstIndex(of: "-PlainFixturePost"), index + 1 < arguments.count,
           let asked = URL(string: arguments[index + 1]), asked.scheme == "https" || (asked.scheme == "http" && TestIsolation.isActive) {
            url = asked
        }
        return PostCard(
            url: url, platform: SocialLink(url)?.platform, authorName: "Ivy Tran", handle: "ivy.tran",
            caption: "Found this little guy on the trail.", imageAspect: 1
        )
    }()
}

/// The made-up cards' pictures: soft two-color washes with a sun, drawn once.
nonisolated enum FixturePictures {
    static let aspects: [Double] = [0.8, 16.0 / 9.0, 0.5625, 1, 1, 1]

    static func index(for card: PostCard) -> Int {
        MessagesFixtureModel.cards.firstIndex { $0.url == card.url } ?? 0
    }

    private static let washes: [(UInt32, UInt32, UInt32)] = [
        (0xFFC08E, 0xFF6E5E, 0xFFF6E6), (0x3F86FF, 0x121552, 0x9CFFE8), (0x33DBC7, 0x16344A, 0xFFF6E6),
        (0xFFB096, 0x3A2FCF, 0xFFF8E8), (0xDCE5EC, 0x0A2133, 0xFFC08E), (0x9CFFE8, 0x2973FF, 0xFFF6E6),
    ]

    static func jpeg(index: Int, aspect: Double, width: Int = 480) -> Data? {
        let height = Int(Double(width) / max(aspect, 0.3))
        let space = CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        let wash = washes[index % washes.count]
        func color(_ rgb: UInt32) -> CGColor {
            CGColor(red: CGFloat((rgb >> 16) & 0xFF) / 255, green: CGFloat((rgb >> 8) & 0xFF) / 255, blue: CGFloat(rgb & 0xFF) / 255, alpha: 1)
        }
        if let gradient = CGGradient(colorsSpace: space, colors: [color(wash.1), color(wash.0)] as CFArray, locations: [0, 1]) {
            context.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: CGFloat(width) * 0.3, y: CGFloat(height)), options: [])
        }
        let sun = CGFloat(width) * 0.22
        context.setFillColor(color(wash.2).copy(alpha: 0.9) ?? color(wash.2))
        context.fillEllipse(in: CGRect(x: CGFloat(width) * 0.6, y: CGFloat(height) * 0.58, width: sun, height: sun))
        context.setFillColor(color(wash.1).copy(alpha: 0.55) ?? color(wash.1))
        context.move(to: CGPoint(x: 0, y: 0))
        context.addLine(to: CGPoint(x: 0, y: CGFloat(height) * 0.28))
        context.addCurve(
            to: CGPoint(x: CGFloat(width), y: CGFloat(height) * 0.2),
            control1: CGPoint(x: CGFloat(width) * 0.35, y: CGFloat(height) * 0.42),
            control2: CGPoint(x: CGFloat(width) * 0.7, y: CGFloat(height) * 0.08)
        )
        context.addLine(to: CGPoint(x: CGFloat(width), y: 0))
        context.closePath()
        context.fillPath()
        guard let image = context.makeImage() else { return nil }
        let out = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        return CGImageDestinationFinalize(destination) ? out as Data : nil
    }
}

// MARK: - Photos, videos and files (media-ui lane)

extension MessagesFixtureModel {
    nonisolated public enum MediaConversation {
        /// Ivy: one of every photo, video and file state.
        public static let ivy = MessagesFixtureModel.id(201)
        /// Forty photo messages, for the scroll test.
        public static let photos = MessagesFixtureModel.id(202)
    }

    private func buildMedia() {
        let ivy = ChatPerson(id: Self.id(6), name: "Ivy Tran", handle: "ivy")
        let sam = ChatPerson(id: Self.id(5), name: "Sam Okafor", handle: "sam")
        friends = [ivy, sam]
        func at(_ minutesAgo: Int) -> Date { now.addingTimeInterval(TimeInterval(-minutesAgo * 60)) }
        var counter = 2000
        func next() -> UUID {
            counter += 1
            return Self.id(counter)
        }
        func item(_ id: UUID, _ index: Int, _ kind: ChatMedia.Kind, aspect: Double, state: ChatMedia.State = .ready, seconds: Double? = nil) -> ChatMedia {
            ChatMedia(
                id: "\(id.uuidString)/\(index)", index: index, kind: kind, aspect: aspect,
                thumb: FixturePictures.jpeg(index: (index + Int(id.uuid.15)) % 6, aspect: aspect, width: 24), durationSeconds: seconds, state: state
            )
        }
        func theirs(_ text: String, _ date: Date, media: (UUID) -> [ChatMedia] = { _ in [] }, file: ChatFile? = nil) -> ChatMessage {
            let id = next()
            var m = ChatMessage(id: id, sender: ivy, isOwn: false, text: text, date: date)
            m.media = media(id)
            m.file = file
            return m
        }
        func mine(_ text: String, _ date: Date, _ delivery: ChatDelivery = .read, media: (UUID) -> [ChatMedia] = { _ in [] }, file: ChatFile? = nil) -> ChatMessage {
            let id = next()
            var m = ChatMessage(id: id, sender: me, isOwn: true, text: text, date: date, delivery: delivery, canEdit: false, canUnsend: false)
            m.media = media(id)
            m.file = file
            return m
        }
        var edited = mine("See you at 9 at the trailhead", at(70))
        edited.isEdited = true
        edited.editHistory = ["See you at 8", "See you at 8:30 at the trailhead"]
        var uploading = mine("", at(1), .sending) { [item($0, 0, .photo, aspect: 0.75)] }
        uploading.canUnsend = true
        let messages: [ChatMessage] = [
            theirs("Trail this morning", at(240)) { [item($0, 0, .photo, aspect: 1.5)] },
            mine("", at(236)) { id in (0..<4).map { item(id, $0, .photo, aspect: [0.75, 1.33, 1, 0.8][$0]) } },
            mine("The view from the top", at(236)),
            theirs("", at(200)) { [item($0, 0, .video, aspect: 16.0 / 9.0, seconds: 34)] },
            theirs("", at(190), file: ChatFile(name: "Trail map.pdf", mimeType: "application/pdf", byteSize: 2_480_000)),
            theirs("Results from Saturday", at(185), file: ChatFile(name: "Race results.xlsx", mimeType: "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet", byteSize: 48_200, state: .remote)),
            theirs("", at(180)) { [item($0, 0, .video, aspect: 0.5625, state: .remote, seconds: 62)] },
            theirs("", at(150)) { [item($0, 0, .photo, aspect: 1, state: .unavailable)] },
            edited,
            ChatMessage(id: next(), kind: .notice, sender: ivy, isOwn: false, text: String(localized: "\(ivy.name) unsent a message."), date: at(30)),
            theirs("Send me the group shot?", at(5)),
            uploading,
        ]
        add(MediaConversation.ivy, title: ivy.name, people: [ivy], messages: messages, pinned: true)
        transfers[uploading.id] = 0.42

        // The photo dump: forty messages of one to four photos, every eighth a video.
        var dump: [ChatMessage] = []
        for index in 0..<40 {
            let own = index % 3 == 1
            let date = at(60 * 24 * 3 - index * 30)
            let count = [1, 1, 2, 4, 1, 3][index % 6]
            let media: (UUID) -> [ChatMedia] = { id in
                (0..<count).map { item(id, $0, index % 8 == 5 && $0 == 0 ? .video : .photo, aspect: [0.75, 1.5, 1, 0.5625, 1.33][(index + $0) % 5], seconds: 12) }
            }
            let id = next()
            var m = ChatMessage(id: id, sender: own ? me : sam, isOwn: own, text: index % 5 == 2 ? "Look at this one" : "", date: date, delivery: own ? .read : nil)
            m.media = media(id)
            dump.append(m)
        }
        add(MediaConversation.photos, title: sam.name, people: [sam], messages: dump)
        conversations.sort { $0.date > $1.date }
        loadMediaFiles()
    }

    /// Ivy's conversation hides its media, and two of its texts (one hers, one the user's) are
    /// marked hidden: what the hidden-media captures and UI tests open.
    private func buildHidden() {
        update(MediaConversation.ivy) { $0.hidesMedia = true }
        guard var messages = history[MediaConversation.ivy] else { return }
        if let index = messages.firstIndex(where: { $0.text == "Send me the group shot?" }) {
            messages[index].isHidden = true
        }
        if let index = messages.firstIndex(where: { $0.text == "The view from the top" }) {
            messages[index].isHidden = true
        }
        // `-PlainHiddenLongHistory`: twenty-four older hidden texts before the rest, so the history
        // is long enough on every screen to scroll a cover past its top edge (the cut-cover UI
        // test; on the Duo's inner screen in landscape the history was too short, 2026-12-11).
        if ProcessInfo.processInfo.arguments.contains("-PlainHiddenLongHistory"), let ivy = friends.first(where: { $0.id == Self.id(6) }) {
            let start = (messages.map(\.date).min() ?? now).addingTimeInterval(-3_600)
            let older: [ChatMessage] = (0..<24).map { i in
                let own = i % 2 == 1
                var m = ChatMessage(
                    id: Self.id(2700 + i), sender: own ? me : ivy, isOwn: own,
                    text: "Earlier message \(i + 1)", date: start.addingTimeInterval(TimeInterval((i - 24) * 60))
                )
                m.isHidden = true
                return m
            }
            messages = older + messages
        }
        setHistory(messages, for: MediaConversation.ivy)
        refreshSummary(MediaConversation.ivy)
    }

    /// The made-up photos, the video and a document, written off the main thread, then put on
    /// their messages.
    private func loadMediaFiles() {
        let wanted: [(conversation: UUID, message: UUID, item: ChatMedia)] = history.flatMap { conversation, messages in
            messages.flatMap { message in
                message.media.filter { $0.state != .remote && $0.state != .unavailable }.map { (conversation: conversation, message: message.id, item: $0) }
            }
        }
        let documents = history.flatMap { conversation, messages in
            messages.compactMap { m in m.file.flatMap { $0.state == .ready ? (conversation, m.id, $0.name) : nil } }
        }
        picturesTask = Task { [weak self] in
            let written = await Task.detached(priority: .userInitiated) { () -> [String: URL] in
                var out: [String: URL] = [:]
                var video: URL?
                for (_, _, item) in wanted {
                    if item.kind == .video {
                        if video == nil { video = await FixtureMedia.video() }
                        out[item.id] = video
                    } else {
                        out[item.id] = FixtureMedia.photo(seed: abs(item.id.hashValue) % 6, aspect: item.aspect, name: item.id)
                    }
                }
                return out
            }.value
            let files = await Task.detached { documents.map { ($0.0, $0.1, FixtureMedia.document(named: $0.2)) } }.value
            guard let self else { return }
            for (conversation, var messages) in self.history {
                var changed = false
                for index in messages.indices where !messages[index].media.isEmpty {
                    for m in messages[index].media.indices {
                        if let url = written[messages[index].media[m].id] {
                            messages[index].media[m].file = url
                            changed = true
                        }
                    }
                }
                for (c, message, url) in files where c == conversation {
                    if let index = messages.firstIndex(where: { $0.id == message }) {
                        messages[index].file?.file = url
                        changed = true
                    }
                }
                if changed { self.history[conversation] = messages }
            }
        }
    }
}

/// The made-up media's files, in a folder of the run's temporary directory.
nonisolated enum FixtureMedia {
    static var folder: URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "MessagesFixtureMedia", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static func photo(seed: Int, aspect: Double, name: String) -> URL? {
        let url = folder.appending(path: name.replacingOccurrences(of: "/", with: "-") + ".jpg")
        if FileManager.default.fileExists(atPath: url.path) { return url }
        guard let data = FixturePictures.jpeg(index: seed, aspect: aspect, width: 1200), (try? data.write(to: url)) != nil else { return nil }
        return url
    }

    /// A one-page PDF (or a small file of the name's kind) saying what it is.
    static func document(named name: String) -> URL? {
        let url = folder.appending(path: name)
        if FileManager.default.fileExists(atPath: url.path) { return url }
        guard (name as NSString).pathExtension.lowercased() == "pdf" else {
            return (try? Data("A made-up file: \(name)\n".utf8).write(to: url)) == nil ? nil : url
        }
        var box = CGRect(x: 0, y: 0, width: 612, height: 792)
        guard let context = CGContext(url as CFURL, mediaBox: &box, nil) else { return nil }
        context.beginPDFPage(nil)
        context.setFillColor(CGColor(red: 0.2, green: 0.55, blue: 0.95, alpha: 1))
        context.fill(CGRect(x: 72, y: 600, width: 468, height: 120))
        context.setStrokeColor(CGColor(gray: 0.3, alpha: 1))
        context.setLineWidth(4)
        context.move(to: CGPoint(x: 90, y: 200))
        context.addCurve(to: CGPoint(x: 520, y: 520), control1: CGPoint(x: 200, y: 520), control2: CGPoint(x: 400, y: 160))
        context.strokePath()
        context.endPDFPage()
        context.closePDF()
        return url
    }

    /// Ten seconds of a sun crossing a wash, H.264 in MP4, so a video plays in the viewer.
    static func video(upright: Bool = false) async -> URL? {
        let url = folder.appending(path: upright ? "trail-upright.mp4" : "trail.mp4")
        if FileManager.default.fileExists(atPath: url.path) { return url }
        // Written beside its place: another caller never reads a half-written one.
        let draft = folder.appending(path: "\(UUID().uuidString).mp4")
        guard let writer = try? AVAssetWriter(outputURL: draft, fileType: .mp4) else { return nil }
        let width = upright ? 360 : 640, height = upright ? 640 : 360
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32ARGB, kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
        ])
        writer.add(input)
        guard writer.startWriting() else { return nil }
        writer.startSession(atSourceTime: .zero)
        for frame in 0..<150 {
            while !input.isReadyForMoreMediaData { try? await Task.sleep(for: .milliseconds(5)) }
            var buffer: CVPixelBuffer?
            CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32ARGB, nil, &buffer)
            guard let buffer else { continue }
            CVPixelBufferLockBaseAddress(buffer, [])
            if let context = CGContext(
                data: CVPixelBufferGetBaseAddress(buffer), width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue
            ) {
                context.setFillColor(CGColor(red: 0.07, green: 0.2, blue: 0.3, alpha: 1))
                context.fill(CGRect(x: 0, y: 0, width: width, height: height))
                context.setFillColor(CGColor(red: 1, green: 0.75, blue: 0.55, alpha: 1))
                let x = CGFloat(frame) / 150 * CGFloat(width - 120) + 30
                context.fillEllipse(in: CGRect(x: x, y: 120, width: 90, height: 90))
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 15))
        }
        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else { return nil }
        if (try? FileManager.default.moveItem(at: draft, to: url)) == nil { try? FileManager.default.removeItem(at: draft) }
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }
}
