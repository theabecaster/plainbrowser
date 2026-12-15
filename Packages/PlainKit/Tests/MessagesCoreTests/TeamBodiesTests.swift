import Foundation
@testable import MessagesCore
import Testing

/// Plain Team's wire shapes (docs/research/team-friend-design.md §18).
@Suite struct TeamBodiesTests {
    @Test func aTextsTeamMarkReads() {
        let body = Data(#"{"t":"text","text":"Hi","team":{"v":1,"by":"owner","kind":"reply","place":"settings.autofill","in_reply_to":"r1"}}"#.utf8)
        let mark = TeamMark.of(textBody: body)
        #expect(mark == TeamMark(by: .owner, kind: .reply, place: "settings.autofill", inReplyTo: "r1"))
        // The text itself still reads as any text.
        #expect((try? Body.parse(body)) == .text(text: "Hi", mentions: []))
    }

    @Test func aBadMarkIsIgnoredNeverMalformed() {
        for team in [#""x""#, #"{"v":2,"by":"owner","kind":"reply"}"#, #"{"v":1,"by":"someone","kind":"reply"}"#, #"{"v":1,"by":"owner"}"#] {
            let body = Data(#"{"t":"text","text":"Hi","team":\#(team)}"#.utf8)
            #expect(TeamMark.of(textBody: body) == nil)
            #expect((try? Body.parse(body)) != nil)
        }
        #expect(TeamMark.of(textBody: Data(#"{"t":"text","text":"Hi"}"#.utf8)) == nil)
    }

    @Test func anAnswerReadsAndIsBounded() {
        let ok = Data(#"{"t":"team_a","v":1,"in_reply_to":"q1","kind":"answer","text":"That's Settings › AutoFill.","place":"settings.autofill"}"#.utf8)
        #expect(TeamAnswer.parse(ok) == TeamAnswer(inReplyTo: "q1", kind: "answer", text: "That's Settings › AutoFill.", place: "settings.autofill"))
        let long = String(repeating: "a", count: 1001)
        #expect(TeamAnswer.parse(Data(#"{"t":"team_a","v":1,"in_reply_to":"q1","kind":"answer","text":"\#(long)"}"#.utf8)) == nil)
        #expect(TeamAnswer.parse(Data(#"{"t":"text","v":1,"in_reply_to":"q1","kind":"answer","text":"x"}"#.utf8)) == nil)
        #expect(Body.parse2(ok) == .unknown(kind: "team_a"))
    }

    @Test func onlyTheServersTrueMarksAnAnswerAsAI() {
        func ai(_ member: String) -> Bool? {
            TeamAnswer.parse(Data(#"{"t":"team_a","v":1,"in_reply_to":"q1","kind":"answer","text":"x"\#(member)}"#.utf8))?.ai
        }
        #expect(ai(#","ai":true"#) == true)
        #expect(ai("") == false)
        #expect(ai(#","ai":false"#) == false)
        #expect(ai(#","ai":"true""#) == false)
        #expect(ai(#","ai":1"#) == false)
    }

    @Test func theReportCarriesExactlyWhatTheCardShows() throws {
        let report = TeamReport(
            id: "r1", subject: "Blank page\u{0007} after rotating", words: String(repeating: "w", count: 2100), version: "1.0", build: 2612091530,
            ios: "27.2", device: "phone-large", lang: "en"
        )
        let data = TeamBodies.report(report, subjectMax: 80, wordsMax: 2000)
        let o = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(Set(o.keys) == ["t", "v", "id", "subject", "words", "version", "build", "ios", "device", "lang", "contact"])
        #expect(o["t"] as? String == "team_report")
        #expect(o["subject"] as? String == "Blank page after rotating")
        #expect((o["words"] as? String)?.count == 2000)
        #expect(o["contact"] as? Bool == true)
    }

    @Test func questionAndConsentShapes() throws {
        let q = try #require(try JSONSerialization.jsonObject(with: TeamBodies.question(
            id: "q1", text: "how do I", build: 5, lang: "en", provider: "openai", epoch: 2, expires: 100, max: 500
        )) as? [String: Any])
        #expect(q["t"] as? String == "team_q" && q["epoch"] as? Int == 2 && q["expires"] as? Int == 100)
        let c = try #require(try JSONSerialization.jsonObject(with: TeamBodies.consent(provider: "openai", cardVersion: 1, state: .off, epoch: 3))
            as? [String: Any])
        #expect(c["t"] as? String == "team_consent" && c["state"] as? String == "off" && c["card_v"] as? Int == 1)
    }

    // Device details on request (docs/research/team-assistant-next.md §2).

    @Test func aDeviceAskReadsOnlyWithAReasonTheAppKnows() {
        func parse(_ members: String) -> TeamAnswer? {
            TeamAnswer.parse(Data(#"{"t":"team_a","v":1,"in_reply_to":"q1","text":"Can I see these details?"\#(members)}"#.utf8))
        }
        for reason in TeamDeviceReason.allCases {
            #expect(parse(#","kind":"device","reason":"\#(reason.rawValue)""#)?.reason == reason)
        }
        // A device ask with no reason, or one the app does not know, is no answer at all.
        #expect(parse(#","kind":"device""#) == nil)
        #expect(parse(#","kind":"device","reason":"imei""#) == nil)
        // Another kind never carries a reason, whatever the server put there.
        #expect(parse(#","kind":"answer","reason":"version""#)?.reason == nil)
        // The ask is a fixed line: the AI byline needs the server's word, as for any answer.
        #expect(parse(#","kind":"device","reason":"screen""#)?.ai == false)
    }

    @Test func shareSendsExactlyTheDetailsAndNotNowOnlyTheChoice() throws {
        let details = TeamDeviceDetails(version: "1.3", build: 2612101200, ios: "27.2", model: "iPhone 17 Pro", device: "phone-large", lang: "es")
        #expect(details.rows == ["Plain 1.3 (2612101200)", "iOS 27.2", "iPhone 17 Pro", "Spanish"])
        let shared = try #require(try JSONSerialization.jsonObject(with: TeamBodies.device(details, inReplyTo: "q1")) as? [String: Any])
        // The card's rows and nothing else: the kind of device is not one (policy, Plain Team).
        #expect(Set(shared.keys) == ["t", "v", "in_reply_to", "version", "build", "ios", "model", "lang"])
        #expect(shared["t"] as? String == "team_device" && shared["v"] as? Int == 1 && shared["in_reply_to"] as? String == "q1")
        #expect(shared["version"] as? String == "1.3" && shared["build"] as? Int == 2612101200 && shared["ios"] as? String == "27.2")
        #expect(shared["model"] as? String == "iPhone 17 Pro" && shared["device"] == nil && shared["lang"] as? String == "es")
        let declined = try #require(try JSONSerialization.jsonObject(with: TeamBodies.deviceDeclined(inReplyTo: "q1")) as? [String: Any])
        #expect(Set(declined.keys) == ["t", "v", "in_reply_to", "declined"])
        #expect(declined["declined"] as? Bool == true)
    }

    @Test func aQuestionSaysWhichCardsTheBuildCanShow() throws {
        let with = try #require(try JSONSerialization.jsonObject(with: TeamBodies.question(
            id: "q1", text: "x", build: 5, lang: "en", provider: "openai", epoch: 2, expires: 100, max: 500, can: ["device"]
        )) as? [String: Any])
        #expect(with["can"] as? [String] == ["device"])
        let without = try #require(try JSONSerialization.jsonObject(with: TeamBodies.question(
            id: "q1", text: "x", build: 5, lang: "en", provider: "openai", epoch: 2, expires: 100, max: 500
        )) as? [String: Any])
        #expect(without["can"] == nil)
    }

    @Test func theModelIsItsNameOrTheIdentifierItself() {
        #expect(TeamDeviceModels.name(for: "iPhone18,1") == "iPhone 17 Pro")
        #expect(TeamDeviceModels.name(for: "iPhone19,4") == "iPhone Duo")
        #expect(TeamDeviceModels.name(for: "iPad16,2") == "iPad mini (A17 Pro)")
        // Unknown: shown as it is, never a guess.
        #expect(TeamDeviceModels.name(for: "iPhone99,9") == "iPhone99,9")
        // The simulator stands for a device; on hardware, the machine's own name.
        #expect(TeamDeviceModels.currentIdentifier(environment: ["SIMULATOR_MODEL_IDENTIFIER": "iPhone18,3"]) == "iPhone18,3")
        #expect(!TeamDeviceModels.currentIdentifier(environment: [:]).isEmpty)
        // Every name is the closed list Plain Team's server checks against: no identifier-like name.
        #expect(TeamDeviceModels.names.values.allSatisfy { !$0.contains(",") && !$0.isEmpty })
        #expect(TeamDeviceModels.names.keys.allSatisfy { $0.wholeMatch(of: /(iPhone|iPad)\d{1,2},\d{1,2}/) != nil })
    }
}

private extension Body {
    static func parse2(_ data: Data) -> Body? { try? Body.parse(data) }
}
