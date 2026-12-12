import Foundation
@testable import Messages
@testable import MessagesCore
import Testing

/// A mention card's row (docs/research/comment-mentions-design.md §3), through the same
/// extension path as every message row (`NotificationsTests.World`).
@Suite struct CommentMentionNotificationTests {
    typealias World = NotificationsTests.World

    static func comment(madeAt ms: UInt64) -> UUID { UUID(uuidString: Identifiers.makeClientID(nowMs: ms).uuidString)! }

    static func card(_ comment: UUID, caption: String? = "@robin this is the part\nsecond line", mention: String = #"{"page":"https://www.nytimes.com/a"}"#) -> String {
        var json = #"{"t":"card","url":"https://plainbrowser.com/c#nytimes.com/"# + comment.uuidString.lowercased() + #"","title":"nytimes.com""#
        if let caption { json += #","caption":""# + caption.replacingOccurrences(of: "\n", with: "\\n") + "\"" }
        return json + #","handle":"ana","mention":"# + mention + "}"
    }

    static func shown(_ d: NotificationDecision) -> NotificationPlan? {
        guard case .show(let plan) = d else { return nil }
        return plan
    }

    func row(_ w: World, _ json: String, clientID: ID16? = nil, in conversation: ID16? = nil) async throws -> NotificationPlan? {
        let c = conversation ?? w.dm
        let sealed = try w.seal(json, from: w.ana, in: c, clientID: clientID)
        return Self.shown(await w.decide(w.push(sealed, k: "m", conversation: c)))
    }

    @Test func test25_theRowSaysMentionedYouAndCarriesItsRoute() async throws {
        let w = try World()
        let id = Self.comment(madeAt: NotificationsTests.now - 60_000)
        let p = try #require(try await row(w, Self.card(id)))
        #expect(p.title == "Ana" && p.body == "Mentioned you on nytimes.com: \u{201C}@robin this is the part\u{201D}")
        #expect(p.sound && !p.passive && !p.mentionsMe)
        #expect(p.category == "msg.cm" && p.commentRoute == "nytimes.com/" + id.uuidString.lowercased())
        let route = NotificationComposer.route(for: p, previewsShown: true)
        #expect(route.category == NotificationChoices.commentMentionCategory)
        #expect(route.userInfo[NotificationChoices.commentMentionKey] == "nytimes.com/" + id.uuidString.lowercased())
        #expect(route.userInfo[NotificationChoices.conversationKey] == w.dm.uuidString)
        #expect(route.userInfo[NotificationChoices.accountKey] == w.me.id.uuidString)
        #expect(route.userInfo[NotificationChoices.messageKey] == p.messageID?.uuidString)
        // The tap reads it back.
        let tap = try #require(NotificationComposer.commentMentionTap(category: route.category, userInfo: route.userInfo))
        #expect(tap.host == "nytimes.com" && tap.comment == id && tap.conversationID == w.dm.uuidString)
        // Without a caption.
        let bare = try #require(try await row(w, Self.card(id, caption: nil)))
        #expect(bare.body == "Mentioned you on nytimes.com")
    }

    @Test func test15d_aCardForAnOldCommentIsPassiveAndSilent() async throws {
        let w = try World()
        let old = Self.comment(madeAt: NotificationsTests.now - 25 * 3_600_000)
        let p = try #require(try await row(w, Self.card(old)))
        #expect(!p.sound && p.passive && p.category == "msg.cm")
    }

    /// Review C1 item 11: the age downgrade held only for an unredacted row.
    @Test func test15d_c1_11_anOldCommentsRedactedRowIsPassiveAndSilentToo() async throws {
        let old = Self.comment(madeAt: NotificationsTests.now - 25 * 3_600_000)
        // Hide Media: "Link".
        let hiding = try World(dmHidesMedia: true)
        let h = try #require(try await row(hiding, Self.card(old)))
        #expect(h.commentRoute == nil && !h.sound && h.passive)
        // A message marked hidden.
        let w = try World()
        let client = Identifiers.makeClientID(nowMs: NotificationsTests.now)
        try w.change(w.dm) { $0.hiddenMessages = [client] }
        let hidden = try #require(try await row(w, Self.card(old), clientID: client))
        #expect(hidden.commentRoute == nil && !hidden.sound && hidden.passive)
        // A fresh one under Hide Media still sounds.
        let fresh = try #require(try await row(hiding, Self.card(Self.comment(madeAt: NotificationsTests.now - 60_000))))
        #expect(fresh.sound && !fresh.passive)
    }

    @Test func test24_inAGroupOrARequestItIsAnOrdinaryRow() async throws {
        let w = try World()
        let id = Self.comment(madeAt: NotificationsTests.now - 60_000)
        let group = try #require(try await row(w, Self.card(id), in: w.group))
        #expect(group.commentRoute == nil && group.category == "msg" && !group.body.contains("Mentioned you"))
        try w.change(w.dm) { $0.state = .request }
        if let request = try await row(w, Self.card(id)) {
            #expect(request.commentRoute == nil && request.category == "msg" && !request.body.contains("Mentioned you"))
        }
        // From a blocked sender: never a mention row.
        let blocked = try World(anaBlocked: true)
        if let p = try await row(blocked, Self.card(id)) { #expect(p.commentRoute == nil) }
    }

    @Test func test26_test31g_redactedRowsCarryNoRouteAndNoRowHoldsThePage() async throws {
        let id = Self.comment(madeAt: NotificationsTests.now - 60_000)
        // Hide Media: "Link", `msg`.
        let hiding = try World(dmHidesMedia: true)
        let h = try #require(try await row(hiding, Self.card(id)))
        #expect(h.commentRoute == nil && h.category == "msg" && NotificationComposer.route(for: h, previewsShown: true).userInfo.isEmpty)
        // A message marked hidden.
        let w = try World()
        let client = Identifiers.makeClientID(nowMs: NotificationsTests.now)
        try w.change(w.dm) { $0.hiddenMessages = [client] }
        let hidden = try #require(try await row(w, Self.card(id), clientID: client))
        #expect(hidden.commentRoute == nil && hidden.category == "msg")
        // Previews off: an ordinary `msg` row with none of the route's members.
        let open = try World()
        let p = try #require(try await row(open, Self.card(id)))
        let redacted = NotificationComposer.route(for: p, previewsShown: false)
        #expect(redacted.category == NotificationChoices.category && redacted.userInfo.isEmpty)
        #expect(NotificationComposer.commentMentionTap(category: redacted.category, userInfo: redacted.userInfo) == nil)
        // Unverifiable: the generic row.
        #expect(Self.shown(await open.decide(open.push(nil, k: "m", conversation: open.dm, f: 1))).map { $0.commentRoute == nil } ?? true)
        // No row's `userInfo` ever holds the page.
        let shown = NotificationComposer.route(for: p, previewsShown: true)
        #expect(!shown.userInfo.values.contains { $0.contains("www.nytimes.com") })
        #expect(!p.body.contains("www.nytimes.com"))
    }

    /// Codex round 45, item 3: under hidden previews a mention row shows the ordinary card body
    /// (neither the site nor the caption), and with previews shown it keeps its mention body.
    @Test func aMentionRowUnderHiddenPreviewsShowsTheOrdinaryCardBody() async throws {
        let w = try World()
        let id = Self.comment(madeAt: NotificationsTests.now - 60_000)
        let p = try #require(try await row(w, Self.card(id)))
        let hidden = NotificationComposer.shownBody(for: p, previewsShown: false)
        #expect(hidden == "Sent a link")
        #expect(!hidden.contains("nytimes.com"))
        #expect(!hidden.contains("this is the part"))
        let shown = NotificationComposer.shownBody(for: p, previewsShown: true)
        #expect(shown == p.body)
        #expect(shown == "Mentioned you on nytimes.com: \u{201C}@robin this is the part\u{201D}")
    }

    @Test func aTapThatPlainDidNotWriteIsNoMentionTap() {
        let good: [AnyHashable: Any] = [
            NotificationChoices.commentMentionKey: "nytimes.com/01a23e59-d788-77ed-85e7-19a7d552df44",
            NotificationChoices.conversationKey: ID16.random().uuidString, NotificationChoices.messageKey: ID16.random().uuidString,
            NotificationChoices.accountKey: ID16.random().uuidString,
        ]
        #expect(NotificationComposer.commentMentionTap(category: "msg.cm", userInfo: good) != nil)
        #expect(NotificationComposer.commentMentionTap(category: "msg", userInfo: good) == nil)
        var bad = good
        bad[NotificationChoices.commentMentionKey] = "nytimes.com"
        #expect(NotificationComposer.commentMentionTap(category: "msg.cm", userInfo: bad) == nil)
        bad = good
        bad[NotificationChoices.accountKey] = nil
        #expect(NotificationComposer.commentMentionTap(category: "msg.cm", userInfo: bad) == nil)
        #expect(NotificationChoices.isMessageCategory("msg") && NotificationChoices.isMessageCategory("msg.cm"))
        #expect(!NotificationChoices.isMessageCategory("req"))
    }
}
