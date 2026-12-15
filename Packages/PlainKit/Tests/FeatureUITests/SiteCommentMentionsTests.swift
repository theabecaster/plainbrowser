import BrowserCore
@testable import FeatureUI
import Foundation
import Messages
import MessagesCore
#if os(iOS)
import SwiftUI
#endif
import Testing

/// Comment mentions' pure rules (docs/research/comment-mentions-design.md §1.6, §2.1, §6): who
/// the field offers, the words a Post sends and the page it may carry. Each test names its edge
/// case row in §6.
@Suite struct SiteCommentMentionsTests {
    static let me = "00000000-0000-7000-8000-000000000001"
    static let robinID = "00000000-0000-7000-8000-000000000002"
    static let leoID = "00000000-0000-7000-8000-000000000004"
    let robin = CommentFriend(accountID: robinID, handle: "robin", name: "Robin García")
    let leo = CommentFriend(accountID: leoID, handle: "leo", name: nil)

    /// The token for `friend` over the first `words` in `text`.
    private func token(_ friend: CommentFriend, _ words: String, in text: String) -> CommentToken {
        CommentToken(range: (text as NSString).range(of: words), friend: friend)
    }

    /// Each mention's words in the body as sent.
    private func spelled(_ sent: SiteCommentMentions.Serialized) -> [String] {
        sent.mentions.map { (sent.body as NSString).substring(with: NSRange(location: $0.start, length: $0.length)) }
    }

    // MARK: Who is offered

    @Test func row1_anAtAfterALetterOpensNothing() {
        #expect(MentionSuggestions.query(in: "ana@x.com", caret: 9) == nil)
        #expect(MentionSuggestions.query(in: "mail ana@ro", caret: 11) == nil)
        #expect(MentionSuggestions.query(in: "hi @ro", caret: 6)?.text == "ro", "at a word's start it does")
    }

    @Test func row3_onlyActiveDMFriendsAreOffered() {
        let friends = [
            Friend(id: Self.robinID, handle: "robin", name: "Robin García", conversationID: "dm-1"),
            Friend(id: Self.me, handle: "me", name: "Me", conversationID: "dm-self"),
            Friend(id: Self.leoID, handle: "leo", conversationID: "dm-2", isBlocked: true),
            // Pending, or met only in a group: no DM.
            Friend(id: "00000000-0000-7000-8000-000000000005", handle: "pending", conversationID: nil),
            Friend(id: "not-an-account", handle: "odd", conversationID: "dm-3"),
            Friend(id: "00000000-0000-7000-8000-000000000006", handle: "", conversationID: "dm-4"),
            Friend(id: "00000000-0000-7000-8000-000000000007", handle: "ana", name: "Ana", conversationID: "dm-5"),
        ]
        let offered = SiteCommentMentions.eligible(friends, me: Self.me.uppercased())
        #expect(offered.map(\.handle) == ["ana", "robin"], "self, blocked, pending, group-only and malformed are left out; in name order")
    }

    @Test func row8_row10_theStripLeavesOutTheTakenAndThoseAtTheLimit() {
        let counts = [Self.robinID: FixedChoices.commentMentionsPerFriendPerDay]
        #expect(SiteCommentMentions.offered([robin, leo], counts: counts, taken: []) == [leo], "row 9's limit: left out")
        #expect(SiteCommentMentions.offered([robin, leo], counts: [:], taken: [Self.leoID]) == [robin], "one token per person")
    }

    // MARK: The words a Post sends

    @Test func row4_aFriendWithoutANameIsInsertedAsTheirHandle() {
        #expect(robin.insertion == "Robin García")
        #expect(leo.insertion == "@leo")
        #expect(CommentFriend(accountID: Self.leoID, handle: "leo", name: "  ").insertion == "@leo", "a blank name is no name")
    }

    @Test func row5_typedWordsAreNeverAMention() {
        let text = "Robin García and @robin said so"
        let sent = SiteCommentMentions.serialize(text, tokens: [])
        #expect(sent.body == text)
        #expect(sent.mentions.isEmpty, "no token, no mention, no card")
    }

    @Test func row7_tokensBecomeHandlesWithUTF16RangesAndNames() {
        let text = "  Olé 👋🏽 Robin García, mira"
        let sent = SiteCommentMentions.serialize(text, tokens: [token(robin, "Robin García", in: text)])
        #expect(sent.body == "  Olé 👋🏽 @robin, mira")
        #expect(spelled(sent) == ["@robin"])
        #expect(sent.mentions.first?.name == "Robin García")
        #expect(sent.mentions.first?.accountID == Self.robinID)
        // As posted: trimmed, every range moved by what left the front.
        let posted = SiteCommentMentions.posted(text, tokens: [token(robin, "Robin García", in: text)])
        #expect(posted.body == "Olé 👋🏽 @robin, mira")
        #expect(spelled(posted) == ["@robin"])
    }

    @Test func row4d_aTokenTouchingAHandleCharacterGetsASpace() {
        let text = "See.Robin Garcías and xRobin García" + "Robin García"
        let ns = text as NSString
        let first = CommentToken(range: NSRange(location: 4, length: 12), friend: robin)
        let second = CommentToken(range: NSRange(location: 23, length: 12), friend: leo)
        let third = CommentToken(range: NSRange(location: 35, length: 12), friend: robin)
        #expect(ns.substring(with: first.range) == "Robin García")
        let sent = SiteCommentMentions.serialize(text, tokens: [first, second, third])
        #expect(sent.body == "See. @robin s and x @leo @robin")
        #expect(spelled(sent) == ["@robin", "@leo", "@robin"], "all stay mentions")
        // A `.` followed by a handle character continues the handle; a full stop does not.
        let dotted = "Robin García.dev"
        #expect(SiteCommentMentions.serialize(dotted, tokens: [token(robin, "Robin García", in: dotted)]).body == "@robin .dev")
        let stop = "Robin García. Yes"
        #expect(SiteCommentMentions.serialize(stop, tokens: [token(robin, "Robin García", in: stop)]).body == "@robin. Yes")
    }

    /// Independent round 42, item 2: an unnamed token (over the daily limit) keeps a separating
    /// space before any character that could continue a handle, and shifts later mention ranges.
    @Test func i42_2_anUnnamedTokenKeepsASpaceBeforeHandleCharactersAndShiftsLaterMentions() {
        for (suffix, expected) in [("hello", "@robin hello"), ("123", "@robin 123"), ("_x", "@robin _x"), ("!", "@robin!")] {
            let text = "Robin García" + suffix
            let draft = SiteCommentMentions.unnamedDraft(text, tokens: [token(robin, "Robin García", in: text)], unnamed: [Self.robinID])
            let sent = SiteCommentMentions.posted(draft.text, tokens: draft.tokens)
            #expect(sent.body == expected)
            #expect(sent.mentions.isEmpty)
        }
        let both = "Robin Garcíahello @leo"
        let draft = SiteCommentMentions.unnamedDraft(
            both, tokens: [token(robin, "Robin García", in: both), token(leo, "@leo", in: both)], unnamed: [Self.robinID]
        )
        let sent = SiteCommentMentions.posted(draft.text, tokens: draft.tokens)
        #expect(sent.body == "@robin hello @leo")
        #expect(sent.mentions.map(\.accountID) == [Self.leoID])
        #expect(spelled(sent) == ["@leo"], "later mention range shifts with the inserted space")
    }

    /// Codex round 46, item 3: `unnamedDraft` turns unnamed tokens (case-insensitive) into spaced
    /// plain `@handle` text and shifts every remaining token's UTF-16 range to match.
    @Test func c46_3_unnamedDraftSpacesAdjacentWordsShiftsTokensAndHandlesEnds() {
        // Adjacent words on both sides get spaces.
        let bothSides = "xRobin Garcíahello"
        let spaced = SiteCommentMentions.unnamedDraft(
            bothSides, tokens: [token(robin, "Robin García", in: bothSides)], unnamed: [Self.robinID.uppercased()]
        )
        #expect(spaced.text == "x @robin hello")
        #expect(spaced.tokens.isEmpty)

        // Start and end of text.
        let atStart = "Robin Garcíahello"
        #expect(SiteCommentMentions.unnamedDraft(atStart, tokens: [token(robin, "Robin García", in: atStart)], unnamed: [Self.robinID]).text == "@robin hello")
        let atEnd = "hiRobin García"
        #expect(SiteCommentMentions.unnamedDraft(atEnd, tokens: [token(robin, "Robin García", in: atEnd)], unnamed: [Self.robinID]).text == "hi @robin")
        let alone = "Robin García"
        #expect(SiteCommentMentions.unnamedDraft(alone, tokens: [token(robin, "Robin García", in: alone)], unnamed: [Self.robinID]).text == "@robin")

        // Other tokens before and after shift to match (including emoji UTF-16 units).
        let sam = CommentFriend(accountID: "00000000-0000-7000-8000-000000000005", handle: "sam", name: "Sam")
        let mixed = "👋🏽 @leo and xRobin Garcíahello Sam!"
        let tokens = [token(leo, "@leo", in: mixed), token(robin, "Robin García", in: mixed), token(sam, "Sam", in: mixed)]
        let shifted = SiteCommentMentions.unnamedDraft(mixed, tokens: tokens, unnamed: [Self.robinID])
        #expect(shifted.text == "👋🏽 @leo and x @robin hello Sam!")
        let ns = shifted.text as NSString
        #expect(shifted.tokens.map(\.friend.accountID) == [Self.leoID, sam.accountID])
        #expect(shifted.tokens.map { ns.substring(with: $0.range) } == ["@leo", "Sam"])
        let posted = SiteCommentMentions.posted(shifted.text, tokens: shifted.tokens)
        #expect(posted.body == "👋🏽 @leo and x @robin hello @sam!")
        #expect(spelled(posted) == ["@leo", "@sam"])

        // A link right before an unnamed token gets a space so the link does not swallow `@handle`.
        let linked = "https://nytimes.com/a/Robin García"
        let unlinked = SiteCommentMentions.unnamedDraft(linked, tokens: [token(robin, "Robin García", in: linked)], unnamed: [Self.robinID])
        #expect(unlinked.text == "https://nytimes.com/a/ @robin")
    }

    @Test func row4e_row51e_aNameThatFailsTheRulesGoesWithoutAName() {
        for name in ["see www.x.com", "Robin\nGarcía", String(repeating: "r", count: FixedChoices.commentMentionNameScalars + 1)] {
            let friend = CommentFriend(accountID: Self.robinID, handle: "robin", name: name)
            let text = "hi " + friend.insertion
            let sent = SiteCommentMentions.serialize(text, tokens: [CommentToken(range: NSRange(location: 3, length: (friend.insertion as NSString).length), friend: friend)])
            #expect(sent.mentions.count == 1)
            #expect(sent.mentions.first?.name == nil, "\(name.debugDescription): no name, readers see @robin")
            #expect(spelled(sent) == ["@robin"], "never the handle as a name, never the name as words")
        }
        let dev = CommentFriend(accountID: Self.robinID, handle: "robin", name: "Robin.dev")
        let sent = SiteCommentMentions.serialize("Robin.dev", tokens: [CommentToken(range: NSRange(location: 0, length: 9), friend: dev)])
        #expect(sent.mentions.first?.name == "Robin.dev", "no link in it: kept")
    }

    @Test func row7a_theCounterCountsTheSerializedText() {
        // Short names, long handles: what goes is longer than what shows.
        let long = CommentFriend(accountID: Self.robinID, handle: String(repeating: "r", count: 30), name: "R")
        let filler = String(repeating: "a", count: 480)
        let text = filler + " R"
        let tokens = [CommentToken(range: NSRange(location: 481, length: 1), friend: long)]
        #expect(text.unicodeScalars.count == 482)
        #expect(SiteCommentMentions.counted(text, tokens: tokens) == 481 + 31, "the @handle's 31, not the name's 1")
        #expect(SiteCommentMentions.counted(text, tokens: tokens) > FixedChoices.commentBodyLimit)
        #expect(SiteCommentMentions.counted("plain", tokens: []) == 5)
    }

    @Test func row11_theFriendsCurrentHandleIsSent() {
        let text = "hi Robin García"
        let picked = token(robin, "Robin García", in: text)
        // Renamed between the pick and Post: the field's friend now has the new handle.
        let renamed = CommentToken(range: picked.range, friend: CommentFriend(accountID: Self.robinID, handle: "robin_g", name: "Robin García"))
        let sent = SiteCommentMentions.serialize(text, tokens: [renamed])
        #expect(spelled(sent) == ["@robin_g"])
    }

    @Test func row51d_aTokenAfterAnAddressEndingInSlashOrEqualsGetsASpace() {
        for address in ["https://nytimes.com/a/", "https://nytimes.com/?q="] {
            let text = address + "Robin García"
            let sent = SiteCommentMentions.serialize(text, tokens: [token(robin, "Robin García", in: text)])
            #expect(sent.body == address + " @robin", "\(address): the link does not swallow the handle")
            #expect(spelled(sent) == ["@robin"])
            if let mention = sent.mentions.first, let handle = Range(NSRange(location: mention.start, length: mention.length), in: sent.body) {
                #expect(!CommentLinks.links(in: sent.body).contains { $0.range.overlaps(handle) }, "the mention is stored")
            } else {
                Issue.record("\(address): no mention")
            }
        }
    }

    // MARK: The page (D3)

    @Test func row20_aPageThatFailsARuleIsNeverSent() throws {
        let host = "nytimes.com"
        let good = try #require(URL(string: "https://www.nytimes.com/2026/12/09/tech/x.html?page=2"))
        #expect(SiteCommentMentions.page(for: good, host: host, isPrivate: false) == good.absoluteString)
        #expect(SiteCommentMentions.page(for: good, host: host, isPrivate: true) == nil, "a private tab never gives one")
        #expect(SiteCommentMentions.page(for: URL(string: "http://www.nytimes.com/x"), host: host, isPrivate: false) == nil, "https only")
        #expect(SiteCommentMentions.page(for: URL(string: "https://www.wsj.com/x"), host: host, isPrivate: false) == nil, "another thread's host")
        #expect(SiteCommentMentions.page(for: URL(string: "https://ana:pw@www.nytimes.com/x"), host: host, isPrivate: false) == nil, "no user name or password")
        let long = try #require(URL(string: "https://www.nytimes.com/" + String(repeating: "a", count: FixedChoices.commentMentionPageBytes)))
        #expect(SiteCommentMentions.page(for: long, host: host, isPrivate: false) == nil, "over 2,048 bytes")
        // The fragment goes; tracking goes as Send in Plain cleans it.
        let fragment = try #require(URL(string: "https://www.nytimes.com/x.html#comments"))
        #expect(SiteCommentMentions.page(for: fragment, host: host, isPrivate: false) == "https://www.nytimes.com/x.html")
        #expect(SiteCommentMentions.page(for: nil, host: host, isPrivate: false) == nil)
    }

    @Test func row21_readerGivesTheArticlesAddress() throws {
        // Under Reader the caller hands the article's address, which is the page that goes.
        let article = try #require(URL(string: "https://www.nytimes.com/2026/12/09/tech/x.html"))
        #expect(SiteCommentMentions.page(for: article, host: "nytimes.com", isPrivate: false) == article.absoluteString)
    }

    // MARK: Reading

    @Test func row49_aStoredMentionIsDrawnOnlyOnItsHandleWords() {
        let body = "@robin see https://nytimes.com/@leo and @leo"
        let robin = SiteCommentMention(accountID: Self.robinID, handle: "robin", start: 0, length: 6, name: "Robin García")
        let inLink = SiteCommentMention(accountID: Self.leoID, handle: "leo", start: 31, length: 4, name: "Leo")
        let leo = SiteCommentMention(accountID: Self.leoID, handle: "leo", start: 40, length: 4, name: nil)
        let outside = SiteCommentMention(accountID: Self.leoID, handle: "leo", start: 60, length: 4, name: nil)
        let drawn = SiteCommentMentions.drawable([leo, inLink, robin, outside], in: body)
        #expect(drawn == [robin, leo], "inside a link or outside the body: plain words")
        #expect(robin.shown(in: body) == "Robin García")
        #expect(leo.shown(in: body) == "@leo", "no name: the handle")
        #expect(SiteCommentMentions.text(body, mentions: [robin, leo]) == "Robin García see https://nytimes.com/@leo and @leo")
    }

    @Test func drawableWithPrecomputedLinkRangesMatchesDrawable() {
        let body = "👋🏽 @robin see https://nytimes.com/@leo and @leo plus plain"
        let ns = body as NSString
        let robinRange = ns.range(of: "@robin")
        let inLinkRange = ns.range(of: "@leo")
        let leoRange = ns.range(of: "@leo", options: .backwards)
        let plainRange = ns.range(of: "plain")
        let robin = SiteCommentMention(accountID: Self.robinID, handle: "robin", start: robinRange.location, length: robinRange.length, name: "Robin García")
        let overlappingRobin = SiteCommentMention(accountID: Self.leoID, handle: "leo", start: robinRange.location + 2, length: 4, name: "Overlap")
        let inLink = SiteCommentMention(accountID: Self.leoID, handle: "leo", start: inLinkRange.location, length: inLinkRange.length, name: "Leo")
        let leo = SiteCommentMention(accountID: Self.leoID, handle: "leo", start: leoRange.location, length: leoRange.length, name: nil)
        let notAt = SiteCommentMention(accountID: Self.leoID, handle: "plain", start: plainRange.location, length: plainRange.length, name: "NotAt")
        let outside = SiteCommentMention(accountID: Self.leoID, handle: "leo", start: ns.length + 5, length: 4, name: nil)
        let splitSurrogate = SiteCommentMention(accountID: Self.leoID, handle: "leo", start: 1, length: 3, name: nil)
        let mentions = [leo, outside, notAt, overlappingRobin, inLink, splitSurrogate, robin]

        let linkRanges = CommentLinks.links(in: body).map { NSRange($0.range, in: body) }
        let expected = SiteCommentMentions.drawable(mentions, in: body)
        let precomputed = SiteCommentMentions.drawable(mentions, in: body, linkRanges: linkRanges)
        #expect(expected == [robin, leo])
        #expect(precomputed == expected)
    }

    #if os(iOS)
    @Test func preParsedCommentTextMatchesDrawableAndConvenienceOverloads() {
        let body = "@robin see https://nytimes.com/a/story-one and https://nytimes.com/b/story-two with https://nytimes.com/@leo and @leo"
        let ns = body as NSString
        let inLinkRange = ns.range(of: "@leo")
        let leoRange = ns.range(of: "@leo", options: .backwards)
        let robin = SiteCommentMention(accountID: Self.robinID, handle: "robin", start: 0, length: 6, name: "Robin García")
        let overlap = SiteCommentMention(accountID: Self.leoID, handle: "leo", start: 2, length: 4, name: "Overlap")
        let inLink = SiteCommentMention(accountID: Self.leoID, handle: "leo", start: inLinkRange.location, length: inLinkRange.length, name: "Leo")
        let leo = SiteCommentMention(accountID: Self.leoID, handle: "leo", start: leoRange.location, length: leoRange.length, name: nil)
        let outside = SiteCommentMention(accountID: Self.leoID, handle: "leo", start: ns.length + 10, length: 4, name: nil)
        let mentions = [leo, overlap, inLink, outside, robin]
        let parsed = SiteCommentText.parse(body, mentions: mentions)

        #expect(parsed.mentions == SiteCommentMentions.drawable(mentions, in: body))
        #expect(parsed.mentions == [robin, leo])
        #expect(parsed.links.count == 3)
        #expect(
            SiteCommentText.attributed(body, parsed: parsed, prefix: "ana", accent: .blue, quiet: .secondary, tappable: true)
                == SiteCommentText.attributed(body, prefix: "ana", accent: .blue, quiet: .secondary, mentions: mentions, tappable: true)
        )
        #expect(
            SiteCommentText.spoken(body, parsed: parsed, prefix: "ana")
                == SiteCommentText.spoken(body, prefix: "ana", mentions: mentions)
        )
    }
    #endif
}
