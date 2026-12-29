import Foundation
import MessagesCore

// Notices inside the app (docs/research/in-app-notices.md): what Plain shows, in a card of its
// own, for a push that arrives while it is in front. The push has already been judged by the
// server and the notification extension, with the words it would have had on the lock screen;
// these rules only take away from that. Pure: no clock, no files, no UIKit.

/// One push as `willPresent` hands it over, as plain values.
public struct InAppPush: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        /// A message, a reaction, a countdown and its changes: the Messages row.
        case message
        /// A mention of the person or a reply to them: the Mentions row.
        case mention
        case request
        /// Has its own toast (Notices).
        case accountUpdate
        /// A countdown at zero: the system shows it, with its sound and its buttons.
        case reminder
        /// Plain's own local row, a site claim's and the owner's pushes: words, and no chat.
        case other
        /// A push the extension emptied (a clear, an unsend) or marked unwanted (a blocked asker).
        case empty
    }

    public var identifier: String
    public var kind: Kind
    public var category: String
    public var title: String
    public var body: String
    /// The push rules would have played a sound for it.
    public var sounds: Bool
    public var conversation: String?
    public var originAccount: String?
    /// The conversation's opaque ref, which names a row the extension could not open.
    public var thread: String
    public var made: NotificationRows.Made?
    /// The place in the chat of the message the push is about.
    public var seq: UInt64?
    public var commentMention: CommentMentionTap?
    /// A site claim's push: the site it names.
    public var site: String?
    public var deliveredAt: Date
    /// For `InAppNoticeLog`: which push a line is about, without its words.
    public var logName: String {
        #if DEBUG
        "\(kind) \(Int(deliveredAt.timeIntervalSince1970 * 1000) % 1_000_000)"
        #else
        ""
        #endif
    }

    public init(
        identifier: String, category: String, title: String, body: String, sounds: Bool, thread: String,
        userInfo: [AnyHashable: Any], deliveredAt: Date
    ) {
        self.identifier = identifier
        self.category = category
        self.title = title
        self.body = body
        self.sounds = sounds
        self.thread = thread
        self.deliveredAt = deliveredAt
        conversation = userInfo[NotificationChoices.conversationKey] as? String
        originAccount = userInfo[NotificationChoices.originAccountKey] as? String
        made = NotificationRows.Made(userInfo: userInfo)
        let info = NotificationProcessor.info(userInfo: userInfo)
        seq = info?.s
        commentMention = NotificationComposer.commentMentionTap(category: category, userInfo: userInfo)
        site = NotificationChoices.site(category: category, userInfo: userInfo)
        kind = if identifier.hasPrefix(CountdownNotifications.reminderPrefix) {
            .reminder
        } else if NotificationChoices.isAccountUpdate(category: category, userInfo: userInfo) {
            .accountUpdate
        } else if body.isEmpty || userInfo[NotificationChoices.unwantedKey] != nil {
            .empty
        } else if category == NotificationChoices.requestCategory {
            .request
        } else if NotificationChoices.isMessageCategory(category) {
            info?.k == .mentions ? .mention : .message
        } else {
            .other
        }
    }

    /// The extension could not open it: "New message", and no chat named.
    public var isUnopened: Bool { (kind == .message || kind == .mention) && conversation == nil }

    func isSame(as other: InAppPush) -> Bool { identifier == other.identifier && deliveredAt == other.deliveredAt && seq == other.seq }
}

/// The message a push is about, found in the store by its chat and its place there: that one,
/// never another unread one.
public enum PushedMessage: Equatable, Sendable {
    /// Not here yet.
    case missing
    /// The app is past its place and has no message of someone else's there it can put into
    /// words: a reaction, a countdown's change, one that could not be opened.
    case unnamed
    /// Read, unsent, or from someone blocked here.
    case over
    /// Its line in the list, or nil: it is hidden here.
    case message(ID16, line: String?, carriesMedia: Bool)
}

/// What the card says and what a tap opens.
public struct InAppNotice: Equatable, Sendable {
    public var push: InAppPush
    /// The chat, once known (an unopened push's is found by its thread).
    public var conversation: String?
    /// The person's or the group's name.
    public var title: String
    /// One message's words. The row's third line ("4 new", "Ana and 3 more · 9 new") is not here:
    /// the card is about the message that just came, and the unread mark counts.
    public var body: String
    /// The words with nothing of anyone in them, for a private or shared screen; nil where there
    /// are none: then nothing shows there.
    public var neutralBody: String?
    /// Show Previews is Never: the neutral words everywhere.
    public var alwaysNeutral: Bool
    /// Whose it is.
    public var account: String
    /// The push's message is not known yet: "New message" for now.
    public var awaitsWords = false
    /// Brings the words of one that shows or waits already, and shows nothing by itself.
    public var isLate = false

    public init(
        push: InAppPush, account: String, conversation: String?, title: String, body: String, neutralBody: String?,
        alwaysNeutral: Bool = false
    ) {
        self.account = account
        self.push = push
        self.conversation = conversation
        self.title = title
        self.body = body
        self.neutralBody = neutralBody
        self.alwaysNeutral = alwaysNeutral
    }

    /// Notices with the same key share one card.
    public var key: String {
        push.kind == .request ? NotificationChoices.requestCategory : conversation?.lowercased() ?? push.site ?? push.thread
    }
}

public enum InAppNoticeRules {
    /// The chat as the app has it now.
    public struct Chat: Equatable, Sendable {
        public var title: String
        public var isGroup: Bool
        public var isMuted: Bool
        public var unread: Int
        public var hiding: NotificationRows.Hiding
        /// The other person of a DM is blocked.
        public var isBlocked: Bool

        public init(title: String, isGroup: Bool, isMuted: Bool, unread: Int, hiding: NotificationRows.Hiding, isBlocked: Bool = false) {
            self.title = title
            self.isGroup = isGroup
            self.isMuted = isMuted
            self.unread = unread
            self.hiding = hiding
            self.isBlocked = isBlocked
        }
    }

    /// What the app knows as the push arrives.
    public struct App: Equatable, Sendable {
        public var account: String?
        /// Banners are off for Plain in the Settings app (Deliver Quietly too).
        public var alertsOff: Bool
        /// Show Previews: Never.
        public var previewsOff: Bool
        public var activeSince: Date
        public var conversation: String?
        public var chat: Chat?
        /// For a push the extension could not open.
        public var message: PushedMessage
        /// This chat is on screen, in any window.
        public var isOnScreen: Bool

        public init(
            account: String?, alertsOff: Bool = false, previewsOff: Bool = false, activeSince: Date = .distantPast,
            conversation: String? = nil, chat: Chat? = nil, message: PushedMessage = .missing, isOnScreen: Bool = false
        ) {
            self.account = account
            self.alertsOff = alertsOff
            self.previewsOff = previewsOff
            self.activeSince = activeSince
            self.conversation = conversation
            self.chat = chat
            self.message = message
            self.isOnScreen = isOnScreen
        }
    }

    /// The card for a push, or nil: nothing shows. It can only say less than the push did.
    public static func notice(for push: InAppPush, app: App) -> InAppNotice? {
        guard let account = app.account, !app.alertsOff, !push.body.isEmpty else { return nil }
        // Made for another account, or delivered before this return to Plain (the unread mark
        // already says it).
        if let origin = push.originAccount, origin.caseInsensitiveCompare(account) != .orderedSame { return nil }
        guard push.deliveredAt >= app.activeSince else { return nil }
        switch push.kind {
        case .accountUpdate, .reminder, .empty:
            return nil
        case .other:
            // Titled "Plain" on the lock screen; inside Plain the name says nothing.
            let title = push.title == "Plain" ? "" : push.title
            return InAppNotice(push: push, account: account, conversation: nil, title: title, body: push.body, neutralBody: nil, alwaysNeutral: app.previewsOff)
        case .request:
            return InAppNotice(
                push: push, account: account, conversation: push.conversation, title: "", body: push.body, neutralBody: NotificationChoices.requestGenericBody,
                alwaysNeutral: app.previewsOff
            )
        case .message, .mention:
            break
        }
        guard !app.isOnScreen else { return nil }
        // Muted since the extension read its snapshot: only a group's mention or reply.
        if let chat = app.chat, chat.isMuted, !(chat.isGroup && push.kind == .mention) { return nil }
        var notice = InAppNotice(
            push: push, account: account, conversation: app.conversation ?? push.conversation,
            title: app.chat.flatMap { $0.title.isEmpty ? nil : $0.title } ?? push.title,
            body: push.body, neutralBody: NotificationChoices.genericBody, alwaysNeutral: app.previewsOff
        )
        if push.isUnopened {
            // With Plain open the app often takes the message off the queue before the extension
            // asks for it. Its own message's words, checked by the app's engine, or "New message"
            // under the chat's name: never another message's words.
            guard let chat = app.chat, !chat.isBlocked, app.message != .over else { return nil }
            // A push that names no message: only a chat with something unread has a new one.
            guard push.seq != nil || chat.unread > 0 else { return nil }
            notice.body = NotificationChoices.genericBody
            if case let .message(id, line, carriesMedia) = app.message {
                notice.push.made = NotificationRows.Made(messageID: id, carriesMedia: carriesMedia)
                if let line, !line.isEmpty, !NotificationRows.reveals(notice.push.made, under: chat.hiding) { notice.body = line }
            } else {
                notice.awaitsWords = true
            }
        } else if let chat = app.chat, NotificationRows.reveals(push.made, under: chat.hiding) {
            // Hidden, or Hide Media, since the extension judged it.
            notice.body = NotificationChoices.genericBody
        }
        return notice
    }

    /// What has become of a notice that waits or shows.
    public enum Standing: Equatable, Sendable {
        /// Signed out, or hidden since: its words may not show a moment longer.
        case gone
        /// Muted since.
        case over
        /// Read or unsent, or the app does not have the message yet.
        case read
        case unread
    }

    public static func standing(of notice: InAppNotice, account: String?, chat: Chat?) -> Standing {
        guard account == notice.account else { return .gone }
        guard notice.conversation != nil, notice.push.kind == .message || notice.push.kind == .mention else { return .unread }
        guard let chat else { return .read }
        if notice.body != NotificationChoices.genericBody,
           NotificationRows.reveals(notice.push.made, under: chat.hiding) { return .gone }
        if chat.isMuted, !(chat.isGroup && notice.push.kind == .mention) { return .over }
        return chat.unread > 0 ? .unread : .read
    }

    /// The window in front, as the card would find it.
    public struct Screen: Equatable, Sendable {
        /// Active, its own window in front (a full-screen video and the private lock are windows
        /// of their own).
        public var isFront = true
        public var isCovered = false
        public var isFullScreen = false
        public var isPrivate = false
        /// Recorded, mirrored or shared.
        public var isCaptured = false
        public var showsChat = false
        public var showsList = false
        /// An address is being typed, or the caret is where the card would be.
        public var mustWait = false
        public init() {}
    }

    public enum Form: Equatable, Sendable { case nothing, wait, neutral, full }

    public static func form(of notice: InAppNotice, on screen: Screen) -> Form {
        guard screen.isFront, !screen.isCovered, !screen.isFullScreen else { return .nothing }
        if screen.showsChat { return .nothing }
        // The list draws the row, or the request, as it arrives.
        if screen.showsList, notice.push.kind != .other { return .nothing }
        let neutral = notice.alwaysNeutral || screen.isPrivate || screen.isCaptured
        if neutral, notice.neutralBody == nil { return .nothing }
        if screen.mustWait { return .wait }
        return neutral ? .neutral : .full
    }
}

/// One card at a time: a chat's newer message takes its card over in place, other chats follow
/// one by one, and past `limit` the oldest waiting goes (the unread mark has it).
public struct InAppNoticeQueue: Equatable, Sendable {
    public enum Change: Equatable, Sendable { case show, update, wait, tooLate }

    public private(set) var shown: InAppNotice?
    public private(set) var waiting: [InAppNotice] = []
    let limit: Int

    public init(limit: Int) { self.limit = limit }

    public mutating func add(_ notice: InAppNotice) -> Change {
        if notice.isLate {
            if let current = shown, current.push.isSame(as: notice.push) {
                shown = notice
                return .update
            }
            guard let n = waiting.firstIndex(where: { $0.push.isSame(as: notice.push) }) else { return .tooLate }
            waiting[n] = notice
            return .wait
        }
        guard let current = shown else {
            shown = notice
            return .show
        }
        if current.key == notice.key {
            shown = notice
            return .update
        }
        waiting.removeAll { $0.key == notice.key }
        waiting.append(notice)
        if waiting.count > limit { waiting.removeFirst(waiting.count - limit) }
        return .wait
    }

    /// The card left: the next one, if any.
    public mutating func next() -> InAppNotice? {
        shown = waiting.isEmpty ? nil : waiting.removeFirst()
        return shown
    }

    public mutating func removeAll() {
        shown = nil
        waiting = []
    }
}
