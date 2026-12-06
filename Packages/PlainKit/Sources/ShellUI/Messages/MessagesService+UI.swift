#if canImport(UIKit)
import BrowserCore
import FeatureUI
import Foundation
import Messages
import Observation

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
            return row
        }
    }

    var friends: [ChatPerson] { service.friends.filter { !$0.isBlocked }.map(Self.person) }
    var requestCount: Int { service.requests.filter { $0.direction == .incoming }.count }

    var connection: ChatConnection {
        // "Connecting" is quiet: only a connection that is gone is said.
        service.connection == .offline && service.account.isReady && isActive ? .offline : .online
    }

    /// Set by the shell with the app's state: before the first `setActive(true)` the stream is
    /// off by design, and that is no reason to say "You're offline."
    var isActive = false

    let capabilities: ChatCapabilities = .all

    func clearFailure() { failure = nil }

    func setVisible(_ visible: Bool, conversation: UUID) {
        service.setVisible(visible, conversationID: Self.string(conversation))
        if visible {
            service.markRead(Self.string(conversation))
            loadMembers(of: conversation)
        }
    }

    private func thread(_ conversation: UUID) -> MessagesThread {
        if let thread = threads[conversation] { return thread }
        let thread = service.thread(for: Self.string(conversation))
        // A few are kept: the one on screen, and the ones a post tab's Back returns to.
        if threads.count >= 4, let other = threads.keys.first { threads[other] = nil }
        threads[conversation] = thread
        return thread
    }

    func messages(in conversation: UUID) -> [ChatMessage] {
        thread(conversation).messages.compactMap(Self.message)
    }

    func hasEarlier(in conversation: UUID) -> Bool { thread(conversation).hasEarlier }
    func loadEarlier(in conversation: UUID) async { await thread(conversation).loadEarlier() }

    /// What was last read; asking also reads it again, so the info sheet fills in a moment.
    func members(of conversation: UUID) -> [ChatMember] {
        if memberLists[conversation] == nil { loadMembers(of: conversation) }
        return memberLists[conversation] ?? []
    }

    private func loadMembers(of conversation: UUID) {
        guard service.conversations.first(where: { $0.id == Self.string(conversation) })?.kind == .group,
              memberLoads.insert(conversation).inserted else { return }
        Task { [weak self] in
            guard let self else { return }
            let members = await self.service.members(of: Self.string(conversation)).map {
                ChatMember(person: Self.person($0.friend), isAdmin: $0.isAdmin, isMe: $0.isMe)
            }
            self.memberLoads.remove(conversation)
            if self.memberLists[conversation] != members { self.memberLists[conversation] = members }
        }
    }

    func draft(in conversation: UUID) -> String {
        service.conversations.first { $0.id == Self.string(conversation) }?.draft ?? ""
    }

    func setDraft(_ text: String, in conversation: UUID) {
        service.setDraft(text, for: Self.string(conversation))
    }

    // MARK: Messages

    @discardableResult
    func send(text: String, card: PostCard?, replyingTo: UUID?, in conversation: UUID) -> UUID {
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
            cardImage: card?.imageData, replyTo: replyingTo.map(Self.string)
        )
        let id = service.send(outgoing, in: Self.string(conversation))
        return UUID(uuidString: id) ?? UUID()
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

    func edit(_ message: UUID, text: String, in conversation: UUID) {
        guard let item = item(message, in: conversation) else { return }
        run { try await self.service.edit(item, text: text) }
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
            } catch MessagesError.tooLate {
                self?.failure = .tooLate
            } catch MessagesError.offline {
                self?.failure = .offline
            } catch {
                self?.failure = .other
            }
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

    func delete(_ conversation: UUID) {
        threads[conversation] = nil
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
            guard let first = people.first, let friend = service.friends.first(where: { UUID(uuidString: $0.id) == first }) else { return nil }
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
        setPinned(false, for: conversation)
        run { try await self.service.leaveGroup(Self.string(conversation)) }
    }

    /// The engine's own message and person, for safety's sheets (Report, Block).
    func engineMessage(_ message: UUID, in conversation: UUID) -> MessageItem? { item(message, in: conversation) }

    func enginePeer(of conversation: UUID) -> Friend? {
        service.conversations.first { $0.id == Self.string(conversation) }?.peer
    }

    func card(for url: URL, textReady: @escaping @MainActor (PostCard) -> Void) async -> PostCard? {
        guard LinkFetchRules.isAllowed(url) else { return nil }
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
                        text: reply.text
                    )
                }
            },
            reactions: item.reactions.map { ChatReaction(emoji: $0.emoji, count: $0.count, isMine: $0.includesMe) },
            isEdited: item.isEdited, canEdit: item.canEdit, canUnsend: item.canUnsend
        )
        message.notDeliveredTo = item.notDeliveredTo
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
        case .unsent:
            message.kind = .notice
            message.text = item.sender.isMe
                ? String(localized: "You unsent a message.") : String(localized: "\(sender.name) unsent a message.")
        case .unreadable:
            message.kind = .waiting
        case .unsupported:
            message.kind = .notice
            message.text = String(localized: "Update Plain to see this message.")
        }
        return message
    }
}
#endif
