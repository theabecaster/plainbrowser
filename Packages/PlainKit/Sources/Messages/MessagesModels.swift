import Foundation
import MessagesCore

// The value types Messages' UI reads (docs/research/messages.md §8, "The app"). Plain values:
// Sendable, Hashable, built off the main thread and handed over whole. Ids are lowercase UUID
// strings, as on the wire (docs/messages-api.md §3).

/// The signed-in account.
public struct MessagesAccount: Hashable, Sendable {
    public let id: String
    /// Lowercase, without `@`. Nil until the handle step is done.
    public var handle: String?
    public var memberNumber: Int
    public var createdAt: Date

    public init(id: String, handle: String?, memberNumber: Int, createdAt: Date = Date(timeIntervalSince1970: 0)) {
        self.id = id
        self.handle = handle
        self.memberNumber = memberNumber
        self.createdAt = createdAt
    }
}

/// Where the account stands. The UI shows one screen per case.
public enum MessagesAccountState: Hashable, Sendable {
    /// Not read from the Keychain yet (the first moments after launch).
    case loading
    case signedOut
    /// Signed in, no handle yet: the handle step.
    case needsHandle(MessagesAccount)
    /// Signed in with a handle; the device is publishing its keys.
    case settingUp(MessagesAccount)
    case ready(MessagesAccount)
    /// The session ended: "Sign in again to get messages."
    case signInAgain
    /// The server refuses this build: "Update Plain to use Messages."
    case updateRequired
    case banned

    public var account: MessagesAccount? {
        switch self {
        case .needsHandle(let a), .settingUp(let a), .ready(let a): a
        default: nil
        }
    }

    public var isReady: Bool { if case .ready = self { true } else { false } }
}

/// Where setting up this device stands while the account is `.settingUp` (review B3,
/// docs/messages-protocol.md §6 "Asking first").
public enum MessagesSetupStep: Hashable, Sendable {
    /// Publishing this device's keys.
    case publishing
    /// The account key lives on the person's other iPhone and has not reached this one through
    /// iCloud Keychain yet: a short, bounded wait.
    case waitingForKey
    /// The wait ended without the key. The phone keeps looking for it and enrolls by itself if it
    /// comes; meanwhile the person may Start Fresh on this iPhone with a new key (the other
    /// devices are signed out of Messages, friends see a key change). Kept across launches.
    case keyMissing
    /// The account is on as many devices as it can be, and every one is in use.
    case tooManyDevices
}

/// Why this device's session ended, when the server said (docs/messages-auth.md §7.6).
public enum MessagesSessionEnd: String, Hashable, Sendable, Codable {
    /// Messages was set up again on another iPhone, with a new account key.
    case replaced = "device_replaced"
    /// Another device removed this one from the account.
    case removed = "device_removed"
    /// The account was deleted from another device. This phone's Messages data is gone too.
    case accountDeleted = "account_deleted"
}

/// The event stream's state, for a quiet "Connecting" mark. Never blocks the UI.
public enum MessagesConnection: Hashable, Sendable {
    case offline, connecting, connected
}

/// What a signed-in person is to this account.
public struct Friend: Identifiable, Hashable, Sendable {
    /// The account id.
    public let id: String
    public var handle: String
    /// The name the person set, when one came; else show the handle.
    public var name: String?
    /// The DM with this person, when one exists on this device.
    public var conversationID: String?
    public var isBlocked: Bool

    public init(id: String, handle: String, name: String? = nil, conversationID: String? = nil, isBlocked: Bool = false) {
        self.id = id
        self.handle = handle
        self.name = name
        self.conversationID = conversationID
        self.isBlocked = isBlocked
    }

    /// What Messages calls this person (`ShownName`): the name they set, else the bare handle.
    public var shownName: String { ShownName.of(name: name, handle: handle) }
}

/// A first message or group add from someone this account has not accepted (plan §5, "Message
/// requests"): Accept, Block, Delete. Outgoing ones wait for the other side.
public struct FriendRequest: Identifiable, Hashable, Sendable {
    public enum Direction: Hashable, Sendable { case incoming, outgoing }

    /// The conversation id: a request is a conversation in its `request` state.
    public let id: String
    public var direction: Direction
    public var from: Friend
    /// The one message a request may carry, as one line, when it has arrived and opened.
    public var preview: String?
    /// That message's link card, with its picture once fetched (owner, 2026-12-07): the request
    /// shows it as a card. Nil for a text.
    public var card: MessageCard?
    /// The words sent with the card, if any.
    public var text: String?
    public var receivedAt: Date
    /// A group invite: `from` is the person who added this account.
    public var isGroup: Bool
    /// A group invite's name, when it has arrived: "Ana added you to <title>".
    public var groupTitle: String?

    public init(
        id: String, direction: Direction, from: Friend, preview: String?, receivedAt: Date, isGroup: Bool = false, groupTitle: String? = nil
    ) {
        self.id = id
        self.direction = direction
        self.from = from
        self.preview = preview
        self.receivedAt = receivedAt
        self.isGroup = isGroup
        self.groupTitle = groupTitle
    }
}

/// One row of the conversation list.
/// A chat's running countdown as its list row shows it: the countdown message's client id, and
/// its start and end on this phone's clock; and its sender's account id (the composer: one's own
/// is replaced by a new one, someone else's blocks one, owner 2026-12-15).
public struct RunningCountdown: Hashable, Sendable {
    public var messageID: String
    public var start: Date
    public var end: Date
    public var sender: String

    public init(messageID: String, start: Date, end: Date, sender: String = "") {
        self.messageID = messageID
        self.start = start
        self.end = end
        self.sender = sender
    }
}

public struct ConversationSummary: Identifiable, Hashable, Sendable {
    public enum Kind: Hashable, Sendable { case dm, group }

    public let id: String
    public var kind: Kind
    /// A DM: the other person's name or handle. A group: its name, or its members' handles.
    public var title: String
    /// A DM's other member.
    public var peer: Friend?
    public var memberCount: Int
    /// The last message as one line, already reduced ("Photo", a card's title, "Message unsent").
    public var preview: String?
    public var previewIsOwn: Bool
    /// The last own message's state, when the last message is this account's.
    public var previewDelivery: MessageItem.Delivery?
    public var lastActivity: Date
    public var unreadCount: Int
    /// Of `unreadCount`, the messages that mention this account or reply to it, in a group (0 in
    /// a DM): they still raise the badge in a muted group (notifications §5), and the list marks
    /// the row with `@` (group mentions).
    public var unreadMentions = 0
    /// The draft's mentions (group mentions), in `draft`'s UTF-16 units.
    public var draftMentions: [OutgoingMention] = []
    /// Text typed and not sent, kept on this device.
    public var draft: String?
    /// Nil: not muted. `.distantFuture`: always.
    public var mutedUntil: Date?
    /// This account sent a request the other side has not accepted: "Waiting for Ana to accept."
    public var isWaitingForAccept: Bool
    /// Nothing can be sent here: this account was removed from the group, or the conversation
    /// cannot be verified ("Can't verify this group."). The history stays readable.
    public var isReadOnly = false
    /// This account is an admin of the group.
    public var isAdmin = false
    /// Pinned on the account (its settings record): the same on every device.
    public var isPinned = false
    /// Its place among the pinned, first 0 (the account's order, `pins` in the settings record);
    /// nil when not pinned.
    public var pinOrder: Int?
    /// Marked unread on the account until it is read.
    public var isMarkedUnread = false
    /// Hide Media: every photo, video, file and link here is covered until shown.
    public var hidesMedia = false
    /// The message `preview` stands for (its client id), and whether the line hides it: how a
    /// Hide made here knows the list has it (`MessagesService.settle`).
    public var previewMessageID: String?
    public var previewIsHidden = false
    /// The kind of Plain Team's mark on the message `preview` stands for (`welcome`: the app may
    /// show its own words for it in the app's language), nil for any other message.
    public var previewTeamKind: TeamMark.Kind?
    /// Deleted here (or on another phone of the account) before: what it held then is gone.
    public var wasCleared = false
    /// The chat's marked messages (client ids): a delivered notification of one goes
    /// (`NotificationRows.revealing`), and a Hide made here knows the list has it.
    public var hiddenMessageIDs: Set<String> = []
    /// Why nothing can be sent here, when `isReadOnly`.
    public var readOnlyReason: ReadOnlyReason?
    /// Members whose key change waits for this account's Accept. In a DM, what is sent waits for
    /// it too; in a group it goes to everyone else.
    public var keyChanged: [Friend] = []
    /// The countdown running here now, for the list row's ring and time (owner, 2026-12-14). Nil
    /// when none runs. The row hides it by itself once `end` passes, so no read is needed then.
    public var runningCountdown: RunningCountdown?

    public enum ReadOnlyReason: Hashable, Sendable {
        /// This account left the group from another of its devices.
        case left
        /// An admin removed this account.
        case removed
        /// The group's membership could not be verified ("Can't verify this group.").
        case unverifiable
    }

    public init(
        id: String, kind: Kind, title: String, peer: Friend? = nil, memberCount: Int = 2, preview: String? = nil,
        previewIsOwn: Bool = false, previewDelivery: MessageItem.Delivery? = nil, lastActivity: Date, unreadCount: Int = 0,
        draft: String? = nil, mutedUntil: Date? = nil, isWaitingForAccept: Bool = false
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        self.peer = peer
        self.memberCount = memberCount
        self.preview = preview
        self.previewIsOwn = previewIsOwn
        self.previewDelivery = previewDelivery
        self.lastActivity = lastActivity
        self.unreadCount = unreadCount
        self.draft = draft
        self.mutedUntil = mutedUntil
        self.isWaitingForAccept = isWaitingForAccept
    }

    public var isMuted: Bool { mutedUntil.map { $0 > Date() } ?? false }
}

/// A shared post's card as a message carries it (plan §4 "The card", protocol §9 `card`). The
/// platform mark is never in here: the UI reads it from `url` with Plain's own recognizer.
public struct MessageCard: Hashable, Sendable {
    public var url: URL
    public var title: String?
    public var caption: String?
    public var authorName: String?
    public var handle: String?
    public var isVideo: Bool
    public var durationSeconds: Int?
    /// The picture's width over height, known before the picture itself, so the card never moves.
    public var imageAspect: Double?
    /// A tiny blurred stand-in that travels inside the message (at most a few KB).
    public var imageThumb: Data?
    /// The picture on disk (JPEG), once it has been fetched and opened. Decode it off the main thread.
    public var imageFile: URL?
    /// The picture expired on the server or failed for good: the card stands without it.
    public var imageUnavailable: Bool

    public init(
        url: URL, title: String? = nil, caption: String? = nil, authorName: String? = nil, handle: String? = nil,
        isVideo: Bool = false, durationSeconds: Int? = nil, imageAspect: Double? = nil, imageThumb: Data? = nil,
        imageFile: URL? = nil, imageUnavailable: Bool = false
    ) {
        self.url = url
        self.title = title
        self.caption = caption
        self.authorName = authorName
        self.handle = handle
        self.isVideo = isVideo
        self.durationSeconds = durationSeconds
        self.imageAspect = imageAspect
        self.imageThumb = imageThumb
        self.imageFile = imageFile
        self.imageUnavailable = imageUnavailable
    }

    /// A mention card (comment mentions, docs/research/comment-mentions-design.md §2.1): set only
    /// when the card passes the recipient rules in its conversation (a DM, accepted, not a
    /// request, the sender not blocked). Nil for an ordinary card, a comment card in a group or a
    /// request included, whose `page` is never used.
    public var commentMention: CommentMentionCard?
}

/// What a mention card adds to a comment card.
public struct CommentMentionCard: Hashable, Sendable {
    /// The exact page the card opens, when its `page` passed the rules; nil opens the host's
    /// root.
    public var page: URL?
    /// This account removed its name from the comment (design §1.4): Remove My Name leaves the
    /// card's menu.
    public var nameRemoved: Bool

    public init(page: URL?, nameRemoved: Bool = false) {
        self.page = page
        self.nameRemoved = nameRemoved
    }
}

/// A photo, video or file of a message (protocol §9 `media` and `file`).
public struct MessageAttachment: Hashable, Sendable {
    public enum Kind: Int, Hashable, Sendable { case photo = 0, video = 1, file = 4 }

    public enum State: Hashable, Sendable {
        /// On this device (`file`).
        case ready
        /// On the server; it loads by itself (photos, small videos) or on a tap.
        case remote
        case loading
        /// The user's own, going up.
        case uploading
        /// Gone from the server or failed for good: "No longer available".
        case unavailable
    }

    public var index: Int
    public var kind: Kind
    public var width: Int
    public var height: Int
    public var durationMs: UInt64?
    /// The inline stand-in (≤ 2 KB JPEG).
    public var thumb: Data?
    public var file: URL?
    public var state: State
    /// A file's name, as its sender gave it.
    public var name: String?
    public var mimeType: String
    /// The file's own size (decrypted), in bytes.
    public var byteSize: Int64

    public init(
        index: Int, kind: Kind, width: Int = 0, height: Int = 0, durationMs: UInt64? = nil, thumb: Data? = nil, file: URL? = nil,
        state: State, name: String? = nil, mimeType: String, byteSize: Int64 = 0
    ) {
        self.index = index
        self.kind = kind
        self.width = width
        self.height = height
        self.durationMs = durationMs
        self.thumb = thumb
        self.file = file
        self.state = state
        self.name = name
        self.mimeType = mimeType
        self.byteSize = byteSize
    }
}

/// A photo, video or file the composer hands over. `file` is the picked copy: the engine copies
/// it into its own folder before `send` returns, then prepares it off the main thread (a photo
/// downscaled and re-encoded as JPEG without its location, a video compressed to MP4).
public struct OutgoingAttachment: Hashable, Sendable {
    public enum Kind: Hashable, Sendable { case photo, video, file }

    public var kind: Kind
    public var file: URL
    /// A file's name as the other side sees it.
    public var name: String?
    public var mimeType: String?
    /// The composer's small picture, shown in the bubble until the upload's own is made.
    public var thumb: Data?
    public var width: Int?
    public var height: Int?
    public var durationMs: UInt64?
    /// Already in its final form (tests, a re-send): no preparing. `width`, `height` and, for a
    /// video, `durationMs` must be set.
    public var isPrepared: Bool

    public init(
        kind: Kind, file: URL, name: String? = nil, mimeType: String? = nil, thumb: Data? = nil, width: Int? = nil, height: Int? = nil,
        durationMs: UInt64? = nil, isPrepared: Bool = false
    ) {
        self.kind = kind
        self.file = file
        self.name = name
        self.mimeType = mimeType
        self.thumb = thumb
        self.width = width
        self.height = height
        self.durationMs = durationMs
        self.isPrepared = isPrepared
    }
}

/// One message as the conversation shows it.
public struct MessageItem: Identifiable, Hashable, Sendable {
    public enum Content: Hashable, Sendable {
        case text(String)
        /// A card, with the text sent along with it, if any.
        case card(MessageCard, text: String?)
        /// Photos and videos (1 to 10), with a caption.
        case media([MessageAttachment], text: String?)
        /// A document, with a caption.
        case file(MessageAttachment, text: String?)
        /// "Message unsent".
        case unsent
        /// It reached this device and could not be read ("Message could not be decrypted").
        case unreadable
        /// A kind this build does not know: "Update Plain to see this message."
        case unsupported
        /// A line of the conversation itself: who joined, left or renamed the group. `sender` is
        /// the person who did it.
        case notice(Notice)
    }

    /// What a notice row says happened.
    public enum Notice: Hashable, Sendable {
        case created
        case added([Sender])
        case removed([Sender])
        case left
        /// Nil: the name was cleared (the group shows its members).
        case renamed(String?)
        /// The group's photo was changed, or removed.
        case photoChanged(removed: Bool)
        /// The sender's key changed (a new phone without the account key, a reset, a
        /// reinstall): "Ana's identity changed." with Accept while it waits, "You accepted Ana's
        /// new key." once accepted on any of the account's devices. This device's own line.
        case keyChanged(KeyChange)
    }

    /// Where a key change stands, for its row.
    public struct KeyChange: Hashable, Sendable {
        /// Waiting for Accept: the row offers it, and the sender's messages are held.
        public var isPending: Bool
        /// The same key with another device list (protocol §5 "Forks"): "Ana's devices changed."
        /// A code can't settle it; only Accept does.
        public var isDevicesOnly: Bool
        /// Taken by itself, a friend nobody on the account verified ("hold only verified
        /// friends"): the quiet notice, "Leo's key changed." with Check Code, never Accept.
        public var isQuiet: Bool
        /// Which change waits (its list's hash): Accept takes this one and never a later one. Nil
        /// when none does.
        public var changeID: String?

        public init(isPending: Bool, isDevicesOnly: Bool = false, isQuiet: Bool = false, changeID: String? = nil) {
            self.isPending = isPending
            self.isDevicesOnly = isDevicesOnly
            self.isQuiet = isQuiet
            self.changeID = changeID
        }
    }

    /// The states under the last own message (plan §5, row 1). Ordered: a later one never moves back.
    public enum Delivery: Int, Hashable, Sendable, Comparable {
        /// In the outbox, not accepted by the server yet.
        case sending
        /// Held until the other side accepts the request.
        case waitingForAccept
        case sent
        case delivered
        case read
        /// "Not Delivered", with Retry.
        case failed

        public static func < (a: Delivery, b: Delivery) -> Bool { a.rawValue < b.rawValue }
    }

    public struct Sender: Hashable, Sendable {
        public let accountID: String
        public var handle: String?
        public var name: String?
        public var isMe: Bool

        public init(accountID: String, handle: String?, name: String? = nil, isMe: Bool) {
            self.accountID = accountID
            self.handle = handle
            self.name = name
            self.isMe = isMe
        }

        /// What Messages calls this sender (`ShownName`).
        public var shownName: String { ShownName.of(name: name, handle: handle ?? "") }
    }

    public struct Reaction: Hashable, Sendable {
        public var emoji: String
        public var count: Int
        /// This account is one of them.
        public var includesMe: Bool
        public var senders: [String]
        /// Who they are, as `senders` (filled only where the people are asked for: the reactions'
        /// card, `MessagesService.reactors`; a conversation's rows leave it empty).
        public var people: [Sender]

        public init(emoji: String, count: Int, includesMe: Bool, senders: [String], people: [Sender] = []) {
            self.emoji = emoji
            self.count = count
            self.includesMe = includesMe
            self.senders = senders
            self.people = people
        }
    }

    /// A mention in the message's text (group mentions): who, and where its sent words sit
    /// (UTF-16 units of `text`). `currentName`: the person's name as this phone shows them now,
    /// when the words named them and they are still a member; nil keeps the sent words.
    public struct Mention: Hashable, Sendable {
        public let accountID: String
        public var handle: String?
        public let start: Int
        public let length: Int
        public var currentName: String?
        /// The mention names this account.
        public var isMe = false

        public init(accountID: String, handle: String?, start: Int, length: Int, currentName: String?, isMe: Bool = false) {
            self.accountID = accountID
            self.handle = handle
            self.start = start
            self.length = length
            self.currentName = currentName
            self.isMe = isMe
        }
    }

    /// The quote above a reply. `text` nil: "Original message not available".
    public struct ReplyQuote: Hashable, Sendable {
        public let messageID: String
        public var sender: Sender?
        public var text: String?
        /// The quoted message is hidden (marked, or media in a Hide Media chat): its words show
        /// only while it is shown.
        public var isHidden = false

        public init(messageID: String, sender: Sender?, text: String?, isHidden: Bool = false) {
            self.messageID = messageID
            self.sender = sender
            self.text = text
            self.isHidden = isHidden
        }
    }

    /// The message's client id: stable from the send tap on, so a bubble never changes identity.
    public let id: String
    public let conversationID: String
    public var sender: Sender
    public var sentAt: Date
    public var content: Content
    public var reply: ReplyQuote?
    public var reactions: [Reaction]
    /// Own messages only.
    public var delivery: Delivery?
    /// Own messages only: the people it has not reached because their identity change waits for
    /// Accept ("Not delivered to Ana"), by shown name. Empty once it reaches them.
    public var notDeliveredTo: [String] = []
    public var editCount: Int
    /// Earlier texts, oldest first, for "Edited" on tap.
    public var editHistory: [String]
    /// The rules of plan §5 already applied (own, text or a caption, inside 15 minutes, under 5 edits).
    public var canEdit: Bool
    /// Own, inside 2 minutes (`MessagesRules.unsendWindowMs`).
    public var canUnsend: Bool
    /// Marked hidden on this account (Hide): covered until shown.
    public var isHidden = false
    /// The mentions in `text` (a group's), in order.
    public var mentions: [Mention] = []
    /// A group: the members whose read position is this message, the last they read (a face
    /// each under it, group-seen). Never this account, never the message's own author, never
    /// with Read Receipts off. In the order of their names.
    public var seenBy: [Sender] = []
    /// Plain Team's mark on a message it sent (design §6.2): who wrote it and the place it opens.
    /// Stored only for Plain Team's account; honoured only while its key is the shipped one
    /// (`MessagesService.plainTeamTrusted`).
    public var team: TeamMark?
    /// The countdown this message carries (docs/research/chat-timer-plan.md §13), nil for none
    /// (or a void one: the message is text).
    public var countdown: MessageCountdown?
    /// This message is a countdown's +5 or cancel (chat-timer-plan §5.1): drawn as a centered line.
    public var countdownChange: CountdownChange?

    public init(
        id: String, conversationID: String, sender: Sender, sentAt: Date, content: Content, reply: ReplyQuote? = nil,
        reactions: [Reaction] = [], delivery: Delivery? = nil, notDeliveredTo: [String] = [], editCount: Int = 0, editHistory: [String] = [],
        canEdit: Bool = false, canUnsend: Bool = false
    ) {
        self.id = id
        self.conversationID = conversationID
        self.sender = sender
        self.sentAt = sentAt
        self.content = content
        self.reply = reply
        self.reactions = reactions
        self.delivery = delivery
        self.notDeliveredTo = notDeliveredTo
        self.editCount = editCount
        self.editHistory = editHistory
        self.canEdit = canEdit
        self.canUnsend = canUnsend
    }

    public var isEdited: Bool { editCount > 0 }

    /// The message's text, whatever carries it.
    public var text: String? {
        switch content {
        case .text(let t): t
        case .card(_, let t): t
        case .media(_, let t): t
        case .file(_, let t): t
        default: nil
        }
    }
}

/// A countdown on a message, as the conversation shows it (docs/research/chat-timer-plan.md §13):
/// the shared state from the fold, read against server time when the screen asked.
public struct MessageCountdown: Hashable, Sendable {
    public enum Phase: Hashable, Sendable { case running, ended, cancelled, replaced }

    public struct Answer: Hashable, Sendable {
        public var person: MessageItem.Sender
        public var answer: CountdownAnswer

        public init(person: MessageItem.Sender, answer: CountdownAnswer) {
            self.person = person
            self.answer = answer
        }
    }

    /// The countdown's key (`CountdownBody.key`): its reminder's and its Live Activity's name.
    public var key: String
    public var phase: Phase
    /// The end, on this phone's clock (server time converted, chat-timer-plan §14 G2).
    public var end: Date
    public var durationS: Int
    public var extensions: Int
    /// Who answered what, In first, then Late, then Can't; by name within each.
    public var answers: [Answer]
    /// This account's answer, the one it tapped included while it is on its way.
    public var myAnswer: CountdownAnswer?
    /// The sender is this account.
    public var isMine: Bool
    /// Own and not accepted by the server yet: the end is the tap's plus the duration.
    public var isProvisional: Bool
    /// The members a Nudge would mention: current members who answered Late or nothing, by
    /// handle (the sender's own view, from zero until settle; empty otherwise).
    public var nudgeHandles: [String]

    public init(
        key: String, phase: Phase, end: Date, durationS: Int, extensions: Int, answers: [Answer], myAnswer: CountdownAnswer?, isMine: Bool,
        isProvisional: Bool = false, nudgeHandles: [String] = []
    ) {
        self.key = key
        self.phase = phase
        self.end = end
        self.durationS = durationS
        self.extensions = extensions
        self.answers = answers
        self.myAnswer = myAnswer
        self.isMine = isMine
        self.isProvisional = isProvisional
        self.nudgeHandles = nudgeHandles
    }

    public var canExtend: Bool { isMine && phase == .running && extensions < MessagesRules.countdownMaxExtensions }
    public var canCancel: Bool { isMine && phase == .running }
}

/// A countdown to attach to an outgoing message (chat-timer-plan §4.1).
public struct OutgoingCountdown: Hashable, Sendable {
    public var durationS: Int
    /// The duration in the sender's words ("10 min"): the line old builds read ("⏱ 10 min").
    public var words: String
    /// The text sent when nothing was typed ("On in 10 min").
    public var emptyText: String

    public init(durationS: Int, words: String, emptyText: String) {
        self.durationS = durationS
        self.words = words
        self.emptyText = emptyText
    }
}

/// What the composer hands over.
public struct OutgoingMessage: Hashable, Sendable {
    public var text: String
    public var card: MessageCard?
    /// The picture for `card`, as JPEG bytes (the card builder's output). Sent encrypted.
    public var cardImage: Data?
    /// The id of the message this one answers.
    public var replyTo: String?
    /// Photos and videos (one `media` message, `text` its caption), or one file (a `file`
    /// message). Never with a card.
    public var attachments: [OutgoingAttachment]
    /// A countdown on a text or card message; never with attachments (chat-timer-plan §4.1).
    public var countdown: OutgoingCountdown?
    /// The names picked in the composer (group mentions), in `text`'s UTF-16 units as typed.
    public var mentions: [OutgoingMention]

    public init(
        text: String, card: MessageCard? = nil, cardImage: Data? = nil, replyTo: String? = nil, attachments: [OutgoingAttachment] = [],
        mentions: [OutgoingMention] = [], countdown: OutgoingCountdown? = nil
    ) {
        self.text = text
        self.card = card
        self.cardImage = cardImage
        self.replyTo = replyTo
        self.attachments = attachments
        self.countdown = countdown
        self.mentions = mentions
    }
}

/// A handle check's answer (docs/messages-auth.md §6.4).
public enum HandleAvailability: Hashable, Sendable {
    public enum Reason: String, Hashable, Sendable { case taken, reserved, length, characters, dots, digits }
    case available
    case unavailable(Reason)
}

/// Why an action did not happen. The UI picks the words; `message` is for logs only.
public enum MessagesError: Error, Hashable, Sendable {
    case notSignedIn
    /// No network, or the server did not answer. The outbox retries by itself; this is for
    /// actions with no outbox (sign-in, the handle step, a lookup).
    case offline
    case handleUnavailable(HandleAvailability.Reason)
    /// Sign-up needs an invite code: show the field, then call again with the code.
    case inviteRequired
    case inviteInvalid
    /// No such handle, conversation or message.
    case notFound
    /// The server refused ("Couldn't add @ana.").
    case notAllowed
    case rateLimited(retryAfter: TimeInterval)
    case updateRequired
    case banned
    /// The edit or unsend window closed, or the edit limit was reached.
    case tooLate
    case tooLong
    /// The action needs a sign-in from the last 5 minutes (Delete Account): reauthenticate first.
    case reauthRequired
    /// "Sign in again" reached another account than the one whose messages are on this device;
    /// nothing was erased. `confirmAccountSwitch()` erases and continues, `cancelAccountSwitch()`
    /// keeps the device as it was (review M10).
    case differentAccount
    /// "Sign in again" found no account for that sign-in: the person used another method before.
    case noAccount
    /// Setup stopped without the account key (`setupStep == .keyMissing`).
    case accountKeyMissing
    /// The account is on as many devices as it can be, all in use.
    case tooManyDevices
    case server(code: String)
}

/// What stands for a hidden message outside its chat: the list's line, a quote, a notification
/// (docs/decisions.md, "Hidden messages"). The kind at most, never a count or a word of it.
public enum HiddenLines {
    public static let message = String(localized: "Hidden message")
    public static let photo = String(localized: "Photo")
    public static let video = String(localized: "Video")
    public static let file = String(localized: "File")
    public static let link = String(localized: "Link")
}

/// A person as People Nearby showed them, reported with no message (report-gaps, 2026-12-20).
public typealias ReportedProfile = ReportManifest.Profile

/// Someone's reaction as a report's item (App Review 1.2, ugc-report-block): the id the report
/// sheet chooses it by, among message ids, and the engine reads back to send the reaction's own
/// signed envelope (docs/messages-moderation.md §5.1). A reaction is one per person per message:
/// the message (its client id and author, client ids being unique per sender) and the reactor
/// name it, and the emoji the sheet showed pins it, so a reaction changed since is never sent in
/// its place.
public enum ReportedReactionID {
    private static let prefix = "reaction:"

    public struct Parts: Hashable, Sendable {
        public let messageID: String
        public let authorID: String
        public let reactorID: String
        public let emoji: String

        public init(messageID: String, authorID: String, reactorID: String, emoji: String) {
            self.messageID = messageID
            self.authorID = authorID
            self.reactorID = reactorID
            self.emoji = emoji
        }
    }

    public static func make(messageID: String, authorID: String, reactorID: String, emoji: String) -> String {
        prefix + [messageID.lowercased(), authorID.lowercased(), reactorID.lowercased(), emoji].joined(separator: ":")
    }

    /// The parts of an id `make` made; nil for a message's id. The emoji is last and whole.
    public static func parse(_ id: String) -> Parts? {
        guard id.hasPrefix(prefix) else { return nil }
        let parts = id.dropFirst(prefix.count).split(separator: ":", maxSplits: 3, omittingEmptySubsequences: false)
        guard parts.count == 4, parts.allSatisfy({ !$0.isEmpty }) else { return nil }
        return Parts(messageID: String(parts[0]), authorID: String(parts[1]), reactorID: String(parts[2]), emoji: String(parts[3]))
    }
}
