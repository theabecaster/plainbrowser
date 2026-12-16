import Foundation
@testable import MessagesCore
import Testing

/// The countdown members of a body (docs/research/chat-timer-plan.md §5.1, §14 T6, T25, L11, S19).
@Suite struct CountdownBodyTests {
    private let target = ID16(uuidString: "0193a2b4-1c2d-7e3f-8a9b-0c1d2e3f4a5b")!

    private func data(_ s: String) -> Data { Data(s.utf8) }

    /// §14 T6: every shape that is not an integer in 60…14,400 makes only the countdown void.
    @Test func memberShapes() {
        #expect(CountdownBody.countdown(inBody: data(#"{"t":"text","text":"I'm on","countdown":{"duration_s":600}}"#))
            == .init(durationS: 600, line: nil))
        #expect(CountdownBody.countdown(inBody: data(#"{"t":"card","url":"https://a.b","countdown":{"duration_s":60}}"#))?.durationS == 60)
        #expect(CountdownBody.countdown(inBody: data(#"{"t":"text","text":"x","countdown":{"duration_s":14400}}"#))?.durationS == 14_400)
        for bad in [
            #"{"t":"text","text":"x","countdown":{"duration_s":59}}"#,
            #"{"t":"text","text":"x","countdown":{"duration_s":14401}}"#,
            #"{"t":"text","text":"x","countdown":{"duration_s":0}}"#,
            #"{"t":"text","text":"x","countdown":{"duration_s":-600}}"#,
            #"{"t":"text","text":"x","countdown":{"duration_s":"600"}}"#,
            #"{"t":"text","text":"x","countdown":{"duration_s":null}}"#,
            #"{"t":"text","text":"x","countdown":{"duration_s":true}}"#,
            #"{"t":"text","text":"x","countdown":{}}"#,
            #"{"t":"text","text":"x","countdown":600}"#,
            #"{"t":"text","text":"x","countdown":[600]}"#,
            #"{"t":"text","text":"x","countdown":{"duration_s":600,"line":0}}"#,
            #"{"t":"text","text":"x","countdown":{"duration_s":600,"line":"9"}}"#,
            #"{"t":"media","items":[],"countdown":{"duration_s":600}}"#,
            #"{"t":"reaction","countdown":{"duration_s":600}}"#,
        ] {
            #expect(CountdownBody.countdown(inBody: data(bad)) == nil, "\(bad)")
        }
        // The text itself still parses: the member is unknown to `Body` and never makes it malformed.
        let body = try? Body.parse(data(#"{"t":"text","text":"I'm on","countdown":{"duration_s":"x"}}"#))
        #expect(body == .text(text: "I'm on", mentions: []))
    }

    /// §14 T6: a fraction anywhere is the protocol's own malformed body.
    @Test func fractionIsMalformed() {
        #expect(throws: BodyError.malformed) { _ = try Body.parse(data(#"{"t":"text","text":"x","countdown":{"duration_s":600.5}}"#)) }
    }

    /// §14 S19: a build without countdowns reads the text, its ⏱ line included.
    @Test func oldBuildReadsText() throws {
        let text = "I'm on\n⏱ 10 min"
        let body = try Body.parse(data(#"{"t":"text","text":"I'm on\n⏱ 10 min","countdown":{"duration_s":600,"line":9}}"#))
        #expect(body == .text(text: text, mentions: []))
    }

    /// §14 T25, L11: the line goes only when the countdown names its length and it starts "\n⏱".
    @Test func lineStrippedOnlyWhenMarked() {
        let (suffix, units) = CountdownBody.line("10 min")
        #expect(suffix == "\n⏱ 10 min")
        #expect(CountdownBody.display("I'm on" + suffix, line: units) == "I'm on")
        #expect(CountdownBody.display("I'm on" + suffix, line: nil) == "I'm on" + suffix)
        // An old device's edit dropped the line: the units no longer start with it.
        #expect(CountdownBody.display("I'm on, really", line: units) == "I'm on, really")
        // A user's own ⏱ line under a countdown without `line`: kept.
        #expect(CountdownBody.display("Go\n⏱ now", line: nil) == "Go\n⏱ now")
        // Longer than the text: kept.
        #expect(CountdownBody.display("Hi", line: 40) == "Hi")
        // Emoji before the line count in UTF-16, as the sender measured.
        #expect(CountdownBody.display("🎮🎮" + suffix, line: units) == "🎮🎮")
    }

    /// §14 T25: the composer reserves the line inside the 4,000-scalar limit.
    @Test func textLimitReservesLine() {
        let (suffix, _) = CountdownBody.line("1 hour")
        let room = MessagesRules.maxTextScalars - suffix.unicodeScalars.count
        let full = String(repeating: "a", count: room) + suffix
        #expect(full.unicodeScalars.count == MessagesRules.maxTextScalars)
    }

    /// §13.1: a change has one of `add_s` 300 and `cancel` true, a lowercase target, no mentions.
    @Test func changeShapes() {
        let t = target.uuidString.lowercased()
        #expect(CountdownBody.change(inBody: data(#"{"t":"text","text":"+5 min","countdown_change":{"target":"\#(t)","add_s":300}}"#)) == .extend(target: target))
        #expect(CountdownBody.change(inBody: data(#"{"t":"text","text":"x","countdown_change":{"target":"\#(t)","cancel":true}}"#)) == .cancel(target: target))
        for bad in [
            #"{"t":"text","text":"x","countdown_change":{"target":"\#(t)","add_s":600}}"#,
            #"{"t":"text","text":"x","countdown_change":{"target":"\#(t)","add_s":300,"cancel":true}}"#,
            #"{"t":"text","text":"x","countdown_change":{"target":"\#(t)"}}"#,
            #"{"t":"text","text":"x","countdown_change":{"target":"\#(t)","cancel":false}}"#,
            #"{"t":"text","text":"x","countdown_change":{"target":"\#(t)","cancel":1}}"#,
            #"{"t":"text","text":"x","countdown_change":{"target":"\#(t.uppercased())","cancel":true}}"#,
            #"{"t":"text","text":"x","mentions":[],"countdown_change":{"target":"\#(t)","cancel":true}}"#,
            #"{"t":"card","url":"https://a.b","countdown_change":{"target":"\#(t)","cancel":true}}"#,
        ] {
            #expect(CountdownBody.change(inBody: data(bad)) == nil, "\(bad)")
        }
    }

    /// §13.2: an answer only with its own emoji, never on a removal.
    @Test func answerShapes() {
        let t = target.uuidString.lowercased()
        func body(_ emoji: String, _ answer: String, remove: Bool = false) -> Data {
            data(#"{"t":"reaction","target":"\#(t)","target_author":"\#(t)","emoji":"\#(emoji)","remove":\#(remove),"answer":"\#(answer)"}"#)
        }
        #expect(CountdownBody.answer(inBody: body("👍", "in"), emoji: "👍", remove: false) == .going)
        #expect(CountdownBody.answer(inBody: body("⏳", "late"), emoji: "⏳", remove: false) == .late)
        #expect(CountdownBody.answer(inBody: body("👎", "out"), emoji: "👎", remove: false) == .out)
        #expect(CountdownBody.answer(inBody: body("❤️", "in"), emoji: "❤️", remove: false) == nil)
        #expect(CountdownBody.answer(inBody: body("👍", "late"), emoji: "👍", remove: false) == nil)
        #expect(CountdownBody.answer(inBody: body("👍", "maybe"), emoji: "👍", remove: false) == nil)
        #expect(CountdownBody.answer(inBody: body("👍", "in", remove: true), emoji: "👍", remove: true) == nil)
        // A plain reaction (no `answer` member, as an older build or a reaction menu sends it)
        // counts by its emoji: 👍 In, ⏳ Late, 👎 Can't; any other emoji is no answer (owner,
        // 2026-12-15: a reaction counts as a vote).
        func plain(_ emoji: String, remove: Bool = false) -> Data {
            data(#"{"t":"reaction","target":"\#(t)","target_author":"\#(t)","emoji":"\#(emoji)","remove":\#(remove)}"#)
        }
        #expect(CountdownBody.answer(inBody: plain("👍"), emoji: "👍", remove: false) == .going)
        #expect(CountdownBody.answer(inBody: plain("⏳"), emoji: "⏳", remove: false) == .late)
        #expect(CountdownBody.answer(inBody: plain("👎"), emoji: "👎", remove: false) == .out)
        #expect(CountdownBody.answer(inBody: plain("❤️"), emoji: "❤️", remove: false) == nil)
        #expect(CountdownBody.answer(inBody: plain("👍", remove: true), emoji: "👍", remove: true) == nil)
        // An `answer` member that is not a known answer's name counts as none, never by emoji.
        #expect(CountdownBody.answer(inBody: data(#"{"t":"reaction","target":"\#(t)","target_author":"\#(t)","emoji":"👍","remove":false,"answer":1}"#), emoji: "👍", remove: false) == nil)
        #expect(CountdownBody.answer(inBody: data(#"{"t":"reaction","target":"\#(t)","target_author":"\#(t)","emoji":"👍","remove":false,"answer":null}"#), emoji: "👍", remove: false) == nil)
    }

    /// §5.1: the key is 16 bytes of base64url, one per (conversation, sender, client id).
    /// Code review B2 #1: a body with both members starts nothing and changes nothing.
    @Test func bothMembersAreNeither() {
        let both = data(#"{"t":"text","text":"x","countdown":{"duration_s":600},"countdown_change":{"target":"0193a2b4-1c2d-7e3f-8a9b-0c1d2e3f4a5b","add_s":300}}"#)
        #expect(CountdownBody.countdown(inBody: both) == nil)
        #expect(CountdownBody.change(inBody: both) == nil)
    }

    @Test func keyIsPerMessage() {
        let a = ID16(hi: 1, lo: 2), b = ID16(hi: 3, lo: 4), c = ID16(hi: 5, lo: 6)
        let k = CountdownBody.key(conversation: a, sender: b, clientID: c)
        #expect(k.count == 22)
        #expect(k == CountdownBody.key(conversation: a, sender: b, clientID: c))
        #expect(k != CountdownBody.key(conversation: a, sender: c, clientID: b))
        #expect(k != CountdownBody.key(conversation: b, sender: a, clientID: c))
    }
}
