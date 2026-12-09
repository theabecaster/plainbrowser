import BrowserCore
import Foundation
import MessagesCore
import Testing
@testable import FeatureUI

/// Plain Team's help chat (docs/research/team-friend-design.md §2.4, §4.5, §9, §10.5): every state
/// the chat can be in, against a transport that records what would leave the phone.
@MainActor
@Suite(.serialized) struct TeamChatTests {
    @MainActor
    final class Recorder: TeamChatTransport {
        var trusted = true
        var provider: String?
        var sent: [[String: Any]] = []
        var pendingIDs: Set<String> = []
        var onAnswer: (@MainActor (TeamAnswer) -> Void)?
        var failSends = false

        func isTrusted() async -> Bool { trusted }
        func assistProvider() async -> String? { provider }
        func send(_ body: Data) async throws -> String {
            if failSends { throw CancellationError() }
            sent.append((try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:])
            return UUID().uuidString.lowercased()
        }
        func pending(_ ids: [String]) async -> Set<String> { pendingIDs.intersection(ids) }
        func kinds() -> [String] { sent.compactMap { $0["t"] as? String } }
    }

    nonisolated static let help = HelpBundle(
        build: 0,
        articles: [
            HelpArticle(
                id: "autofill", title: "AutoFill", keys: ["en": ["credit card", "card", "autofill", "save my card"]], place: "settings.autofill",
                answer: ["en": "Yes, in Settings › AutoFill."], body: ["en": "Cards stay on this iPhone."]
            ),
            // Other articles, so the search's word weights are those of a real help.
            HelpArticle(id: "history", title: "History", keys: ["en": ["history", "visited"]], place: "history", answer: ["en": "More › History."],
                        body: ["en": "Pages you visited."]),
            HelpArticle(id: "reader", title: "Reader", keys: ["en": ["reader", "article"]], place: "page.reader", answer: ["en": "More › Reader."],
                        body: ["en": "The article alone."]),
            HelpArticle(id: "zoom", title: "Zoom", keys: ["en": ["zoom", "text size"]], place: "page.zoom", answer: ["en": "Site Settings › Zoom."],
                        body: ["en": "Bigger text."]),
            HelpArticle(id: "tabs", title: "Tabs", keys: ["en": ["tabs", "switcher"]], place: "tabs.switcher", answer: ["en": "Swipe up."],
                        body: ["en": "Your open pages."]),
        ],
        phrases: ["en": ["safety": ["hurt me"], "passOn": ["tell abe"], "problem": ["blank", "broken"], "thanks": ["thanks"]]],
        lines: [:]
    )

    nonisolated static func data() -> Data? { try? JSONEncoder().encode(help) }

    func make(_ recorder: Recorder) async -> TeamChat {
        let chat = TeamChat(
            conversation: UUID(), transport: recorder, facts: TeamDeviceFacts(version: "1.0", build: 7, ios: "27.2", device: "phone-large", lang: "en"),
            logURL: nil, helpData: { Self.data() }
        )
        await settle()
        return chat
    }

    func settle(_ ms: Int = 150) async { try? await Task.sleep(for: .milliseconds(ms)) }

    @Test func aHelpAnswerShowsAtOnceWithItsPlaceAndNothingLeaves() async {
        let recorder = Recorder()
        let chat = await make(recorder)
        chat.ask("can I save my credit card")
        await settle()
        #expect(chat.entries.count == 2)
        #expect(chat.entries.last?.text == "Yes, in Settings › AutoFill.")
        #expect(chat.entries.last?.places == ["settings.autofill"])
        #expect(recorder.sent.isEmpty)
        #expect(chat.label == "Automatic answers")
    }

    @Test func safetyTellAbeAndSmallTalkAreFixedLines() async {
        let recorder = Recorder()
        recorder.provider = "openai"
        let chat = await make(recorder)
        chat.ask("someone said they will hurt me")
        chat.ask("tell Abe the share sheet is slow")
        chat.ask("thanks")
        await settle()
        let answers = chat.entries.filter { $0.role == .assistant }
        #expect(answers.map(\.text) == [HelpLine.safety.fallback, HelpLine.passOn.fallback, HelpLine.thanks.fallback])
        #expect(answers[1].report?.words == "tell Abe the share sheet is slow")
        // Never to a provider, even with cloud answers offered and no answer yet: no card either.
        #expect(recorder.sent.isEmpty)
        #expect(!answers.contains { $0.consent != nil })
    }

    @Test func aProblemWithNoArticleOffersTheReportCard() async {
        let chat = await make(Recorder())
        chat.ask("the page goes blank when I rotate")
        await settle()
        let answer = chat.entries.last
        #expect(answer?.text == HelpLine.sorry.fallback)
        #expect(answer?.report?.subject == "The page goes blank when I rotate")
        #expect(answer?.reportState == .ready)
    }

    @Test func sendToAbeSendsExactlyTheCardAndSaysSentOnceTaken() async {
        let recorder = Recorder()
        let chat = await make(recorder)
        chat.ask("the page goes blank when I rotate")
        await settle()
        let card = chat.entries.last!
        chat.sendReport(entry: card.id, subject: "Blank page", words: "It goes blank on every site.")
        await settle(800)
        #expect(recorder.kinds() == ["team_report"])
        let body = recorder.sent[0]
        #expect(body["subject"] as? String == "Blank page")
        #expect(body["words"] as? String == "It goes blank on every site.")
        #expect(body["build"] as? Int == 7 && body["device"] as? String == "phone-large")
        #expect(chat.entries.first { $0.id == card.id }?.reportState == .sent)
        #expect(chat.entries.last?.text == HelpLine.sent.fallback)
        // A second tap on the same card sends nothing.
        chat.sendReport(entry: card.id, subject: "x", words: "y")
        await settle()
        #expect(recorder.sent.count == 1)
    }

    @Test func untrustedPlainTeamGetsNothing() async {
        let recorder = Recorder()
        recorder.trusted = false
        recorder.provider = "openai"
        let chat = await make(recorder)
        chat.ask("the page goes blank when I rotate")
        await settle()
        // Layer 1 still answers; no consent card while the key is not the shipped one.
        #expect(chat.entries.last?.report != nil)
        chat.sendReport(entry: chat.entries.last!.id, subject: "a", words: "b")
        await settle()
        #expect(recorder.sent.isEmpty)
        #expect(chat.entries.last?.text == HelpLine.cantReach.fallback)
    }

    @Test func fiveReportsADayThenTheLine() async {
        let recorder = Recorder()
        let chat = await make(recorder)
        for i in 0..<6 {
            chat.ask("it is broken number \(i)")
            await settle()
            chat.sendReport(entry: chat.entries.last { $0.report != nil }!.id, subject: "s\(i)", words: "w\(i)")
            await settle()
        }
        await settle(800)
        #expect(recorder.kinds().count == 5)
        #expect(chat.entries.contains { $0.text == HelpLine.tooMany.fallback })
    }

    @Test func theFirstQuestionWithCloudAnswersShowsTheConsentCardAndSendsNothing() async {
        let recorder = Recorder()
        recorder.provider = "openai"
        let chat = await make(recorder)
        chat.ask("can I save my credit card")
        await settle()
        let card = chat.entries.last
        #expect(card?.consent?.provider == "openai")
        #expect(card?.consent?.question == "can I save my credit card")
        #expect(recorder.sent.isEmpty)
    }

    @Test func noThanksAnswersFromThePhoneAndTellsPlainTeam() async {
        let recorder = Recorder()
        recorder.provider = "openai"
        let chat = await make(recorder)
        chat.ask("can I save my credit card")
        await settle()
        chat.answerConsent(false, entry: chat.entries.last!.id)
        await settle(300)
        #expect(recorder.kinds() == ["team_consent"])
        #expect(recorder.sent[0]["state"] as? String == "no")
        #expect(chat.entries.last?.text == "Yes, in Settings › AutoFill.")
        #expect(!chat.answersWithAI)
        // No card comes back by itself.
        chat.ask("can I save my credit card")
        await settle()
        #expect(chat.entries.last?.consent == nil)
        #expect(recorder.kinds() == ["team_consent"])
    }

    @Test func continueSendsTheQuestionAndTheCloudAnswerShows() async {
        let recorder = Recorder()
        recorder.provider = "openai"
        let chat = await make(recorder)
        chat.ask("can I save my credit card")
        await settle()
        chat.answerConsent(true, entry: chat.entries.last!.id)
        await settle(300)
        #expect(recorder.kinds() == ["team_consent", "team_q"])
        #expect(chat.answersWithAI)
        #expect(chat.label == "Answers with AI")
        #expect(chat.isWriting)
        let question = recorder.sent[1]
        #expect(question["provider"] as? String == "openai" && question["epoch"] as? Int == 1)
        // An answer to some other question is dropped.
        recorder.onAnswer?(TeamAnswer(inReplyTo: "someone-else", kind: "answer", text: "Nope"))
        recorder.onAnswer?(TeamAnswer(inReplyTo: question["id"] as! String, kind: "answer", text: "That's AutoFill.", place: "settings.autofill"))
        await settle()
        #expect(chat.entries.last?.text == "That's AutoFill.")
        #expect(chat.entries.last?.layer == 2)
        #expect(!chat.entries.contains { $0.text == "Nope" })
        #expect(!chat.isWriting)
    }

    @Test func aLateCloudAnswerFallsBackToThePhoneAndIsThenDropped() async {
        let recorder = Recorder()
        recorder.provider = "openai"
        let chat = await make(recorder)
        chat.ask("can I save my credit card")
        await settle()
        chat.answerConsent(true, entry: chat.entries.last!.id)
        await settle(300)
        let id = recorder.sent[1]["id"] as! String
        try? await Task.sleep(for: FixedChoices.teamCloudAnswerWait + .milliseconds(300))
        #expect(chat.entries.last?.text == "Yes, in Settings › AutoFill.")
        #expect(chat.entries.last?.layer == 1)
        recorder.onAnswer?(TeamAnswer(inReplyTo: id, kind: "answer", text: "Late"))
        await settle()
        #expect(!chat.entries.contains { $0.text == "Late" })
    }

    @Test func aiAnswersOffTellsPlainTeamToForgetAndAnswersLocally() async {
        let recorder = Recorder()
        recorder.provider = "openai"
        let chat = await make(recorder)
        chat.ask("can I save my credit card")
        await settle()
        chat.answerConsent(true, entry: chat.entries.last!.id)
        await settle(300)
        chat.setAIAnswers(false)
        await settle()
        #expect(recorder.sent.last?["state"] as? String == "off")
        #expect(recorder.sent.last?["epoch"] as? Int == 2)
        let before = recorder.sent.count
        chat.ask("can I save my credit card")
        await settle()
        #expect(recorder.sent.count == before)
        // On again: the card first, before anything is sent.
        chat.setAIAnswers(true)
        #expect(chat.entries.last?.consent?.question == "")
    }

    @Test func mergedPutsTheLogBetweenRealMessagesInTimeOrder() async {
        let chat = TeamChat(
            conversation: UUID(), transport: Recorder(), facts: TeamDeviceFacts(version: "1.0", build: 7, ios: "27.2", device: "phone-small", lang: "en"),
            logURL: nil,
            entries: [
                TeamEntry(date: Date(timeIntervalSince1970: 20), role: .me, text: "q"),
                TeamEntry(date: Date(timeIntervalSince1970: 20), role: .assistant, text: "a", places: ["settings.autofill", "nope"]),
            ],
            helpData: { nil }
        )
        let me = ChatPerson(id: UUID(), name: "Me", handle: "me")
        let team = ChatPerson(id: UUID(), name: "Plain Team", handle: "plain.team")
        let welcome = ChatMessage(id: UUID(), sender: team, isOwn: false, text: "Hi", date: Date(timeIntervalSince1970: 10))
        let reply = ChatMessage(id: UUID(), sender: team, isOwn: false, text: "Thanks", date: Date(timeIntervalSince1970: 30))
        let merged = chat.merged([welcome, reply], me: me, plainTeam: team)
        #expect(merged.map(\.text) == ["Hi", "q", "a", "Thanks"])
        #expect(merged[1].isOwn && merged[1].team?.byline == nil && merged[1].team?.isLocal == true)
        #expect(merged[2].team?.byline == .automatic)
        // An id this build does not know shows no card.
        #expect(merged[2].team?.places == [.settingsAutofill])
    }

    @Test func theDeviceLineSaysWhatGoesAndNeverTheModel() {
        let facts = TeamDeviceFacts(version: "1.0", build: 2612091530, ios: "27.2", device: "phone-small", lang: "en")
        #expect(facts.line == "Plain 1.0 (2612091530) · iOS 27.2 · iPhone, small screen · English")
        #expect(TeamDeviceFacts.deviceClass(width: 375, isPad: false) == "phone-small")
        #expect(TeamDeviceFacts.deviceClass(width: 440, isPad: false) == "phone-large")
        #expect(TeamDeviceFacts.deviceClass(width: 744, isPad: true) == "tablet")
    }

    @Test func theConsentCardNamesTheProviderAndItsDays() {
        let body = TeamWording.consentBody(provider: "openai")
        #expect(body.hasPrefix("OpenAI's AI can answer here from Plain's help."))
        #expect(body.contains("30 days"))
        #expect(TeamProviders.info("someone") == nil)
    }
}
