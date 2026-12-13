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
    @ObservationIgnored private let builder = CardBuilder()
    @ObservationIgnored private let defaults: UserDefaults
    /// Members by group, as last read from the engine.
    private var memberLists: [UUID: [ChatMember]] = [:]
    @ObservationIgnored private var memberLoads: Set<UUID> = []
    @ObservationIgnored private var drafts: [UUID: String] = [:]
    /// Countdowns this account sent in the last day (the sender's cap, chat-timer-plan §14.8 R20),
    /// read when a conversation opens and after each one sent.
    private var countdownCounts: [UUID: (hour: Int, day: Int)] = [:]
    /// When the store was last asked for a chat's caps from the composer (at most once a minute).
    @ObservationIgnored private var countdownCountsAsked: [UUID: Date] = [:]
    @ObservationIgnored private var draftMentionList: [UUID: [ChatComposerMention]] = [:]
    private(set) var failure: ChatFailure?

    /// Where pins lived before they belonged to the account: moved to the account once.
    private static let pinnedKey = "messages.pinned"

    init(service: MessagesService, defaults: UserDefaults = TestIsolation.defaults) {
        self.service = service
        self.defaults = defaults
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

    var conversations: [ChatSummary] {
        movePinsToAccount()
        return service.conversations.compactMap { summary in
            guard let id = UUID(uuidString: summary.id) else { return nil }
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
            row.hidesMedia = service.hidesMediaAhead[summary.id.lowercased()] ?? summary.hidesMedia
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

    func setVisible(_ visible: Bool, conversation: UUID) {
        if visible { self.visible.insert(conversation) } else { self.visible.remove(conversation) }
        service.setVisible(visible, conversationID: Self.string(conversation))
        // Off screen, nothing is being written here (the engine ends it too).
        if !visible { service.setTyping(false, conversationID: Self.string(conversation)) }
        if visible {
            service.markRead(Self.string(conversation))
            loadMembers(of: conversation)
            Task { self.countdownCounts[conversation] = await self.service.ownCountdownCounts(conversationID: Self.string(conversation)) }
        }
    }

    func setTyping(_ typing: Bool, in conversation: UUID) {
        service.setTyping(typing, conversationID: Self.string(conversation))
    }

    private func thread(_ conversation: UUID) -> MessagesThread {
        if let thread = threads[conversation] { return thread }
        let thread = service.thread(for: Self.string(conversation))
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
        let messages = thread(conversation).messages.compactMap(Self.message)
        let chat = Self.string(conversation)
        let marks = service.hiddenAhead
        // Hide Media set here, until every publication has it: a quote of a message outside the
        // loaded window holds back, as its target can't be judged (the conversation judges the
        // loaded ones, `HiddenVisit.apply`).
        let quotesAhead = service.hidesMediaAhead[chat] == true
        guard !marks.isEmpty || quotesAhead else { return messages }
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


    func hasEarlier(in conversation: UUID) -> Bool { thread(conversation).hasEarlier }
    func loadEarlier(in conversation: UUID) async { await thread(conversation).loadEarlier() }

    /// What was last read. The list is read again whenever the group's row changed since (a
    /// join, a leave, a swap of one member for another at the same size, an admin change, a
    /// rename: each moves the row), so the info sheet follows in a moment (review §4: a swap kept
    /// the old names).
    func members(of conversation: UUID) -> [ChatMember] {
        let cached = memberLists[conversation]
        let row = service.conversations.first { $0.id == Self.string(conversation) }
        // The newest join or leave line of the history on screen: a swap of one member for
        // another leaves the row's size alone, but adds these lines.
        let change = threads[conversation]?.messages.last { item in
            if case .notice(let notice) = item.content {
                switch notice {
                case .added, .removed, .left, .created: return true
                case .renamed, .photoChanged, .keyChanged: return false
                }
            }
            return false
        }?.id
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
        let counts = countdownCounts[conversation] ?? (0, 0)
        countdownCounts[conversation] = (counts.hour + 1, counts.day + 1)
        return UUID(uuidString: id) ?? UUID()
    }

    /// The sender's caps (chat-timer-plan §14.8 R20): 4 an hour in this chat, from what this
    /// phone shows of it.
    func canStartCountdown(in conversation: UUID) -> Bool {
        let counts = countdownCounts[conversation] ?? (0, 0)
        // At the cap, ask the store again (the hour may have passed, code review B2 #16); the
        // next look at the composer sees the answer.
        if counts.hour >= MessagesRules.countdownsPerHour || counts.day >= FixedChoices.messagesCountdownsPerDay,
           Date().timeIntervalSince(countdownCountsAsked[conversation] ?? .distantPast) > 60 {
            countdownCountsAsked[conversation] = Date()
            Task {
                let fresh = await self.service.ownCountdownCounts(conversationID: Self.string(conversation))
                if self.countdownCounts[conversation].map({ $0 != fresh }) ?? true { self.countdownCounts[conversation] = fresh }
            }
        }
        return counts.hour < MessagesRules.countdownsPerHour && counts.day < FixedChoices.messagesCountdownsPerDay
    }

    func answerCountdown(_ answer: CountdownAnswer?, on message: UUID, in conversation: UUID) {
        guard let item = item(message, in: conversation) else { return }
        Signposts.signposter.emitEvent(Signposts.messagesCountdownAnswer, "bubble")
        run { try await self.service.answerCountdown(answer, to: item) }
    }

    func changeCountdown(_ change: ChatCountdownChange, on message: UUID, in conversation: UUID) {
        guard let item = item(message, in: conversation) else { return }
        switch change {
        case .extend:
            Signposts.signposter.emitEvent(Signposts.messagesCountdownExtend)
            run { try await self.service.changeCountdown(.extend, of: item, words: CountdownWording.addedFive) }
        case .cancel:
            Signposts.signposter.emitEvent(Signposts.messagesCountdownCancel)
            run { try await self.service.changeCountdown(.cancel, of: item, words: CountdownWording.cancelled) }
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
        thread(conversation).message(Self.string(message))
    }

    func retry(_ message: UUID, in conversation: UUID) {
        if let item = item(message, in: conversation) { service.retry(item) }
    }

    func discard(_ message: UUID, in conversation: UUID) {
        if let item = item(message, in: conversation) { service.deleteLocally(item) }
    }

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
        guard let item = item(message, in: conversation) else { return }
        run { try await self.service.unsend(item) }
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

    func setHidesMedia(_ on: Bool, for conversation: UUID) {
        service.setHidesMedia(on, conversationID: Self.string(conversation))
    }

    func setHidden(_ hidden: Bool, message: UUID, in conversation: UUID) {
        service.setHidden(hidden, messageID: Self.string(message), conversationID: Self.string(conversation))
    }

    func delete(_ conversation: UUID) {
        threads[conversation] = nil
        drafts[conversation] = nil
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
            guard let first = people.first, let friend = service.friends.first(where: { UUID(uuidString: $0.id) == first }) else {
                // Never silent: the sheet that asked says it did not go through.
                failure = .other
                return nil
            }
            if let existing = friend.conversationID.flatMap(UUID.init(uuidString:)) { return existing }
            return UUID(uuidString: try await service.openConversation(with: friend))
        } catch {
            failure = (error as? MessagesError) == .offline ? .offline : .other
            return nil
        }
    }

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
        service.acceptKeyChange(of: Self.string(person), devicesOnly: change.isDevicesOnly)
    }

    /// The engine's own message and person, for safety's sheets (Report, Block).
    func engineMessage(_ message: UUID, in conversation: UUID) -> MessageItem? { item(message, in: conversation) }

    func enginePeer(of conversation: UUID) -> Friend? {
        service.conversations.first { $0.id == Self.string(conversation) }?.peer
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
            reactions: item.reactions.map { ChatReaction(emoji: $0.emoji, count: $0.count, isMine: $0.includesMe) },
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
                answers: c.answers.map { .init(person: person($0.person), answer: $0.answer) }, myAnswer: c.myAnswer, isMine: c.isMine,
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
        case .file(let file, let text):
            message.text = text ?? ""
            message.file = ChatFile(
                name: file.name ?? String(localized: "File"), mimeType: file.mimeType, byteSize: file.byteSize, file: file.file,
                state: state(file.state)
            )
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
            message.keyChange = ChatKeyChange(isPending: change.isPending, isDevicesOnly: change.isDevicesOnly, isQuiet: change.isQuiet)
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

    /// A group's notice row as one sentence: who did what, "you" for this account.
    nonisolated static func noticeText(_ notice: MessageItem.Notice, by actor: MessageItem.Sender) -> String {
        let who = actor.shownName
        func names(_ people: [MessageItem.Sender]) -> String {
            let shown = people.map { $0.isMe ? String(localized: "you") : $0.shownName }
            return ListFormatter.localizedString(byJoining: shown)
        }
        switch notice {
        case .created:
            return actor.isMe ? String(localized: "You created the group.") : String(localized: "\(who) created the group.")
        case .added(let people):
            return actor.isMe ? String(localized: "You added \(names(people)).") : String(localized: "\(who) added \(names(people)).")
        case .removed(let people):
            return actor.isMe ? String(localized: "You removed \(names(people)).") : String(localized: "\(who) removed \(names(people)).")
        case .left:
            return actor.isMe ? String(localized: "You left the group.") : String(localized: "\(who) left the group.")
        case .renamed(let name?):
            return actor.isMe ? String(localized: "You named the group “\(name)”.") : String(localized: "\(who) named the group “\(name)”.")
        case .renamed(nil):
            return actor.isMe ? String(localized: "You removed the group's name.") : String(localized: "\(who) removed the group's name.")
        case .photoChanged(removed: false):
            return actor.isMe ? String(localized: "You changed the group photo.") : String(localized: "\(who) changed the group photo.")
        case .photoChanged(removed: true):
            return actor.isMe ? String(localized: "You removed the group photo.") : String(localized: "\(who) removed the group photo.")
        case .keyChanged(let change):
            // Shown as its own row (`ChatKeyChangeCell`); this is its words anywhere else.
            if change.isQuiet {
                return change.isDevicesOnly ? String(localized: "\(who)'s devices changed.") : String(localized: "\(who)'s key changed.")
            }
            return change.isPending
                ? (change.isDevicesOnly ? String(localized: "\(who)'s devices changed.") : String(localized: "\(who)'s identity changed."))
                : (change.isDevicesOnly ? String(localized: "You accepted \(who)'s devices.") : String(localized: "You accepted \(who)'s new key."))
        }
    }
}
#endif
