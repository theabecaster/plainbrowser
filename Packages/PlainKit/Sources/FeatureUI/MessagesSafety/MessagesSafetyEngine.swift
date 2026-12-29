import Foundation
import Messages
import MessagesCore

/// What Messages' safety screens need from the engine: `MessagesService` in the app, a fake in
/// tests. Plain types only, so a test can stand in for the whole engine.
public protocol MessagesSafetyEngine: AnyObject {
    /// Accepted conversations: a report of a whole conversation reads its title here.
    var conversations: [ConversationSummary] { get }
    func thread(for conversationID: String) -> MessagesThread
    func block(accountID: String) async throws
    func unblock(accountID: String) async throws
    func blockedPeople() async throws -> [Friend]
    /// True: the server took the report. False: it is queued on this device and sends by itself.
    /// `profile`: a person as People Nearby showed them, which needs no message. `answers`: Plain
    /// Team's answers among the chosen and context ids, as the sheet showed them (`teamAnswers`).
    func report(
        conversationID: String, category: Int, note: String, reportedAccountIDs: [String], chosenMessageIDs: [String],
        contextMessageIDs: [String], seenThroughSeq: Int64?, profile: ReportedProfile?, answers: [ReportedAnswer]
    ) async throws -> Bool
    func readReceipts() async -> Bool
    func setReadReceipts(_ on: Bool) async throws
    /// The ban's rule, or nil while the account is active (moderation §7.4).
    func banRule() async throws -> Int?
    /// Hide Media and Hides set on this device that the published messages may not show yet
    /// (`MessagesService.hiddenAhead`): Report leaves them out at once. Ids lowercased.
    func mediaHiddenAhead(in conversationID: String) -> Bool?
    func hiddenAheadIDs(in conversationID: String) -> Set<String>
    /// When someone's current reaction on a message was sent, if a report can send it (still the
    /// emoji shown, its envelope kept on this device); nil otherwise
    /// (`MessagesService.reportableReaction`).
    func reportableReaction(_ reaction: ReportedReactionID.Parts, conversationID: String) async -> Date?
    /// The group lines (someone else's new name or photo) whose envelope this device keeps, so a
    /// report can send them (`MessagesService.reportableNoticeIDs`). Ids as `MessageItem.id`.
    func reportableNoticeIDs(in conversationID: String) async -> Set<String>
    /// Plain Team's answers its chat shows from the help log: they are not messages, so the thread
    /// does not hold them. Empty for any other chat.
    func teamAnswers(in conversationID: String) async -> [ReportedAnswer]
}

extension MessagesService: MessagesSafetyEngine {
    public func mediaHiddenAhead(in conversationID: String) -> Bool? { hidesMediaAhead[conversationID.lowercased()] }
    public func hiddenAheadIDs(in conversationID: String) -> Set<String> {
        let id = conversationID.lowercased()
        return Set(hiddenAhead.filter { $0.value.conversationID == id && $0.value.hidden }.keys)
    }
}

extension MessagesSafetyEngine {
    public func mediaHiddenAhead(in conversationID: String) -> Bool? { nil }
    public func hiddenAheadIDs(in conversationID: String) -> Set<String> { [] }
    public func reportableReaction(_ reaction: ReportedReactionID.Parts, conversationID: String) async -> Date? { nil }
    public func reportableNoticeIDs(in conversationID: String) async -> Set<String> { [] }
    public func teamAnswers(in conversationID: String) async -> [ReportedAnswer] { [] }

    /// Which of `messages` are hidden on this account now: marked, a photo, video, file or link in
    /// a Hide Media chat, or a Hide set on this device that is not published yet. Ids lowercased.
    /// A hidden message is never a report's choice nor its context (docs/state-rules.md,
    /// "Messages: hidden messages"), even while its cover is lifted for a look.
    func hiddenIDs(in conversationID: String, among messages: some Sequence<MessageItem>) -> Set<String> {
        let hidesMedia = mediaHiddenAhead(in: conversationID)
            ?? conversations.first { $0.id == conversationID }?.hidesMedia ?? false
        return Set(messages.lazy.filter { $0.isHiddenHere(hidesMedia: hidesMedia) }.map { $0.id.lowercased() })
            .union(hiddenAheadIDs(in: conversationID))
    }

    /// Whether a report of `item` could send it: the report sheet's choices (`ReportModel.load`)
    /// and the message menu's Report… both read this, so Report… never opens on "No messages to
    /// report." (docs/state-rules.md, "Report… (message menu)").
    public func canReport(_ item: MessageItem, now: Date = Date()) -> Bool {
        item.isReportable(now: now) && !hiddenIDs(in: item.conversationID, among: [item]).contains(item.id.lowercased())
    }
}

extension ReportedAnswer {
    /// The answer as the report sheet lists it: Plain Team's words, like any received message.
    public func item(in conversationID: String, from team: Friend) -> MessageItem {
        MessageItem(
            id: id, conversationID: conversationID, sender: .init(accountID: team.id, handle: team.handle, name: team.name, isMe: false),
            sentAt: shownAt, content: .text(text)
        )
    }
}

/// What a report is about. Msg-ui's menus build it from what was long-pressed.
public enum ReportTarget: Hashable, Sendable {
    /// One message: it starts chosen.
    case message(MessageItem)
    /// A whole conversation: its latest message from someone else starts chosen.
    case conversation(id: String)
    /// A person: their latest message in `conversationID` starts chosen (your DM with them, or
    /// the group whose member list they were picked from). Phase 1 reports messages, not
    /// profiles (moderation §14), so a person with no message to send offers Block alone.
    case person(Friend)
    /// Someone's reaction on a message (the who-reacted card): the reaction itself starts chosen,
    /// its emoji the reported content (`ReportedReactionID`). One this device keeps no envelope
    /// for (older, or from before reactions kept one) offers Block alone.
    case reaction(conversationID: String, messageID: String, authorID: String, reactor: Friend, emoji: String)
    /// A person as their People Nearby row showed them (report-gaps, 2026-12-20): their username
    /// and name always go (`ReportedProfile`), so a stranger with no conversation can be reported;
    /// their latest message in the conversation with them, if one exists, starts chosen too.
    case nearby(Friend)

    var conversationID: String? {
        switch self {
        case .message(let m): m.conversationID
        case .conversation(let id): id
        case .person(let f), .nearby(let f): f.conversationID
        case .reaction(let id, _, _, _, _): id
        }
    }

    /// The person the report is about from the start, when it names one.
    var person: Friend? {
        switch self {
        case .person(let f), .nearby(let f): f
        case .reaction(_, _, _, let f, _): f
        case .message, .conversation: nil
        }
    }

    /// What a People Nearby row showed, sent with the report: the username and at most 64
    /// scalars of the name (a profile's limit).
    var profile: ReportedProfile? {
        guard case .nearby(let f) = self, !f.handle.isEmpty else { return nil }
        return ReportedProfile(handle: f.handle.lowercased(), name: String(String.UnicodeScalarView((f.name ?? "").unicodeScalars.prefix(64))))
    }
}

/// A one-line preview of a message as the report sheet lists it.
extension MessageItem {
    var reportText: String? {
        switch content {
        case .text(let text): text
        case .card(let card, let text):
            [card.title ?? card.caption ?? card.url.host(), text].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        case .media(let items, let text):
            [items.count == 1 ? (items[0].kind == .video ? String(localized: "Video") : String(localized: "Photo")) : String(localized: "\(items.count) items"), text].compactMap { $0 }
                .filter { !$0.isEmpty }.joined(separator: " · ")
        case .file(let file, let text): [file.name, text].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        // A group's new name or photo is the member's own act: its line, as the chat shows it
        // (report-gaps). Only lines whose envelope is kept can go (`reportableNoticeIDs`).
        case .notice(let notice) where isGroupLine: notice.line(by: sender)
        case .unsent, .unreadable, .unsupported, .notice: nil
        }
    }

    /// A line for a group's new name or photo.
    var isGroupLine: Bool {
        switch content {
        case .notice(.renamed), .notice(.photoChanged): true
        default: false
        }
    }

    /// Every text field a report of it sends: the text, and a card's title, caption, author,
    /// handle and address (moderation §6.3 prints them all).
    var reportFullText: String {
        switch content {
        case .card(let card, let text):
            [text, card.title, card.caption, card.authorName, card.handle.map { "@\($0)" }, card.url.absoluteString]
                .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n")
        default: reportText ?? ""
        }
    }

    /// A message this device received with text, a card, media or a file in it, inside the 30
    /// days its evidence is kept (storage D6): the ones a report can send, unless hidden
    /// (`MessagesSafetyEngine.canReport`).
    func isReportable(now: Date) -> Bool {
        !sender.isMe && reportText != nil && now.timeIntervalSince(sentAt) < 30 * 24 * 3600
    }

    /// Hidden on this account: marked, or a photo, video, file or link in a Hide Media chat.
    func isHiddenHere(hidesMedia: Bool) -> Bool {
        if isHidden { return true }
        guard hidesMedia else { return false }
        switch content {
        case .card, .media, .file: return true
        default: return false
        }
    }
}

extension Friend {
    /// "@ana": the handle is what a person is known by in Messages.
    var atHandle: String { handle.isEmpty ? String(localized: "this person") : "@\(handle)" }
    var displayName: String { (name?.isEmpty == false ? name : nil) ?? atHandle }
}

extension MessageItem.Sender {
    var person: Friend { Friend(id: accountID, handle: handle ?? "", name: name) }
}
