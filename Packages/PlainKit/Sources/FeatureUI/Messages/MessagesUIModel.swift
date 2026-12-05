import BrowserCore
import Foundation

// What the Messages interface needs from its data, and nothing else. Every screen in
// `FeatureUI/Messages` reads and writes through `MessagesUIModel`; the real service
// (`Messages.MessagesService`) joins through one adapter that conforms to it, and the fixtures
// (`MessagesFixtures.swift`) conform to it for captures, UI tests and the design's own review.
//
// The model is observed with Observation: an implementation is `@Observable` (or forwards to one),
// and the screens re-read inside `withObservationTracking` (`MessagesObservation`).

/// A person in Messages: a friend, a group member, or the user.
nonisolated public struct ChatPerson: Identifiable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    /// Without the `@`.
    public var handle: String
    /// The avatar's picture (JPEG or PNG), when the person set one; the initials stand in.
    public var avatar: Data?

    public init(id: UUID, name: String, handle: String, avatar: Data? = nil) {
        self.id = id
        self.name = name
        self.handle = handle
        self.avatar = avatar
    }
}

/// A conversation as the list shows it.
nonisolated public struct ChatSummary: Identifiable, Hashable, Sendable {
    public var id: UUID
    /// A group's name, or the other person's.
    public var title: String
    public var isGroup: Bool
    /// The other person (a DM), or the members but the user (a group), for the avatar.
    public var people: [ChatPerson]
    /// The last message as one line ("Sent a link" for a card with no text).
    public var preview: String
    public var date: Date
    public var unreadCount: Int
    /// Marked unread by hand: the dot shows with no count.
    public var isMarkedUnread: Bool
    /// Nil: not muted. `.distantFuture`: always.
    public var mutedUntil: Date?
    public var isPinned: Bool
    /// The last message is the user's and has not left yet.
    public var isWaitingToSend: Bool
    /// The last message is the user's and failed.
    public var hasFailed: Bool
    /// The draft kept for the conversation, shown in the row in place of the preview.
    public var draft: String?

    public init(
        id: UUID, title: String, isGroup: Bool, people: [ChatPerson], preview: String, date: Date, unreadCount: Int = 0,
        isMarkedUnread: Bool = false, mutedUntil: Date? = nil, isPinned: Bool = false, isWaitingToSend: Bool = false,
        hasFailed: Bool = false, draft: String? = nil
    ) {
        self.id = id
        self.title = title
        self.isGroup = isGroup
        self.people = people
        self.preview = preview
        self.date = date
        self.unreadCount = unreadCount
        self.isMarkedUnread = isMarkedUnread
        self.mutedUntil = mutedUntil
        self.isPinned = isPinned
        self.isWaitingToSend = isWaitingToSend
        self.hasFailed = hasFailed
        self.draft = draft
    }

    public var isUnread: Bool { unreadCount > 0 || isMarkedUnread }

    public func isMuted(at now: Date = Date()) -> Bool {
        mutedUntil.map { $0 > now } ?? false
    }
}

/// Where the user's own message stands.
nonisolated public enum ChatDelivery: String, Hashable, Sendable {
    case sending, sent, delivered, read, failed
}

/// The message a reply quotes.
nonisolated public struct ChatQuote: Hashable, Sendable {
    public var messageID: UUID
    public var author: String
    /// The quoted text, or what stands for it ("Instagram post"); nil when the original is gone.
    public var text: String?

    public init(messageID: UUID, author: String, text: String?) {
        self.messageID = messageID
        self.author = author
        self.text = text
    }
}

nonisolated public struct ChatReaction: Hashable, Sendable {
    public var emoji: String
    public var count: Int
    public var isMine: Bool

    public init(emoji: String, count: Int, isMine: Bool) {
        self.emoji = emoji
        self.count = count
        self.isMine = isMine
    }
}

/// One row of a conversation's history.
nonisolated public struct ChatMessage: Identifiable, Hashable, Sendable {
    public enum Kind: Hashable, Sendable {
        /// Text, a card, or both.
        case message
        /// A line of the conversation itself ("Ana added a device.", "You named the group").
        case notice
        /// A message that cannot be opened yet ("Waiting for this message.").
        case waiting
    }

    public var id: UUID
    public var kind: Kind
    public var sender: ChatPerson
    public var isOwn: Bool
    public var text: String
    /// The shared post's card, built by the sender (`Messages.CardBuilder`).
    public var card: PostCard?
    public var date: Date
    /// The user's own messages only.
    public var delivery: ChatDelivery?
    public var quote: ChatQuote?
    public var reactions: [ChatReaction]
    public var isEdited: Bool

    public init(
        id: UUID, kind: Kind = .message, sender: ChatPerson, isOwn: Bool, text: String, card: PostCard? = nil, date: Date,
        delivery: ChatDelivery? = nil, quote: ChatQuote? = nil, reactions: [ChatReaction] = [], isEdited: Bool = false
    ) {
        self.id = id
        self.kind = kind
        self.sender = sender
        self.isOwn = isOwn
        self.text = text
        self.card = card
        self.date = date
        self.delivery = delivery
        self.quote = quote
        self.reactions = reactions
        self.isEdited = isEdited
    }
}

/// A group's member, with what the user may do about them.
nonisolated public struct ChatMember: Identifiable, Hashable, Sendable {
    public var person: ChatPerson
    public var isAdmin: Bool
    public var isMe: Bool
    public var id: UUID { person.id }

    public init(person: ChatPerson, isAdmin: Bool, isMe: Bool) {
        self.person = person
        self.isAdmin = isAdmin
        self.isMe = isMe
    }
}

/// Why Messages cannot reach its server, named (`messages-placement.md`, "Pending items").
nonisolated public enum ChatConnection: Hashable, Sendable {
    case online
    case offline
    case cellularOff
    case unreachable
}

/// How long a mute lasts (`messages.md` §5).
nonisolated public enum ChatMute: CaseIterable, Hashable, Sendable {
    case hour, eightHours, week, always

    public func until(from now: Date) -> Date {
        switch self {
        case .hour: now.addingTimeInterval(3600)
        case .eightHours: now.addingTimeInterval(8 * 3600)
        case .week: now.addingTimeInterval(7 * 86400)
        case .always: .distantFuture
        }
    }
}

/// The Messages interface's data. Reads are cheap and synchronous (the implementation keeps what
/// the screens show in memory); writes return at once and show optimistically, as the outbox
/// does. Everything here is main-actor state: the work behind it is the implementation's.
@MainActor
public protocol MessagesUIModel: AnyObject {
    var me: ChatPerson { get }
    /// Every conversation, newest first; the list puts the pinned ones on top itself.
    var conversations: [ChatSummary] { get }
    /// People a new conversation can start with.
    var friends: [ChatPerson] { get }
    /// First messages and group adds waiting for an answer.
    var requestCount: Int { get }
    var connection: ChatConnection { get }

    /// The conversation's history, oldest first.
    func messages(in conversation: UUID) -> [ChatMessage]
    func members(of conversation: UUID) -> [ChatMember]

    func draft(in conversation: UUID) -> String
    func setDraft(_ text: String, in conversation: UUID)

    /// Sends text, a card, or both. Returns the new message's id; it shows at once as `sending`.
    @discardableResult
    func send(text: String, card: PostCard?, replyingTo: UUID?, in conversation: UUID) -> UUID
    func retry(_ message: UUID, in conversation: UUID)
    /// Removes a message that never left (Cancel on a failed or waiting one).
    func discard(_ message: UUID, in conversation: UUID)
    /// Adds the user's reaction, or takes it back when it is already theirs.
    func toggleReaction(_ emoji: String, on message: UUID, in conversation: UUID)
    func edit(_ message: UUID, text: String, in conversation: UUID)
    func unsend(_ message: UUID, in conversation: UUID)
    /// Whether the edit and unsend windows are still open for the user's own message.
    func canEdit(_ message: ChatMessage) -> Bool
    func canUnsend(_ message: ChatMessage) -> Bool

    func markRead(_ conversation: UUID)
    func markUnread(_ conversation: UUID)
    func setMute(_ mute: ChatMute?, for conversation: UUID)
    func setPinned(_ pinned: Bool, for conversation: UUID)
    func delete(_ conversation: UUID)

    /// A DM with one person (the existing one when there is one) or a new group.
    func startConversation(with people: [UUID], name: String?) -> UUID
    func rename(_ conversation: UUID, to name: String)
    func add(_ people: [UUID], to conversation: UUID)
    func remove(_ person: UUID, from conversation: UUID)
    func leave(_ conversation: UUID)

    /// The card for a link in the composer: text first (`textReady`), the picture after. Nil when
    /// the address is no link Plain shows as a card.
    func card(for url: URL, textReady: @escaping @MainActor (PostCard) -> Void) async -> PostCard?
}

extension MessagesUIModel {
    public func summary(_ conversation: UUID) -> ChatSummary? {
        conversations.first { $0.id == conversation }
    }
}

/// Runs `apply` now and again after every change to what it read from an `@Observable` model,
/// until `owner` goes away. One re-read per run loop turn, however many values changed.
@MainActor
enum MessagesObservation {
    static func track(_ owner: AnyObject, _ apply: @escaping @MainActor () -> Void) {
        withObservationTracking {
            apply()
        } onChange: { [weak owner] in
            Task { @MainActor [weak owner] in
                guard let owner else { return }
                track(owner, apply)
            }
        }
    }
}
