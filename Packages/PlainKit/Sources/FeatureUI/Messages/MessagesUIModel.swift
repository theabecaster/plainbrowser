import BrowserCore
import Foundation
import MessagesCore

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

    /// "@username" under the name. Nil while no name came: the handle is then the name already
    /// (`ShownName`), and saying it twice reads as a mistake.
    public var handleLine: String? {
        guard !handle.isEmpty, name != ShownName.bare(handle) else { return nil }
        return "@" + handle
    }
}

/// A conversation as the list shows it.
/// A chat's running countdown as its list row draws it: the countdown message, its start and end
/// on this phone's clock.
nonisolated public struct ChatRowCountdown: Hashable, Sendable {
    public var messageID: UUID
    public var start: Date
    public var end: Date

    public init(messageID: UUID, start: Date, end: Date) {
        self.messageID = messageID
        self.start = start
        self.end = end
    }

    public func isRunning(at now: Date) -> Bool { now < end }

    /// The bubble's own countdown for the same span, so the row's ring and time are drawn by the
    /// same code as the bubble's.
    public var asChatCountdown: ChatCountdown {
        ChatCountdown(key: messageID.uuidString, phase: .running, start: start, end: end, isMine: false)
    }
}

nonisolated public struct ChatSummary: Identifiable, Hashable, Sendable {
    public var id: UUID
    /// A group's name, or the other person's.
    public var title: String
    public var isGroup: Bool
    /// The other person (a DM), or the members but the user (a group), for the avatar.
    public var people: [ChatPerson]
    /// How many are in it, the user included.
    public var memberCount: Int
    /// The last message as one line ("Sent a link" for a card with no text).
    public var preview: String
    public var date: Date
    public var unreadCount: Int
    /// Marked unread by hand: the dot shows with no count.
    public var isMarkedUnread: Bool
    /// Nil: not muted. `.distantFuture`: always.
    public var mutedUntil: Date?
    public var isPinned: Bool
    /// Its place among the pinned, first 0: the account's order, the same on every device. Nil
    /// when not pinned, or when the model keeps no order (the pinned then follow the list's).
    public var pinOrder: Int?
    /// The last message is the user's and has not left yet.
    public var isWaitingToSend: Bool
    /// The last message is the user's and failed.
    public var hasFailed: Bool
    /// The draft kept for the conversation, shown in the row in place of the preview.
    public var draft: String?
    /// Nothing can be sent here (removed from the group, or it cannot be verified): the history
    /// stays and the composer says so.
    public var isReadOnly = false
    /// Why, for the composer's line.
    public var readOnlyReason: ChatReadOnlyReason?
    /// People here whose key change waits for the user's Accept: the list shows a mark, and in a
    /// DM the composer says what sending waits for.
    public var keyChanged: [ChatPerson] = []
    /// A DM the user asked for that the other person has not accepted: the header says so once,
    /// and what can't go until then waits on its bubble ("Sends when Ana accepts").
    public var isWaitingForAccept = false
    /// The people typing here now, the first to start first. Empty when nobody is. Live state:
    /// never stored, and gone with the connection.
    public var typing: [ChatPerson] = []
    /// Hide Media: every photo, video, file and link here is covered until shown
    /// (docs/state-rules.md, "Messages: hidden messages").
    public var hidesMedia = false
    /// The chat with Plain Team (design §2.1): never a target of Send in Plain or a share.
    public var isHelpChat = false
    /// Left out of the Messages list (and its search), still reachable by id: Plain Team's chat
    /// before its trust is known or its first message came.
    public var hidesFromList = false

    /// The messages marked hidden here (Hide), loaded or not, as the store has them: what reads
    /// a chat's messages outside the conversation (its gallery) judges them by.
    public var hiddenMessageIDs: Set<UUID> = []
    /// A group with an unread message that mentions the user or replies to them: the row's `@`.
    public var hasUnreadMention = false
    /// The countdown running here, for the row's ring and time (owner, 2026-12-14: "show the
    /// countdowns in the thread list"). The row shows it only while `end` is ahead.
    public var countdown: ChatRowCountdown?

    public init(
        id: UUID, title: String, isGroup: Bool, people: [ChatPerson], memberCount: Int? = nil, preview: String, date: Date,
        unreadCount: Int = 0,
        isMarkedUnread: Bool = false, mutedUntil: Date? = nil, isPinned: Bool = false, isWaitingToSend: Bool = false,
        hasFailed: Bool = false, draft: String? = nil
    ) {
        self.id = id
        self.title = title
        self.isGroup = isGroup
        self.people = people
        self.memberCount = memberCount ?? people.count + 1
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

/// What one message's text holds, in Unicode scalars (protocol §9; `MessagesRules.maxTextScalars`).
nonisolated enum MessagesTextLimit {
    static let scalars = 4000
}

/// Why nothing can be sent in a conversation.
nonisolated public enum ChatReadOnlyReason: Hashable, Sendable {
    /// The user left the group (from another of their devices).
    case left
    /// An admin removed the user.
    case removed
    /// The group's membership could not be verified.
    case unverifiable
}

/// Where the user's own message stands.
nonisolated public enum ChatDelivery: String, Hashable, Sendable {
    case sending
    /// Held until the other side accepts the request.
    case waitingForAccept
    case sent, delivered, read, failed
}

/// What the data behind the interface can do. A control whose action is not there does not show
/// (`docs/state-rules.md`: every control earns its place).
nonisolated public struct ChatCapabilities: OptionSet, Sendable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }
    /// New groups, members, Add People, Remove, Leave, a group's name.
    public static let groups = ChatCapabilities(rawValue: 1 << 0)
    public static let pin = ChatCapabilities(rawValue: 1 << 1)
    public static let markUnread = ChatCapabilities(rawValue: 1 << 2)
    public static let all: ChatCapabilities = [.groups, .pin, .markUnread]
}

/// An action that did not happen, for one quiet line in the conversation.
nonisolated public enum ChatFailure: Hashable, Sendable {
    /// The edit or unsend window closed.
    case tooLate
    case offline
    case other
}

/// The message a reply quotes.
nonisolated public struct ChatQuote: Hashable, Sendable {
    public var messageID: UUID
    public var author: String
    /// The quoted text, or what stands for it ("Instagram post"); nil when the original is gone.
    public var text: String?
    /// The quoted message is hidden: the quote reads "Hidden message" until it is shown.
    public var isHidden = false

    public init(messageID: UUID, author: String, text: String?, isHidden: Bool = false) {
        self.messageID = messageID
        self.author = author
        self.text = text
        self.isHidden = isHidden
    }
}

nonisolated public struct ChatReaction: Hashable, Sendable {
    public var emoji: String
    public var count: Int
    public var isMine: Bool
    /// Who else reacted with it, the first to react first (never the user: `isMine` says that).
    /// Only people this account may see: nobody it blocked. Empty where it is not known (an old
    /// fixture): the reactions' card then names only the user.
    public var people: [ChatPerson]
    /// Who reacted with it, as a number that changes when they do (the conversation's rows carry
    /// no names): the reactions' card reads the people again when it changes.
    public var reactorsKey: Int

    public init(emoji: String, count: Int, isMine: Bool, people: [ChatPerson] = [], reactorsKey: Int = 0) {
        self.emoji = emoji
        self.count = count
        self.isMine = isMine
        self.people = people
        self.reactorsKey = reactorsKey
    }
}

/// One photo or video of a message (`ChatMessage.media`), up to 10 per message.
nonisolated public struct ChatMedia: Identifiable, Hashable, Sendable {
    public enum Kind: Hashable, Sendable { case photo, video }

    /// Where the item's file stands on this phone.
    public enum State: Hashable, Sendable {
        /// The file is here (`file`).
        case ready
        /// On the server only: it loads by itself (a photo) or on a tap (a large video, a file).
        case remote
        /// Loading now (`MessagesUIModel.transfer(of:)` has the fraction).
        case loading
        /// Expired on the server or failed for good: "No longer available".
        case unavailable
    }

    /// The message's id and the item's place in it: stable for the bubble's life.
    public var id: String

    /// `id` for item `index` of `message`, spelled as the engine spells ids (lowercase).
    public static func id(of message: UUID, index: Int) -> String { "\(message.uuidString.lowercased())/\(index)" }

    public var index: Int
    public var kind: Kind
    /// Width over height, known before the picture (from the message), so the bubble never moves.
    public var aspect: Double
    /// A tiny blurred stand-in that came inside the message (a few KB).
    public var thumb: Data?
    /// The photo (JPEG or PNG) or the video (MP4) on disk, once here. Decode off the main thread.
    public var file: URL?
    public var durationSeconds: Double?
    public var state: State

    public init(
        id: String, index: Int, kind: Kind, aspect: Double, thumb: Data? = nil, file: URL? = nil, durationSeconds: Double? = nil,
        state: State = .ready
    ) {
        self.id = id
        self.index = index
        self.kind = kind
        self.aspect = aspect
        self.thumb = thumb
        self.file = file
        self.durationSeconds = durationSeconds
        self.state = state
    }
}

/// A document a message carries (`ChatMessage.file`): opened in Quick Look.
nonisolated public struct ChatFile: Hashable, Sendable {
    public var name: String
    /// The MIME type the sender gave ("application/pdf"); the icon comes from it and the name's extension.
    public var mimeType: String
    /// The file's own size, in bytes.
    public var byteSize: Int64
    public var file: URL?
    public var state: ChatMedia.State

    public init(name: String, mimeType: String, byteSize: Int64, file: URL? = nil, state: ChatMedia.State = .ready) {
        self.name = name
        self.mimeType = mimeType
        self.byteSize = byteSize
        self.file = file
        self.state = state
    }
}

/// A photo, video or document picked in the composer, before it is sent. The picker's copy is
/// moved into a folder the app owns first (the picker deletes its own), so `file` lives until the
/// send has copied it.
nonisolated public struct ChatAttachmentDraft: Identifiable, Hashable, Sendable {
    public enum Kind: Hashable, Sendable { case photo, video, file }

    public var id: UUID
    public var kind: Kind
    public var file: URL
    /// A document's name, as the other side sees it.
    public var name: String
    /// The picked item's type (`UTType` identifier), when the picker said.
    public var typeIdentifier: String?
    /// A small picture for the composer's tray and the bubble before the upload (JPEG).
    public var thumb: Data?
    /// Width over height, for photos and videos.
    public var aspect: Double?
    public var durationSeconds: Double?
    public var byteSize: Int64
    /// Only its place in the tray so far: `file` is not there yet.
    public var isReading: Bool

    public init(
        id: UUID = UUID(), kind: Kind, file: URL, name: String, typeIdentifier: String? = nil, thumb: Data? = nil, aspect: Double? = nil,
        durationSeconds: Double? = nil, byteSize: Int64 = 0, isReading: Bool = false
    ) {
        self.isReading = isReading
        self.id = id
        self.kind = kind
        self.file = file
        self.name = name
        self.typeIdentifier = typeIdentifier
        self.thumb = thumb
        self.aspect = aspect
        self.durationSeconds = durationSeconds
        self.byteSize = byteSize
    }
}

/// A name picked in the composer (group mentions): who, and where the name sits in the text.
nonisolated public struct ChatComposerMention: Hashable, Sendable {
    public var person: UUID
    /// UTF-16 units of the text it was picked in.
    public var range: NSRange

    public init(person: UUID, range: NSRange) {
        self.person = person
        self.range = range
    }
}

/// A mention in a message (group mentions, docs/research/group-mentions-design.md §3.4).
nonisolated public struct ChatMention: Hashable, Sendable {
    public var person: UUID
    public var handle: String
    /// Where its sent words sit in `ChatMessage.text` (UTF-16 units).
    public var range: NSRange
    /// The person's name as the bubble draws it now; nil keeps the sent words (they did not
    /// name the person).
    public var name: String?
    /// The user is the one mentioned (the list's `@`); the bubble draws the name like any other mention.
    public var isMe: Bool

    public init(person: UUID, handle: String, range: NSRange, name: String?, isMe: Bool) {
        self.person = person
        self.handle = handle
        self.range = range
        self.name = name
        self.isMe = isMe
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
        /// Someone's key changed (`keyChange`): "Ana's identity changed." with Accept, then
        /// "You accepted Ana's new key." `sender` is that person.
        case keyChange
    }

    public var id: UUID
    public var kind: Kind
    public var sender: ChatPerson
    public var isOwn: Bool
    public var text: String
    /// The shared post's card, built by the sender (`Messages.CardBuilder`).
    public var card: PostCard?
    /// The card's picture on disk, when it is not in the card itself (`PostCard.imageData`).
    /// Read and decoded off the main thread.
    public var cardImageFile: URL?
    /// A tiny blurred stand-in for the picture, shown until the picture is decoded.
    public var cardThumb: Data?
    public var date: Date
    /// The user's own messages only.
    public var delivery: ChatDelivery?
    /// The user's own messages only: who it has not reached yet, by name ("Not delivered to Ana").
    public var notDeliveredTo: [String] = []
    /// A `keyChange` row's state.
    public var keyChange: ChatKeyChange?
    public var quote: ChatQuote?
    public var reactions: [ChatReaction]
    public var isEdited: Bool
    /// Earlier texts, oldest first: "Edited" opens them, as in Messages.
    public var editHistory: [String] = []
    /// Photos and videos, in the order they were picked (a `media` message; its text is the caption).
    public var media: [ChatMedia] = []
    /// A document (a `file` message; its text is the caption).
    public var file: ChatFile?
    /// The user's own: every item is on the server, the message itself is not yet. Its bar stands
    /// near its end from here, whatever this run saw of the upload (a relaunch, a Retry).
    public var itemsAreUp = false
    /// Whether the edit and unsend windows are still open (the service's rules, already applied).
    public var canEdit: Bool
    public var canUnsend: Bool
    /// Marked hidden on this account (Hide).
    public var isHidden = false
    /// What the conversation shows is the cover, not the message: every field of its content is
    /// empty (`HiddenMessages.covered`), so no view can show what is not there.
    public var isCovered = false
    /// A group: the people whose last read message this is, a face each under it (group-seen,
    /// docs/research/group-seen.md). Never the user, never the message's author.
    public var seenBy: [ChatPerson] = []
    /// Plain Team's chat (docs/research/team-friend-design.md §2.1): who wrote it, the places it
    /// opens and its card. Nil everywhere else.
    public var team: ChatTeamMark? {
        get { teamBox?.mark }
        set { teamBox = newValue.map(ChatTeamMarkBox.init) }
    }
    /// The mark behind one reference: nil on every message outside Plain Team's chat, so a message
    /// stays as small to copy and compare as before the mark came (a send at 3,000 messages walks
    /// and compares the history several times; the mark inline cost it about 47 million
    /// instructions, docs/perf-log.md 2026-12-16).
    private var teamBox: ChatTeamMarkBox?

    /// The countdown this message carries (docs/research/chat-timer-plan.md §4.1, §13).
    public var countdown: ChatCountdown?
    /// The people the text mentions (a group's), in order.
    public var mentions: [ChatMention] = []
    /// A comment card that tells the user they were mentioned (comment mentions, design §2.1):
    /// the comment, and whether Remove My Name already went through. Nil for any other card.
    public var commentMention: ChatCommentMention?

    /// The text as the bubble shows it: each mention drawn as the person's current name
    /// (`MentionDisplay`). Copy copies this.
    public var shownText: String {
        guard !mentions.isEmpty else { return text }
        return MentionDisplay.make(text: text, ranges: mentionRanges) { range, _ in
            mentions.first { $0.range.location == range.start && $0.person.uuidString.lowercased() == range.account.uuidString }?.name
        }.text
    }

    /// The text as shown and its mentions where they sit in it: what Edit puts in the field, so
    /// every name is a name again (design §3.3, "Edit").
    public var shownComposerText: (text: String, mentions: [ChatComposerMention]) {
        guard !mentions.isEmpty else { return (text, []) }
        let shown = MentionDisplay.make(text: text, ranges: mentionRanges) { range, _ in
            mentions.first { $0.range.location == range.start && $0.person.uuidString.lowercased() == range.account.uuidString }?.name
        }
        let picks = shown.mentions.compactMap { span in
            UUID(uuidString: span.account.uuidString).map { ChatComposerMention(person: $0, range: span.range) }
        }
        return (shown.text, picks)
    }

    /// The mentions as `MessagesCore` ranges, in `text`.
    var mentionRanges: [MentionRange] {
        mentions.compactMap { m in ID16(uuidString: m.person.uuidString.lowercased()).map { MentionRange(account: $0, start: m.range.location, length: m.range.length) } }
    }

    public init(
        id: UUID, kind: Kind = .message, sender: ChatPerson, isOwn: Bool, text: String, card: PostCard? = nil,
        cardImageFile: URL? = nil, cardThumb: Data? = nil, date: Date, delivery: ChatDelivery? = nil, quote: ChatQuote? = nil,
        reactions: [ChatReaction] = [], isEdited: Bool = false, canEdit: Bool = false, canUnsend: Bool = false
    ) {
        self.cardImageFile = cardImageFile
        self.cardThumb = cardThumb
        self.canEdit = canEdit
        self.canUnsend = canUnsend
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

/// A message's Plain Team mark, held by reference (`ChatMessage.team`). Immutable: a change makes a
/// new box.
nonisolated final class ChatTeamMarkBox: Hashable, Sendable {
    let mark: ChatTeamMark
    init(_ mark: ChatTeamMark) { self.mark = mark }
    static func == (lhs: ChatTeamMarkBox, rhs: ChatTeamMarkBox) -> Bool { lhs === rhs || lhs.mark == rhs.mark }
    func hash(into hasher: inout Hasher) { hasher.combine(mark) }
}

/// What Plain Team's chat adds to a message (design §2.1, §6, §9.2, §10.5).
nonisolated public struct ChatTeamMark: Hashable, Sendable {
    /// The quiet line under a run: "AI" under answers the AI wrote, "Automatic" under the other
    /// automatic answers; nil under the person's own questions and under anything Abe wrote
    /// (owner, 2026-12-10: only those two labels; no label means Abe).
    /// `notVerified`: a Plain Team message that would carry no label (and so read as Abe's) while
    /// its key is not the shipped one (lead, 2026-12-16).
    public enum Byline: Hashable, Sendable { case automatic, ai, notVerified }

    public var byline: Byline?
    /// The places the answer opens (none, one, or two for the one-question form).
    public var places: [HelpPlace]
    /// The report card under it, and where the report stands.
    public var report: TeamReportDraft?
    public var reportState: TeamEntry.ReportState?
    /// The last Send to Abe did not go: the card says so and offers Try Again.
    public var reportFailed = false
    /// What the report card says goes besides the words: "Plain 1.0 (…) · iOS 27.2 · …".
    public var reportLine: String?
    /// The device card under it (docs/research/team-assistant-next.md §2).
    public var device: TeamDeviceCard?
    /// The card that asks whether Plain's AI may answer (team-ai-consent).
    public var aiCard: TeamAICard?
    /// An entry of the help log on this phone, not a message: no menu, no reply, no reactions.
    public var isLocal: Bool
    /// A welcome's notice level (2: Abe can read this chat); once its cell was on screen, the
    /// chat keeps its questions for him (`TeamChat.noticeShown`).
    public var notice: Int?

    public init(byline: Byline?, places: [HelpPlace] = [], report: TeamReportDraft? = nil, reportState: TeamEntry.ReportState? = nil,
                reportFailed: Bool = false, reportLine: String? = nil, device: TeamDeviceCard? = nil, aiCard: TeamAICard? = nil, isLocal: Bool,
                notice: Int? = nil) {
        self.notice = notice
        self.byline = byline
        self.places = places
        self.report = report
        self.reportState = reportState
        self.reportFailed = reportFailed
        self.reportLine = reportLine
        self.device = device
        self.aiCard = aiCard
        self.isLocal = isLocal
    }

    public var hasCard: Bool { !places.isEmpty || report != nil || device != nil || aiCard != nil }
}

/// A countdown on a message, as the bubble draws it (docs/research/chat-timer-plan.md §4.1, §13):
/// the ring and the time while it runs, "Now" from zero until settle, then the quiet record.
nonisolated public struct ChatCountdown: Hashable, Sendable {
    public enum Phase: Hashable, Sendable { case running, ended, cancelled, replaced }

    public struct Answer: Hashable, Sendable {
        public var person: ChatPerson
        public var answer: CountdownAnswer
        /// This account's own answer (VoiceOver says it as "Your answer", not by name).
        public var isMe: Bool

        public init(person: ChatPerson, answer: CountdownAnswer, isMe: Bool = false) {
            self.person = person
            self.answer = answer
            self.isMe = isMe
        }
    }

    public var key: String
    public var phase: Phase
    /// When it started (the countdown message's time) and ends, on this phone's clock: the ring
    /// is the share of that span gone.
    public var start: Date
    public var end: Date
    public var extensions: Int
    /// In first, then Late, then Can't.
    public var answers: [Answer]
    /// This account's answer (a recipient's); nil for none or for the sender.
    public var myAnswer: CountdownAnswer?
    public var isMine: Bool
    /// The sender's Nudge: who it would mention (empty: no Nudge).
    public var nudgeHandles: [String]
    /// The one-time line over the answers shows on this one: the first countdown this account
    /// can answer, until its first answer or until the chat closes (owner, 2026-12-16). Set by
    /// the conversation for this visit, never by the store.
    public var intro = false

    public init(
        key: String, phase: Phase, start: Date, end: Date, extensions: Int = 0, answers: [Answer] = [], myAnswer: CountdownAnswer? = nil,
        isMine: Bool, nudgeHandles: [String] = []
    ) {
        self.key = key
        self.phase = phase
        self.start = start
        self.end = end
        self.extensions = extensions
        self.answers = answers
        self.myAnswer = myAnswer
        self.isMine = isMine
        self.nudgeHandles = nudgeHandles
    }

    /// Still counting at `now` (the phase is read when the history was; the clock moves on).
    public func isRunning(at now: Date) -> Bool { phase == .running && now < end }
    /// From zero until settle: "Now".
    public func isNow(at now: Date) -> Bool {
        (phase == .running || phase == .ended) && now >= end && now < end.addingTimeInterval(TimeInterval(FixedChoices.messagesCountdownSettle))
    }
    public var canExtend: Bool { isMine && phase == .running && extensions < 3 }
    public var canCancel: Bool { isMine && phase == .running }
    /// The share of the span gone at `now`, 0 to 1.
    public func progress(at now: Date) -> Double {
        let span = end.timeIntervalSince(start)
        guard span > 0 else { return 1 }
        return min(1, max(0, now.timeIntervalSince(start) / span))
    }
}

/// The sender's two changes to a countdown.
nonisolated public enum ChatCountdownChange: Hashable, Sendable {
    case extend
    case cancel
}

/// Where someone's key change stands, for its row in the conversation.
nonisolated public struct ChatKeyChange: Hashable, Sendable {
    /// Waiting for Accept: the row offers Accept and Check Code.
    public var isPending: Bool
    /// The same key with another set of devices ("Ana's devices changed."): only Accept settles
    /// it, a code can't.
    public var isDevicesOnly: Bool
    /// Taken by itself (a friend nobody on the account verified): the quiet notice, "Leo's key
    /// changed." with Check Code. Nothing waits, so there is no Accept.
    public var isQuiet: Bool
    /// The quiet notice's second line in place of the usual reason, with no Check Code: a key
    /// no code can settle (Plain Team's, when it is not the one the app ships).
    public var reason: String?
    /// Which change waits, for Accept: a later one is another change, and asks again.
    public var changeID: String?

    public init(isPending: Bool, isDevicesOnly: Bool = false, isQuiet: Bool = false, reason: String? = nil, changeID: String? = nil) {
        self.isPending = isPending
        self.isDevicesOnly = isDevicesOnly
        self.isQuiet = isQuiet
        self.reason = reason
        self.changeID = changeID
    }
}

/// A group's member, with what the user may do about them.
nonisolated public struct ChatMember: Identifiable, Hashable, Sendable {
    public var person: ChatPerson
    public var isAdmin: Bool
    public var isMe: Bool
    /// The user blocked them: never offered to mention (their content cannot reach the user).
    public var isBlocked = false
    public var id: UUID { person.id }

    public init(person: ChatPerson, isAdmin: Bool, isMe: Bool) {
        self.person = person
        self.isAdmin = isAdmin
        self.isMe = isMe
    }
}

/// Why Messages cannot reach its server, named (`messages-placement.md`, "Pending items").
/// Where setting up Messages on this phone stands while it is not ready (review N4): a new phone
/// waiting for its account key from iCloud Keychain says so on the list, never an empty silence.
nonisolated public enum ChatSetup: Hashable, Sendable {
    /// Publishing this phone's keys: a moment.
    case publishing
    /// The short wait for the account key from iCloud Keychain.
    case waitingForKey
    /// The wait ended without the key: Start Fresh is offered, and the phone keeps looking.
    case keyMissing
    /// The account is on as many devices as it can be.
    case tooManyDevices
}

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

/// How a change to a group's photo ended (`MessagesUIModel.setPhoto`).
public enum GroupPhotoResult: Hashable, Sendable {
    case changed
    /// Posted or waiting to be: the photo changes when the group has it.
    case pending
    /// Nothing was sent.
    case failed(ChatFailure)
}

/// The Messages interface's data. Reads are cheap and synchronous (the implementation keeps what
/// the screens show in memory); writes return at once and show optimistically, as the outbox
/// does. Everything here is main-actor state: the work behind it is the implementation's.
/// Whether a countdown may start in a chat now, and if not, why: the composer keeps its ways in
/// and says the reason (owner, 2026-12-15: "nothing shows when I hold the send button").
nonisolated public enum CountdownStart: Hashable, Sendable {
    /// Countdowns are not offered here (a model without them): neither way in shows.
    case unavailable
    /// Nothing runs here, or this account's own does: a new one replaces it (owner, 2026-12-15).
    case allowed
    /// Someone else's countdown runs in this chat until then (one at a time, owner 2026-12-14);
    /// `name` is theirs (empty when not known yet).
    case othersRunning(until: Date, name: String)
}

@MainActor
public protocol MessagesUIModel: ChatGalleryModel {
    var me: ChatPerson { get }
    /// Every conversation, newest first; the list puts the pinned ones on top itself.
    var conversations: [ChatSummary] { get }
    /// People a new conversation can start with.
    var friends: [ChatPerson] { get }
    /// Plain Team, while this build's anchor is set and its key is the shipped one: New Message
    /// always offers it, so its chat is reachable after a delete (never an Add row for it).
    var plainTeamPerson: ChatPerson? { get }
    /// The messages that mention a saved package's code, newest first (tracking-codes §8.2).
    func packageMentions(key: String) async -> [PackageMentionItem]
    /// Plain Team's account while this build has an anchor, whatever its trust: never offered for
    /// a group, and offered for a new chat only as `plainTeamPerson`.
    var plainTeamID: UUID? { get }
    /// People this account asked who have not accepted yet: a group can still invite them.
    var requested: [ChatPerson] { get }
    /// First messages and group adds waiting for an answer.
    var requestCount: Int { get }
    var connection: ChatConnection { get }
    /// Nil once Messages is ready on this phone.
    var setup: ChatSetup? { get }
    /// A scan can bring this phone the key (key-recovery-design §2): Use Another Device.
    var joinAvailable: Bool { get }
    /// Another device of the account shows a code now: the Scan Code row (true: an iPad's).
    var pendingJoinIsPad: Bool? { get }
    /// Setup is not moving: true offline, false the server unreachable, nil it moves.
    var setupProblemIsOffline: Bool? { get }
    /// The list came on screen: the codes other devices show, and whether a scan can work.
    func refreshJoins()
    /// The list came on screen: what its rows show that is read only for it.
    func listAppears()
    var capabilities: ChatCapabilities { get }
    /// The last action that did not happen; the conversation says it once and clears it.
    var failure: ChatFailure? { get }
    func clearFailure()
    /// Remove My Name from an incoming mention card's menu (comment mentions, design §1.4): true
    /// once the server has it, and the card's `commentMention.nameRemoved` follows. `account`:
    /// the account signed in at the tap (`removalAccount`), read before anything suspends; the
    /// request goes only while it is still the one signed in.
    func removeMyName(fromComment comment: UUID, as account: UUID) async -> Bool
    /// Who reacted to `message` with what, for the reactions' card (a tap on its reactions): read
    /// when the card opens and again when the message's reactions change, off the main thread.
    /// The chips' order; in each, the people other than the user, the first to react first.
    func reactors(of message: ChatMessage, in conversation: UUID) async -> [ChatReaction]
    /// The account Remove My Name acts as: `me`'s, and the session's while banned, when `me` names
    /// no account (a banned account still removes its name, design §1.4).
    var removalAccount: UUID { get }

    /// A conversation came on screen `screen` or left it: it is read each time it comes, and while
    /// it shows, what arrives is read at once.
    func setVisible(_ visible: Bool, conversation: UUID, screen: UUID)
    /// Older messages exist that `messages(in:)` does not hold yet.
    func hasEarlier(in conversation: UUID) -> Bool
    /// Reads one more page of older messages; returns when they are in `messages(in:)`.
    func loadEarlier(in conversation: UUID) async
    /// The person is back at the newest message on screen `screen`: the earlier pages read on the
    /// way up may go, so a long conversation's every change costs one page again. Only what no
    /// other screen on the conversation shows goes (`setLease`).
    func dropEarlier(in conversation: UUID, screen: UUID)
    /// Screen `screen` shows the history from each of `anchors` on (after each change it shows:
    /// the message of its first row, and of the first row a menu holds back): the window keeps
    /// them, and everything newer, whatever comes in.
    func setLease(in conversation: UUID, screen: UUID, anchors: [UUID])
    /// Screen `screen` closed: its pages go unless another screen shows them. Safe to call twice.
    func endLease(in conversation: UUID, screen: UUID)
    /// Whether the history `messages(in:)` returned last holds a hidden message or a hidden
    /// quote, when the model worked it out with its read (off the main thread); nil when it did
    /// not, and the screen looks itself.
    func holdsHidden(in conversation: UUID) -> Bool?

    /// The revision of the history `messages(in:)` returned last and, for a caller that saw
    /// revision `since`, the ids of messages that may differ since then (rows added or gone are
    /// the caller's to see; nil: not known, so compare every row).
    func messageChanges(in conversation: UUID, since: Int?) -> MessageChanges

    /// The conversation's history, oldest first.
    func messages(in conversation: UUID) -> [ChatMessage]
    func members(of conversation: UUID) -> [ChatMember]

    func draft(in conversation: UUID) -> String
    /// The draft's picked names (group mentions), in `draft(in:)`'s UTF-16 units.
    func draftMentions(in conversation: UUID) -> [ChatComposerMention]
    func setDraft(_ text: String, mentions: [ChatComposerMention], in conversation: UUID)
    /// The user is writing in the conversation's field (true, on every change that leaves text
    /// in it) or cleared it (false). Sending, and the conversation leaving the screen, end it by
    /// themselves. The model decides what the other side is told, and when.
    func setTyping(_ typing: Bool, in conversation: UUID)

    /// Sends text, a card, or both. Returns the new message's id; it shows at once as `sending`.
    @discardableResult
    /// `mentions`: the names picked in the composer, in `text`'s UTF-16 units as typed (the
    /// service trims and cleans, keeping each on its name).
    func send(text: String, mentions: [ChatComposerMention], card: PostCard?, replyingTo: UUID?, in conversation: UUID) -> UUID
    /// A text or card message with a countdown of `countdown` seconds (chat-timer-plan §4.1);
    /// with nothing typed, the text says it ("On in 10 min").
    func send(text: String, mentions: [ChatComposerMention], card: PostCard?, replyingTo: UUID?, countdown: Int, in conversation: UUID) -> UUID
    /// Whether this account may put another countdown in this chat now, and if not, why: someone
    /// else's runs here (one's own is replaced by the next, owner 2026-12-15). The composer's
    /// Countdown is enabled only when it may, and otherwise says whose runs and its time left.
    func countdownStart(in conversation: UUID) -> CountdownStart
    /// An answer on someone's countdown (nil takes it back), §13.2.
    func answerCountdown(_ answer: CountdownAnswer?, on message: UUID, in conversation: UUID)
    /// The sender's +5 Min or Cancel Countdown, §13.1.
    func changeCountdown(_ change: ChatCountdownChange, on message: UUID, in conversation: UUID)
    /// Whether this account has yet to see the one-time moment over the first countdown it can
    /// answer (owner, 2026-12-16): once per account, also for people who answered before.
    func countdownIntroDue() async -> Bool
    /// The moment showed and the person answered or moved on: never again on this account.
    func countdownIntroSeen()
    /// Sends photos and videos (one message, the text as its caption) and documents (one message
    /// each; the text goes with the first message). Returns the new messages' ids, in order; each
    /// shows at once as `sending`, with its upload in `transfer(of:)`.
    @discardableResult
    func send(text: String, mentions: [ChatComposerMention], attachments: [ChatAttachmentDraft], replyingTo: UUID?, in conversation: UUID) -> [UUID]
    /// How far a message's upload or download has come, 0 to 1; nil when nothing moves.
    func transfer(of message: UUID) -> Double?
    /// Loads an item that waits for a tap (a large video, a document), or tries a failed one again.
    func load(_ message: UUID, item index: Int, in conversation: UUID)
    func retry(_ message: UUID, in conversation: UUID)
    /// Removes a message that never left (Cancel on a failed or waiting one).
    func discard(_ message: UUID, in conversation: UUID)
    /// Adds the user's reaction, or takes it back when it is already theirs.
    func toggleReaction(_ emoji: String, on message: UUID, in conversation: UUID)
    /// The quick reactions' row, adapted to the emoji the account reacts with
    /// (`ReactionUses.quickRow`): read when a message's menu or the double tap opens, so it is
    /// a stored value, never worked out there.
    var quickReactions: QuickReactions { get }
    /// False when the edit was refused (`failure` says why): the caller keeps the new text.
    func edit(_ message: UUID, text: String, mentions: [ChatComposerMention], in conversation: UUID) async -> Bool
    func unsend(_ message: UUID, in conversation: UUID)
    /// Delete for Me: a message that left goes from every phone of this account, never from
    /// anyone else's. Quotes of it read "Original message not available". `account` is the
    /// tap's (`removalAccount`, read in the menu action's own turn): another account signed in
    /// since deletes nothing. True when the deletion committed.
    func deleteForMe(_ message: UUID, in conversation: UUID, as account: UUID) async -> Bool

    func markRead(_ conversation: UUID)
    func markUnread(_ conversation: UUID)
    func setMute(_ mute: ChatMute?, for conversation: UUID)
    func setPinned(_ pinned: Bool, for conversation: UUID)
    /// The pinned chats in the order the person put them (a drag, VoiceOver's Move). The account
    /// keeps the order on every device.
    func setPinOrder(_ conversations: [UUID])
    /// Hide Media for a chat (docs/state-rules.md, "Messages: hidden messages").
    func setHidesMedia(_ on: Bool, for conversation: UUID)
    /// Marks a message hidden on every device of the account, or takes the mark away.
    func setHidden(_ hidden: Bool, message: UUID, in conversation: UUID)
    func delete(_ conversation: UUID)

    /// A DM with one person (the existing one when there is one) or a new group. Nil when it
    /// could not be made; `failure` says why.
    func startConversation(with people: [UUID], name: String?) async -> UUID?
    func rename(_ conversation: UUID, to name: String)
    /// Sets a group's photo (a square JPEG, as the profile's), or with nil removes it. Any member.
    /// Returns once the group has the change (`changed`), when it is still on its way after a
    /// while (`pending`: it is sent when it can be), or when nothing was sent (`failed`). Info
    /// says which under the picture, so it is not also `failure`'s toast.
    func setPhoto(_ jpeg: Data?, for conversation: UUID) async -> GroupPhotoResult
    func add(_ people: [UUID], to conversation: UUID)
    func remove(_ person: UUID, from conversation: UUID)
    func leave(_ conversation: UUID)
    /// Accept on a key change row: `person`'s new key is trusted on every device of the
    /// account, what they sent meanwhile shows and what waited for them goes. `change` is what
    /// the row showed: a change that has since become another kind is not accepted under it.
    func acceptKeyChange(of person: UUID, change: ChatKeyChange, in conversation: UUID)

    /// The card for a link in the composer: text first (`textReady`), the picture after. Nil when
    /// the address is no link Plain shows as a card.
    func card(for url: URL, textReady: @escaping @MainActor (PostCard) -> Void) async -> PostCard?

    /// Plain Team's help chat when `conversation` is the chat with Plain Team (design §2), else
    /// nil: then it is an ordinary conversation.
    func team(in conversation: UUID) -> TeamChat?
}

extension ChatQuote {
    /// What a quote says for a message with no text: "Instagram post", "Photo", "2 Photos", a file's name.
    nonisolated static func stand(for message: ChatMessage) -> String? {
        if let card = message.card {
            return card.platform == nil && card.site == nil && card.hostName == nil ? MessagesWording.webPost : card.fallbackTitle
        }
        if let file = message.file { return file.name }
        guard !message.media.isEmpty else { return nil }
        let videos = message.media.filter { $0.kind == .video }.count
        return MessagesWording.mediaLine(photos: message.media.count - videos, videos: videos)
    }

    /// The quote of `message`, as a reply to it shows it.
    public init(of message: ChatMessage) {
        self.init(
            messageID: message.id, author: message.isOwn ? MessagesWording.youName : message.sender.name,
            text: message.text.isEmpty ? Self.stand(for: message) : message.text
        )
    }
}

/// No gallery: a model that has none (a test's) shows the tabs empty.
extension ChatGalleryModel {
    public func galleryPage(_ tab: ChatGalleryTab, in conversation: UUID, after cursor: ChatGalleryCursor?, includeHidden: Bool) async -> ChatGalleryPage {
        ChatGalleryPage(items: [], next: nil)
    }

    public func galleryPinned(_ tab: ChatGalleryTab, in conversation: UUID, includeHidden: Bool) async -> [ChatGalleryItem] { [] }
    public func galleryItem(_ id: String, in conversation: UUID) async -> ChatGalleryItem? { nil }
    public func setGalleryPinned(_ pinned: Bool, item: ChatGalleryItem, in conversation: UUID) {}
    public func galleryRevision(of conversation: UUID) -> Int { 0 }
    public func galleryRemoved(in conversation: UUID, since cursor: Int?) -> ChatGalleryRemoved { .empty }
    public func loadGalleryItem(_ item: ChatGalleryItem, in conversation: UUID) {}
}

/// A mention card's comment (comment mentions, design §1.4).
nonisolated public struct ChatCommentMention: Hashable, Sendable {
    public var comment: UUID
    /// Remove My Name went through from this phone: the menu no longer offers it.
    public var nameRemoved: Bool

    public init(comment: UUID, nameRemoved: Bool) {
        self.comment = comment
        self.nameRemoved = nameRemoved
    }
}

extension MessagesUIModel {
    public var setup: ChatSetup? { nil }
    /// A model that learns nothing: the defaults.
    public var quickReactions: QuickReactions { .defaults }
    /// A model with no pin order (tests' counting models) moves nothing.
    public func setPinOrder(_ conversations: [UUID]) {}
    public func send(text: String, mentions: [ChatComposerMention], card: PostCard?, replyingTo: UUID?, countdown: Int, in conversation: UUID) -> UUID {
        send(text: text, mentions: mentions, card: card, replyingTo: replyingTo, in: conversation)
    }
    public func countdownStart(in conversation: UUID) -> CountdownStart { .unavailable }
    public func answerCountdown(_ answer: CountdownAnswer?, on message: UUID, in conversation: UUID) {}
    public func changeCountdown(_ change: ChatCountdownChange, on message: UUID, in conversation: UUID) {}
    public func countdownIntroDue() async -> Bool { false }
    public func countdownIntroSeen() {}
    public var joinAvailable: Bool { false }
    public var pendingJoinIsPad: Bool? { nil }
    public var setupProblemIsOffline: Bool? { nil }
    public func refreshJoins() {}
    public func listAppears() {}
    public var requested: [ChatPerson] { [] }
    public func team(in conversation: UUID) -> TeamChat? { nil }

    /// Remove My Name from an incoming mention card's menu (`MessagesService.removeMyName`):
    /// true once the server has it. A model without it says no.
    public func removeMyName(fromComment comment: UUID, as account: UUID) async -> Bool { false }

    /// A model that cannot name them: the chips' own reactions, the user's alone named.
    public func reactors(of message: ChatMessage, in conversation: UUID) async -> [ChatReaction] { message.reactions }

    public var removalAccount: UUID { me.id }

    public func summary(_ conversation: UUID) -> ChatSummary? {
        conversations.first { $0.id == conversation }
    }
}

/// Runs `apply` now and again after every change to what it read from an `@Observable` model,
/// until `owner` goes away. One re-read per run loop turn, however many values changed.
@MainActor
public extension MessagesUIModel {
    func holdsHidden(in conversation: UUID) -> Bool? { nil }
    /// A model without Plain Team has none.
    var plainTeamPerson: ChatPerson? { nil }
    var plainTeamID: UUID? { nil }
    func messageChanges(in conversation: UUID, since: Int?) -> MessageChanges { MessageChanges(revision: nil, changed: nil) }
}

/// Whether two arrays are the same storage: a step, where `==` walks them when they hold the
/// same values (chat-send-scroll lane: a history that is the same array has not changed).
/// What a model can tell of its history since a revision (`MessagesUIModel.messageChanges`).
public nonisolated struct MessageChanges: Sendable, Equatable {
    /// The revision of what `messages(in:)` returned last; nil when the model keeps none.
    public let revision: Int?
    /// The messages that may have changed since the revision asked about; nil: not known.
    public let changed: Set<UUID>?
    public init(revision: Int?, changed: Set<UUID>?) {
        self.revision = revision
        self.changed = changed
    }
}

public nonisolated func sameStorage<T>(_ a: [T], _ b: [T]) -> Bool {
    guard a.count == b.count else { return false }
    guard !a.isEmpty else { return true }
    return a.withUnsafeBufferPointer { left in b.withUnsafeBufferPointer { right in left.baseAddress == right.baseAddress } }
}

enum MessagesObservation {
    private final class Weak: @unchecked Sendable {
        weak var object: AnyObject?
        init(_ object: AnyObject) { self.object = object }
    }

    static func track(_ owner: AnyObject, _ apply: @escaping @MainActor () -> Void) {
        track(Weak(owner), apply)
    }

    private static func track(_ owner: Weak, _ apply: @escaping @MainActor () -> Void) {
        withObservationTracking {
            apply()
        } onChange: {
            Task { @MainActor in
                guard owner.object != nil else { return }
                track(owner, apply)
            }
        }
    }
}

/// A message that mentions a saved package (tracking-codes §8.2): its chat and when.
nonisolated public struct PackageMentionItem: Identifiable, Hashable, Sendable {
    public var conversationID: UUID
    public var messageID: UUID
    public var sentAt: Date
    public var isOwn: Bool
    public var senderName: String?
    public var id: UUID { messageID }

    public init(conversationID: UUID, messageID: UUID, sentAt: Date, isOwn: Bool, senderName: String?) {
        self.conversationID = conversationID
        self.messageID = messageID
        self.sentAt = sentAt
        self.isOwn = isOwn
        self.senderName = senderName
    }
}

/// Where a package was mentioned: none in a model with no index of its own (a test's).
public extension MessagesUIModel {
    func packageMentions(key: String) async -> [PackageMentionItem] { [] }
}

/// The call shapes without mentions: what screens that never pick a name (Send in Plain, the
/// share sheet's) send.
public extension MessagesUIModel {
    @discardableResult
    func send(text: String, card: PostCard?, replyingTo: UUID?, in conversation: UUID) -> UUID {
        send(text: text, mentions: [], card: card, replyingTo: replyingTo, in: conversation)
    }

    @discardableResult
    func send(text: String, attachments: [ChatAttachmentDraft], replyingTo: UUID?, in conversation: UUID) -> [UUID] {
        send(text: text, mentions: [], attachments: attachments, replyingTo: replyingTo, in: conversation)
    }

    func edit(_ message: UUID, text: String, in conversation: UUID) async -> Bool {
        await edit(message, text: text, mentions: [], in: conversation)
    }

    func setDraft(_ text: String, in conversation: UUID) { setDraft(text, mentions: [], in: conversation) }
}

#if DEBUG
extension MessagesUIModel {
    /// Tests with one screen a chat.
    public func setVisible(_ visible: Bool, conversation: UUID) { setVisible(visible, conversation: conversation, screen: conversation) }
}
#endif
