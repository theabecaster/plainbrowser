#if canImport(UIKit)
import BrowserCore
@testable import FeatureUI
import Foundation
@testable import Messages
import MessagesCore
import Observation
@testable import ShellUI
import Testing

/// This account, in Messages' preview.
private let liveTestsMe = "00000000-0000-7000-8000-000000000001"

/// Answers the feed's reads (no account), by path.
private final class Reads: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var answers: [String: Data] = [:]
    static let lock = NSLock()

    static func set(_ path: String, _ object: Any) {
        let data = try! JSONSerialization.data(withJSONObject: object)
        lock.withLock { answers[path] = data }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let answer = Self.lock.withLock { Self.answers[request.url?.path ?? ""] }
        let response = HTTPURLResponse(url: request.url!, statusCode: answer == nil ? 500 : 200, httpVersion: "HTTP/2", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: answer ?? Data())
        client?.urlProtocolDidFinishLoading(self)
    }
}

/// Messages' signed-in session, standing in: keeps each request and answers a POST with the
/// comment as the server stores it, with the mentions it kept.
private final class Session: SiteCommentsSession, @unchecked Sendable {
    let apiBaseURL = URL(string: "https://api.example.test")!
    let clientHeader = "ios/1/1"
    private let lock = NSLock()
    private var sent: [URLRequest] = []

    var requests: [URLRequest] { lock.withLock { sent } }

    func authorizedData(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        lock.withLock { sent.append(request) }
        var data = Data()
        if request.httpMethod == "POST", let body = request.httpBody,
           let posted = try JSONSerialization.jsonObject(with: body) as? [String: Any] {
            var stored: [String: Any] = [
                "id": posted["id"] ?? "", "author": ["account_id": liveTestsMe, "handle": "abe"],
                "body": posted["body"] ?? "", "created_at": 1_796_385_600_000, "like_count": 0, "reply_count": 0, "state": "visible",
            ]
            // The server keeps each mention, with the friend's current handle.
            stored["mentions"] = ((posted["mentions"] as? [[String: Any]]) ?? []).map { m in
                var kept = m
                kept["handle"] = "ana"
                return kept
            }
            data = try JSONSerialization.data(withJSONObject: stored)
        }
        let status = request.httpMethod == "POST" ? 201 : 204
        return (data, HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }
}

/// Comment mentions on the live path (docs/research/comment-mentions-design.md §1.1, §1.4, §2.1 to
/// §2.3, §2.2 step 5): the shell's client over Messages' feed with the server's answers scripted
/// at the wire, Messages' preview service behind it, the sheet's ties to Messages and its tab,
/// and the Messages adapter's conversion of an engine message. No hand-built sheet fixtures.
@MainActor @Suite(.serialized) struct CommentMentionsLiveTests {
    static let host = "nytimes.com"
    static let me = liveTestsMe
    static let ana = "00000000-0000-7000-8000-000000000002"
    static let comment = UUID(uuidString: "0193b000-0000-7000-8000-0000000000c1")!
    static let page = "https://www.nytimes.com/2026/12/10/climate/story.html"

    // MARK: Support

    /// Messages' side of the client, recording what it was handed. A post runs the request the
    /// client gave it, as Messages does.
    @MainActor final class Owner: SiteCommentMentionsOwner {
        var drafts: [CommentMentionDraft] = []
        var deletes: [(id: UUID, host: String)] = []
        var removed: [UUID] = []
        var deleteAnswer = CommentDeleteOutcome.deleted
        var removeFailure: CommentsError?

        func postComment(
            _ draft: CommentMentionDraft, post: @escaping @Sendable () async throws(CommentsError) -> Messages.Comment
        ) async throws(CommentsError) -> Messages.Comment {
            drafts.append(draft)
            return try await post()
        }

        var deleteAccounts: [String?] = []
        var removeAccounts: [String?] = []

        func deleteComment(_ id: UUID, host: String, tappedAt: Date, as account: String?) async -> CommentDeleteOutcome {
            deletes.append((id, host))
            deleteAccounts.append(account)
            return deleteAnswer
        }

        func removeMyName(fromComment id: UUID, as account: String?) async throws(CommentsError) {
            removed.append(id)
            removeAccounts.append(account)
            if let removeFailure { throw removeFailure }
        }
    }

    /// The tab the sheet opened over: its address and whether it is private.
    @Observable @MainActor final class Tab {
        var url: URL?
        var isPrivate = false
    }

    private func feed(_ session: Session) -> SiteCommentsFeed {
        let likes = CommentLikes(directory: nil)
        return SiteCommentsFeed(client: CommentsClient(session: session, readProtocols: [Reads.self]), likes: likes) { SiteCommentsViewer() }
    }

    /// A bounded wait for what the check reads; it returns as soon as it holds.
    private func until(_ condition: @MainActor () -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(30)
        while !condition(), ContinuousClock.now < deadline {
            // A poll's interval inside a bounded wait (docs/testing.md).
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    /// A request's JSON body.
    private static func json(_ request: URLRequest) throws -> [String: Any] {
        let data = try #require(request.httpBody)
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private static func wire(_ id: UUID, body: String, mentions: [[String: Any]]? = nil) -> [String: Any] {
        var comment: [String: Any] = [
            "id": id.uuidString.lowercased(), "author": ["account_id": "0193a1b2-0000-4000-8000-0000000000a1", "handle": "leo"],
            "body": body, "created_at": 1_796_385_600_000, "like_count": 0, "reply_count": 0, "state": "visible",
        ]
        if let mentions { comment["mentions"] = mentions }
        return comment
    }

    // MARK: Finding 1: the live adapter keeps the stored mentions and the thread's flag

    @Test func liveReadMapsTheStoredMentionsAndTheThreadsFlag() async throws {
        Reads.set("/v1/comments/read", [
            "mode": "open", "mentions": true,
            "comments": [Self.wire(Self.comment, body: "hi @ana look", mentions: [
                ["account_id": Self.ana.uppercased(), "handle": "Ana", "s": 3, "l": 4, "name": "Ana García"],
            ])],
        ])
        let client = LiveSiteCommentsClient(feed: feed(Session()), mentions: Owner())
        let page = try await client.read(host: Self.host, cursor: nil)
        #expect(page.mentionsOn)
        let mention = try #require(page.comments.first?.mentions.first)
        #expect(mention == SiteCommentMention(accountID: Self.ana, handle: "ana", start: 3, length: 4, name: "Ana García"))
        // The feature off: no flag, no mentions, the words plain.
        Reads.set("/v1/comments/read", ["mode": "open", "comments": [Self.wire(Self.comment, body: "hi @ana look")]])
        let off = try await client.read(host: Self.host, cursor: nil)
        #expect(!off.mentionsOn)
        #expect(off.comments.first?.mentions == [])
    }

    // MARK: Finding 3: a post, a Delete and Remove My Name go through Messages

    @Test func livePostNamingFriendsHandsMessagesTheDraftAndSendsTheMentions() async throws {
        let session = Session()
        let owner = Owner()
        let client = LiveSiteCommentsClient(feed: feed(session), mentions: owner)
        let id = client.makeID()
        let sent = SiteComment(id: id, handle: "abe", isOwn: true, body: "@ana look", created: Date(), isPending: true)
        let mentioning = SiteCommentMentionPost(
            mentions: [CommentMentionOut(accountID: Self.ana, start: 0, length: 4, name: "Ana")], recipients: [Self.ana], page: Self.page
        )
        let stored = try await client.post(sent, host: Self.host, parent: nil, replyTo: nil, mentioning: mentioning)
        // Messages froze the recipients and the page before the request went.
        #expect(owner.drafts == [CommentMentionDraft(commentID: id, host: Self.host, page: Self.page, recipients: [Self.ana])])
        // The POST carries the mentions.
        let post = try #require(session.requests.first { $0.httpMethod == "POST" })
        let body = try Self.json(post)
        let mentions = try #require(body["mentions"] as? [[String: Any]])
        #expect(mentions.count == 1)
        #expect(mentions.first?["account_id"] as? String == Self.ana)
        #expect(mentions.first?["s"] as? Int == 0)
        #expect(mentions.first?["l"] as? Int == 4)
        #expect(mentions.first?["name"] as? String == "Ana")
        // The stored comment comes back with the server's mentions.
        #expect(stored.id == id)
        #expect(stored.isOwn)
        #expect(stored.mentions == [SiteCommentMention(accountID: Self.ana, handle: "ana", start: 0, length: 4, name: "Ana")])
    }

    /// Review C6 item 1: every post from the sheet, with names or without (a draft whose names
    /// all went at the daily limit), reaches Messages with the account that tapped Post, so
    /// Messages sends it only as that account.
    @Test func livePostCarriesTheTappingAccountWithOrWithoutNames() async throws {
        let session = Session()
        let owner = Owner()
        let client = LiveSiteCommentsClient(feed: feed(session), mentions: owner)
        let plain = client.makeID()
        _ = try await client.post(
            SiteComment(id: plain, handle: "abe", isOwn: true, body: "look", created: Date(), isPending: true),
            host: Self.host, parent: nil, replyTo: nil, mentioning: nil, as: Self.me
        )
        let named = client.makeID()
        let mentioning = SiteCommentMentionPost(
            mentions: [CommentMentionOut(accountID: Self.ana, start: 0, length: 4, name: "Ana")], recipients: [Self.ana], page: nil
        )
        _ = try await client.post(
            SiteComment(id: named, handle: "abe", isOwn: true, body: "@ana look", created: Date(), isPending: true),
            host: Self.host, parent: nil, replyTo: nil, mentioning: mentioning, as: Self.me
        )
        #expect(owner.drafts == [
            CommentMentionDraft(commentID: plain, host: Self.host, page: nil, recipients: [], account: Self.me),
            CommentMentionDraft(commentID: named, host: Self.host, page: nil, recipients: [Self.ana], account: Self.me),
        ])
        #expect(session.requests.filter { $0.httpMethod == "POST" }.count == 2, "each post went, through Messages")
    }

    @Test func livePostThroughTheMessagesServiceKeepsTheMentions() async throws {
        let session = Session()
        let client = LiveSiteCommentsClient(feed: feed(session), mentions: MessagesService.preview())
        let sent = SiteComment(id: client.makeID(), handle: "abe", isOwn: true, body: "@ana look", created: Date(), isPending: true)
        let mentioning = SiteCommentMentionPost(
            mentions: [CommentMentionOut(accountID: Self.ana, start: 0, length: 4, name: nil)], recipients: [Self.ana], page: nil
        )
        let stored = try await client.post(sent, host: Self.host, parent: nil, replyTo: nil, mentioning: mentioning)
        let post = try #require(session.requests.first { $0.httpMethod == "POST" })
        let body = try Self.json(post)
        #expect((body["mentions"] as? [[String: Any]])?.first?["account_id"] as? String == Self.ana)
        #expect(stored.mentions.map(\.accountID) == [Self.ana])
    }

    @Test func liveDeleteWithinTheWindowAndRemoveMyNameGoThroughMessages() async throws {
        let owner = Owner()
        let client = LiveSiteCommentsClient(feed: feed(Session()), mentions: owner)
        let tapped = Date()
        let cases: [(CommentDeleteOutcome, SiteCommentDeleteOutcome)] = [
            (.outsideWindow, .outsideWindow),
            (.deleted, .deleted),
            (.pending, .pending),
            (.notDeleted(.offline), .notDeleted(.offline)),
            (.notDeleted(.banned), .notDeleted(.changed(.banned))),
        ]
        for (answer, expected) in cases {
            owner.deleteAnswer = answer
            #expect(await client.deleteWithinWindow(Self.comment, host: Self.host, tappedAt: tapped) == expected)
        }
        #expect(owner.deletes.allSatisfy { $0.id == Self.comment && $0.host == Self.host })
        try await client.removeMyName(from: Self.comment)
        #expect(owner.removed == [Self.comment])
        owner.removeFailure = .offline
        await #expect(throws: SiteCommentsActionError.offline) { try await client.removeMyName(from: Self.comment) }
        // Review C13 item 1: the account that tapped reaches Messages with each of them.
        owner.removeFailure = nil
        owner.deleteAnswer = .deleted
        #expect(await client.deleteWithinWindow(Self.comment, host: Self.host, tappedAt: tapped, as: Self.ana) == .deleted)
        try await client.removeMyName(from: Self.comment, as: Self.ana)
        #expect(owner.deleteAccounts.last == .some(Self.ana))
        #expect(owner.removeAccounts.last == .some(Self.ana))
    }

    // MARK: Finding 4: the adapter's conversion and Remove My Name on a card

    @Test func liveConversionFillsTheMentionCardAndRemovalGoesThroughMessages() async throws {
        let url = try #require(SiteCommentLink.url(host: Self.host, comment: Self.comment))
        var card = MessageCard(url: url, title: Self.host, caption: "@abe look", handle: "ana")
        card.commentMention = CommentMentionCard(page: URL(string: Self.page))
        func converted(_ card: MessageCard) -> ChatMessage? {
            let item = MessageItem(
                id: "0193b000-0000-7000-8000-0000000000d1", conversationID: "0193b000-0000-7000-8000-0000000000e1",
                sender: .init(accountID: Self.ana, handle: "ana", isMe: false), sentAt: Date(), content: .card(card, text: nil)
            )
            return MessagesServiceModel.message(item)
        }
        #expect(converted(card)?.commentMention == ChatCommentMention(comment: Self.comment, nameRemoved: false))
        card.commentMention?.nameRemoved = true
        #expect(converted(card)?.commentMention == ChatCommentMention(comment: Self.comment, nameRemoved: true))
        // An ordinary comment card (the recipient rules failed, or no `mention`): nothing to offer.
        card.commentMention = nil
        #expect(converted(card)?.commentMention == nil)

        let suite = "plain.test.comment-mentions.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = MessagesServiceModel(service: .preview(), defaults: defaults)
        #expect(await model.removeMyName(fromComment: Self.comment, as: model.me.id))
    }

    // MARK: Finding 2: the sheet's ties to Messages and to its tab

    @Test func wiringFeedsTheSheetFromMessagesAndFollowsTheTab() async throws {
        let service = MessagesService.preview()
        await until { service.friends.contains { $0.id == Self.ana } }
        let model = SiteCommentsModel(
            host: Self.host, account: .signedIn(handle: "abe", hasConversations: true),
            client: LiveSiteCommentsClient(feed: feed(Session()), mentions: service)
        )
        let tab = Tab()
        tab.url = URL(string: Self.page + "#part")
        let wiring = SiteCommentsMentionWiring(model: model, messages: service) { (tab.url, tab.isPrivate) }
        defer { wiring.stop() }
        #expect(model.mentionFriends() == service.friends)
        #expect(model.ownAccountID() == Self.me)
        service.commentsDeleting = [Self.comment]
        #expect(model.isDeleting(Self.comment))
        // The capsule's page: the tab's address as sent (no fragment), re-fixed on a new one.
        #expect(model.page == Self.page)
        let next = "https://www.nytimes.com/2026/12/11/world/other.html"
        tab.url = URL(string: next)
        await until { model.page == next }
        #expect(model.page == next)
        // Never a private tab's, never plain http.
        tab.isPrivate = true
        await until { model.page == nil }
        #expect(model.page == nil)
        tab.isPrivate = false
        await until { model.page == next }
        #expect(model.page == next)
        tab.url = URL(string: "http://www.nytimes.com/2026/12/11/world/other.html")
        await until { model.page == nil }
        #expect(model.page == nil)
    }

    @Test func wiringPutsBackARefusedDeleteAndFollowsTheFriends() async throws {
        let service = MessagesService.preview()
        await until { service.friends.contains { $0.id == Self.ana } }
        Reads.set("/v1/comments/read", ["mode": "open", "mentions": true, "comments": [Self.wire(Self.comment, body: "mine")]])
        Reads.set("/v1/comments/one", ["comment": Self.wire(Self.comment, body: "mine"), "mentions": true])
        let model = SiteCommentsModel(
            host: Self.host, account: .signedIn(handle: "abe", hasConversations: true),
            client: LiveSiteCommentsClient(feed: feed(Session()), mentions: service)
        )
        let wiring = SiteCommentsMentionWiring(model: model, messages: service) { (nil, false) }
        defer { wiring.stop() }
        // Messages is still repeating this comment's Delete: the read keeps it hidden.
        service.commentsDeleting = [Self.comment]
        await model.load()
        #expect(model.mentionsOn)
        #expect(model.threads.isEmpty)
        // Refused in the end: it comes back with "Couldn't delete.", and once the one open sheet
        // has read the refusal Messages forgets it.
        service.commentsDeleting = []
        service.commentDeleteRefused(Self.comment)
        await until { model.threads.contains { $0.id == Self.comment } }
        #expect(model.threads.map(\.id) == [Self.comment])
        #expect(model.toast == String(localized: "Couldn't delete."))
        #expect(service.commentDeleteRefusals.isEmpty)

        // The field names Messages' friends; a block takes that friend out at once.
        let anaID = try #require(UUID(uuidString: Self.ana))
        #expect(model.field.friends[anaID] != nil)
        try await service.block(accountID: Self.ana)
        await until { model.field.friends[anaID] == nil }
        #expect(model.field.friends[anaID] == nil)
    }

    /// Independent review round 5: two windows' sheets both hide the comment whose Delete is
    /// pending. One refusal reaches both, whichever looks first; a sheet opened after it shows
    /// the comment.
    @Test func wiringPutsBackARefusedDeleteInEverySheetThatHidIt() async throws {
        let service = MessagesService.preview()
        Reads.set("/v1/comments/read", ["mode": "open", "mentions": true, "comments": [Self.wire(Self.comment, body: "mine")]])
        Reads.set("/v1/comments/one", ["comment": Self.wire(Self.comment, body: "mine"), "mentions": true])
        func sheet() -> (model: SiteCommentsModel, wiring: SiteCommentsMentionWiring) {
            let model = SiteCommentsModel(
                host: Self.host, account: .signedIn(handle: "abe", hasConversations: true),
                client: LiveSiteCommentsClient(feed: feed(Session()), mentions: service)
            )
            return (model, SiteCommentsMentionWiring(model: model, messages: service) { (nil, false) })
        }
        let first = sheet()
        defer { first.wiring.stop() }
        let second = sheet()
        defer { second.wiring.stop() }
        // Messages is still repeating this comment's Delete: both reads keep it hidden.
        service.commentsDeleting = [Self.comment]
        await first.model.load()
        await second.model.load()
        #expect(first.model.threads.isEmpty)
        #expect(second.model.threads.isEmpty)
        // Refused in the end: each sheet puts it back with "Couldn't delete.".
        service.commentDeleteRefused(Self.comment)
        await until { [first.model, second.model].allSatisfy { $0.threads.contains { $0.id == Self.comment } } }
        for model in [first.model, second.model] {
            #expect(model.threads.map(\.id) == [Self.comment])
            #expect(model.toast == String(localized: "Couldn't delete."))
        }
        // Both sheets read it, so Messages forgets it; the comment is no longer being deleted.
        #expect(service.commentDeleteRefusals.isEmpty)
        #expect(!service.commentsDeleting.contains(Self.comment))
        // A sheet opened after the refusal never hides the comment, so it has nothing to put back.
        let third = sheet()
        defer { third.wiring.stop() }
        await third.model.load()
        #expect(third.model.threads.map(\.id) == [Self.comment])
        #expect(third.model.toast == nil)
        // Every sheet closed: Messages keeps no reader, and a refusal nobody can have hidden is
        // not kept.
        for open in [first, second, third] { open.wiring.stop() }
        #expect(service.commentDeleteRefusalReaders.isEmpty)
        service.commentDeleteRefused(UUID())
        #expect(service.commentDeleteRefusals.isEmpty)
    }

    /// Codex round 46, item 2: a mention card in a cached chat opens its kept page only while its
    /// chat is an accepted DM whose peer is not blocked; blocking the peer (or listing them in
    /// `blockedAccountIDs`), a group, or a request drops `page` so a tap opens the site's root.
    @Test func mentionCardOpensItsPageOnlyInAnUnblockedAcceptedDM() async throws {
        let service = MessagesService.preview()
        // The preview sends its chats and its requests as two events: wait for both.
        await until { service.conversations.contains { $0.peer?.id == Self.ana } && !service.requests.isEmpty }
        let anaChat = try #require(service.conversations.first { $0.peer?.id == Self.ana })
        let group = try #require(service.conversations.first { $0.kind == .group })
        let request = try #require(service.requests.first)
        let url = try #require(SiteCommentLink.url(host: Self.host, comment: Self.comment))
        var card = MessageCard(url: url, title: Self.host, caption: "@abe look", handle: "ana")
        card.commentMention = CommentMentionCard(page: URL(string: Self.page))

        let open = try #require(BrowserViewController.mentionCardTarget(card, in: anaChat.id, service: service))
        #expect(open.host == Self.host && open.comment == Self.comment)
        #expect(open.page?.absoluteString == Self.page)

        // Listed in `blockedAccountIDs` before `peer.isBlocked` catches up: no page.
        service.apply(.blocked([Self.ana]))
        let inBlockedSet = try #require(BrowserViewController.mentionCardTarget(card, in: anaChat.id, service: service))
        #expect(inBlockedSet.host == Self.host && inBlockedSet.comment == Self.comment && inBlockedSet.page == nil)

        // Blocked through the service (`peer.isBlocked` and `blockedAccountIDs`): no page.
        try await service.block(accountID: Self.ana)
        await until { service.conversations.first { $0.id == anaChat.id }?.peer?.isBlocked == true }
        let blocked = try #require(BrowserViewController.mentionCardTarget(card, in: anaChat.id, service: service))
        #expect(blocked.host == Self.host && blocked.comment == Self.comment && blocked.page == nil)

        // Unblocked again: the page comes back.
        try await service.unblock(accountID: Self.ana)
        await until {
            service.conversations.first { $0.id == anaChat.id }?.peer?.isBlocked == false
                && !service.blockedAccountIDs.contains(Self.ana)
        }
        let unblocked = try #require(BrowserViewController.mentionCardTarget(card, in: anaChat.id, service: service))
        #expect(unblocked.page?.absoluteString == Self.page)

        // A group or a request never yields the page.
        #expect(BrowserViewController.mentionCardTarget(card, in: group.id, service: service)?.page == nil)
        #expect(BrowserViewController.mentionCardTarget(card, in: request.id, service: service)?.page == nil)
    }

    /// Independent round 43, item 2: two wired sheets already loaded on the same thread; when a
    /// delete becomes pending in `MessagesService.commentsDeleting`, the second sheet hides the
    /// loaded row at once, and a later refusal brings it back.
    @Test func wiringHidesAlreadyLoadedRowsWhenCommentsDeletingChanges() async throws {
        let service = MessagesService.preview()
        Reads.set("/v1/comments/read", ["mode": "open", "mentions": true, "comments": [Self.wire(Self.comment, body: "mine")]])
        Reads.set("/v1/comments/one", ["comment": Self.wire(Self.comment, body: "mine"), "mentions": true])
        func sheet() -> (model: SiteCommentsModel, wiring: SiteCommentsMentionWiring) {
            let model = SiteCommentsModel(
                host: Self.host, account: .signedIn(handle: "abe", hasConversations: true),
                client: LiveSiteCommentsClient(feed: feed(Session()), mentions: service)
            )
            return (model, SiteCommentsMentionWiring(model: model, messages: service) { (nil, false) })
        }
        let first = sheet()
        defer { first.wiring.stop() }
        let second = sheet()
        defer { second.wiring.stop() }
        await first.model.load()
        await second.model.load()
        #expect(first.model.threads.map(\.id) == [Self.comment])
        #expect(second.model.threads.map(\.id) == [Self.comment])

        service.commentsDeleting = [Self.comment]
        await until { second.model.threads.isEmpty }
        #expect(second.model.threads.isEmpty)

        service.commentDeleteRefused(Self.comment)
        await until { second.model.threads.map(\.id) == [Self.comment] }
        #expect(second.model.threads.map(\.id) == [Self.comment])
        #expect(second.model.toast == String(localized: "Couldn't delete."))
    }

    /// Blocking a friend from outside the sheet triggers `SiteCommentsMentionWiring` to reread
    /// loaded comments mentioning that account so the sheet converges to the server's truth.
    @Test func wiringRereadsLoadedCommentWhenFriendIsBlockedOutsideSheet() async throws {
        let service = MessagesService.preview()
        await until { service.friends.contains { $0.id == Self.ana } }
        let anaMention: [String: Any] = ["account_id": Self.ana, "handle": "ana", "s": 3, "l": 4, "name": "Ana García"]
        var own: [String: Any] = [
            "id": Self.comment.uuidString.lowercased(), "author": ["account_id": Self.me, "handle": "abe"],
            "body": "hi @ana look", "created_at": 1_796_385_600_000, "like_count": 0, "reply_count": 0, "state": "visible",
            "mentions": [anaMention],
        ]
        Reads.set("/v1/comments/read", ["mode": "open", "mentions": true, "comments": [own]])
        let model = SiteCommentsModel(
            host: Self.host, account: .signedIn(handle: "abe", hasConversations: true),
            client: LiveSiteCommentsClient(feed: feed(Session()), mentions: service)
        )
        let wiring = SiteCommentsMentionWiring(model: model, messages: service) { (nil, false) }
        defer { wiring.stop(); model.close() }
        await model.load()
        #expect(model.threads.first?.root.mentions.map(\.accountID) == [Self.ana])

        // Server removes Ana's mention when the block lands; Messages notifies the wired sheet.
        own["mentions"] = []
        Reads.set("/v1/comments/read", ["mode": "open", "mentions": true, "comments": [own]])
        try await service.block(accountID: Self.ana)
        await until { model.threads.first?.root.mentions.isEmpty == true }
        #expect(model.threads.first?.root.mentions.isEmpty == true)
    }

    /// Codex round 49, item 2: wiring delivers a confirmed deletion to an open sheet that never
    /// observed the comment in `MessagesService.commentsDeleting`: its loaded row goes, an earlier
    /// held read does not bring it back, and a later read shows a comment reusing that id.
    @Test func row_c49_2_wiringDeliversConfirmedDeleteWhenPendingSetWasMissed() async {
        let service = MessagesService.preview()
        let own = SiteComment(id: Self.comment, authorID: Self.me, handle: "abe", isOwn: true, body: "mine", created: Date())
        let other = SiteComment(authorID: Self.ana, handle: "ana", body: "still here", created: Date())
        let client = ConfirmedDeleteReadClient(page: SiteCommentsPage(comments: [own, other], mentionsOn: true))

        let model = SiteCommentsModel(
            host: Self.host, account: .signedIn(handle: "abe", hasConversations: true), client: client
        )
        let wiring = SiteCommentsMentionWiring(model: model, messages: service) { (nil, false) }
        defer { wiring.stop(); model.close() }

        await model.load()
        #expect(model.threads.map(\.id) == [own.id, other.id])

        // Hold an earlier refresh before the Delete confirms.
        let started = ConfirmedDeleteGate(), hold = ConfirmedDeleteGate()
        client.setReadGates(started: started, hold: hold)
        let refresh = Task { await model.load() }
        await started.wait()

        // Never publish `own.id` in `commentsDeleting`; deliver only the empty set and the
        // confirmation event (matching a fast DELETE overtaking the pending-set publication).
        client.setPage(SiteCommentsPage(comments: [other], mentionsOn: true))
        client.setReadGates(started: nil, hold: nil)
        service.apply(.commentsDeleting([]))
        service.apply(.commentDeleteConfirmed(own.id))
        await until { model.threads.map(\.id) == [other.id] }
        #expect(model.threads.map(\.id) == [other.id], "loaded row leaves even without observing commentsDeleting")
        #expect(service.commentDeleteConfirms.isEmpty, "confirmation is pruned once the open sheet reads it")

        // Release the earlier read containing `own`: the confirmation window re-read keeps it gone.
        await hold.open()
        await refresh.value
        await until { model.isIdleForTesting }
        #expect(model.threads.map(\.id) == [other.id], "earlier read does not bring back the deleted comment")

        // A later read shows a comment reusing the id.
        let reused = SiteComment(id: own.id, authorID: Self.me, handle: "abe", isOwn: true, body: "reused", created: Date())
        client.setPage(SiteCommentsPage(comments: [reused, other], mentionsOn: true))
        await model.load()
        #expect(model.threads.map(\.id) == [own.id, other.id], "later read shows a reused id")
        #expect(model.threads.first?.root.body == "reused")

        wiring.stop()
        #expect(service.commentDeleteConfirmReaders.isEmpty)
    }

    /// Codex round 53, item 3: Clear History discarding an unknown-outcome Delete publishes
    /// `.commentDeletesCancelled`, releasing local hiding in every open wired sheet and bringing
    /// the comment back without a failure toast.
    @Test func row_c53_3_wiringCancelsPendingDeleteOnClearHistoryAndRestoresComment() async throws {
        let service = MessagesService.preview()
        Reads.set("/v1/comments/read", ["mode": "open", "mentions": true, "comments": [Self.wire(Self.comment, body: "still on server")]])
        func sheet() -> (model: SiteCommentsModel, wiring: SiteCommentsMentionWiring) {
            let model = SiteCommentsModel(
                host: Self.host, account: .signedIn(handle: "abe", hasConversations: true),
                client: LiveSiteCommentsClient(feed: feed(Session()), mentions: service)
            )
            return (model, SiteCommentsMentionWiring(model: model, messages: service) { (nil, false) })
        }
        let first = sheet()
        let second = sheet()
        defer {
            first.wiring.stop(); first.model.close()
            second.wiring.stop(); second.model.close()
        }
        await first.model.load()
        await second.model.load()
        #expect(first.model.threads.map(\.id) == [Self.comment])
        #expect(second.model.threads.map(\.id) == [Self.comment])

        // Unknown-outcome delete hides the row in both open sheets.
        service.apply(.commentsDeleting([Self.comment]))
        await until { first.model.threads.isEmpty && second.model.threads.isEmpty }

        // Clear History empties pending deletes and emits cancellation: both sheets restore it.
        service.apply(.commentsDeleting([]))
        service.apply(.commentDeletesCancelled([Self.comment]))
        await until {
            first.model.threads.map(\.id) == [Self.comment] && second.model.threads.map(\.id) == [Self.comment]
        }
        for open in [first, second] {
            #expect(open.model.threads.map(\.id) == [Self.comment])
            #expect(open.model.toast == nil, "cancellation shows no Couldn't delete. toast")
        }
        #expect(service.commentDeleteCancels.isEmpty)
        first.wiring.stop()
        second.wiring.stop()
        #expect(service.commentDeleteCancelReaders.isEmpty)
    }
}

private actor ConfirmedDeleteGate {
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if opened { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        opened = true
        for waiter in waiters { waiter.resume() }
        waiters = []
    }
}

private final class ConfirmedDeleteReadClient: SiteCommentsClient, @unchecked Sendable {
    private let lock = NSLock()
    private var page: SiteCommentsPage
    private var readStarted: ConfirmedDeleteGate?
    private var readHold: ConfirmedDeleteGate?

    init(page: SiteCommentsPage) { self.page = page }

    func setPage(_ next: SiteCommentsPage) { lock.withLock { page = next } }
    func setReadGates(started: ConfirmedDeleteGate?, hold: ConfirmedDeleteGate?) {
        lock.withLock {
            readStarted = started
            readHold = hold
        }
    }

    func makeID() -> UUID { UUID() }
    func read(host: String, cursor: String?) async throws(SiteCommentsReadError) -> SiteCommentsPage {
        let (started, hold, snapshot) = lock.withLock { (readStarted, readHold, page) }
        if let started { await started.open() }
        if let hold {
            await hold.wait()
            return snapshot
        }
        return lock.withLock { page }
    }
    func replies(to parent: UUID, host: String, cursor: String?) async throws(SiteCommentsActionError) -> SiteCommentsPage {
        SiteCommentsPage(comments: [])
    }
    func post(_ comment: SiteComment, host: String, parent: UUID?, replyTo: String?) async throws(SiteCommentsPostFailure) -> SiteComment {
        var stored = comment
        stored.isPending = false
        return stored
    }
    func setLiked(_ liked: Bool, comment: UUID) async throws(SiteCommentsActionError) -> (isLiked: Bool, count: Int) { (liked, 0) }
    func delete(_ comment: UUID) async throws(SiteCommentsActionError) {}
    func report(_ comment: UUID, category: SiteCommentReportCategory, note: String) async throws(SiteCommentsActionError) {}
    func one(_ comment: UUID, host: String) async throws(SiteCommentsReadError) -> (comment: SiteComment, parent: SiteComment?)? { nil }
}
#endif
