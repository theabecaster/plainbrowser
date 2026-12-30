import Foundation
import Messages
import MessagesCore

/// What Messages' safety screens need from the engine: `MessagesService` in the app, a fake in
/// tests. Plain types only.
public protocol MessagesSafetyEngine: AnyObject {
    var conversations: [ConversationSummary] { get }
    func thread(for conversationID: String) -> MessagesThread
    func block(accountID: String) async throws
    func unblock(accountID: String) async throws
    func blockedPeople() async throws -> [Friend]
    /// True: the server took the report. False: it is queued on this device and sends by itself.
    /// `profile`: a person as People Nearby showed them, which needs no message. `answers`: Plain
    /// Team's answers among the ids, as the sheet showed them (`teamAnswers`).
    func report(
        conversationID: String, category: Int, note: String, reportedAccountIDs: [String], chosenMessageIDs: [String],
        contextMessageIDs: [String], seenThroughSeq: Int64?, profile: ReportedProfile?, answers: [ReportedAnswer]
    ) async throws -> Bool
    func readReceipts() async -> Bool
    func setReadReceipts(_ on: Bool) async throws
    /// The ban's rule, or nil while the account is active (moderation §7.4).
    func banRule() async throws -> Int?
    /// Set on this device and not yet in the published messages (`MessagesService.hiddenAhead`). Ids
    /// lowercased.
    func mediaHiddenAhead(in conversationID: String) -> Bool?
    func hiddenAheadIDs(in conversationID: String) -> Set<String>
    /// When someone's current reaction was sent, if this device keeps its envelope and it is still the
    /// emoji shown.
    func reportableReaction(_ reaction: ReportedReactionID.Parts, conversationID: String) async -> Date?
    /// The group lines (someone else's new name or photo) whose envelope this device keeps. Ids as
    /// `MessageItem.id`.
    func reportableNoticeIDs(in conversationID: String) async -> Set<String>
    /// Plain Team's answers from the help log: the thread does not hold them. Empty for any other chat.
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

    /// Which of `messages` are hidden on this account now, a Hide not published yet included. Ids
    /// lowercased. A hidden message is never a report's choice nor its context (docs/state-rules.md,
    /// "Messages: hidden messages"), even while its cover is lifted for a look.
    func hiddenIDs(in conversationID: String, among messages: some Sequence<MessageItem>) -> Set<String> {
        let hidesMedia = mediaHiddenAhead(in: conversationID)
            ?? conversations.first { $0.id == conversationID }?.hidesMedia ?? false
        return Set(messages.lazy.filter { $0.isHiddenHere(hidesMedia: hidesMedia) }.map { $0.id.lowercased() })
            .union(hiddenAheadIDs(in: conversationID))
    }

    /// The report sheet's choices and the menu's Report… both read this, so Report… never opens on "No
    /// messages to report."
    public func canReport(_ item: MessageItem, now: Date = Date()) -> Bool {
        item.isReportable(now: now) && !hiddenIDs(in: item.conversationID, among: [item]).contains(item.id.lowercased())
    }
}

extension ReportedAnswer {
    public func item(in conversationID: String, from team: Friend) -> MessageItem {
        MessageItem(
            id: id, conversationID: conversationID, sender: .init(accountID: team.id, handle: team.handle, name: team.name, isMe: false),
            sentAt: shownAt, content: .text(text)
        )
    }
}

public enum ReportTarget: Hashable, Sendable {
    /// It starts chosen.
    case message(MessageItem)
    /// Its latest message from someone else starts chosen.
    case conversation(id: String)
    /// Their latest message in `conversationID` starts chosen. With no message to send, Block alone.
    case person(Friend)
    /// The reaction itself starts chosen, its emoji the reported content (`ReportedReactionID`). With
    /// no envelope kept, Block alone.
    case reaction(conversationID: String, messageID: String, authorID: String, reactor: Friend, emoji: String)
    /// Their username and name as their People Nearby row showed them always go, so a stranger with no
    /// conversation can be reported.
    case nearby(Friend)

    var conversationID: String? {
        switch self {
        case .message(let m): m.conversationID
        case .conversation(let id): id
        case .person(let f), .nearby(let f): f.conversationID
        case .reaction(let id, _, _, _, _): id
        }
    }

    var person: Friend? {
        switch self {
        case .person(let f), .nearby(let f): f
        case .reaction(_, _, _, let f, _): f
        case .message, .conversation: nil
        }
    }

    /// At most 64 scalars of the name (a profile's limit).
    var profile: ReportedProfile? {
        guard case .nearby(let f) = self, !f.handle.isEmpty else { return nil }
        return ReportedProfile(handle: f.handle.lowercased(), name: String(String.UnicodeScalarView((f.name ?? "").unicodeScalars.prefix(64))))
    }
}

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
        // A group's new name or photo is the member's own act.
        case .notice(let notice) where isGroupLine: notice.line(by: sender)
        case .unsent, .unreadable, .unsupported, .notice: nil
        }
    }

    var isGroupLine: Bool {
        switch content {
        case .notice(.renamed), .notice(.photoChanged): true
        default: false
        }
    }

    /// Every text field a report of it sends (moderation §6.3 prints them all).
    var reportFullText: String {
        switch content {
        case .card(let card, let text):
            [text, card.title, card.caption, card.authorName, card.handle.map { "@\($0)" }, card.url.absoluteString]
                .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n")
        default: reportText ?? ""
        }
    }

    /// Received, with content, inside the 30 days its evidence is kept.
    func isReportable(now: Date) -> Bool {
        !sender.isMe && reportText != nil && now.timeIntervalSince(sentAt) < 30 * 24 * 3600
    }

    /// Marked, or a photo, video, file or link in a Hide Media chat.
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
    var atHandle: String { handle.isEmpty ? String(localized: "this person") : "@\(handle)" }
    var displayName: String { (name?.isEmpty == false ? name : nil) ?? atHandle }
}

extension MessageItem.Sender {
    var person: Friend { Friend(id: accountID, handle: handle ?? "", name: name) }
}
