import Foundation
@testable import MessagesCore
import Testing

/// `mention_ranges` (docs/research/group-mentions-design.md §4): ranges in UTF-16 units of the
/// body's text, validated whole or left out, never `malformed`.
@Suite struct MentionTests {
    let ana = ID16(uuidString: "01a23e59-d788-77ed-85e7-19a7d552df44")!
    let leo = ID16(uuidString: "01a23e59-d788-77ed-85e7-19a7d552df45")!

    func body(_ text: String, _ ranges: String, extra: String = "") -> Data {
        let quoted = String(data: try! JSONSerialization.data(withJSONObject: [text], options: []), encoding: .utf8)!.dropFirst().dropLast()
        return Data(#"{"t":"text","text":\#(quoted),"mention_ranges":\#(ranges)\#(extra)}"#.utf8)
    }

    func range(_ id: ID16, _ s: Int, _ l: Int) -> String { #"{"a":"\#(id.uuidString)","s":\#(s),"l":\#(l)}"# }

    @Test func aValidRangeParses() throws {
        let data = body("Ana, are you in?", "[\(range(ana, 0, 3))]")
        #expect(MessageMentions.ranges(inBody: data) == [MentionRange(account: ana, start: 0, length: 3)])
        // The body itself is an ordinary text: old and new builds read the same words.
        guard case .text(let text, let mentions) = try Body.parse(data) else { Issue.record("not text"); return }
        #expect(text == "Ana, are you in?" && mentions.isEmpty)
    }

    @Test func outOfBoundsOverlapAndEmptyAreLeftOut() {
        let text = "Ana and Leo"
        #expect(MessageMentions.ranges(inBody: body(text, "[\(range(ana, 8, 4))]")).isEmpty)
        #expect(MessageMentions.ranges(inBody: body(text, "[\(range(ana, 0, 0))]")).isEmpty)
        // The second overlaps the first and goes; the first stays.
        #expect(MessageMentions.ranges(inBody: body(text, "[\(range(ana, 0, 3)),\(range(leo, 2, 3))]")) == [MentionRange(account: ana, start: 0, length: 3)])
        // Out of order is fine: sorted by start.
        #expect(MessageMentions.ranges(inBody: body(text, "[\(range(leo, 8, 3)),\(range(ana, 0, 3))]")).map(\.account) == [ana, leo])
    }

    @Test func aRangeNeverSplitsACharacter() {
        // 👩‍👩‍👧 is 8 UTF-16 units and one character; "é" decomposed would not be NFC, so use an
        // emoji with a skin tone (4 units, one character) and a surrogate pair.
        let text = "👋🏽 Ana"
        #expect(MessageMentions.ranges(inBody: body(text, "[\(range(ana, 1, 3))]")).isEmpty)  // inside the pair
        #expect(MessageMentions.ranges(inBody: body(text, "[\(range(ana, 2, 3))]")).isEmpty)  // between hand and tone
        #expect(MessageMentions.ranges(inBody: body(text, "[\(range(ana, 5, 3))]")) == [MentionRange(account: ana, start: 5, length: 3)])
        let family = "👩‍👩‍👧"
        #expect(MessageMentions.ranges(inBody: body(family, "[\(range(ana, 0, 2))]")).isEmpty)
        #expect(MessageMentions.ranges(inBody: body(family, "[\(range(ana, 0, 8))]")).count == 1)
    }

    @Test func badShapesShowPlainTextNeverMalformed() throws {
        let text = "Ana, hi"
        for list in [#""x""#, "{}", "[1]", #"[{"a":"nope","s":0,"l":3}]"#, #"[{"a":"\#(ana.uuidString.uppercased())","s":0,"l":3}]"#,
                     #"[{"a":"\#(ana.uuidString)","s":"0","l":3}]"#, #"[{"a":"\#(ana.uuidString)","s":0}]"#, "null"] {
            let data = body(text, list)
            #expect(MessageMentions.ranges(inBody: data).isEmpty, "\(list)")
            guard case .text = try Body.parse(data) else { Issue.record("dropped: \(list)"); continue }
        }
        // 33 ranges: the whole member is left out.
        let many = (0..<33).map { _ in range(ana, 0, 3) }.joined(separator: ",")
        #expect(MessageMentions.ranges(inBody: body(text, "[\(many)]")).isEmpty)
        // Too long a span.
        let long = String(repeating: "a", count: 300)
        #expect(MessageMentions.ranges(inBody: body(long, "[\(range(ana, 0, 257))]")).isEmpty)
    }

    @Test func aFractionIsMalformedEverywhereAsBefore() {
        // The JSON rule of §9 covers ignored members too: every build refuses it alike.
        #expect(throws: BodyError.malformed) { try Body.parse(body("Ana", #"[{"a":"\#(ana.uuidString)","s":0,"l":3.0}]"#)) }
    }

    @Test func textTheRulesWouldChangeKeepsNoRanges() {
        // A bidi control the reader strips: the sent offsets would point at other words.
        #expect(MessageMentions.ranges(inBody: body("\u{200F}Ana", "[\(range(ana, 1, 3))]")).isEmpty)
        // Decomposed é (not NFC).
        #expect(MessageMentions.ranges(inBody: body("Rene\u{301} hi", "[\(range(ana, 0, 5))]")).isEmpty)
    }

    @Test func unknownMembersOfARangeAreIgnored() {
        let r = #"[{"a":"\#(ana.uuidString)","s":0,"l":3,"future":true}]"#
        #expect(MessageMentions.ranges(inBody: body("Ana", r)).count == 1)
    }

    @Test func typedHandlesBecomeRanges() {
        let text = "@ana and @Leo_x, ana@mail.com, @anabel"
        let found = MessageMentions.handleRanges(in: text, handles: [(ana, "ana"), (leo, "leo_x")])
        #expect(found == [MentionRange(account: ana, start: 0, length: 4), MentionRange(account: leo, start: 9, length: 6)])
        // A given range wins where they overlap.
        let given = [MentionRange(account: leo, start: 0, length: 4)]
        #expect(MessageMentions.handleRanges(in: "@ana hi", handles: [(ana, "ana")], besides: given).isEmpty)
    }

    @Test func aRangeNamingTheReaderLetsPingStand() throws {
        let zero = Crypto.sha256(Data())
        let header = EnvelopeHeader(
            envelopeClass: .message, notify: .ping, conversationID: leo, membershipVersion: 1, membershipHash: zero, senderAccount: leo,
            senderDevice: leo, recipientAccount: ana, recipientDevice: ana, prekeyID: ana, clientID: ana, senderTs: 1, reply: nil,
            bodyLen: 1, bodyHash: zero
        )
        let data = body("Ana, are you in?", "[\(range(ana, 0, 3))]")
        let parsed = try Body.parse(data)
        let ranges = MessageMentions.ranges(inBody: data)
        #expect(EnvelopeMatrix.effectiveNotify(.ping, header: header, body: parsed, ownAccount: ana, ownHandle: "ana", ownName: "Ana", mentionRanges: ranges) == .ping)
        // The words must be the reader's name or @handle: "Ana" for an account named "Robin" stays quiet.
        #expect(EnvelopeMatrix.effectiveNotify(.ping, header: header, body: parsed, ownAccount: ana, ownHandle: "robin", ownName: "Robin", mentionRanges: ranges) == .normal)
        // A DM's ranges never alert.
        #expect(EnvelopeMatrix.effectiveNotify(.ping, header: header, body: parsed, ownAccount: ana, ownHandle: "ana", ownName: "Ana", mentionRanges: ranges, isGroup: false) == .normal)
        // Someone else named: lowered.
        #expect(EnvelopeMatrix.effectiveNotify(.ping, header: header, body: parsed, ownAccount: leo, ownHandle: "leo", ownName: "Leo", mentionRanges: ranges) == .normal)
        // No ranges, no @handle: lowered, as before.
        #expect(EnvelopeMatrix.effectiveNotify(.ping, header: header, body: parsed, ownAccount: ana, ownHandle: "ana") == .normal)
        // Never raised.
        #expect(EnvelopeMatrix.effectiveNotify(.normal, header: header, body: parsed, ownAccount: ana, ownHandle: "ana", ownName: "Ana", mentionRanges: ranges) == .normal)
        // A zero-width range over hidden words can't alert anyone.
        let hidden = body("hi\u{200B}", "[\(range(ana, 2, 1))]")
        #expect(MessageMentions.ranges(inBody: hidden).isEmpty)
    }

    @Test func aRangeOverAnAddressIsRefused() {
        let text = "see https://example.com/robin now"
        // "robin" inside the address: refused, so it can neither alert nor hide the link.
        #expect(MessageMentions.ranges(inBody: body(text, "[\(range(ana, 24, 5))]")).isEmpty)
        #expect(MessageMentions.ranges(inBody: body(text, "[\(range(ana, 0, 3))]")).count == 1)
    }

    @Test func theShownTextNamesEachPersonAndMovesEverySpan() {
        let text = "Al, see https://plain.app and Leo"
        let ranges = [MentionRange(account: ana, start: 0, length: 2), MentionRange(account: leo, start: 30, length: 3)]
        let shown = MentionDisplay.make(text: text, ranges: ranges) { r, _ in r.account == self.ana ? "Ana Martín" : nil }
        #expect(shown.text == "Ana Martín, see https://plain.app and Leo")
        #expect(shown.mentions.map(\.range) == [NSRange(location: 0, length: 10), NSRange(location: 38, length: 3)])
        #expect(shown.mentions.map(\.isNamed) == [true, false])
        #expect(shown.links.count == 1 && (shown.text as NSString).substring(with: shown.links[0].range) == "https://plain.app")
    }

    @Test func aNameThatWouldJoinItsNeighbourKeepsTheSentWords() {
        // A combining mark can't follow a mention's end on a boundary, but a name ending in a
        // regional indicator next to another would join into a flag.
        let text = "ab\u{1F1EB}"  // "ab" then a lone regional indicator
        let ranges = [MentionRange(account: ana, start: 0, length: 2)]
        let shown = MentionDisplay.make(text: text, ranges: ranges) { _, _ in "\u{1F1EB}" }
        #expect(shown.text == text && shown.mentions.first?.isNamed == false)
    }

    @Test func membersOnlyAndNeverTheSender() {
        let ranges = [MentionRange(account: ana, start: 0, length: 3), MentionRange(account: leo, start: 4, length: 3)]
        #expect(MessageMentions.ofMembers(ranges, members: [ana], sender: leo).map(\.account) == [ana])
        #expect(MessageMentions.ofMembers(ranges, members: [ana, leo], sender: ana).map(\.account) == [leo])
    }

    @Test func theOldHandleRuleGoesThroughTheSameSet() throws {
        let zero = Crypto.sha256(Data())
        let header = EnvelopeHeader(
            envelopeClass: .message, notify: .ping, conversationID: leo, membershipVersion: 1, membershipHash: zero, senderAccount: leo,
            senderDevice: leo, recipientAccount: ana, recipientDevice: ana, prekeyID: ana, clientID: ana, senderTs: 1, reply: nil,
            bodyLen: 1, bodyHash: zero
        )
        func notify(_ json: String) throws -> Notify {
            let data = Data(json.utf8)
            return EnvelopeMatrix.effectiveNotify(
                .ping, header: header, body: try Body.parse(data), ownAccount: ana, ownHandle: "ana", ownName: "Ana",
                mentionRanges: MessageMentions.ranges(inBody: data)
            )
        }
        let id = ana.uuidString
        // An old sender's @ana still alerts.
        #expect(try notify(#"{"t":"text","text":"@ana you in?","mentions":["\#(id)"]}"#) == .ping)
        // Inside a web address it does not.
        #expect(try notify(#"{"t":"text","text":"https://youtube.com/@ana","mentions":["\#(id)"]}"#) == .normal)
        // Under a range naming someone else it does not.
        let other = leo.uuidString
        #expect(try notify(#"{"t":"text","text":"@ana hi","mentions":["\#(id)"],"mention_ranges":[{"a":"\#(other)","s":0,"l":4}]}"#) == .normal)
    }

    @Test func unrelatedWordsAreNeverNamed() {
        #expect(MessageMentions.wordsName("Ana", name: "ana", handle: "ana_m"))
        #expect(MessageMentions.wordsName("@ANA_M", name: "Ana", handle: "ana_m"))
        #expect(!MessageMentions.wordsName("I approve this payment", name: "Ana", handle: "ana_m"))
    }

    @Test func linkPrefilterSkipsProseAndKeepsEveryURL() {
        // Normal prose and punctuation that must skip NSDataDetector.
        for prose in [
            "", "a", "hi", "Hello world.", "First sentence. Second sentence.",
            "Wait...", "Wait... what?", "Mr. Smith went to Dr. Jones.",
            "Item 1. Next item 2. Done.", ".hidden", "foo.", "a..b", ":/", "a:b/c",
        ] {
            #expect(!MessageMentions.mightContainLink(prose), "\(prose)")
            #expect(MessageMentions.links(in: prose).isEmpty, "\(prose)")
        }
        // Valid URLs and bare hosts that must pass the prefilter and be found.
        for candidate in [
            "http://localhost",
            "http://localhost:8080/path",
            "https://1.2.3.4",
            "https://robin.dev",
            "example.com",
            "foo.co.uk",
            "münchen.de",
            "café.fr",
            "Check out https://example.com/a/b now.",
        ] {
            #expect(MessageMentions.mightContainLink(candidate), "\(candidate)")
            #expect(!MessageMentions.links(in: candidate).isEmpty, "\(candidate)")
        }
        // Bare new gTLDs & non-ASCII TLDs pass the prefilter so NSDataDetector can judge them on iOS/macOS.
        #expect(MessageMentions.mightContainLink("robin.dev"))
        #expect(MessageMentions.mightContainLink("пример.рф"))
    }
}
