import BrowserCore
import Foundation
import MessagesCore

// What the Messages interface needs from its data, and nothing else. Every screen in
// `FeatureUI/Messages` reads and writes through `MessagesUIModel`: an adapter over
// `Messages.MessagesService` conforms to it, and so do the fixtures (`MessagesFixtures.swift`).
//
// An implementation is `@Observable` (or forwards to one), and the screens re-read inside
// `withObservationTracking` (`MessagesObservation`).

nonisolated public struct ChatPerson: Identifiable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var handle: String
    /// The avatar's picture (JPEG or PNG), when the person set one; the initials stand in.
    public var avatar: Data?

    public init(id: UUID, name: String, handle: String, avatar: Data? = nil) {
        self.id = id
        self.name = name
        self.handle = handle
        self.avatar = avatar
    }

    /// "@username" under the name. Nil while no name came: the handle is then the name already.
    public var handleLine: String? {
        guard !handle.isEmpty, name != ShownName.bare(handle) else { return nil }
        return "@" + handle
    }
}

/// A chat's running countdown as its list row draws it, on this phone's clock.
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

    /// For the bubble's own drawing code.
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
    /// Its place among the pinned, first 0, the same on every device. Nil when not pinned, or when the
    /// model keeps no order.
    public var pinOrder: Int?
    /// The last message is the user's and has not left yet.
    public var isWaitingToSend: Bool
    /// The last message is the user's and failed.
    public var hasFailed: Bool
    /// Shown in the row in place of the preview.
    public var draft: String?
    /// Nothing can be sent here: the history stays and the composer says so.
    public var isReadOnly = false
    /// Why, for the composer's line.
    public var readOnlyReason: ChatReadOnlyReason?
    /// People here whose key change waits for the user's Accept.
    public var keyChanged: [ChatPerson] = []
    /// A DM the user asked for that the other person has not accepted.
    public var isWaitingForAccept = false
    /// The people typing here now, the first to start first. Live state: never stored.
    public var typing: [ChatPerson] = []
    /// Hide Media: every photo, video, file and link here is covered until shown.
    public var hidesMedia = false
    /// The chat with Plain Team: never a target of Send in Plain or a share.
    public var isHelpChat = false
    /// Left out of the Messages list and its search, still reachable by id.
    public var hidesFromList = false

    /// The messages marked hidden here, loaded or not: what reads a chat's messages outside the
    /// conversation judges them by.
    public var hiddenMessageIDs: Set<UUID> = []
    /// A group with an unread message that mentions the user or replies to them: the row's `@`.
    public var hasUnreadMention = false
    /// The countdown running here. The row shows it only while `end` is ahead.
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

nonisolated public enum ChatReadOnlyReason: Hashable, Sendable {
    /// The user left the group (from another of their devices).
    case left
    /// An admin removed the user.
    case removed
    /// The group's membership could not be verified.
    case unverifiable
}

nonisolated public enum ChatDelivery: String, Hashable, Sendable {
    case sending
    /// Held until the other side accepts the request.
    case waitingForAccept
    /// Held until the other person has a device that can take it.
    case waitingToSend
    case sent, delivered, read, failed
}

/// What the data behind the interface can do. A control whose action is not there does not show.
nonisolated public struct ChatCapabilities: OptionSet, Sendable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }
    /// New groups, members, Add People, Remove, Leave, a group's name.
    public static let groups = ChatCapabilities(rawValue: 1 << 0)
    public static let pin = ChatCapabilities(rawValue: 1 << 1)
    public static let markUnread = ChatCapabilities(rawValue: 1 << 2)
    public static let all: ChatCapabilities = [.groups, .pin, .markUnread]
}

nonisolated public enum ChatFailure: Hashable, Sendable {
    /// The edit or unsend window closed.
    case tooLate
    case offline
    case other
}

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
    /// Who else reacted with it, the first to react first: never the user (`isMine`), nor anybody it
    /// blocked. Empty where it is not known.
    public var people: [ChatPerson]
    /// A number that changes when who reacted does, as the conversation's rows carry no names.
    public var reactorsKey: Int

    public init(emoji: String, count: Int, isMine: Bool, people: [ChatPerson] = [], reactorsKey: Int = 0) {
        self.emoji = emoji
        self.count = count
        self.isMine = isMine
        self.people = people
        self.reactorsKey = reactorsKey
    }

    /// `reactions` with the user's own set to `emoji` (nil: taken back): one per person, a new kind last.
    public static func setting(mine emoji: String?, in reactions: [ChatReaction]) -> [ChatReaction] {
        guard reactions.first(where: { $0.isMine })?.emoji != emoji else { return reactions }
        var out = reactions.compactMap { reaction -> ChatReaction? in
            guard reaction.isMine else { return reaction }
            var reaction = reaction
            reaction.count -= 1
            reaction.isMine = false
            return reaction.count > 0 ? reaction : nil
        }
        guard let emoji else { return out }
        if let index = out.firstIndex(where: { $0.emoji == emoji }) {
            out[index].count += 1
            out[index].isMine = true
        } else {
            out.append(ChatReaction(emoji: emoji, count: 1, isMine: true))
        }
        return out
    }
}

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
        /// Its sender's phone still sends it: the soft preview alone, which no tap or wait makes sharp.
        case awaited
        /// Expired on the server or failed for good: "No longer available".
        case unavailable
    }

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
    /// A smaller version of the photo that came before it, good enough to look at.
    public var smaller: URL?
    public var durationSeconds: Double?
    public var state: State

    public init(
        id: String, index: Int, kind: Kind, aspect: Double, thumb: Data? = nil, file: URL? = nil, smaller: URL? = nil,
        durationSeconds: Double? = nil, state: State = .ready
    ) {
        self.id = id
        self.index = index
        self.kind = kind
        self.aspect = aspect
        self.thumb = thumb
        self.file = file
        self.smaller = smaller
        self.durationSeconds = durationSeconds
        self.state = state
    }

    /// The best picture here.
    var shown: URL? { file ?? smaller }
}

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

/// A photo, video or document picked in the composer. The copy is in a folder the app owns, so
/// `file` lives until the send has copied it.
nonisolated public struct ChatAttachmentDraft: Identifiable, Hashable, Sendable {
    public enum Kind: Hashable, Sendable { case photo, video, file }

    public var id: UUID
    public var kind: Kind
    public var file: URL
    public var name: String
    /// The picked item's type (`UTType` identifier), when the picker said.
    public var typeIdentifier: String?
    /// A small picture for the composer's tray and the bubble before the upload (JPEG).
    public var thumb: Data?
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

nonisolated public struct ChatComposerMention: Hashable, Sendable {
    public var person: UUID
    /// UTF-16 units of the text it was picked in.
    public var range: NSRange

    public init(person: UUID, range: NSRange) {
        self.person = person
        self.range = range
    }
}

nonisolated public struct ChatMention: Hashable, Sendable {
    public var person: UUID
    public var handle: String
    /// Where its sent words sit in `ChatMessage.text` (UTF-16 units).
    public var range: NSRange
    /// The person's name as the bubble draws it now; nil keeps the sent words.
    public var name: String?
    /// The user is the one mentioned.
    public var isMe: Bool

    public init(person: UUID, handle: String, range: NSRange, name: String?, isMe: Bool) {
        self.person = person
        self.handle = handle
        self.range = range
        self.name = name
        self.isMe = isMe
    }
}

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
    public var card: PostCard?
    /// The card's picture on disk, when it is not in the card itself. Read and decode it off the main
    /// thread.
    public var cardImageFile: URL?
    /// A tiny blurred stand-in for the picture, shown until the picture is decoded.
    public var cardThumb: Data?
    public var date: Date
    public var delivery: ChatDelivery?
    /// The user's own messages only: who it has not reached yet, by name ("Not delivered to Ana").
    public var notDeliveredTo: [String] = []
    public var keyChange: ChatKeyChange?
    public var quote: ChatQuote?
    public var reactions: [ChatReaction]
    public var isEdited: Bool
    /// Earlier texts, oldest first.
    public var editHistory: [String] = []
    /// In the order they were picked (a `media` message; its text is the caption).
    public var media: [ChatMedia] = []
    public var file: ChatFile?
    /// The user's own: every item is on the server, the message itself is not yet. Its bar stands near
    /// its end, also after a relaunch or a Retry.
    public var itemsAreUp = false
    /// The user's own, on its way up: the server has held it for long, so words stand in for its bar.
    public var uploadWaits = false
    /// Whether the edit and unsend windows are still open (the service's rules, already applied).
    public var canEdit: Bool
    public var canUnsend: Bool
    /// Marked hidden on this account (Hide).
    public var isHidden = false
    /// What shows is the cover: every field of the content is empty (`HiddenMessages.covered`).
    public var isCovered = false
    /// A group: the people whose last read message this is. Never the user, never the message's author.
    public var seenBy: [ChatPerson] = []
    /// Plain Team's chat: who wrote it, the places it opens and its card. Nil everywhere else.
    public var team: ChatTeamMark? {
        get { teamBox?.mark }
        set { teamBox = newValue.map(ChatTeamMarkBox.init) }
    }
    /// Behind one reference, so a message stays small: a send walks, copies and compares the whole
    /// history several times.
    private var teamBox: ChatTeamMarkBox?

    public var countdown: ChatCountdown?
    /// The people the text mentions (a group's), in order.
    public var mentions: [ChatMention] = []
    /// A comment card that tells the user they were mentioned. Nil for any other card.
    public var commentMention: ChatCommentMention?

    /// The text as the bubble shows it, each mention drawn as the person's current name. Copy copies
    /// this.
    public var shownText: String {
        guard !mentions.isEmpty else { return text }
        return MentionDisplay.make(text: text, ranges: mentionRanges) { range, _ in
            mentions.first { $0.range.location == range.start && $0.person.uuidString.lowercased() == range.account.uuidString }?.name
        }.text
    }

    /// The shown text and its mentions where they sit in it: what Edit puts in the field.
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

/// A message's Plain Team mark, held by reference. Immutable: a change makes a new box.
nonisolated final class ChatTeamMarkBox: Hashable, Sendable {
    let mark: ChatTeamMark
    init(_ mark: ChatTeamMark) { self.mark = mark }
    static func == (lhs: ChatTeamMarkBox, rhs: ChatTeamMarkBox) -> Bool { lhs === rhs || lhs.mark == rhs.mark }
    func hash(into hasher: inout Hasher) { hasher.combine(mark) }
}

/// What Plain Team's chat adds to a message.
nonisolated public struct ChatTeamMark: Hashable, Sendable {
    /// The quiet line under a run: "AI" under answers the AI wrote, "Automatic" under the other
    /// automatic ones; no label means Abe wrote it. `notVerified`: a message that would carry no label
    /// while Plain Team's key is not the shipped one.
    public enum Byline: Hashable, Sendable { case automatic, ai, notVerified }

    public var byline: Byline?
    /// The places the answer opens (none, one, or two for the one-question form).
    public var places: [HelpPlace]
    public var report: TeamReportDraft?
    public var reportState: TeamEntry.ReportState?
    /// The last send did not go: the card says so and offers Try Again.
    public var reportFailed = false
    /// What goes besides the words: "Plain 1.0 (…) · iOS 27.2 · …".
    public var reportLine: String?
    public var device: TeamDeviceCard?
    /// The card that asks whether Plain's AI may answer.
    public var aiCard: TeamAICard?
    /// An entry of the help log on this phone, not a message: no reply, no reactions.
    public var isLocal: Bool
    /// A welcome's notice level (2: Abe can read this chat; `TeamChat.noticeShown`).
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

/// A countdown on a message, as the bubble draws it: the ring and the time while it runs, "Now"
/// from zero until settle, then the quiet record.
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
    /// On this phone's clock.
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
    /// The one-time line over the answers shows on this one. Set by the conversation for this visit,
    /// never by the store.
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

    /// Still counting at `now`: `phase` was read with the history, and the clock moves on.
    public func isRunning(at now: Date) -> Bool { phase == .running && now < end }
    /// From zero until settle: "Now".
    public func isNow(at now: Date) -> Bool {
        (phase == .running || phase == .ended) && now >= end && now < end.addingTimeInterval(TimeInterval(FixedChoices.messagesCountdownSettle))
    }
    public var canExtend: Bool { isMine && phase == .running && extensions < 3 }
    public var canCancel: Bool { isMine && phase == .running }
    public func progress(at now: Date) -> Double {
        let span = end.timeIntervalSince(start)
        guard span > 0 else { return 1 }
        return min(1, max(0, now.timeIntervalSince(start) / span))
    }
}

nonisolated public enum ChatCountdownChange: Hashable, Sendable {
    case extend
    case cancel
}

nonisolated public struct ChatKeyChange: Hashable, Sendable {
    /// Waiting for Accept: the row offers Accept and Check Code.
    public var isPending: Bool
    /// The same key with another set of devices: only Accept settles it, a code can't.
    public var isDevicesOnly: Bool
    /// Taken by itself (a friend nobody on the account verified). Nothing waits, so there is no Accept.
    public var isQuiet: Bool
    /// The quiet notice's second line in place of the usual reason, for a key no code can settle: no
    /// Check Code.
    public var reason: String?
    /// Which change waits, for Accept: a later one asks again.
    public var changeID: String?

    public init(isPending: Bool, isDevicesOnly: Bool = false, isQuiet: Bool = false, reason: String? = nil, changeID: String? = nil) {
        self.isPending = isPending
        self.isDevicesOnly = isDevicesOnly
        self.isQuiet = isQuiet
        self.reason = reason
        self.changeID = changeID
    }
}

nonisolated public struct ChatMember: Identifiable, Hashable, Sendable {
    public var person: ChatPerson
    public var isAdmin: Bool
    public var isMe: Bool
    /// The user blocked them: never offered to mention.
    public var isBlocked = false
    public var id: UUID { person.id }

    public init(person: ChatPerson, isAdmin: Bool, isMe: Bool) {
        self.person = person
        self.isAdmin = isAdmin
        self.isMe = isMe
    }
}

/// Where setting up Messages on this phone stands while it is not ready.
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

/// Why an empty list or chat may still fill, on a phone that just signed in.
nonisolated public enum ChatHistoryWait: Hashable, Sendable {
    case coming
    /// Nothing comes now: what the connection says, `.unreachable` after a failed read.
    case held(ChatConnection)
}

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

public enum GroupPhotoResult: Hashable, Sendable {
    case changed
    /// Posted or waiting to be: the photo changes when the group has it.
    case pending
    /// Nothing was sent.
    case failed(ChatFailure)
}

/// Whether a countdown may start in a chat now, and if not, why.
nonisolated public enum CountdownStart: Hashable, Sendable {
    /// Countdowns are not offered here (a model without them): neither way in shows.
    case unavailable
    /// Nothing runs here, or this account's own does: a new one replaces it.
    case allowed
    /// Someone else's countdown runs in this chat until then; `name` is empty when not known yet.
    case othersRunning(until: Date, name: String)
}

@MainActor
public protocol MessagesUIModel: ChatGalleryModel {
    var me: ChatPerson { get }
    /// Every conversation, newest first; the list puts the pinned ones on top itself.
    var conversations: [ChatSummary] { get }
    /// People a new conversation can start with.
    var friends: [ChatPerson] { get }
    /// Plain Team, while its key is the shipped one: New Message always offers it, so its chat is
    /// reachable after a delete.
    var plainTeamPerson: ChatPerson? { get }
    func packageMentions(key: String) async -> [PackageMentionItem]
    /// Plain Team's account, whatever its trust: never offered for a group.
    var plainTeamID: UUID? { get }
    /// People this account asked who have not accepted yet: a group can still invite them.
    var requested: [ChatPerson] { get }
    var requestCount: Int { get }
    var connection: ChatConnection { get }
    /// Nil once Messages is ready on this phone.
    var setup: ChatSetup? { get }
    /// A scan can bring this phone the key: Use Another Device.
    var joinAvailable: Bool { get }
    /// Another device of the account shows a code now: the Scan Code row (true: an iPad's).
    var pendingJoinIsPad: Bool? { get }
    /// Setup is not moving: true offline, false the server unreachable, nil it moves.
    var setupProblemIsOffline: Bool? { get }
    /// Messages sent while this phone was away are gone for good, and nobody has read so yet.
    var hasLoss: Bool { get }
    func lossSeen()
    /// Nil once the account's history was read to its end.
    var historyWait: ChatHistoryWait? { get }
    /// The same for one chat: nil too until its messages were read from the store, so a chat that
    /// has some never shows a wait.
    func historyWait(in conversation: UUID) -> ChatHistoryWait?
    /// The list came on screen: the codes other devices show, and whether a scan can work.
    func refreshJoins()
    /// The list came on screen: what its rows show that is read only for it.
    func listAppears()
    var capabilities: ChatCapabilities { get }
    var failure: ChatFailure? { get }
    func clearFailure()
    /// Remove My Name from an incoming mention card's menu: true once the server has it. `account`: the
    /// account signed in at the tap (`removalAccount`), read before anything suspends; the request goes
    /// only while it is still the one signed in.
    func removeMyName(fromComment comment: UUID, as account: UUID) async -> Bool
    /// Who reacted to `message` with what, read off the main thread. The chips' order; in each, the
    /// people other than the user, the first to react first.
    func reactors(of message: ChatMessage, in conversation: UUID) async -> [ChatReaction]
    /// The account Remove My Name acts as: `me`'s, or the session's while banned, as a banned account
    /// still removes its name.
    var removalAccount: UUID { get }

    /// A conversation came on screen `screen` or left it: while it shows, what arrives is read at once.
    func setVisible(_ visible: Bool, conversation: UUID, screen: UUID)
    func hasEarlier(in conversation: UUID) -> Bool
    /// Reads one more page of older messages; returns when they are in `messages(in:)`.
    func loadEarlier(in conversation: UUID) async
    /// The person is back at the newest message on screen `screen`: the earlier pages may go, so every
    /// change costs one page again. Only what no other screen on the conversation shows goes
    /// (`setLease`).
    func dropEarlier(in conversation: UUID, screen: UUID)
    /// Screen `screen` shows the history from each of `anchors` on: the window keeps them, and
    /// everything newer, whatever comes in.
    func setLease(in conversation: UUID, screen: UUID, anchors: [UUID])
    /// Screen `screen` closed: its pages go unless another screen shows them. Safe to call twice.
    func endLease(in conversation: UUID, screen: UUID)
    /// Whether the history `messages(in:)` returned last holds a hidden message or quote; nil when the
    /// model did not work it out, and the screen looks itself.
    func holdsHidden(in conversation: UUID) -> Bool?

    /// The revision of the history `messages(in:)` returned last and the ids of messages that may
    /// differ since `since` (rows added or gone are the caller's to see; nil: not known, so compare
    /// every row).
    func messageChanges(in conversation: UUID, since: Int?) -> MessageChanges

    func messages(in conversation: UUID) -> [ChatMessage]
    func members(of conversation: UUID) -> [ChatMember]

    func draft(in conversation: UUID) -> String
    /// The draft's picked names, in `draft(in:)`'s UTF-16 units.
    func draftMentions(in conversation: UUID) -> [ChatComposerMention]
    func setDraft(_ text: String, mentions: [ChatComposerMention], in conversation: UUID)
    /// The user is writing in the conversation's field (call on every change that leaves text in it) or
    /// cleared it. Sending, and the conversation leaving the screen, end it by themselves.
    func setTyping(_ typing: Bool, in conversation: UUID)

    /// Sends text, a card, or both. Returns the new message's id; it shows at once as `sending`.
    @discardableResult
    /// `mentions`: in `text`'s UTF-16 units as typed; the service trims and keeps each on its name.
    func send(text: String, mentions: [ChatComposerMention], card: PostCard?, replyingTo: UUID?, in conversation: UUID) -> UUID
    /// With a countdown of `countdown` seconds; with nothing typed, the text says it ("On in 10 min").
    func send(text: String, mentions: [ChatComposerMention], card: PostCard?, replyingTo: UUID?, countdown: Int, in conversation: UUID) -> UUID
    /// Someone else's running countdown blocks this account's; its own is replaced by the next.
    func countdownStart(in conversation: UUID) -> CountdownStart
    /// An answer on someone's countdown (nil takes it back).
    func answerCountdown(_ answer: CountdownAnswer?, on message: UUID, in conversation: UUID)
    func changeCountdown(_ change: ChatCountdownChange, on message: UUID, in conversation: UUID)
    /// Whether this account has yet to see the one-time moment over the first countdown it can answer.
    func countdownIntroDue() async -> Bool
    /// Never again on this account.
    func countdownIntroSeen()
    /// Sends photos and videos (one message, the text as its caption) and documents (one message each;
    /// the text goes with the first message). Returns the new messages' ids, in order.
    @discardableResult
    func send(text: String, mentions: [ChatComposerMention], attachments: [ChatAttachmentDraft], replyingTo: UUID?, in conversation: UUID) -> [UUID]
    /// How far a message's upload or download has come, 0 to 1; nil when nothing moves.
    func transfer(of message: UUID) -> Double?
    /// The same for each of its items on its way, by index, where it is known.
    func transfers(of message: UUID) -> [Int: Double]
    func load(_ message: UUID, item index: Int, in conversation: UUID)
    func retry(_ message: UUID, in conversation: UUID)
    /// Removes a message that never left (Cancel on a failed or waiting one).
    func discard(_ message: UUID, in conversation: UUID)
    /// Adds the user's reaction, or takes it back when it is already theirs.
    func toggleReaction(_ emoji: String, on message: UUID, in conversation: UUID)
    /// The reactions of messages whose tap the history does not hold yet, by message. A refused one is gone
    /// from here, and the message reads as the history has it.
    func reactionsAhead(in conversation: UUID) -> [UUID: [ChatReaction]]
    /// The quick reactions' row, adapted to the emoji the account uses. Read as a menu opens, so it is
    /// a stored value.
    var quickReactions: QuickReactions { get }
    /// False when the edit was refused (`failure` says why): the caller keeps the new text.
    func edit(_ message: UUID, text: String, mentions: [ChatComposerMention], in conversation: UUID) async -> Bool
    func unsend(_ message: UUID, in conversation: UUID)
    /// Delete for Me: a message that left goes from every phone of this account, never from anyone
    /// else's. `account` is the tap's (`removalAccount`, read in the menu action's own turn): another
    /// account signed in since deletes nothing. True when the deletion committed.
    func deleteForMe(_ message: UUID, in conversation: UUID, as account: UUID) async -> Bool

    func markRead(_ conversation: UUID)
    func markUnread(_ conversation: UUID)
    func setMute(_ mute: ChatMute?, for conversation: UUID)
    func setPinned(_ pinned: Bool, for conversation: UUID)
    /// The pinned chats in the order the person put them, kept on every device.
    func setPinOrder(_ conversations: [UUID])
    func setHidesMedia(_ on: Bool, for conversation: UUID)
    func setHidden(_ hidden: Bool, message: UUID, in conversation: UUID)
    func delete(_ conversation: UUID)

    /// A DM with one person (the existing one when there is one) or a new group. Nil when it could not
    /// be made; `failure` says why.
    func startConversation(with people: [UUID], name: String?) async -> UUID?
    func rename(_ conversation: UUID, to name: String)
    /// Sets a group's photo (a square JPEG), or with nil removes it. Returns once the group has it,
    /// when it is still on its way after a while, or when nothing was sent. Info shows the outcome, so
    /// it is not also `failure`'s toast.
    func setPhoto(_ jpeg: Data?, for conversation: UUID) async -> GroupPhotoResult
    func add(_ people: [UUID], to conversation: UUID)
    func remove(_ person: UUID, from conversation: UUID)
    func leave(_ conversation: UUID)
    /// Accept on a key change row: `person`'s new key is trusted on every device of the account, what
    /// they sent meanwhile shows and what waited for them goes. `change` is what the row showed: one
    /// that has since become another kind is not accepted.
    func acceptKeyChange(of person: UUID, change: ChatKeyChange, in conversation: UUID)

    /// The card for a link in the composer: text first (`textReady`), the picture after. Nil when the
    /// address is no link Plain shows as a card.
    func card(for url: URL, textReady: @escaping @MainActor (PostCard) -> Void) async -> PostCard?

    /// Plain Team's help chat when `conversation` is the chat with Plain Team, else nil.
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

    public init(of message: ChatMessage) {
        self.init(
            messageID: message.id, author: message.isOwn ? MessagesWording.youName : message.sender.name,
            text: message.text.isEmpty ? Self.stand(for: message) : message.text
        )
    }
}

/// No gallery: the tabs are empty.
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

/// A mention card's comment.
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
    public var quickReactions: QuickReactions { .defaults }
    public func reactionsAhead(in conversation: UUID) -> [UUID: [ChatReaction]] { [:] }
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
    public var hasLoss: Bool { false }
    public func lossSeen() {}
    public var historyWait: ChatHistoryWait? { nil }
    public func historyWait(in conversation: UUID) -> ChatHistoryWait? { historyWait }
    public func refreshJoins() {}
    public func listAppears() {}
    public var requested: [ChatPerson] { [] }
    public func team(in conversation: UUID) -> TeamChat? { nil }

    public func removeMyName(fromComment comment: UUID, as account: UUID) async -> Bool { false }

    /// Cannot name them: the chips' own reactions, the user's alone named.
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
    var plainTeamPerson: ChatPerson? { nil }
    var plainTeamID: UUID? { nil }
    func messageChanges(in conversation: UUID, since: Int?) -> MessageChanges { MessageChanges(revision: nil, changed: nil) }
}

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

    /// Runs `apply` now and again after every change to what it read, until `owner` goes away. One
    /// re-read per run loop turn, however many values changed.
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

/// A message that mentions a saved package.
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

public extension MessagesUIModel {
    func transfers(of message: UUID) -> [Int: Double] { [:] }
}

public extension MessagesUIModel {
    func packageMentions(key: String) async -> [PackageMentionItem] { [] }
}

/// The call shapes without mentions, for screens that never pick a name.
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
    public func setVisible(_ visible: Bool, conversation: UUID) { setVisible(visible, conversation: conversation, screen: conversation) }
}
#endif
