import BrowserCore
import Foundation
import MessagesCore
import Testing
@testable import FeatureUI

/// The fixed lines that depend on whether AI answers run (lead's ruling, 2026-12-10): with them
/// off the phone says it is Plain Team's auto-helper, never the AI; with them on, the AI's lines.
/// And the privacy question's one line (owner, 2026-12-10).
@MainActor
@Suite(.serialized) struct TeamChatLinesTests {
    typealias Recorder = TeamChatTests.Recorder

    /// A help with the small-talk groups and no lines of its own: the built-in words answer.
    nonisolated static let help = HelpBundle(
        build: 0,
        articles: TeamChatTests.help.articles,
        phrases: ["en": [
            "safety": ["hurt me"], "passOn": ["tell abe"], "problem": ["blank"], "thanks": ["thanks"],
            "who": ["who are you"], "person": ["are you a real person"], "bot": ["are you a bot"],
            "privacy": ["which company gets my questions"],
        ], "es": ["who": ["quien eres"]]],
        lines: [:]
    )

    nonisolated static func data() -> Data? { try? JSONEncoder().encode(help) }

    let facts = TeamDeviceFacts(version: "1.0", build: 7, ios: "27.2", device: "phone-large", lang: "en")
    let tests = TeamChatTests()

    func make(_ recorder: Recorder, consent: TeamConsent? = nil) async -> TeamChat {
        let chat = TeamChat(conversation: UUID(), transport: recorder, facts: facts, logURL: nil, consent: consent, helpData: { Self.data() })
        await tests.until("the first read of the trust and the kill switch") { chat.refreshes > 0 }
        return chat
    }

    /// Asks each question in turn and returns the answers, in order.
    func answers(_ chat: TeamChat, _ questions: [String]) async -> [String] {
        var out: [String] = []
        for q in questions {
            let before = chat.entries.count
            chat.ask(q)
            await tests.until("the answer to \(q)") { chat.entries.count == before + 2 && chat.entries.last?.role == .assistant }
            out.append(chat.entries.last?.text ?? "")
        }
        return out
    }

    static let identity = ["who are you", "are you a bot?", "are you a real person?"]
    static let auto = [HelpLine.whoAuto.fallback, HelpLine.botAuto.fallback, HelpLine.personAuto.fallback]
    static let ai = [HelpLine.who.fallback, HelpLine.bot.fallback, HelpLine.person.fallback]

    static func yes(_ provider: String = "openai") -> TeamConsent {
        TeamConsent(provider: provider, yes: true, cardVersion: FixedChoices.teamConsentCardVersion, epoch: 5)
    }

    @Test func noCloudAnswersOfferedSaysAutoHelper() async {
        let chat = await make(Recorder())
        #expect(await answers(chat, Self.identity) == Self.auto)
        #expect(await answers(chat, ["¿quién eres?"]) == [HelpLine.whoAuto.fallback])
    }

    @Test func offeredButNotAnsweredSaysAutoHelperAndSendsNothing() async {
        let recorder = Recorder()
        recorder.provider = "openai"
        let chat = await make(recorder)
        #expect(await answers(chat, Self.identity) == Self.auto)
        #expect(recorder.sent.isEmpty)
        #expect(!chat.entries.contains { $0.consent != nil })
    }

    @Test func noThanksSaysAutoHelper() async {
        let recorder = Recorder()
        recorder.provider = "openai"
        let chat = await make(recorder, consent: TeamConsent(provider: "openai", yes: false, cardVersion: FixedChoices.teamConsentCardVersion, epoch: 5))
        #expect(await answers(chat, Self.identity) == Self.auto)
    }

    @Test func aYesSaysTheAIThenOffInInfoSaysAutoHelper() async {
        let recorder = Recorder()
        recorder.provider = "openai"
        let chat = await make(recorder, consent: Self.yes())
        await tests.until("cloud answers on") { chat.answersWithAI }
        #expect(await answers(chat, Self.identity) == Self.ai)
        chat.setAIAnswers(false)
        #expect(await answers(chat, Self.identity) == Self.auto)
        // Small talk never leaves the phone, AI answers on or off.
        #expect(!recorder.kinds().contains("team_q"))
    }

    /// A yes to a provider the server no longer runs, or a Plain Team whose key is not the
    /// shipped one: no AI answers, so the auto-helper speaks.
    @Test func aYesThatCannotRunSaysAutoHelper() async {
        let other = Recorder()
        other.provider = "another"
        #expect(await answers(await make(other, consent: Self.yes()), Self.identity) == Self.auto)
        let untrusted = Recorder()
        untrusted.provider = "openai"
        untrusted.trusted = false
        #expect(await answers(await make(untrusted, consent: Self.yes()), Self.identity) == Self.auto)
    }

    /// "Which company gets my questions?" gets the policy line in both states, nothing else; the
    /// other lines never name the policy.
    @Test func thePrivacyQuestionGetsThePolicyLine() async {
        let off = await make(Recorder())
        #expect(await answers(off, ["Which company gets my questions?"]) == ["That's in the Privacy Policy: Settings › About."])
        let recorder = Recorder()
        recorder.provider = "openai"
        let on = await make(recorder, consent: Self.yes())
        #expect(await answers(on, ["which company gets my questions"]) == [HelpLine.privacy.fallback])
        #expect(on.entries.last?.places == [] && on.entries.last?.report == nil)
        #expect(!recorder.kinds().contains("team_q"))
        for line in HelpLine.allCases where line != .privacy { #expect(!line.fallback.contains("Privacy Policy"), "\(line)") }
    }
}
