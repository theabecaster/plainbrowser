import BrowserCore
import Foundation
@testable import MessagesCore
import Testing

/// A mention card's body and its rules on both phones (docs/research/comment-mentions-design.md
/// §2.1, §1.1 "Name rules"): each test names its §6 edge-case row.
@Suite struct CommentMentionCardTests {
    static let comment = UUID(uuidString: "01a23e59-d788-77ed-85e7-19a7d552df44")!
    static let url = "https://plainbrowser.com/c#nytimes.com/01a23e59-d788-77ed-85e7-19a7d552df44"

    static func card(_ json: String) throws -> CardData {
        guard case .card(let card, _) = try Body.parse(Data(json.utf8)) else { throw BodyError.malformed }
        return card
    }

    static func body(mention: String) -> String {
        #"{"t":"card","url":""# + url + #"","title":"nytimes.com","mention":"# + mention + "}"
    }

    // MARK: The fixture

    @Test func test19_theFixtureCarriesTheCommentAndItsKeptPage() throws {
        let card = try Self.card(String(decoding: try Fixtures.data("body-card-mention.json"), as: UTF8.self))
        #expect(card.url == Self.url && card.title == "nytimes.com" && card.handle == "ana")
        #expect(card.caption == "@robin this is the part I meant\nsecond line")
        #expect(card.mention?.page == "https://www.nytimes.com/2026/12/10/climate/story.html?smid=url-share")
        let target = try #require(CommentMentionRules.target(of: card))
        #expect(target.host == "nytimes.com" && target.comment == Self.comment)
        #expect(target.page?.absoluteString == card.mention?.page)
        #expect(target.routeKey == "nytimes.com/01a23e59-d788-77ed-85e7-19a7d552df44")
    }

    // MARK: Recipient rules (a) and (b)

    @Test func test22_aWrongTypeInsideMentionIsNeverMalformed() throws {
        // `mention` not an object: an ordinary comment card.
        for wrong in [#""yes""#, "true", "1", "[]", "null"] {
            let card = try Self.card(Self.body(mention: wrong))
            #expect(card.mention == nil && CommentMentionRules.target(of: card) == nil)
            #expect(card.url == Self.url)
        }
        // `page` of the wrong type, or failing a rule: a mention card on the host's root.
        for page in ["7", "{}", "[]", "null", #""http://www.nytimes.com/a""#, #""https://example.com/a""#,
                     #""https://www.nytimes.com/a#top""#, #""https://u:p@www.nytimes.com/a""#, #""""#] {
            let card = try Self.card(Self.body(mention: #"{"page":"# + page + "}"))
            let target = try #require(CommentMentionRules.target(of: card))
            #expect(target.page == nil && target.host == "nytimes.com")
        }
        // An empty object: a mention card, no page.
        let bare = try Self.card(Self.body(mention: "{}"))
        #expect(CommentMentionRules.target(of: bare)?.page == nil && bare.mention != nil)
        // A `url` that names no comment: never a mention card, whatever `mention` says.
        let plain = try Self.card(#"{"t":"card","url":"https://www.nytimes.com/a","mention":{"page":"https://www.nytimes.com/a"}}"#)
        #expect(CommentMentionRules.target(of: plain) == nil)
    }

    @Test func test23_aDuplicateMemberIsMalformed() {
        #expect(throws: BodyError.malformed) { try Body.parse(Data(Self.body(mention: #"{},"mention":{}"#).utf8)) }
        #expect(throws: BodyError.malformed) { try Body.parse(Data(Self.body(mention: #"{"page":"a","page":"b"}"#).utf8)) }
    }

    @Test func test41_anOldBuildSeesTheSameCommentCard() throws {
        // A build without the member reads every other member alike (unknown members ignored).
        let with = try Self.card(String(decoding: try Fixtures.data("body-card-mention.json"), as: UTF8.self))
        var json = try #require(try JSONSerialization.jsonObject(with: try Fixtures.data("body-card-mention.json")) as? [String: Any])
        json["mention"] = nil
        let without = try Self.card(String(decoding: try JSONSerialization.data(withJSONObject: json), as: UTF8.self))
        #expect(without.mention == nil)
        #expect(with.url == without.url && with.title == without.title && with.caption == without.caption && with.handle == without.handle)
        #expect(SiteCommentLink.target(of: URL(string: without.url)!)?.comment == Self.comment)
    }

    @Test func test54_unknownMembersInsideMentionAreIgnored() throws {
        let card = try Self.card(Self.body(mention: #"{"page":"https://www.nytimes.com/a","later":{"x":1}}"#))
        #expect(card.mention?.page == "https://www.nytimes.com/a")
    }

    // MARK: Rule (c)

    @Test func test24_test51c_onlyAnAcceptedDMFromAnUnblockedSender() {
        #expect(CommentMentionRules.isMentionCard(isDM: true, isAccepted: true, isRequest: false, senderBlocked: false))
        #expect(!CommentMentionRules.isMentionCard(isDM: false, isAccepted: true, isRequest: false, senderBlocked: false))
        #expect(!CommentMentionRules.isMentionCard(isDM: true, isAccepted: false, isRequest: true, senderBlocked: false))
        #expect(!CommentMentionRules.isMentionCard(isDM: true, isAccepted: true, isRequest: true, senderBlocked: false))
        #expect(!CommentMentionRules.isMentionCard(isDM: true, isAccepted: true, isRequest: false, senderBlocked: true))
    }

    // MARK: The page (both sides)

    @Test func test20_thePageRules() {
        let host = "nytimes.com"
        #expect(CommentMentionRules.page("https://www.nytimes.com/a?b=1", host: host) != nil)
        #expect(CommentMentionRules.page("https://cooking.nytimes.com/a", host: host) == nil)
        #expect(CommentMentionRules.page("http://www.nytimes.com/a", host: host) == nil)
        #expect(CommentMentionRules.page("https://www.nytimes.com/a#b", host: host) == nil)
        #expect(CommentMentionRules.page("https://me@www.nytimes.com/a", host: host) == nil)
        #expect(CommentMentionRules.page("https://www.nytimes.com/a b", host: host) == nil)
        #expect(CommentMentionRules.page(nil, host: host) == nil)
        let path = String(repeating: "a", count: FixedChoices.commentMentionPageBytes)
        let long = "https://www.nytimes.com/" + path
        #expect(CommentMentionRules.page(long, host: host) == nil)
        let fits = "https://www.nytimes.com/" + path.prefix(FixedChoices.commentMentionPageBytes - 24)
        #expect(fits.utf8.count == FixedChoices.commentMentionPageBytes && CommentMentionRules.page(String(fits), host: host) != nil)
        // The sender: a private tab never gives one.
        let url = URL(string: "https://www.nytimes.com/a")!
        #expect(CommentMentionRules.sendablePage(url, host: host, isPrivate: false) == "https://www.nytimes.com/a")
        #expect(CommentMentionRules.sendablePage(url, host: host, isPrivate: true) == nil)
        #expect(CommentMentionRules.sendablePage(nil, host: host, isPrivate: false) == nil)
    }

    // MARK: The name

    @Test func test4e_test51e_aNameWithALinkABreakOrTooLongGoesWithout() {
        #expect(CommentMentionRules.sendableName("Robin García") == "Robin García")
        #expect(CommentMentionRules.sendableName("Robin.dev") == "Robin.dev")
        #expect(CommentMentionRules.sendableName("see www.x.com") == nil)
        #expect(CommentMentionRules.sendableName("Robin\nGarcía") == nil)
        #expect(CommentMentionRules.sendableName("Robin\u{2028}") == nil)
        #expect(CommentMentionRules.sendableName("Ro\u{202E}bin") == nil)
        #expect(CommentMentionRules.sendableName(" Robin") == nil)
        #expect(CommentMentionRules.sendableName("Robin ") == nil)
        #expect(CommentMentionRules.sendableName("") == nil)
        #expect(CommentMentionRules.sendableName(nil) == nil)
        #expect(CommentMentionRules.sendableName(String(repeating: "\u{E9}", count: 64)) != nil)
        #expect(CommentMentionRules.sendableName(String(repeating: "\u{E9}", count: 65)) == nil)
    }

    // MARK: A late card

    @Test func test15d_aCommentOver24HoursOldIsLate() {
        let made: UInt64 = 1_796_342_400_000
        let id = UUID(uuidString: Identifiers.makeClientID(nowMs: made).uuidString)!
        let day = UInt64(FixedChoices.commentMentionWindow * 1000)
        #expect(!CommentMentionRules.isLate(comment: id, nowMs: made + 60_000))
        #expect(!CommentMentionRules.isLate(comment: id, nowMs: made + day))
        #expect(CommentMentionRules.isLate(comment: id, nowMs: made + day + 1))
        // Not a UUIDv7: never late (nothing to measure).
        #expect(!CommentMentionRules.isLate(comment: UUID(uuidString: "0193a1b2-0000-4000-8000-000000000001")!, nowMs: made + 2 * day))
    }

    @Test func aRouteKeyReadsBackOnlyAsPlainWroteIt() {
        let key = "nytimes.com/01a23e59-d788-77ed-85e7-19a7d552df44"
        #expect(CommentMentionTarget.parse(routeKey: key)?.comment == Self.comment)
        #expect(CommentMentionTarget.parse(routeKey: "nytimes.com/01A23E59-D788-77ED-85E7-19A7D552DF44") == nil)
        #expect(CommentMentionTarget.parse(routeKey: "www.nytimes.com/01a23e59-d788-77ed-85e7-19a7d552df44") == nil)
        #expect(CommentMentionTarget.parse(routeKey: "nytimes.com/x/01a23e59-d788-77ed-85e7-19a7d552df44") == nil)
    }
}
