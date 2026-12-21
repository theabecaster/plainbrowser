import BrowserCore
import Foundation
import MessagesCore
import Testing
@testable import FeatureUI

/// Who answers the identity and privacy questions (owner, 2026-12-17: "just have it be AI"): the
/// AI, never a line of the phone's own; with no AI to reach, the unavailable line, never the
/// auto-helper's words.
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

    func make(_ recorder: Recorder) async -> TeamChat { await make(recorder, consent: TeamChatTests.allowed) }

    func make(_ recorder: Recorder, consent: TeamConsent?) async -> TeamChat {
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

    /// Identity, small talk and the privacy question go to the AI, as any question does.
    @Test func identityAndPrivacyQuestionsGoToTheAI() async {
        let recorder = Recorder()
        recorder.provider = "openai"
        let chat = await make(recorder)
        for (n, q) in (Self.identity + ["which company gets my questions"]).enumerated() {
            chat.ask(q)
            await tests.until("question \(n) sent") { recorder.kinds().count == n + 1 }
        }
        #expect(Set(recorder.kinds()) == ["team_q"])
    }

    /// No AI to reach: the unavailable line, never the auto-helper's identity lines.
    @Test func withNoAITheIdentityQuestionsGetTheUnavailableLine() async {
        let chat = await make(Recorder())
        let lines = await answers(chat, Self.identity + ["¿quién eres?"])
        #expect(lines.allSatisfy { $0 == HelpLine.unavailable.fallback }, "\(lines)")
        #expect(!lines.contains { $0.contains("auto-helper") })
    }

    /// Not trusted: no AI and nothing offered; the line says it cannot be reached safely.
    @Test func anUntrustedPlainTeamSaysItCannotBeReached() async {
        let untrusted = Recorder()
        untrusted.provider = "openai"
        untrusted.trusted = false
        #expect(await answers(await make(untrusted), Self.identity) == Array(repeating: HelpLine.cantReach.fallback, count: 3))
        #expect(untrusted.sent.isEmpty)
    }

    /// No line of the chat's own names the policy but the privacy one.
    @Test func onlyThePrivacyLineNamesThePolicy() {
        for line in HelpLine.allCases where line != .privacy { #expect(!line.fallback.contains("Privacy Policy"), "\(line)") }
    }
}
