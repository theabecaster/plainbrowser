#if canImport(UIKit)
import BrowserCore
import FeatureUI
import Foundation
import Messages
import MessagesCore
import Observation
import PerfSignposts
import UniformTypeIdentifiers

/// `MessagesService` as the Messages interface reads it (`FeatureUI.MessagesUIModel`): the one
/// place the interface's types meet the engine's. Ids are lowercase UUID strings on the engine's
/// side and `UUID`s on the interface's. What the engine does not have yet is kept here, on the
/// device, or left out through `capabilities`:
///
/// - pins and "marked unread" belong to the account (the engine keeps them in its settings
///   record, so every device shows the same);
/// - a group's members are read from the engine when its conversation or info shows, and kept
///   here for the screens' synchronous reads.
@Observable
final class MessagesServiceModel: MessagesUIModel {
    @ObservationIgnored let service: MessagesService
    /// The conversations whose history is on screen (or was read): the engine keeps a thread
    /// alive only while something holds it.
    @ObservationIgnored private var threads: [UUID: MessagesThread] = [:]
    /// Each thread's last window and its bubbles' messages: a screen asks again on every change of
    /// the model (someone typing, another chat's message), and the window is the same array then,
    /// so its messages are not made again (chat-send-scroll lane: 4 ms at 3,000, Debug).
    /// Also each item's message in the items' order (nil: not a bubble), so a window that slid or
    /// changed converts only the items that are new or changed: they are matched by place, from
    /// where the last window's first item went, with no hashing (chat-send-scroll lane: a message
    /// that comes in costs the main thread what it changed, not the 3,000 messages read).
    @ObservationIgnored private var converted: [UUID: Kept] = [:]
    /// A window's conversion kept for the next read, with the newest join or leave line in it
    /// (`members(of:)`) and the latest end of any running countdown in it, found with the
    /// conversion: off the main actor for a read.
    private typealias Kept = (
        items: [MessageItem], messages: [ChatMessage], each: [ChatMessage?], anyHidden: Bool?, memberChange: String?, runningCountdown: RunningInWindow?,
        /// The off-main conversion this window was (nil: made here): `Converted.changed(since:)`.
        window: Converted.Window?
    )
    /// Whether the history last returned holds a hidden message or quote, when known from the read
    /// (`holdsHidden(in:)`).
    @ObservationIgnored private var hiddenHint: [UUID: Bool] = [:]
    /// Each conversation's history as `messages(in:)` returned it: a revision per new window, the
    /// ids that may have changed at each (nil: not known), and whether the last return was the
    /// window as converted (no marks ahead, no Plain Team changes): `messageChanges(in:since:)`.
    @ObservationIgnored private var messageLog: [UUID: MessageLog] = [:]
    private struct MessageLog {
        var revision = 0
        /// The revision before this one, and what may have changed from it to this one.
        var previous: Int?
        var changed: [UUID]?
        var plain = false
    }
    /// Revisions count across every conversation, so a chat reopened never repeats one.
    @ObservationIgnored private var nextRevision = 0
    @ObservationIgnored private let builder = CardBuilder()
    @ObservationIgnored let defaults: UserDefaults
    /// Members by group, as last read from the engine.
    private var memberLists: [UUID: [ChatMember]] = [:]
    @ObservationIgnored private var memberLoads: Set<UUID> = []
    @ObservationIgnored private var drafts: [UUID: String] = [:]
    /// Wall-clock end of any non-void countdown currently running in each chat (any sender,
    /// including this device's own provisional send; owner, 2026-12-14).
    private var runningCountdowns: [UUID: RunningInWindow] = [:]
    /// Chats whose `runningCountdowns` is the store's answer for the chat as it is now (none
    /// running included): only until it lands does the loaded window's end stand in.
    private var countdownStateSettled: Set<UUID> = []
    /// Moves when a running countdown's expiry timer fires, waking composer observers.
    private var countdownClockTick = 0
    /// Per-chat `messageChangeCount` as of the last countdown-state refresh.
    @ObservationIgnored private var countdownRefreshChanges: [UUID: Int] = [:]
    /// Monotonic per-chat generation so an older store read never overwrites a newer optimistic send.
    @ObservationIgnored private var countdownStateGeneration: [UUID: Int] = [:]
    /// One-shot per-chat timers that re-evaluate `countdownStart(in:)` once a running countdown ends.
    @ObservationIgnored private var countdownEndTimers: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var countdownEndTimerDates: [UUID: Date] = [:]
    /// Last expired `runningCountdowns` end we already kicked a store refresh for.
    @ObservationIgnored private var countdownExpiredRefreshed: [UUID: Date] = [:]
    /// The wall clock the countdown start state reads, and the wait of its end timer. Tests move
    /// both themselves: a countdown that ends "in a quarter second" ended before a loaded Mac
    /// looked (FLAKY in the merge gate of 2026-12-15).
    @ObservationIgnored var countdownNow: @MainActor () -> Date = { Date() }
    @ObservationIgnored var countdownWait: @MainActor (TimeInterval) async -> Void = { try? await Task.sleep(for: .seconds($0)) }
    @ObservationIgnored private var draftMentionList: [UUID: [ChatComposerMention]] = [:]
    private(set) var failure: ChatFailure?
    /// Plain Team's help chats by conversation and the account they belong to (design §2), made
    /// the first time one opens.
    @ObservationIgnored var teamChats: [UUID: (account: String, chat: TeamChat)] = [:]
    /// Plain Team's help chats held here whose log holds anything (a question asked after a
    /// delete): the list reads this, observed, so the row comes with the first question in a list
    /// already open (owner, TestFlight 2026-12-17), not at the next redraw.
    var teamAsked: Set<UUID> = []
    /// The newest words of each help chat's log: its questions and answers are not messages, so the
    /// engine's row does not know them. Kept in step while the chat is held; before it is opened in
    /// this run, read from the log once, when the list comes on screen (`listAppears`).
    var teamLatest: [UUID: TeamLatestLine] = [:]
    /// The chats whose log was read for the list, and the read that counts (a delete ends it).
    @ObservationIgnored var teamLatestReads: [UUID: UUID] = [:]
    /// Whose logs were read for the list.
    @ObservationIgnored var teamLatestAccount: String?
    @ObservationIgnored var listHasShown = false
    /// Help chats the list started, so a chat started again after a delete lists after a relaunch
    /// with what its log holds, unopened (one start per chat and run).
    @ObservationIgnored var teamStartedForList: Set<UUID> = []
    /// Moves when an empty Plain Team chat has waited long enough for its hello, so a list already
    /// open draws its row (`emptyTeamChatShows`).
    var teamEmptyRowTick = 0
    /// The wait for that by chat, the chats whose wait is over (whatever the clock says), and the
    /// clock it reads (tests move it).
    @ObservationIgnored var teamEmptyRowWaits: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored var teamEmptyRowsDue: Set<UUID> = []
    @ObservationIgnored var teamEmptyRowNow: @MainActor () -> Date = { Date() }
    /// How Plain Team's cloud answers did lately, for every help chat of this run.
    @ObservationIgnored let teamCloudHealth = TeamCloudHealth()
    /// The welcome in each language this build's help has it in, read once off the main thread
    /// (`welcomeLines`): empty until then, and the welcome shows as it came.
    private(set) var teamWelcomes: [String: String] = [:]
    /// The app's language for Plain Team's welcome, as its chat reads it (`Locale.preferredLanguages`).
    @ObservationIgnored var teamLanguage: String = Locale.preferredLanguages.first.map { String($0.prefix(2)) } ?? "en"

    #if DEBUG
    /// Per-adapter counts and main-thread times of message-list reads and whole-history walks
    /// (`ConversationStateCostTests`).
    struct ReadsForTests: Equatable {
        var sameLast = 0
        var derived = 0
        var convertedHere = 0
        var convertMs: Double = 0
        var hiddenCopies = 0
        var hiddenCopyMs: Double = 0
        var memberChangeWalks = 0
        var memberChangeMs: Double = 0
        var itemLookups = 0
        var itemLookupMs: Double = 0
    }
    @ObservationIgnored private(set) var readsForTests = ReadsForTests()

    func resetReadsForTests() {
        readsForTests = ReadsForTests()
    }

    private nonisolated static func ms(_ duration: Duration) -> Double {
        Double(duration.components.attoseconds) / 1e15 + Double(duration.components.seconds) * 1000
    }
    #endif

    /// Where pins lived before they belonged to the account: moved to the account once.
    private static let pinnedKey = "messages.pinned"

    init(service: MessagesService, defaults: UserDefaults = TestIsolation.defaults) {
        self.service = service
        self.defaults = defaults
        // Plain Team's help chats end with their account: sign-out, a deleted account, another
        // account (design §10.1), not only when a chat is next opened.
        service.onAccountChange = { [weak self] state in
            guard let self else { return }
            // Another account's Plain Team trust is read again when New Message asks.
            self.lastTeamTrustAsk = nil
            let account = state.account?.id.lowercased()
            if !state.isReady || self.teamLatestAccount.map({ $0 != account }) == true || self.teamChats.values.contains(where: { $0.account != account }) {
                self.closeTeamChats()
                self.teamLatestAccount = nil
            }
        }
        // Deleted on another phone: the help chat held here ends, as it does for a delete here
        // (the service erases its log).
        service.onTeamChatCleared = { [weak self] leases in self?.closeTeamChats(leases: leases) }
        service.onTeamEvidenceExpiry = { [weak self] in
            for held in self?.teamChats.values.map(\.chat) ?? [] { held.expireEvidence() }
        }
        // The chat's own Report… lists the answers its help chat shows (team-report).
        service.shownTeamAnswers = { [weak self] conversation in
            guard let self, let id = UUID(uuidString: conversation), let chat = self.team(in: id) else { return [] }
            await chat.whenLoaded()
            return chat.shownAnswers()
        }
        Task { [weak self] in
            let welcomes = await Task.detached(priority: .utility) { Self.welcomeLines() }.value
            self?.teamWelcomes = welcomes
        }
    }

    /// The help's welcome lines, by language; a build without help has none.
    nonisolated static func welcomeLines() -> [String: String] {
        TeamHelpResource.data().flatMap(HelpBundle.decode)?.welcomes ?? [:]
    }

    /// Plain Team's welcome in the app's language (owner, 2026-12-16): a build that has Plain
    /// Team's anchor shows its own help's welcome for a message the trusted Plain Team account
    /// marked `welcome`, in place of the body's English; English, anything else, an untrusted
    /// sender or a language the help lacks show the text as it came.
    nonisolated static func shownWelcome(_ text: String, isWelcome: Bool, trusted: Bool, language: String, welcomes: [String: String]) -> String {
        guard isWelcome, trusted, language != "en", let line = welcomes[language] else { return text }
        return line
    }

    /// Pins this device kept before they belonged to the account go to the account, once it is
    /// ready to take them.
    private func movePinsToAccount() {
        guard service.account.isReady, let old = defaults.stringArray(forKey: Self.pinnedKey) else { return }
        defaults.removeObject(forKey: Self.pinnedKey)
        for id in old where UUID(uuidString: id) != nil { service.setPinned(true, conversationID: id.lowercased()) }
    }

    // MARK: Reads

    var me: ChatPerson {
        let account = service.account.account
        let handle = account?.handle ?? ""
        let name = Friend(id: "", handle: handle, name: service.profile.name).shownName
        return ChatPerson(id: account.flatMap { UUID(uuidString: $0.id) } ?? Self.nobody, name: name, handle: handle)
    }

    /// Whether Plain Team's row shows in the list (lead, 2026-12-16): once its trust is known, so
    /// its chat never opens with anything left to pop in, and with its first message.
    /// A chat holding only questions asked here (after a delete, opened from New Message) shows.
    /// `keptEmpty`: an empty chat nobody deleted, whose hello is not on its way (after Start Fresh
    /// on a new device; team-report, 2026-12-29); only while Plain Team is trusted and not blocked.
    nonisolated static func showsPlainTeamRow(hasMessage: Bool, trust: Bool?, askedHere: Bool, keptEmpty: Bool = false) -> Bool {
        trust != nil && (hasMessage || askedHere || (keptEmpty && trust == true))
    }

    var conversations: [ChatSummary] {
        movePinsToAccount()
        return service.conversations.compactMap { summary in
            guard let id = UUID(uuidString: summary.id) else { return nil }
            // Plain Team's row comes with its first message, and once its trust is known: its chat
            // never opens with anything left to pop in (lead, 2026-12-16).
            let delivery = summary.previewIsOwn ? summary.previewDelivery : nil
            let preview = summary.preview ?? ""
            var row = ChatSummary(
                id: id, title: summary.title, isGroup: summary.kind == .group, people: summary.peer.map { [Self.person($0)] } ?? [],
                memberCount: summary.memberCount,
                preview: summary.previewIsOwn && !preview.isEmpty ? String(localized: "You: \(preview)") : preview,
                date: summary.lastActivity, unreadCount: summary.unreadCount,
                isMarkedUnread: summary.isMarkedUnread, mutedUntil: summary.mutedUntil, isPinned: summary.isPinned,
                isWaitingToSend: delivery == .sending, hasFailed: delivery == .failed, draft: summary.draft
            )
            row.isReadOnly = summary.isReadOnly
            row.pinOrder = summary.pinOrder
            row.hidesMedia = service.hidesMediaAhead[summary.id.lowercased()] ?? summary.hidesMedia
            row.isHelpChat = summary.kind == .dm && summary.peer.map { service.isPlainTeam($0.id) } == true
            // Plain Team's row waits for its trust and its first message; the chat itself stays
            // reachable (New Message, a link), so only the list leaves it out.
            if row.isHelpChat {
                row.preview = Self.shownWelcome(
                    row.preview, isWelcome: !summary.previewIsOwn && summary.previewTeamKind == .welcome,
                    trusted: service.plainTeamTrust == true, language: teamLanguage, welcomes: teamWelcomes
                )
                // Never deleted here, so what its log holds is this chat's own.
                let kept = summary.preview == nil && !summary.wasCleared
                let blocked = summary.peer.map { service.blockedAccountIDs.contains($0.id) } ?? false
                row.hidesFromList = !Self.showsPlainTeamRow(
                    hasMessage: summary.preview != nil, trust: service.plainTeamTrust,
                    askedHere: teamAsked.contains(id) || (kept && teamLatest[id] != nil),
                    keptEmpty: kept && !blocked && emptyTeamChatShows(id, since: summary.lastActivity)
                )
                if summary.preview == nil, summary.wasCleared { startTeamChatForList(id) } else if listHasShown { readTeamLatest(id) }
                // The newest of the chat, wherever it is kept. With no message left (a delete) only
                // what the chat held now has counts, never a log read before the delete.
                if let latest = teamLatest[id], summary.preview == nil ? kept || teamAsked.contains(id) : latest.date > summary.lastActivity {
                    row.preview = latest.isOwn ? String(localized: "You: \(latest.text)") : latest.text
                    row.date = latest.date
                    row.isWaitingToSend = false
                    row.hasFailed = false
                }
            }
            // With the Hide and Unhide made on this phone that the store has not taken yet, so the
            // chat's other window (its gallery) agrees with this one at once (Codex round 52).
            var marked = Set(summary.hiddenMessageIDs.compactMap { UUID(uuidString: $0) })
            let chat = summary.id.lowercased()
            for (id, ahead) in service.hiddenAhead where ahead.conversationID == chat {
                guard let message = UUID(uuidString: id) else { continue }
                if ahead.hidden { marked.insert(message) } else { marked.remove(message) }
            }
            row.hiddenMessageIDs = marked
            // A Hide set here that the line may not know of yet: no line until it does, rather
            // than the words the Hide was for (its search reads the same).
            if service.hidesAhead(in: summary.id, published: summary.hidesMedia) { row.preview = "" }
            row.isWaitingForAccept = summary.kind != .group && summary.isWaitingForAccept
            if summary.isReadOnly, summary.draft != nil {
                // A chat that became read-only keeps no draft (review N11): the row never says
                // "Draft" where nothing can be sent, and the saved text goes, once.
                row.draft = nil
                dropDraft(of: id)
            } else if !summary.isReadOnly, !droppingDrafts.isEmpty {
                droppingDrafts.remove(id)
            }
            row.readOnlyReason = switch summary.readOnlyReason {
            case .left?: .left
            case .removed?: .removed
            case .unverifiable?: .unverifiable
            case nil: summary.isReadOnly ? .removed : nil
            }
            row.keyChanged = summary.keyChanged.map(Self.person)
            row.countdown = summary.runningCountdown.flatMap { c in
                UUID(uuidString: c.messageID).map { ChatRowCountdown(messageID: $0, start: c.start, end: c.end) }
            }
            row.hasUnreadMention = summary.kind == .group && summary.unreadMentions > 0
            // Live, from the engine: nobody shows as typing in a chat nothing can be sent in.
            if !summary.isReadOnly, let typing = service.typing[summary.id] { row.typing = typing.map(Self.person) }
            return row
        }
    }

    /// Read-only chats whose saved draft is being cleared (one write each).
    @ObservationIgnored private var droppingDrafts: Set<UUID> = []

    private func dropDraft(of conversation: UUID) {
        drafts[conversation] = nil
        guard droppingDrafts.insert(conversation).inserted else { return }
        // Not inside the read the list is drawing from: the write publishes a new list.
        Task { @MainActor [weak self] in self?.service.setDraft("", for: Self.string(conversation)) }
    }

    var friends: [ChatPerson] { service.friends.filter { !$0.isBlocked }.map(Self.person) }

    /// Plain Team while this build's anchor is set and its pinned key is the shipped one; not
    /// while it is blocked (a block is undone from its chat or Settings, not by a new chat).
    var plainTeamPerson: ChatPerson? {
        // Not read yet this run (its chat was deleted before, so no list asked): read off the
        // main thread, again at most every few seconds while it stays unknown (a store that could
        // not be read); New Message offers it when the answer comes.
        if service.plainTeamAnchor != nil, service.plainTeamTrust == nil,
           lastTeamTrustAsk.map({ Date().timeIntervalSince($0) > 5 }) ?? true {
            lastTeamTrustAsk = Date()
            Task { [service] in _ = await service.plainTeamTrusted() }
        }
        return Self.plainTeamPerson(anchor: service.plainTeamAnchor, trust: service.plainTeamTrust, blocked: service.blockedAccountIDs)
    }
    @ObservationIgnored private var lastTeamTrustAsk: Date?

    var plainTeamID: UUID? { service.plainTeamAnchor.flatMap { UUID(uuidString: $0.accountID) } }

    nonisolated static func plainTeamPerson(anchor: FixedChoices.PlainTeamAnchor?, trust: Bool?, blocked: Set<String>) -> ChatPerson? {
        guard let anchor, trust == true, let id = UUID(uuidString: anchor.accountID),
              !blocked.contains(where: { $0.lowercased() == anchor.accountID.lowercased() }) else { return nil }
        return ChatPerson(id: id, name: "Plain Team", handle: "plain.team")
    }
    var requested: [ChatPerson] {
        service.requests.filter { $0.direction == .outgoing && !$0.isGroup && !$0.from.isBlocked }.map { Self.person($0.from) }
    }
    var requestCount: Int { service.requests.filter { $0.direction == .incoming }.count }

    var connection: ChatConnection {
        // "Connecting" is quiet: only a connection that is gone is said, and why: no network
        // here, cellular off for Plain, or a network that does not reach Messages' server.
        guard service.connection == .offline, service.account.isReady, isActive else { return .online }
        switch network.state {
        case .online: return .unreachable
        case .cellularOff: return .cellularOff
        case .offline, .unknown: return .offline
        }
    }

    /// A new phone still setting up says so on the list (review N4).
    var setup: ChatSetup? {
        guard case .settingUp = service.account else { return nil }
        return switch service.setupStep {
        case .publishing: .publishing
        case .waitingForKey: .waitingForKey
        case .keyMissing: .keyMissing
        case .tooManyDevices: .tooManyDevices
        }
    }

    var joinAvailable: Bool { service.joinAvailability != .none }
    var pendingJoinIsPad: Bool? { service.account.isReady ? service.pendingJoins.first?.isPad : nil }
    var setupProblemIsOffline: Bool? { service.setupProblem.map { $0 == .offline } }
    func refreshJoins() {
        if service.account.isReady { service.refreshLiveJoins() } else { service.refreshJoinAvailability() }
    }

    /// Whether this phone has a network at all, for the line above: the app's one watcher.
    @ObservationIgnored private let network = NetworkPath.shared

    /// Set by the shell with the app's state: before the first `setActive(true)` the stream is
    /// off by design, and that is no reason to say "You're offline."
    var isActive = false

    let capabilities: ChatCapabilities = .all

    func clearFailure() { failure = nil }

    /// Remove My Name from an incoming mention card (comment mentions, design §1.4): Messages
    /// sends `DELETE /v1/comments/{id}/mention` and, on the server's yes, marks the card, so its
    /// menu no longer offers it. False on any failure: the menu says so and keeps the item.
    /// `me`'s account, or the session's while banned (`account` names none then).
    var removalAccount: UUID {
        service.sessionAccountID.flatMap { UUID(uuidString: $0) } ?? me.id
    }

    func reactors(of message: ChatMessage, in conversation: UUID) async -> [ChatReaction] {
        let found = await service.reactors(
            messageID: Self.string(message.id), author: Self.string(message.sender.id),
            conversationID: Self.string(conversation)
        )
        return found.map { reaction in
            ChatReaction(
                emoji: reaction.emoji, count: reaction.count, isMine: reaction.includesMe,
                people: reaction.people.filter { !$0.isMe }.map(Self.person)
            )
        }
    }

    func removeMyName(fromComment comment: UUID, as account: UUID) async -> Bool {
        do {
            // `account` is the tap's (`me.id`, read in the menu action's own turn): Messages
            // sends the request only while it is still the one signed in.
            try await service.removeMyName(fromComment: comment, as: account.uuidString.lowercased())
            return true
        } catch {
            return false
        }
    }

    /// The conversations on screen: their threads are never let go here.
    @ObservationIgnored private var visible: Set<UUID> = []

    /// Which screens show each conversation now (two windows may show one): the service hears
    /// invisible (and stopped typing) only when the last leaves. By name, never a number: a screen
    /// that says something twice counts once.
    @ObservationIgnored private(set) var screensShowing: [UUID: Set<UUID>] = [:]

    func setVisible(_ visible: Bool, conversation: UUID, screen: UUID) {
        let before = screensShowing[conversation] ?? []
        let screens = visible ? before.union([screen]) : before.subtracting([screen])
        screensShowing[conversation] = screens.isEmpty ? nil : screens
        if !screens.isEmpty { self.visible.insert(conversation) } else { self.visible.remove(conversation) }
        if visible {
            // Each time, not only for the first screen: the person opened it, so it is read,
            // whatever another screen left behind (owner, 2026-12-23: a chat opened many times
            // stayed unread). Nothing to mark costs one small read off the main thread.
            service.setVisible(true, conversationID: Self.string(conversation))
            guard before.isEmpty else { return }
            loadMembers(of: conversation)
            refreshCountdownStartState(for: conversation)
        } else if !before.isEmpty, screens.isEmpty {
            service.setVisible(false, conversationID: Self.string(conversation))
            // Off screen, nothing is being written here (the engine ends it too).
            service.setTyping(false, conversationID: Self.string(conversation))
            countdownEndTimers.removeValue(forKey: conversation)?.cancel()
            countdownEndTimerDates.removeValue(forKey: conversation)
            // A store read still on its way for this chat must not set the timer again offscreen.
            countdownStateGeneration[conversation, default: 0] += 1
        }
    }

    func setTyping(_ typing: Bool, in conversation: UUID) {
        service.setTyping(typing, conversationID: Self.string(conversation))
    }

    private func thread(_ conversation: UUID) -> MessagesThread {
        if let thread = threads[conversation] { return thread }
        let thread = service.thread(for: Self.string(conversation))
        // Each read's bubbles' messages are made off the main actor, from the last read's.
        thread.derive = { items, last in Self.derive(items, last: last) }
        // A few are kept: the one on screen, and the ones a post tab's Back returns to. One a
        // send is being watched in stays (`holdThreads`).
        if threads.count >= 4, let other = threads.keys.first(where: { held[$0] == nil }) { threads[other] = nil }
        threads[conversation] = thread
        return thread
    }

    /// Conversations whose threads stay while something watches them, by how many watch.
    @ObservationIgnored private var held: [UUID: Int] = [:]

    /// Send in Plain to many chats watches each new message until it has left: its thread stays
    /// loaded meanwhile. With more chats than the few kept, each read used to make a thread that
    /// had not loaded yet, so every message looked unsent (review §4, 5 or more chats ended on
    /// "Waiting to send").
    func holdThreads(_ conversations: [UUID]) {
        for id in conversations {
            held[id, default: 0] += 1
            _ = thread(id)
        }
    }

    func releaseThreads(_ conversations: [UUID]) {
        for id in conversations {
            guard let count = held[id] else { continue }
            held[id] = count > 1 ? count - 1 : nil
        }
        // Back to the few kept: a send to many chats leaves no threads behind.
        for id in conversations where threads.count > 4 && held[id] == nil && !visible.contains(id) { threads[id] = nil }
    }

    func messages(in conversation: UUID) -> [ChatMessage] {
        let thread = self.thread(conversation)
        let items = thread.messages
        var messages: [ChatMessage]
        let anyHidden: Bool?
        // By storage, never by walking the items: the same array as last time, or the one the
        // read made its messages for off the main actor, is found in a step.
        if let last = converted[conversation], sameStorage(last.items, items) {
            #if DEBUG
            readsForTests.sameLast += 1
            #endif
            messages = last.messages
            anyHidden = last.anyHidden
        } else if let derived = thread.derived, sameStorage(derived.items, items), let made = derived.output as? Converted {
            #if DEBUG
            readsForTests.derived += 1
            #endif
            messages = made.messages
            anyHidden = made.anyHidden
            // Made from the window last kept here, directly or through windows made off the main
            // actor since that never showed (a send's bubble, then the store's answer, between
            // two reads): the ids made anew on the way are what changed since.
            noteWindow(in: conversation, changed: converted[conversation]?.window.flatMap { made.changed(since: $0) })
            keepConverted(
                (items, made.messages, made.each, made.anyHidden, made.memberChange, made.runningCountdown, made.window), for: conversation
            )
        } else {
            // Changed here on the main actor (a send's bubble before the store has it, the cut
            // back to one page): made here, from the last.
            #if DEBUG
            let started = ContinuousClock.now
            #endif
            let (each, fresh) = Self.convertNoting(items, reusing: converted[conversation].map { ($0.items, $0.each) })
            messages = each.compactMap(\.self)
            noteWindow(in: conversation, changed: fresh)
            anyHidden = nil
            keepConverted(
                (items, messages, each, nil, Self.memberChange(items), converted[conversation]?.runningCountdown, nil),
                for: conversation
            )
            #if DEBUG
            readsForTests.convertedHere += 1
            readsForTests.convertMs += Self.ms(ContinuousClock.now - started)
            #endif
        }
        // Plain Team's chat: its labels always; its cards and places while its key is the shipped
        // one; not shipped, it ends with the changed-key notice.
        if team(in: conversation) != nil {
            messages = plainTeamMessages(messages, items: items)
            if let peer = service.conversations.first(where: { $0.id == Self.string(conversation) })?.peer,
               let notice = untrustedNotice(in: messages, plainTeam: Self.person(peer)) {
                // Once, at the bottom, where the chat opens and the person writes; higher up,
                // "Not verified" says it (lead, 2026-12-16).
                messages.append(notice)
            }
        }
        let chat = Self.string(conversation)
        // Only this conversation's marks: a Hide waiting in another chat never sends this one's
        // whole history through the copy below (Codex review on c18035c3d).
        let marks = service.hiddenAhead.filter { $0.value.conversationID == chat }
        // Hide Media set here, until every publication has it: a quote of a message outside the
        // loaded window holds back, as its target can't be judged (the conversation judges the
        // loaded ones, `HiddenVisit.apply`).
        let quotesAhead = service.hidesMediaAhead[chat] == true
        hiddenHint[conversation] = marks.isEmpty && !quotesAhead ? anyHidden : nil
        // What changed is known only for the window as converted. A switch between the window as
        // converted and one changed after (marks ahead, Plain Team) is a new revision, not known.
        let plain = marks.isEmpty && !quotesAhead && team(in: conversation) == nil
        if messageLog[conversation]?.plain != plain {
            noteWindow(in: conversation, changed: nil)
            messageLog[conversation]?.plain = plain
        }
        guard !marks.isEmpty || quotesAhead else { return messages }
        #if DEBUG
        let copyStarted = ContinuousClock.now
        defer {
            readsForTests.hiddenCopies += 1
            readsForTests.hiddenCopyMs += Self.ms(ContinuousClock.now - copyStarted)
        }
        #endif
        let loaded = quotesAhead ? Set(messages.map(\.id)) : []
        return messages.map { message in
            var message = message
            if let ahead = marks[Self.string(message.id)] { message.isHidden = ahead.hidden }
            if let quote = message.quote,
               (quotesAhead && !loaded.contains(quote.messageID)) || marks[Self.string(quote.messageID)]?.hidden == true {
                message.quote?.isHidden = true
            }
            return message
        }
    }


    /// The conversion kept for the next read. The one it replaces, and those of threads no longer
    /// kept, are as long as their histories: they are let go off the main actor, so a message
    /// coming in never frees a history's worth of messages on it (Codex review on 3ed2fb811).
    /// A new window for `conversation`: its revision, and what may have changed since the last.
    private func noteWindow(in conversation: UUID, changed: [UUID]?) {
        var log = messageLog[conversation] ?? MessageLog()
        nextRevision += 1
        log.previous = log.revision == 0 ? nil : log.revision
        log.revision = nextRevision
        log.changed = changed
        messageLog[conversation] = log
    }

    func messageChanges(in conversation: UUID, since: Int?) -> MessageChanges {
        guard let log = messageLog[conversation], log.plain, log.revision > 0 else { return MessageChanges(revision: nil, changed: nil) }
        if since == log.revision { return MessageChanges(revision: log.revision, changed: []) }
        // One window on from the caller's only: across two or more, the reuse was worked out
        // against windows the caller never saw, and what changed by place no longer adds up
        // (Codex on 60d2b9d46: [A…E], [D, E], [A, E, C]).
        guard let since, since == log.previous, let changed = log.changed else { return MessageChanges(revision: log.revision, changed: nil) }
        return MessageChanges(revision: log.revision, changed: Set(changed))
    }

    private func keepConverted(_ entry: Kept, for conversation: UUID) {
        var gone = [Kept]()
        for key in Array(converted.keys) where threads[key] == nil {
            if let old = converted.removeValue(forKey: key) { gone.append(old) }
            messageLog[key] = nil
        }
        if let old = converted.updateValue(entry, forKey: conversation) { gone.append(old) }
        if !gone.isEmpty { releaseOffMain(gone) }
    }

    /// A window's bubbles' messages, and each item's (nil: not a bubble), made off the main actor
    /// with the thread's read (`MessagesThread.derive`).
    nonisolated struct Converted: Sendable {
        let messages: [ChatMessage]
        let each: [ChatMessage?]
        /// A hidden message or a hidden quote among them (`HiddenVisit.touches`).
        let anyHidden: Bool
        /// The newest join or leave line's id (`members(of:)`).
        let memberChange: String?
        /// The `.running` countdown in this window with the latest end (`countdownStart(in:)`).
        let runningCountdown: RunningInWindow?
        /// This conversion's identity: a step names the window it was made from by it, not by
        /// holding that window's history-long items (freed wherever the step goes).
        let window = Window()
        /// The conversions this one was made from, oldest first, each with the ids of the messages
        /// made anew from it (nil: none reused): what may have changed since (`messageChanges`).
        var steps: [Step] = []

        nonisolated final class Window: Sendable {}

        nonisolated struct Step: Sendable {
            let base: Window
            let fresh: [UUID]?
        }

        /// The windows a conversion goes back through: the screen reads after each one or two
        /// (a send's bubble, then the store's answer), so a few cover it.
        static let stepsKept = 3

        /// The ids that may differ from the messages of conversion `base`, when this window was
        /// made from it through the kept steps; nil when not, or a step reused nothing.
        func changed(since base: Window) -> [UUID]? {
            guard let start = steps.lastIndex(where: { $0.base === base }) else { return nil }
            var changed = [UUID]()
            for step in steps[start...] {
                guard let fresh = step.fresh else { return nil }
                changed += fresh
            }
            return changed
        }
    }

    /// A countdown running in a chat as the composer needs it: its end on this phone's clock,
    /// whether it is this account's own (a new one replaces it, owner 2026-12-15), and whose.
    nonisolated struct RunningInWindow: Equatable, Sendable {
        let end: Date
        let isMine: Bool
        /// The sender's name as the window has it (empty from the store: looked up by `sender`).
        let name: String
        /// The sender's account.
        var sender: UUID?
    }

    /// Latest wall-clock end of any `.running` countdown in a window.
    nonisolated static func runningCountdownEnd(in messages: [ChatMessage]) -> Date? { runningCountdown(in: messages)?.end }

    /// The `.running` countdown in a window with the latest end.
    nonisolated static func runningCountdown(in messages: [ChatMessage]) -> RunningInWindow? {
        var latest: RunningInWindow?
        for m in messages {
            // A send the server refused never started a countdown anywhere.
            guard let c = m.countdown, c.phase == .running, m.delivery != .failed else { continue }
            if latest.map({ c.end > $0.end }) ?? true {
                latest = RunningInWindow(end: c.end, isMine: c.isMine, name: m.sender.name, sender: m.sender.id)
            }
        }
        return latest
    }

    /// The newest join or leave line in a window, from its end.
    nonisolated static func memberChange(_ items: [MessageItem]) -> String? {
        items.last { item in
            if case .notice(let notice) = item.content {
                switch notice {
                case .added, .removed, .left, .created: return true
                case .renamed, .photoChanged, .keyChanged: return false
                }
            }
            return false
        }?.id
    }

    nonisolated static func derive(_ items: [MessageItem], last: MessagesThread.Derived?) -> any Sendable {
        let lastConverted = last?.output as? Converted
        let previous = last.flatMap { last in lastConverted.map { (items: last.items, each: $0.each) } }
        let (each, fresh) = convertNoting(items, reusing: previous)
        let messages = each.compactMap(\.self)
        let steps = lastConverted.map { last in last.steps.suffix(Converted.stepsKept - 1) + [Converted.Step(base: last.window, fresh: fresh)] } ?? []
        return Converted(
            messages: messages, each: each, anyHidden: messages.contains { $0.isHidden || $0.quote?.isHidden == true },
            memberChange: memberChange(items), runningCountdown: runningCountdown(in: messages), steps: steps
        )
    }

    /// Each item's message, the last window's reused where its item is the same in the same place
    /// (the window slid by however many left at the top, or grew above or below).
    nonisolated static func convert(_ items: [MessageItem], reusing last: (items: [MessageItem], each: [ChatMessage?])?) -> [ChatMessage?] {
        convertNoting(items, reusing: last).each
    }

    /// `convert`, and the ids of the messages it made anew rather than reused (nil when there was
    /// nothing to reuse): every other message is the last window's, unchanged.
    nonisolated static func convertNoting(
        _ items: [MessageItem], reusing last: (items: [MessageItem], each: [ChatMessage?])?
    ) -> (each: [ChatMessage?], fresh: [UUID]?) {
        guard let last, let first = items.first else { return (items.map(message), last == nil ? nil : []) }
        // Where the new first item stood in the last window (it slid by that many), or where the
        // last first item stands now (pages came in above).
        // Where it would stand if the window was cut back to its newest messages (the cut to one
        // page) is looked at first, in a step: the cut is converted on the main actor, and a
        // search from the top would walk the pages let go (class A of the chat-send-scroll lane).
        var shift = 0
        let cut = last.items.count - items.count
        if cut > 0, last.items[cut].id == first.id {
            shift = cut
        } else if let index = last.items.firstIndex(where: { $0.id == first.id }) {
            shift = index
        } else if let lastFirst = last.items.first, let index = items.firstIndex(where: { $0.id == lastFirst.id }) {
            shift = -index
        }
        var fresh: [UUID] = []
        let each = items.indices.map { index -> ChatMessage? in
            let old = index + shift
            if last.items.indices.contains(old), last.items[old] == items[index] { return last.each[old] }
            let made = message(items[index])
            if let made { fresh.append(made.id) }
            return made
        }
        return (each, fresh)
    }

    func hasEarlier(in conversation: UUID) -> Bool { thread(conversation).hasEarlier }
    func loadEarlier(in conversation: UUID) async { await thread(conversation).loadEarlier() }
    /// The thread is shared by every screen on the conversation, on screen or not: one at its
    /// newest message never cuts the pages another shows (`MessagesThread` leases; Codex reviews
    /// on c18035c3d and 7e097947e).
    func dropEarlier(in conversation: UUID, screen: UUID) {
        threads[conversation]?.dropEarlier(lease: screen)
    }

    func setLease(in conversation: UUID, screen: UUID, anchors: [UUID]) {
        threads[conversation]?.setLease(screen, anchors: anchors.map(Self.string))
    }

    func endLease(in conversation: UUID, screen: UUID) {
        threads[conversation]?.endLease(screen)
    }
    func holdsHidden(in conversation: UUID) -> Bool? { hiddenHint[conversation] }

    /// What was last read. The list is read again whenever the group's row changed since (a
    /// join, a leave, a swap of one member for another at the same size, an admin change, a
    /// rename: each moves the row), so the info sheet follows in a moment (review §4: a swap kept
    /// the old names).
    func members(of conversation: UUID) -> [ChatMember] {
        let cached = memberLists[conversation]
        let row = service.conversations.first { $0.id == Self.string(conversation) }
        // The newest join or leave line of the history on screen: a swap of one member for
        // another leaves the row's size alone, but adds these lines. Found with the window's
        // conversion (off the main actor for a read), so a message coming in never walks a long
        // history here (Codex review on d01f5bc30).
        let change: String?
        if let items = threads[conversation]?.messages {
            if let kept = converted[conversation], sameStorage(kept.items, items) {
                change = kept.memberChange
            } else {
                #if DEBUG
                let started = ContinuousClock.now
                #endif
                change = Self.memberChange(items)
                #if DEBUG
                readsForTests.memberChangeWalks += 1
                readsForTests.memberChangeMs += Self.ms(ContinuousClock.now - started)
                #endif
            }
        } else {
            change = nil
        }
        let mark = row.map { MemberMark($0, change: change) }
        if cached == nil || (mark != nil && memberMarks[conversation] != mark) {
            if let mark { memberMarks[conversation] = mark }
            loadMembers(of: conversation)
        }
        return cached ?? []
    }

    /// What a group's row says about its members: when it changes, the list is read again.
    private struct MemberMark: Equatable {
        var count: Int
        var isAdmin: Bool
        var isReadOnly: Bool
        var lastActivity: Date
        var title: String
        var change: String?
        init(_ row: ConversationSummary, change: String?) {
            self.change = change
            count = row.memberCount
            isAdmin = row.isAdmin
            isReadOnly = row.isReadOnly
            lastActivity = row.lastActivity
            title = row.title
        }
    }

    @ObservationIgnored private var memberMarks: [UUID: MemberMark] = [:]

    private func loadMembers(of conversation: UUID) {
        guard service.conversations.first(where: { $0.id == Self.string(conversation) })?.kind == .group else { return }
        // A change while a read is out: one more read after it, so the list ends on the latest.
        guard memberLoads.insert(conversation).inserted else {
            memberRereads.insert(conversation)
            return
        }
        Task { [weak self] in
            guard let self else { return }
            let members = await self.service.members(of: Self.string(conversation)).map {
                var member = ChatMember(person: Self.person($0.friend), isAdmin: $0.isAdmin, isMe: $0.isMe)
                member.isBlocked = $0.friend.isBlocked
                return member
            }
            self.memberLoads.remove(conversation)
            if self.memberLists[conversation] != members { self.memberLists[conversation] = members }
            if self.memberRereads.remove(conversation) != nil { self.loadMembers(of: conversation) }
        }
    }

    @ObservationIgnored private var memberRereads: Set<UUID> = []

    /// The draft as this process last set it, else as the engine last published it: a write
    /// reaches the published list a moment later, and a conversation opening in that moment (the
    /// Duo folding moves it to another screen) must not get the older text.
    func draft(in conversation: UUID) -> String {
        if let mine = drafts[conversation] { return mine }
        return service.conversations.first { $0.id == Self.string(conversation) }?.draft ?? ""
    }

    func draftMentions(in conversation: UUID) -> [ChatComposerMention] {
        if let mine = draftMentionList[conversation] { return mine }
        let published = service.conversations.first { $0.id == Self.string(conversation) }?.draftMentions ?? []
        return published.compactMap { m in UUID(uuidString: m.accountID).map { ChatComposerMention(person: $0, range: m.range) } }
    }

    func setDraft(_ text: String, mentions: [ChatComposerMention], in conversation: UUID) {
        drafts[conversation] = text
        draftMentionList[conversation] = mentions
        service.setDraft(text, mentions: mentions.map(Self.outgoing), for: Self.string(conversation))
    }

    nonisolated static func outgoing(_ mention: ChatComposerMention) -> OutgoingMention {
        OutgoingMention(accountID: string(mention.person), range: mention.range)
    }

    // MARK: Messages

    @discardableResult
    func send(text: String, mentions: [ChatComposerMention], card: PostCard?, replyingTo: UUID?, in conversation: UUID) -> UUID {
        // The thread exists before the send, so the bubble is in it at once.
        _ = thread(conversation)
        let outgoing = OutgoingMessage(
            text: text,
            card: card.map {
                MessageCard(
                    url: $0.url, title: $0.title, caption: $0.caption, authorName: $0.authorName, handle: $0.handle,
                    isVideo: $0.isVideo, durationSeconds: $0.durationSeconds, imageAspect: $0.imageAspect
                )
            },
            cardImage: card?.imageData, replyTo: replyingTo.map(Self.string), mentions: mentions.map(Self.outgoing)
        )
        let id = service.send(outgoing, in: Self.string(conversation))
        return UUID(uuidString: id) ?? UUID()
    }

    func send(text: String, mentions: [ChatComposerMention], card: PostCard?, replyingTo: UUID?, countdown: Int, in conversation: UUID) -> UUID {
        _ = thread(conversation)
        Signposts.signposter.emitEvent(Signposts.messagesCountdownSend, "\(countdown / 60)")
        let outgoing = OutgoingMessage(
            text: text,
            card: card.map {
                MessageCard(
                    url: $0.url, title: $0.title, caption: $0.caption, authorName: $0.authorName, handle: $0.handle,
                    isVideo: $0.isVideo, durationSeconds: $0.durationSeconds, imageAspect: $0.imageAspect
                )
            },
            cardImage: card?.imageData, replyTo: replyingTo.map(Self.string), mentions: mentions.map(Self.outgoing),
            countdown: OutgoingCountdown(durationS: countdown, words: CountdownWording.duration(countdown), emptyText: CountdownWording.emptyText(countdown))
        )
        let id = service.send(outgoing, in: Self.string(conversation))
        // This provisional one is the chat's running countdown at once (own: a next one replaces
        // it, owner 2026-12-15); the engine's acked server end refines it once stored.
        let optimisticEnd = countdownNow().addingTimeInterval(TimeInterval(countdown))
        countdownStateGeneration[conversation, default: 0] += 1
        runningCountdowns[conversation] = RunningInWindow(end: optimisticEnd, isMine: true, name: me.name, sender: me.id)
        countdownStateSettled.insert(conversation)
        scheduleCountdownEndTimer(for: conversation, end: optimisticEnd)
        return UUID(uuidString: id) ?? UUID()
    }

    /// Refreshes this chat's countdown start state (whether a non-void countdown is running now by
    /// server time, and whose) off the main thread.
    private func refreshCountdownStartState(for conversation: UUID) {
        let chat = Self.string(conversation)
        countdownRefreshChanges[conversation] = service.messageChangeCount(for: chat)
        countdownStateSettled.remove(conversation)
        let generation = (countdownStateGeneration[conversation] ?? 0) + 1
        countdownStateGeneration[conversation] = generation
        Task { [weak self] in
            guard let self else { return }
            let fresh = await self.service.runningCountdown(conversationID: chat)
            guard self.countdownStateGeneration[conversation] == generation else { return }
            let live = fresh.flatMap { running -> RunningInWindow? in
                guard running.end > self.countdownNow() else { return nil }
                let sender = UUID(uuidString: running.sender)
                return RunningInWindow(end: running.end, isMine: sender != nil && sender == self.me.id, name: "", sender: sender)
            }
            if self.runningCountdowns[conversation] != live {
                self.runningCountdowns[conversation] = live
            }
            self.countdownStateSettled.insert(conversation)
            self.scheduleCountdownEndTimer(for: conversation, end: live?.end)
        }
    }

    /// Re-evaluates `countdownStart(in:)` right when a running countdown expires, so Hold Send
    /// and `+ › Countdown` return without waiting for another message.
    private func scheduleCountdownEndTimer(for conversation: UUID, end: Date?) {
        countdownEndTimers.removeValue(forKey: conversation)?.cancel()
        countdownEndTimerDates.removeValue(forKey: conversation)
        guard let end, end > countdownNow() else { return }
        countdownEndTimerDates[conversation] = end
        let delay = max(0.05, end.timeIntervalSince(countdownNow()) + 0.05)
        let wait = countdownWait
        countdownEndTimers[conversation] = Task { [weak self] in
            await wait(delay)
            guard !Task.isCancelled, let self else { return }
            self.countdownEndTimers.removeValue(forKey: conversation)
            self.countdownEndTimerDates.removeValue(forKey: conversation)
            if let current = self.runningCountdowns[conversation], current.end <= self.countdownNow() {
                self.runningCountdowns[conversation] = nil
            }
            self.countdownClockTick &+= 1
            self.refreshCountdownStartState(for: conversation)
        }
    }

    /// The first name to show for `sender`'s countdown in `conversation`: from the chat's members,
    /// else the loaded window's countdown by the same account, else a one-to-one chat's title;
    /// empty when none is known yet (the line then shows the time alone).
    private func countdownSenderName(_ sender: UUID?, in conversation: UUID, window: RunningInWindow?) -> String {
        guard let sender else { return "" }
        if let member = memberLists[conversation]?.first(where: { $0.person.id == sender }) { return member.person.name }
        if let window, window.sender == sender, !window.name.isEmpty { return window.name }
        let chat = Self.string(conversation)
        if let row = service.conversations.first(where: { $0.id == chat }), row.kind == .dm { return row.title }
        return ""
    }

    /// Whether a new countdown can start in `conversation`, and if not, why (owner, 2026-12-15:
    /// "you should be able to replace your own countdowns but not others in a group chat. no need
    /// for a fancy workflow simply greyed out or a notice will work when another person has
    /// already set a countdown"): one chat runs one countdown at a time by server time (any
    /// sender, including this device's own provisional send; owner, 2026-12-14). This account's
    /// own running one does not block: a new one replaces it. Someone else's does, until it ends.
    /// No hourly or daily cap (owner, 2026-12-15).
    func countdownStart(in conversation: UUID) -> CountdownStart {
        _ = countdownClockTick
        let now = countdownNow()
        let chat = Self.string(conversation)
        let changeCount = service.messageChangeCount(for: chat)
        if countdownRefreshChanges[conversation] != changeCount {
            refreshCountdownStartState(for: conversation)
        }
        // Check both the store-backed running countdown (covers off-page countdowns and optimistic
        // own sends) and the loaded thread's latest derived window (instant when a peer's
        // countdown arrives before the store refresh completes).
        let derived = (threads[conversation]?.derived?.output as? Converted)?.runningCountdown
            ?? converted[conversation]?.runningCountdown
        let stored = runningCountdowns[conversation]
        // The store's answer, by the exact server offset, decides once it is in; the loaded
        // window's (display clock, 2 s tolerance) only covers the moment before that read lands.
        // Before it lands, someone else's in the window wins over the user's own stored one: a
        // peer's start that just came in dims Countdown at once (the server would skip a new one).
        let active: RunningInWindow?
        if countdownStateSettled.contains(conversation) {
            active = stored
        } else if let derived, !derived.isMine, derived.end > now {
            active = derived
        } else {
            active = stored ?? derived
        }
        if let active, active.end > now {
            if countdownEndTimerDates[conversation] != active.end {
                scheduleCountdownEndTimer(for: conversation, end: active.end)
            }
            guard !active.isMine else { return .allowed }
            return .othersRunning(until: active.end, name: countdownSenderName(active.sender, in: conversation, window: derived))
        }
        if let stored, stored.end <= now, countdownExpiredRefreshed[conversation] != stored.end {
            countdownExpiredRefreshed[conversation] = stored.end
            refreshCountdownStartState(for: conversation)
        }
        return .allowed
    }

    func answerCountdown(_ answer: CountdownAnswer?, on message: UUID, in conversation: UUID) {
        guard let item = item(message, in: conversation) else { return }
        Signposts.signposter.emitEvent(Signposts.messagesCountdownAnswer, "bubble")
        run { try await self.service.answerCountdown(answer, to: item) }
    }

    func countdownIntroDue() async -> Bool { await !service.isTaught(FixedChoices.messagesCountdownIntroTopic) }

    func countdownIntroSeen() {
        run { await self.service.markTaught(FixedChoices.messagesCountdownIntroTopic) }
    }

    func changeCountdown(_ change: ChatCountdownChange, on message: UUID, in conversation: UUID) {
        guard let item = item(message, in: conversation) else { return }
        switch change {
        case .extend:
            Signposts.signposter.emitEvent(Signposts.messagesCountdownExtend)
            run {
                try await self.service.changeCountdown(.extend, of: item, words: CountdownWording.addedFive)
                self.refreshCountdownStartState(for: conversation)
            }
        case .cancel:
            Signposts.signposter.emitEvent(Signposts.messagesCountdownCancel)
            run {
                try await self.service.changeCountdown(.cancel, of: item, words: CountdownWording.cancelled)
                self.refreshCountdownStartState(for: conversation)
            }
        }
    }

    /// Photos and videos go as one message (the text its caption); each document as its own
    /// message, the text with the first one when there are no photos.
    @discardableResult
    func send(text: String, mentions: [ChatComposerMention], attachments: [ChatAttachmentDraft], replyingTo: UUID?, in conversation: UUID) -> [UUID] {
        _ = thread(conversation)
        func outgoing(_ draft: ChatAttachmentDraft) -> OutgoingAttachment {
            let w = draft.aspect.map { _ in 1000 }
            let h = draft.aspect.map { aspect in max(1, Int((1000 / max(aspect, 0.01)).rounded())) }
            return OutgoingAttachment(
                kind: draft.kind == .photo ? .photo : draft.kind == .video ? .video : .file, file: draft.file, name: draft.name,
                mimeType: draft.typeIdentifier.flatMap { UTType($0)?.preferredMIMEType }, thumb: draft.thumb, width: w, height: h,
                durationMs: draft.durationSeconds.map { UInt64(max(0, $0) * 1000) }
            )
        }
        let media = attachments.filter { $0.kind != .file }.prefix(FixedChoices.messagesMaxMediaItems)
        let files = attachments.filter { $0.kind == .file }
        var ids: [UUID] = []
        var caption: String? = text
        var reply = replyingTo
        if !media.isEmpty {
            let id = service.send(
                OutgoingMessage(
                    text: text, replyTo: reply.map(Self.string), attachments: media.map(outgoing), mentions: mentions.map(Self.outgoing)
                ), in: Self.string(conversation)
            )
            ids.append(UUID(uuidString: id) ?? UUID())
            caption = nil
            reply = nil
        }
        for file in files {
            let id = service.send(
                OutgoingMessage(
                    text: caption ?? "", replyTo: reply.map(Self.string), attachments: [outgoing(file)],
                    mentions: caption == nil ? [] : mentions.map(Self.outgoing)
                ), in: Self.string(conversation)
            )
            ids.append(UUID(uuidString: id) ?? UUID())
            caption = nil
            reply = nil
        }
        return ids
    }

    func transfer(of message: UUID) -> Double? { service.transfers[Self.string(message)] }

    func load(_ message: UUID, item index: Int, in conversation: UUID) {
        if let item = item(message, in: conversation) { service.loadAttachment(item, index: index) }
    }

    private func item(_ message: UUID, in conversation: UUID) -> MessageItem? {
        #if DEBUG
        let started = ContinuousClock.now
        defer {
            readsForTests.itemLookups += 1
            readsForTests.itemLookupMs += Self.ms(ContinuousClock.now - started)
        }
        #endif
        return thread(conversation).message(Self.string(message))
    }

    func retry(_ message: UUID, in conversation: UUID) {
        if let item = item(message, in: conversation) { service.retry(item) }
    }

    func discard(_ message: UUID, in conversation: UUID) {
        if let item = item(message, in: conversation) {
            service.deleteLocally(item)
            refreshCountdownStartState(for: conversation)
        }
    }

    /// By its ids (an older gallery item is not in the loaded thread): the durable path, its
    /// deletion record going to the account's other phones (offline, at the next upload).
    func deleteForMe(_ message: UUID, in conversation: UUID, as account: UUID) async -> Bool {
        await service.deleteForMe(
            messageID: Self.string(message), conversationID: Self.string(conversation), account: account.uuidString.lowercased()
        )
    }

    var quickReactions: QuickReactions { service.quickReactions }

    func toggleReaction(_ emoji: String, on message: UUID, in conversation: UUID) {
        guard let item = item(message, in: conversation) else { return }
        let mine = item.reactions.first { $0.includesMe }?.emoji
        run { try await self.service.react(mine == emoji ? nil : emoji, to: item) }
    }

    func edit(_ message: UUID, text: String, mentions: [ChatComposerMention], in conversation: UUID) async -> Bool {
        guard let item = item(message, in: conversation) else { return false }
        do {
            try await service.edit(item, text: text, mentions: mentions.map(Self.outgoing))
            return true
        } catch {
            failure = Self.failure(error)
            return false
        }
    }

    func unsend(_ message: UUID, in conversation: UUID) {
        guard let item = item(message, in: conversation) else {
            // Not in the loaded thread (the gallery's older items): by its ids.
            let id = Self.string(message), chat = Self.string(conversation)
            run {
                try await self.service.unsend(messageID: id, conversationID: chat)
                self.refreshCountdownStartState(for: conversation)
            }
            return
        }
        run {
            try await self.service.unsend(item)
            self.refreshCountdownStartState(for: conversation)
        }
    }

    /// Runs an action that may be refused, and says so once when it is.
    private func run(_ action: @escaping @MainActor () async throws -> Void) {
        Task { [weak self] in
            do {
                try await action()
            } catch {
                self?.failure = Self.failure(error)
            }
        }
    }

    private nonisolated static func failure(_ error: any Error) -> ChatFailure {
        switch error as? MessagesError {
        case .tooLate?: .tooLate
        case .offline?: .offline
        default: .other
        }
    }

    // MARK: Conversations

    func markRead(_ conversation: UUID) {
        service.markRead(Self.string(conversation))
    }

    func markUnread(_ conversation: UUID) {
        service.setMarkedUnread(true, conversationID: Self.string(conversation))
    }

    func setMute(_ mute: ChatMute?, for conversation: UUID) {
        run { try await self.service.setMuted(until: mute?.until(from: Date()), conversationID: Self.string(conversation)) }
    }

    func setPinned(_ isPinned: Bool, for conversation: UUID) {
        service.setPinned(isPinned, conversationID: Self.string(conversation))
    }

    func setPinOrder(_ conversations: [UUID]) {
        service.setPinOrder(conversations.map(Self.string))
    }

    func setHidesMedia(_ on: Bool, for conversation: UUID) {
        service.setHidesMedia(on, conversationID: Self.string(conversation))
    }

    func setHidden(_ hidden: Bool, message: UUID, in conversation: UUID) {
        service.setHidden(hidden, messageID: Self.string(message), conversationID: Self.string(conversation))
    }

    func delete(_ conversation: UUID) {
        threads[conversation] = nil
        drafts[conversation] = nil
        // Plain Team's help log goes with its chat (design §7.4), opened this launch or not,
        // through its owner. The engine's delete also owes the erase, so one that fails here is
        // tried again by the service, and the log is not read meanwhile.
        let held = teamChats.removeValue(forKey: conversation)
        held?.chat.close()
        noteTeamAsked(false, in: conversation)
        noteTeamLatest(nil, in: conversation)
        teamStartedForList.remove(conversation)
        if let row = service.conversations.first(where: { $0.id == Self.string(conversation) }), row.kind == .dm,
           let peer = row.peer, service.isPlainTeam(peer.id), let account = service.account.account?.id.lowercased(),
           let url = teamLogURL(account: account) {
            Task { [log = service.teamLog] in await log.erase(url) }
        }
        setPinned(false, for: conversation)
        run { try await self.service.deleteConversation(Self.string(conversation)) }
    }

    /// The DM with one person (the one this device has, or a new one), or a new group.
    func startConversation(with people: [UUID], name: String?) async -> UUID? {
        do {
            if people.count > 1 {
                let id = try await service.createGroup(name: name ?? "", memberAccountIDs: people.map(Self.string))
                return UUID(uuidString: id)
            }
            // Plain Team, offered by New Message while it can be reached: its DM, made again after a
            // delete (the server keeps the sign-up friendship).
            if people.count == 1, people[0] == plainTeamID {
                // Only while it can still be reached when the tap lands (Codex, 2026-12-16).
                guard let team = plainTeamPerson else {
                    failure = .other
                    return nil
                }
                if let existing = conversations.first(where: { $0.isHelpChat })?.id { return existing }
                let friend = Friend(id: Self.string(team.id), handle: team.handle, name: team.name)
                return await listed(UUID(uuidString: try await service.openConversation(with: friend)))
            }
            guard let first = people.first, let friend = service.friends.first(where: { UUID(uuidString: $0.id) == first }) else {
                // Never silent: the sheet that asked says it did not go through.
                failure = .other
                return nil
            }
            if let existing = friend.conversationID.flatMap(UUID.init(uuidString:)) { return existing }
            return await listed(UUID(uuidString: try await service.openConversation(with: friend)))
        } catch {
            failure = (error as? MessagesError) == .offline ? .offline : .other
            return nil
        }
    }

    /// How long a DM just made may take to reach the list before the start says it did not go
    /// through (tests shorten it).
    @ObservationIgnored var newChatListWait: Duration = .seconds(5)

    /// A DM just made is opened only once the list has it (the screen opens what the list knows):
    /// the engine answers with its id before the list's next publish. Waits for that publish; if
    /// it never comes, the sheet says it did not go through (the usual failure line), never a
    /// silent nothing (live run, 2026-12-16: Plain Team's chat made again did not open).
    private func listed(_ id: UUID?) async -> UUID? {
        guard let id else { return nil }
        // The service's own list, not the model's rows: a look costs a scan of ids, nothing made.
        let key = Self.string(id)
        func has() -> Bool { service.conversations.contains { $0.id.lowercased() == key } }
        let deadline = ContinuousClock.now + newChatListWait
        #if DEBUG
        if !has() { debugWaitsForList += 1 }
        #endif
        while !has(), ContinuousClock.now < deadline {
            do { try await Task.sleep(for: .milliseconds(50)) } catch { return nil }
        }
        // The sheet closed meanwhile: nothing to open, and no line over another screen.
        if Task.isCancelled { return nil }
        guard has() else {
            failure = .other
            return nil
        }
        return id
    }

    #if DEBUG
    /// How many starts waited for the list (tests: the start is waiting, not answered early).
    @ObservationIgnored private(set) var debugWaitsForList = 0
    #endif

    func rename(_ conversation: UUID, to name: String) {
        run { try await self.service.renameGroup(Self.string(conversation), name: name) }
    }

    func setPhoto(_ jpeg: Data?, for conversation: UUID) async -> GroupPhotoResult {
        do {
            return try await service.setGroupPhoto(Self.string(conversation), jpeg: jpeg) ? .changed : .pending
        } catch {
            return .failed(Self.failure(error))
        }
    }

    func add(_ people: [UUID], to conversation: UUID) {
        run {
            try await self.service.addMembers(people.map(Self.string), to: Self.string(conversation))
            self.loadMembers(of: conversation)
        }
    }

    func remove(_ person: UUID, from conversation: UUID) {
        run {
            try await self.service.removeMember(Self.string(person), from: Self.string(conversation))
            self.loadMembers(of: conversation)
        }
    }

    func leave(_ conversation: UUID) {
        threads[conversation] = nil
        drafts[conversation] = nil
        setPinned(false, for: conversation)
        run { try await self.service.leaveGroup(Self.string(conversation)) }
    }

    func acceptKeyChange(of person: UUID, change: ChatKeyChange, in conversation: UUID) {
        guard let changeID = change.changeID else { return }
        run { try await self.service.acceptKeyChange(of: Self.string(person), changeID: changeID) }
    }

    /// The engine's own message and person, for safety's sheets (Report, Block).
    func engineMessage(_ message: UUID, in conversation: UUID) -> MessageItem? { item(message, in: conversation) }

    /// What Report… on `message` is about: the engine's message, or the answer of Plain Team's its
    /// chat shows from the help log.
    func reportItem(_ message: UUID, in conversation: UUID) -> MessageItem? {
        if let item = engineMessage(message, in: conversation) { return item }
        let id = Self.string(message)
        guard let peer = enginePeer(of: conversation), service.isPlainTeam(peer.id),
              let answer = team(in: conversation)?.shownAnswers().first(where: { $0.id == id }) else { return nil }
        return answer.item(in: Self.string(conversation), from: peer)
    }

    func enginePeer(of conversation: UUID) -> Friend? {
        service.conversations.first { $0.id == Self.string(conversation) }?.peer
    }

    /// Someone met in `conversation` (a group's member, a reactor) as safety's sheets take them: a
    /// report of them reads that conversation; Block or Unblock follows the block list now.
    func enginePerson(_ person: ChatPerson, in conversation: UUID) -> Friend {
        let id = Self.string(person.id)
        let blocked = service.blockedAccountIDs.contains { $0.lowercased() == id }
        return Friend(id: id, handle: person.handle, name: person.name, conversationID: Self.string(conversation), isBlocked: blocked)
    }

    func card(for url: URL, textReady: @escaping @MainActor (PostCard) -> Void) async -> PostCard? {
        // A card carries only an https page (protocol §9 `card`): any other link stays text.
        guard url.scheme?.lowercased() == "https", LinkFetchRules.isAllowed(url) else { return nil }
        let build = await builder.build(url) { build in
            guard !build.card.isFallback else { return }
            Task { @MainActor in textReady(build.card) }
        }
        return Task.isCancelled ? nil : build.card
    }

    // MARK: Mapping

    nonisolated private static let nobody = UUID(uuidString: "00000000-0000-0000-0000-000000000000")!

    nonisolated static func string(_ id: UUID) -> String { id.uuidString.lowercased() }

    nonisolated static func person(_ friend: Friend) -> ChatPerson {
        ChatPerson(id: UUID(uuidString: friend.id) ?? nobody, name: friend.shownName, handle: friend.handle)
    }

    nonisolated static func person(_ sender: MessageItem.Sender) -> ChatPerson {
        let handle = sender.handle ?? ""
        return ChatPerson(id: UUID(uuidString: sender.accountID) ?? nobody, name: sender.shownName, handle: handle)
    }

    nonisolated static func delivery(_ delivery: MessageItem.Delivery) -> ChatDelivery {
        switch delivery {
        case .sending: .sending
        case .waitingForAccept: .waitingForAccept
        case .sent: .sent
        case .delivered: .delivered
        case .read: .read
        case .failed: .failed
        }
    }

    nonisolated static func message(_ item: MessageItem) -> ChatMessage? {
        guard let id = UUID(uuidString: item.id) else { return nil }
        let sender = person(item.sender)
        var message = ChatMessage(
            id: id, sender: sender, isOwn: item.sender.isMe, text: "", date: item.sentAt, delivery: item.delivery.map(delivery),
            quote: item.reply.flatMap { reply in
                UUID(uuidString: reply.messageID).map {
                    ChatQuote(
                        messageID: $0, author: reply.sender.map { $0.isMe ? String(localized: "You") : person($0).name } ?? "",
                        text: reply.text, isHidden: reply.isHidden
                    )
                }
            },
            reactions: item.reactions.map { ChatReaction(emoji: $0.emoji, count: $0.count, isMine: $0.includesMe, reactorsKey: $0.senders.hashValue) },
            isEdited: item.isEdited, canEdit: item.canEdit, canUnsend: item.canUnsend
        )
        message.notDeliveredTo = item.notDeliveredTo
        message.seenBy = item.seenBy.map(person)
        message.editHistory = item.editHistory
        message.isHidden = item.isHidden
        if let c = item.countdown {
            let phase: ChatCountdown.Phase = switch c.phase {
            case .running: .running
            case .ended: .ended
            case .cancelled: .cancelled
            case .replaced: .replaced
            }
            let span = TimeInterval(c.durationS + c.extensions * Int(MessagesRules.countdownExtendSeconds))
            message.countdown = ChatCountdown(
                key: c.key, phase: phase, start: c.end.addingTimeInterval(-span), end: c.end, extensions: c.extensions,
                answers: c.answers.map { .init(person: person($0.person), answer: $0.answer, isMe: $0.person.isMe) }, myAnswer: c.myAnswer, isMine: c.isMine,
                nudgeHandles: c.nudgeHandles
            )
        }
        // A countdown's +5 or cancel: a centered line, as every new build draws it (chat-timer-plan §5.1).
        if let change = item.countdownChange {
            message.kind = .notice
            let who = item.sender.isMe ? String(localized: "You") : sender.name
            message.text = change == .extend ? String(localized: "\(who) added 5 min") : String(localized: "\(who) cancelled the countdown")
            return message
        }
        message.mentions = item.mentions.compactMap { m in
            UUID(uuidString: m.accountID).map {
                ChatMention(
                    person: $0, handle: m.handle ?? "", range: NSRange(location: m.start, length: m.length), name: m.currentName, isMe: m.isMe
                )
            }
        }
        switch item.content {
        case .text(let text):
            message.text = text
        case .card(let card, let text):
            message.text = text ?? ""
            // The platform comes from Plain's recognizer, never from the message.
            let link = SocialLink(card.url)
            message.card = PostCard(
                url: card.url, platform: link?.platform, authorName: card.authorName, handle: card.handle ?? link?.handle,
                caption: card.caption, title: card.title, imageAspect: card.imageUnavailable ? nil : card.imageAspect,
                isVideo: card.isVideo, durationSeconds: card.durationSeconds
            )
            message.cardImageFile = card.imageFile
            message.cardThumb = card.imageThumb
            // A mention card: the engine set `commentMention` only where the recipient rules hold
            // (comment mentions, design §2.1: a DM, accepted, not a request, the sender not
            // blocked; a `url` naming a comment; `mention` an object). Its menu then offers Remove
            // My Name until it went through.
            if let mention = card.commentMention, let named = SiteCommentLink.target(of: card.url) {
                message.commentMention = ChatCommentMention(comment: named.comment, nameRemoved: mention.nameRemoved)
            }
        case .media(let items, let text):
            message.text = text ?? ""
            message.media = items.map { media(item.id, $0) }
            message.itemsAreUp = item.sender.isMe && items.allSatisfy { $0.state == .ready }
        case .file(let file, let text):
            message.text = text ?? ""
            message.file = ChatFile(
                name: file.name ?? String(localized: "File"), mimeType: file.mimeType, byteSize: file.byteSize, file: file.file,
                state: state(file.state)
            )
            message.itemsAreUp = item.sender.isMe && file.state == .ready
        case .unsent:
            message.kind = .notice
            message.text = item.sender.isMe
                ? String(localized: "You unsent a message.") : String(localized: "\(sender.name) unsent a message.")
        case .unreadable:
            message.kind = .waiting
        case .unsupported:
            message.kind = .notice
            message.text = String(localized: "Update Plain to see this message.")
        case .notice(.keyChanged(let change)):
            message.kind = .keyChange
            message.delivery = nil
            message.keyChange = ChatKeyChange(
                isPending: change.isPending, isDevicesOnly: change.isDevicesOnly, isQuiet: change.isQuiet, changeID: change.changeID
            )
        case .notice(let notice):
            message.kind = .notice
            message.delivery = nil
            message.text = noticeText(notice, by: item.sender)
        }
        return message
    }

    nonisolated static func state(_ state: MessageAttachment.State) -> ChatMedia.State {
        switch state {
        // The user's own item on its way shows its own file; the ring says how far it is.
        case .ready, .uploading: .ready
        case .remote: .remote
        case .loading: .loading
        case .unavailable: .unavailable
        }
    }

    nonisolated static func media(_ message: String, _ a: MessageAttachment) -> ChatMedia {
        ChatMedia(
            id: "\(message)/\(a.index)", index: a.index, kind: a.kind == .video ? .video : .photo,
            aspect: a.width > 0 && a.height > 0 ? Double(a.width) / Double(a.height) : 1, thumb: a.thumb, file: a.file,
            durationSeconds: a.durationMs.map { Double($0) / 1000 }, state: state(a.state)
        )
    }

    /// A group's notice row as one sentence: who did what, "you" for this account
    /// (`MessageItem.Notice.line(by:)`, which the report sheet shares).
    nonisolated static func noticeText(_ notice: MessageItem.Notice, by actor: MessageItem.Sender) -> String {
        notice.line(by: actor)
    }
}
#endif
