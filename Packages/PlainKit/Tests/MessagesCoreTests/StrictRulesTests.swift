import Foundation
@testable import MessagesCore
import Testing

/// Strictness rules: the JSON rules of protocol §9 and wire §3, body member tables, and the layout
/// rules a canonical parser must refuse.
@Suite struct StrictRulesTests {
    private func json(_ s: String) throws -> JSONValue { try StrictJSON.parse(Data(s.utf8)) }

    @Test func strictJSONRefusesWhatIJSONForbids() throws {
        #expect(try json(#"{"a":1,"b":[true,null,"x"]}"#) == .object([.init("a", .int(1)), .init("b", .array([.bool(true), .null, .string("x")]))]))
        #expect(throws: JSONError.duplicateMember) { _ = try json(#"{"a":1,"a":2}"#) }
        #expect(throws: JSONError.duplicateMember) { _ = try json(#"{"a":1,"\u0061":2}"#) }
        // Two spellings of "é" are two names, and each is found by its own spelling.
        let two = try json(#"{"é":1,"e\u0301":2}"#)
        #expect(two.member("é") == .int(1) && two.member("e\u{301}") == .int(2))
        #expect(throws: JSONError.invalidUTF8) { _ = try StrictJSON.parse(Data([0x22, 0xC3, 0x28, 0x22])) }
        #expect(throws: JSONError.invalidUTF8) { _ = try json(#""\ud800""#) }
        #expect(throws: JSONError.invalidUTF8) { _ = try json(#""\udc00\ud800""#) }
        #expect(throws: JSONError.invalidUTF8) { _ = try json(#""\uffff""#) }
        #expect(throws: JSONError.invalidUTF8) { _ = try StrictJSON.parse(Data([0x22, 0xEF, 0xB7, 0x90, 0x22])) }  // a literal U+FDD0
        #expect(try json(#""\ud83d\ude00""#) == .string("😀"))
        for bad in ["", "{", "[1,]", "{\"a\":1,}", "01", "1.", "+1", "\"a\nb\"", "nul", "{} x", "\u{FEFF}{}", "'a'", "\"\\x\""] {
            #expect(throws: JSONError.syntax) { _ = try json(bad) }
        }
        #expect(throws: JSONError.tooDeep) { _ = try json(String(repeating: "[", count: 40) + String(repeating: "]", count: 40)) }
        // Integers are 0 to 2^53 − 1; anything else is kept apart and refused by typed readers.
        #expect(try json("9007199254740991") == .int(9_007_199_254_740_991))
        for other in ["9007199254740992", "-1", "1.5", "1e2", "-0"] {
            guard case .otherNumber = try json(other) else { Issue.record("\(other) read as an integer"); continue }
        }
        let v = try json(#"{"s":"a\"\\\n\u0001é","n":7}"#)
        #expect(try StrictJSON.parse(v.serialized()) == v)
    }

    @Test func strictJSONValidateMatchesParseAndNumberRules() throws {
        func validate(_ s: String, allowRelevanceScore: Bool = false) throws {
            try StrictJSON.validate(Data(s.utf8), allowRelevanceScore: allowRelevanceScore)
        }
        // Valid objects, arrays, escapes, Unicode, max int, many keys (> 12 triggers Set promotion).
        try validate(#"{"a":1,"b":[true,false,null,"x","😀","\ud83d\ude00","é"]}"#)
        try validate(#"{"é":1,"e\u0301":2}"#)
        try validate("9007199254740991")
        let manyKeys = "{" + (0..<20).map { #""k\#($0)":\#($0)"# }.joined(separator: ",") + "}"
        try validate(manyKeys)
        let dupAfterMany = "{" + (0..<15).map { #""k\#($0)":\#($0)"# }.joined(separator: ",") + #","k0":99}"#
        #expect(throws: JSONError.duplicateMember) { try validate(dupAfterMany) }
        // Duplicate keys including escaped forms and empty keys.
        #expect(throws: JSONError.duplicateMember) { try validate(#"{"a":1,"a":2}"#) }
        #expect(throws: JSONError.duplicateMember) { try validate(#"{"a":1,"\u0061":2}"#) }
        #expect(throws: JSONError.duplicateMember) { try validate(#"{"":1,"":2}"#) }
        // Invalid UTF-8, lone surrogates, noncharacters (escaped & literal including plane 1+).
        #expect(throws: JSONError.invalidUTF8) { try StrictJSON.validate(Data([0x22, 0xC3, 0x28, 0x22])) }
        #expect(throws: JSONError.invalidUTF8) { try StrictJSON.validate(Data([0xFF])) }
        #expect(throws: JSONError.invalidUTF8) { try StrictJSON.validate(Data([0x22, 0xF0, 0x9F, 0xBF, 0xBE, 0x22])) } // U+1FFFE
        #expect(throws: JSONError.invalidUTF8) { try validate(#""\ud800""#) }
        #expect(throws: JSONError.invalidUTF8) { try validate(#""\udc00\ud800""#) }
        #expect(throws: JSONError.invalidUTF8) { try validate(#""\uffff""#) }
        #expect(throws: JSONError.invalidUTF8) { try StrictJSON.validate(Data([0x22, 0xEF, 0xB7, 0x90, 0x22])) }
        // Syntax and depth errors.
        for bad in ["", "{", "[1,]", "{\"a\":1,}", "01", "1.", "+1", "\"a\nb\"", "nul", "{} x", "\u{FEFF}{}", "'a'", "\"\\x\""] {
            #expect(throws: JSONError.syntax) { try validate(bad) }
        }
        #expect(throws: JSONError.tooDeep) { try validate(String(repeating: "[", count: 40) + String(repeating: "]", count: 40)) }
        // Number range rules and aps.relevance-score.
        for badNum in ["9007199254740992", "-1", "1.5", "1e2", "-0"] {
            #expect(throws: DecodingError.self) { try validate(badNum) }
        }
        #expect(throws: DecodingError.self) { try validate(#"{"aps":{"relevance-score":0.8}}"#, allowRelevanceScore: false) }
        try validate(#"{"aps":{"relevance-score":0.8}}"#, allowRelevanceScore: true)
        try validate(#"{"aps":{"relevance-score":0}}"#, allowRelevanceScore: true)
        try validate(#"{"aps":{"relevance-score":1}}"#, allowRelevanceScore: true)
        try validate(#"{"\u0061ps":{"relevance\u002dscore":0.5}}"#, allowRelevanceScore: true)
        #expect(throws: DecodingError.self) { try validate(#"{"aps":{"relevance-score":2}}"#, allowRelevanceScore: true) }
        #expect(throws: DecodingError.self) { try validate(#"{"aps":{"relevance-score":1.1}}"#, allowRelevanceScore: true) }
        #expect(throws: DecodingError.self) { try validate(#"{"aps":{"relevance-score":-0.1}}"#, allowRelevanceScore: true) }
        #expect(throws: DecodingError.self) { try validate(#"{"aps":{"relevance-score":[0.5]}}"#, allowRelevanceScore: true) }
        #expect(throws: DecodingError.self) { try validate(#"{"other":{"relevance-score":0.5}}"#, allowRelevanceScore: true) }
        // JSONError takes precedence over number range error (matching StrictJSON.parse + checkNumbers).
        #expect(throws: JSONError.duplicateMember) { try validate(#"{"a":1.5,"a":2}"#, allowRelevanceScore: true) }
        #expect(throws: JSONError.syntax) { try validate(#"{"a":1.5,}"#, allowRelevanceScore: true) }
    }

    @Test func bodyMemberTables() throws {
        func parse(_ s: String) -> Body? { try? Body.parse(Data(s.utf8)) }
        let uuid = "01a23e59-d788-77ed-85e7-19a7d552df44"
        #expect(parse(#"{"t":"text","text":"hi","extra":{"x":[1]}}"#) == .text(text: "hi", mentions: []))
        // Missing or mistyped required members, an empty text, too many scalars, a duplicate name.
        for bad in [
            #"{"t":"text"}"#, #"{"t":"text","text":7}"#, #"{"t":"text","text":""}"#, #"{"text":"x"}"#, #"["t"]"#,
            #"{"t":"text","text":"a","text":"b"}"#, #"{"t":"text","text":"x","mentions":["\#(uuid.uppercased())"]}"#,
            #"{"t":"text","text":"x","mentions":["\#(uuid)","\#(uuid)"]}"#,
            // A fraction or exponent anywhere, in a known or an ignored member.
            #"{"t":"text","text":"x","extra":1e0}"#, #"{"t":"text","text":"x","extra":{"deep":[-1]}}"#,
            #"{"t":"unsend","target":"\#(uuid)","target_seq":1.0}"#,
            #"{"t":"receipt","state":"seen","targets":["\#(uuid)"]}"#, #"{"t":"receipt","state":"read","targets":[]}"#,
            #"{"t":"card","url":"http://example.com/"}"#, #"{"t":"card","url":"https://"}"#,
            #"{"t":"edit","target":"\#(uuid)","mode":"other"}"#, #"{"t":"sync","op":"nope"}"#,
            #"{"t":"group_meta","commit":"AAAA","name":"x"}"#, #"{"t":"resend_request","targets":[]}"#,
            #"{"t":"reaction","target":"\#(uuid)","target_author":"\#(uuid)","emoji":"","remove":false}"#,
        ] {
            #expect(parse(bad) == nil, "\(bad)")
        }
        #expect(parse(#"{"t":"text","text":""# + String(repeating: "a", count: 4000) + #""}"#) != nil)
        #expect(parse(#"{"t":"text","text":""# + String(repeating: "a", count: 4001) + #""}"#) == nil)
        // Controls and bidi controls are stripped and the text is NFC before lengths are counted.
        #expect(parse(#"{"t":"text","text":"a\u202eb\u0000c\nd e\u0301"}"#) == .text(text: "abc\nd \u{E9}", mentions: []))
        #expect(parse(#"{"t":"text","text":"\u202e"}"#) == nil)
        // Any string is a kind: an unknown one goes through the matrix, however it is spelled.
        #expect(parse(#"{"t":""}"#) == .unknown(kind: ""))
        // A reaction keeps the first grapheme.
        #expect(parse(#"{"t":"reaction","target":"\#(uuid)","target_author":"\#(uuid)","emoji":"👍🏽👎","remove":true}"#)
            == .reaction(target: ID16(uuidString: uuid)!, targetAuthor: ID16(uuidString: uuid)!, emoji: "👍🏽", remove: true))
        #expect(parse(#"{"t":"sync","op":"delete_conversation","conversation_id":"\#(uuid)","through_seq":9}"#)
            == .sync(.deleteConversation(conversation: ID16(uuidString: uuid)!, throughSeq: 9)))
        // Review r28: a delete's own id, when the sender has one.
        #expect(parse(#"{"t":"sync","op":"delete_conversation","conversation_id":"\#(uuid)","through_seq":9,"delete_id":"\#(uuid)"}"#)
            == .sync(.deleteConversation(conversation: ID16(uuidString: uuid)!, throughSeq: 9, deleteID: ID16(uuidString: uuid)!)))
        // Attachment refs: a video needs its duration; the thumb is bounded.
        let k = Base64URL.encode(Data(count: 32))
        func media(_ type: String, _ extra: String = "") -> String {
            #"{"t":"media","items":[{"id":"\#(uuid)","key":"\#(k)","sha256":"\#(k)","size":10,"type":"\#(type)","w":1,"h":1,"expires_at":5\#(extra)}]}"#
        }
        #expect(parse(media("image/jpeg")) != nil && parse(media("video/mp4", #","duration_ms":900"#)) != nil)
        #expect(parse(media("video/mp4")) == nil && parse(media("image/gif")) == nil)
        #expect(parse(media("image/png", #","thumb":"\#(Data(count: 2049).base64EncodedString())""#)) == nil)
        let card = parse(#"{"t":"card","url":"https://example.com/p/1","text":"look"}"#)
        guard case .card(let data, let text) = card else { Issue.record("no card"); return }
        #expect(data.isOnlyURL && text == "look")
    }

    @Test func layoutRulesBeyondTheVectors() throws {
        let hash = Crypto.sha256(Data("x".utf8))
        // A create, and only a create, has pred_version 0.
        #expect(throws: CanonicalError.badValue) {
            _ = try Commit(conversationID: id(1), kind: .group, predVersion: 1, predHash: hash, op: .create, actorAccount: id(2), actorDevice: id(3), issuedAt: 0, targets: [], members: [Member(account: id(2), role: .admin)])
        }
        #expect(throws: CanonicalError.badValue) {
            _ = try Commit(conversationID: id(1), kind: .group, predVersion: 0, predHash: .zero, op: .add, actorAccount: id(2), actorDevice: id(3), issuedAt: 0, targets: [], members: [])
        }
        #expect(throws: CanonicalError.badValue) {
            _ = try Commit(conversationID: id(1), kind: .group, predVersion: .max, predHash: hash, op: .add, actorAccount: id(2), actorDevice: id(3), issuedAt: 0, targets: [], members: [])
        }
        let many = (0..<33).map { Member(account: id(UInt8($0)), role: .member) }
        #expect(throws: CanonicalError.badCount) {
            _ = try Commit(conversationID: id(1), kind: .group, predVersion: 1, predHash: hash, op: .add, actorAccount: id(2), actorDevice: id(3), issuedAt: 0, targets: [], members: many)
        }
        #expect(throws: CanonicalError.badCount) {
            _ = try Commit(conversationID: id(1), kind: .group, predVersion: 1, predHash: hash, op: .add, actorAccount: id(2), actorDevice: id(3), issuedAt: 0, targets: (0..<32).map { id(UInt8($0)) }, members: [])
        }
        #expect(throws: CanonicalError.unsorted) {
            _ = try Commit(conversationID: id(1), kind: .group, predVersion: 1, predHash: hash, op: .add, actorAccount: id(2), actorDevice: id(3), issuedAt: 0, targets: [], members: [many[0], many[0]])
        }
        #expect(throws: CanonicalError.badValue) {
            _ = try Prekey(accountID: id(1), deviceID: id(2), listVersion: 1, prekeyPub: PrekeyPrivate().publicKey, notBefore: .max - 5)
        }

        // The report manifest: normalized note, category 1 to 5, a UUIDv7 report id.
        let report = Identifiers.makeClientID(nowMs: 1_796_342_490_000)
        let item = ReportManifest.Item(role: .chosen, itemHash: hash)
        func manifest(report: ID16? = nil, category: UInt8 = 2, note: String = "spam", accounts: [ID16] = [id(5)], items: [ReportManifest.Item]? = nil) throws -> ReportManifest {
            try ReportManifest(reportID: report ?? Identifiers.makeClientID(nowMs: 1), reporterAccount: id(1), reporterDevice: id(2), conversationID: id(3), category: category, note: note, reportedAccounts: accounts, items: items ?? [item], createdAt: 9)
        }
        let m = try manifest(report: report, note: "  spam\u{202E}\n ")
        #expect(m.note == "spam" && m.noteHash == Crypto.sha256(Data("spam".utf8)))
        #expect(try manifest(note: "").noteHash == Crypto.sha256(Data()))
        #expect(throws: CanonicalError.badValue) { _ = try manifest(category: 0) }
        #expect(throws: CanonicalError.badValue) { _ = try manifest(category: 6) }
        #expect(throws: CanonicalError.badValue) { _ = try manifest(report: id(7)) }
        #expect(throws: CanonicalError.badLength) { _ = try manifest(note: String(repeating: "a", count: 281)) }
        #expect(throws: CanonicalError.badCount) { _ = try manifest(accounts: []) }
        #expect(throws: CanonicalError.badCount) { _ = try manifest(accounts: (0..<6).map { id(UInt8($0)) }) }
        #expect(throws: CanonicalError.unsorted) { _ = try manifest(accounts: [id(5), id(5)]) }
        #expect(throws: CanonicalError.badCount) { _ = try manifest(items: Array(repeating: item, count: 51)) }
    }

    @Test func openingFailuresTheReviewFound() throws {
        let pair = Pair()
        // A plaintext that opens but is not a bucket long is `malformed` (step 3), not `undecryptable`.
        let p = Data(count: 513)
        let key = try CryptoKitSeal.seal(p, to: pair.benPrekey, account: pair.ben, device: pair.benDevice)
        let opened = try Envelope.decrypt(key, prekey: pair.benPrekey, recipientAccount: pair.ben, recipientDevice: pair.benDevice)
        #expect(opened == p)
        #expect(throws: DecryptFailure.malformed) { _ = try Envelope.parse(plaintext: opened) }
        // An unsend with a wrong target_seq is `malformed` at step 4 even from an unknown sender
        // and with another member invalid.
        let bad = #"{"t":"unsend","target":"01a23e59-d788-77ed-85e7-19a7d552df44","target_seq":41,"previous":7}"#
        #expect(try pair.roundTrip(bad, class: .control, notify: .retract, retract: 40, context: FakeContext()) == .failed(.malformed))
        #expect(try pair.roundTrip(bad, class: .control, notify: .retract, retract: 41, context: FakeContext()) == .unverified)
        // An empty trailing chunk is never sealed.
        #expect(throws: AttachmentError.badLength) { _ = try AttachmentCipher.sealChunk(Data(), index: 1, final: true, key: Crypto.random32()) }
        _ = AttachmentCipher.framing(objectLength: .max)
        #expect(AttachmentCipher.chunkCount(plaintextLength: .max) > 0)
    }
}
