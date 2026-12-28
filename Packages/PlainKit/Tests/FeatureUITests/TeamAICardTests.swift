import BrowserCore
import Foundation
import MessagesCore
import Testing
@testable import FeatureUI

/// The AI card (team-ai-consent, 2026-12-20; docs/decisions.md, "Plain Team asks before its AI
/// reads"): a question waits on it until the person allows Plain's AI or picks Not Now; Not Now
/// gives the automatic answers; the folded line opens the card again after either choice (owner,
/// 2026-12-27). The
/// account's choice comes from Plain Team, so a person who already talked to it sees no card.
@MainActor
@Suite(.serialized) struct TeamAICardTests {
    typealias Recorder = TeamChatTests.Recorder
    let tests = TeamChatTests()

    /// A recorder whose Plain Team has its AI, for an account that answered `choice`.
    func recorder(_ choice: String) -> Recorder {
        let recorder = Recorder()
        recorder.provider = "openai"
        recorder.accountChoice = choice
        return recorder
    }

    func openCard(_ chat: TeamChat) -> TeamEntry? {
        chat.entries.last { $0.aiCard != nil && $0.aiCard?.answer == nil }
    }

    func questions(_ recorder: Recorder) -> [[String: Any]] { recorder.sent.filter { $0["t"] as? String == "team_q" } }

    @Test func theFirstQuestionWaitsOnTheCard() async throws {
        let recorder = recorder("none")
        let chat = await tests.make(recorder, consent: nil)
        chat.ask("Can it save my credit card?")
        await tests.until("the card") { openCard(chat) != nil }
        #expect(openCard(chat)?.aiCard?.held.count == 1)
        #expect(questions(recorder).isEmpty, "nothing went to Plain's AI")
        #expect(chat.aiChoice == nil)
        #expect(chat.label == nil, "no line under the name before a choice")
        #expect(chat.entries.contains { $0.role == .me && $0.owed == true })

        // A second question joins the open card: never two cards.
        chat.ask("And my passwords?")
        await tests.until("both wait") { openCard(chat)?.aiCard?.held.count == 2 }
        #expect(chat.entries.filter { $0.aiCard != nil }.count == 1)
    }

    @Test func allowSendsTheWaitingQuestions() async throws {
        let recorder = recorder("none")
        let chat = await tests.make(recorder, consent: nil)
        chat.ask("Can it save my credit card?")
        await tests.until("the card") { openCard(chat) != nil }
        let card = try #require(openCard(chat))
        chat.answerAICard(true, entry: card.id)
        await tests.until("the question goes to Plain's AI") { questions(recorder).count == 1 }
        #expect(chat.aiChoice == true)
        #expect(chat.label == "Answers with AI")
        #expect(chat.entries.first { $0.id == card.id }?.aiCard?.answer == .yes)
        let choice = try #require(recorder.consents.last)
        #expect(choice["state"] as? String == "yes" && choice["provider"] as? String == "auto" && choice["card_v"] as? Int == 3)
        #expect(questions(recorder)[0]["text"] as? String == "Can it save my credit card?")
    }

    @Test func notNowGivesTheAutomaticAnswer() async throws {
        let recorder = recorder("none")
        let chat = await tests.make(recorder, consent: nil)
        chat.ask("Can it save my credit card?")
        await tests.until("the card") { openCard(chat) != nil }
        chat.answerAICard(false, entry: try #require(openCard(chat)).id)
        await tests.until("the automatic answer") { chat.entries.contains { $0.text == "Yes, in Settings › AutoFill." } }
        #expect(questions(recorder).isEmpty, "nothing went to Plain's AI")
        #expect(chat.aiChoice == false)
        #expect(chat.label == "Automatic answers")
        await tests.until("the no sent") { recorder.consents.last?["state"] as? String == "no" }

        // Later questions are answered automatically too, with no card.
        let before = chat.entries.count
        chat.ask("Where is my history?")
        await tests.until("the second automatic answer") { chat.entries.count >= before + 2 && chat.entries.last?.role == .assistant }
        #expect(openCard(chat) == nil)
        #expect(questions(recorder).isEmpty)
    }

    @Test func declinedThenAllowLater() async throws {
        let recorder = recorder("none")
        let chat = await tests.make(recorder, consent: nil)
        chat.ask("Can it save my credit card?")
        await tests.until("the card") { openCard(chat) != nil }
        let card = try #require(openCard(chat))
        chat.answerAICard(false, entry: card.id)
        await tests.until("the automatic answer") { chat.entries.contains { $0.text == "Yes, in Settings › AutoFill." } }

        // A tap on "Automatic answers" opens the same card again, with nothing waiting on it.
        chat.reopenAICard(entry: card.id)
        let reopened = try #require(openCard(chat))
        #expect(reopened.id == card.id && reopened.aiCard?.held.isEmpty == true)
        chat.answerAICard(true, entry: card.id)
        #expect(chat.aiChoice == true)
        await tests.until("the yes sent") { recorder.consents.last?["state"] as? String == "yes" }
        #expect(questions(recorder).isEmpty, "the earlier question kept its automatic answer")

        chat.ask("Where is my history?")
        await tests.until("the next question goes to Plain's AI") { questions(recorder).count == 1 }

    }

    /// Allow, Not Now, Allow (owner, 2026-12-27): a tap on "Answers from Plain's AI" opens the card
    /// again; Not Now turns Plain's AI off for the account, and Allow turns it on again.
    @Test func allowedThenTurnedOffThenAllowed() async throws {
        let recorder = recorder("none")
        let chat = await tests.make(recorder, consent: nil)
        chat.ask("Can it save my credit card?")
        await tests.until("the card") { openCard(chat) != nil }
        let card = try #require(openCard(chat))
        chat.answerAICard(true, entry: card.id)
        await tests.until("the question goes to Plain's AI") { questions(recorder).count == 1 }

        chat.reopenAICard(entry: card.id)
        #expect(openCard(chat)?.id == card.id && openCard(chat)?.aiCard?.held.isEmpty == true)
        #expect(chat.aiChoice == true, "nothing changes before a choice")
        chat.answerAICard(false, entry: card.id)
        #expect(chat.aiChoice == false && chat.label == "Automatic answers")
        #expect(chat.entries.first { $0.id == card.id }?.aiCard?.answer == .no)
        await tests.until("the question that waited gets the automatic answer") { chat.entries.contains { $0.text == "Yes, in Settings › AutoFill." } }
        await tests.until("the no sent") { recorder.consents.last?["state"] as? String == "no" }
        let no = try #require(recorder.consents.last)
        #expect(no["after"] != nil, "says this build can turn it off")
        chat.ask("Where is my history?")
        await tests.until("answered") { !chat.entries.contains { $0.owed == true } }
        #expect(questions(recorder).count == 1, "nothing more went to Plain's AI")

        chat.reopenAICard(entry: card.id)
        chat.answerAICard(true, entry: card.id)
        await tests.until("the yes sent") { recorder.consents.last?["state"] as? String == "yes" }
        #expect(recorder.consents.last?["after"] as? Int == no["epoch"] as? Int, "the yes knew of the no")
        chat.ask("Where is my history?")
        await tests.until("the next question goes to Plain's AI") { questions(recorder).count == 2 }
        #expect(questions(recorder)[1]["can"] as? [String] == ["device-rows", "consent", "consent-off"])
    }

    /// Turned off with no network: kept here, and nothing goes to Plain's AI.
    @Test func turnedOffOfflineIsKept() async throws {
        let recorder = recorder("yes")
        let chat = await tests.make(recorder, consent: TeamChatTests.allowed)
        chat.ask("Can it save my credit card?")
        await tests.until("the question") { questions(recorder).count == 1 }
        recorder.offline = true
        recorder.failSends = true
        let line = try #require(chat.entries.first { $0.aiCard?.answer == .yes })
        chat.reopenAICard(entry: line.id)
        chat.answerAICard(false, entry: line.id)
        chat.ask("Where is my history?")
        await tests.until("answered offline") { !chat.entries.contains { $0.owed == true } }
        #expect(!recorder.consents.contains { $0["state"] as? String == "no" }, "it could not go")
        recorder.offline = false
        recorder.failSends = false
        chat.ask("Where is my history?")
        await tests.until("answered") { !chat.entries.contains { $0.owed == true } }
        #expect(questions(recorder).count == 1)
        // Plain Team still says the old yes: the no that never went stands and goes now, once.
        let before = recorder.consents.count
        recorder.onAnswer?(TeamAnswer(inReplyTo: "consent", kind: TeamAnswer.consentKind, text: "yes", epoch: Int.max / 2)) // from a clock ahead of this one
        recorder.onAnswer?(TeamAnswer(inReplyTo: "consent", kind: TeamAnswer.consentKind, text: "yes", epoch: 1))
        #expect(chat.aiChoice == false)
        await tests.until("the no again") { recorder.consents.count > before }
        chat.ask("Where is my history?")
        await tests.until("answered again") { !chat.entries.contains { $0.owed == true } }
        #expect(recorder.consents.count == before + 1 && recorder.consents.last?["state"] as? String == "no")
    }

    /// The card opened again stays open when Plain Team repeats the choice the phone knows.
    @Test func theSameWordDoesNotFoldTheReopenedCard() async throws {
        let recorder = recorder("yes")
        let chat = await tests.make(recorder, consent: TeamChatTests.allowed)
        chat.ask("Can it save my credit card?")
        await tests.until("the question") { questions(recorder).count == 1 }
        let line = try #require(chat.entries.first { $0.aiCard != nil })
        chat.reopenAICard(entry: line.id)
        recorder.onAnswer?(TeamAnswer(inReplyTo: "consent", kind: TeamAnswer.consentKind, text: "yes", epoch: 9))
        #expect(openCard(chat)?.id == line.id)
    }

    /// The newer of what Plain Team said and what the log holds; a no when they are as old.
    @Test func theNewerChoiceWinsWhenTheLogIsRead() {
        func choice(_ yes: Bool, _ epoch: Int) -> TeamConsent {
            TeamConsent(provider: TeamChat.autoProvider, yes: yes, cardVersion: FixedChoices.teamConsentCardVersion, epoch: epoch)
        }
        #expect(TeamChat.merged(choice(false, 9), choice(true, 5))?.yes == false)
        #expect(TeamChat.merged(choice(true, 9), choice(false, 5))?.yes == true)
        #expect(TeamChat.merged(choice(true, 5), choice(false, 5))?.yes == false)
        #expect(TeamChat.merged(nil, choice(true, 5))?.yes == true)
    }

    @Test func anAccountThatAllowedSeesNoCard() async throws {
        let recorder = recorder("yes")
        let chat = await tests.make(recorder, consent: nil)
        chat.ask("Can it save my credit card?")
        await tests.until("the question goes to Plain's AI") { questions(recorder).count == 1 }
        #expect(openCard(chat) == nil)
        #expect(recorder.consents.contains { $0["state"] as? String == "ask" })
        #expect(chat.aiChoice == true)
        // The folded line comes first, so Not Now stays one tap away (owner, 2026-12-27).
        let line = try #require(chat.entries.first { $0.aiCard?.answer == .yes })
        chat.reopenAICard(entry: line.id)
        #expect(openCard(chat)?.id == line.id)
    }

    @Test func anAccountThatDeclinedGetsAutomaticAnswersWithNoCard() async throws {
        let recorder = recorder("no")
        let chat = await tests.make(recorder, consent: nil)
        chat.ask("Can it save my credit card?")
        await tests.until("the automatic answer") { chat.entries.contains { $0.text == "Yes, in Settings › AutoFill." } }
        #expect(openCard(chat) == nil, "no card to answer")
        // The folded "Automatic answers" line comes first, so Allow stays one tap away.
        let line = try #require(chat.entries.first { $0.aiCard?.answer == .no })
        #expect(questions(recorder).isEmpty)
        chat.reopenAICard(entry: line.id)
        #expect(openCard(chat)?.id == line.id)
    }

    /// Allowed on another device after Not Now here: the declined line says so too, and opens
    /// nothing.
    @Test func aYesElsewhereTurnsTheDeclinedLine() async throws {
        let recorder = recorder("none")
        let chat = await tests.make(recorder, consent: nil)
        chat.ask("Can it save my credit card?")
        await tests.until("the card") { openCard(chat) != nil }
        let card = try #require(openCard(chat))
        chat.answerAICard(false, entry: card.id)
        await tests.until("the no queued") { chat.consent?.unsent == nil }
        recorder.onAnswer?(TeamAnswer(inReplyTo: "consent", kind: TeamAnswer.consentKind, text: "yes", epoch: Int.max / 2))
        #expect(chat.aiChoice == true)
        #expect(chat.entries.first { $0.id == card.id }?.aiCard?.answer == .yes)
    }

    /// Plain Team has no record of this phone's yes (its send failed): the yes goes again, and the
    /// question it turned back goes once more.
    @Test func aYesPlainTeamMissedGoesAgain() async throws {
        let recorder = recorder("none")
        let chat = await tests.make(recorder, consent: TeamChatTests.allowed)
        chat.ask("Can it save my credit card?")
        await tests.until("the question") { questions(recorder).count == 1 }
        let id = try #require(questions(recorder)[0]["id"] as? String)
        recorder.onAnswer?(TeamAnswer(inReplyTo: id, kind: TeamAnswer.consentKind, text: "none", epoch: 0))
        await tests.until("the yes again") { recorder.consents.contains { $0["state"] as? String == "yes" } }
        await tests.until("the question again") { questions(recorder).count == 2 }
        #expect(chat.aiChoice == true)
    }

    /// Two devices: the other one allowed while this card was open. Its card folds to the yes and
    /// its question goes.
    @Test func aYesFromAnotherDeviceFoldsTheOpenCard() async throws {
        let recorder = recorder("none")
        let chat = await tests.make(recorder, consent: nil)
        chat.ask("Can it save my credit card?")
        await tests.until("the card") { openCard(chat) != nil }
        let card = try #require(openCard(chat))
        recorder.onAnswer?(TeamAnswer(inReplyTo: "consent", kind: TeamAnswer.consentKind, text: "yes", epoch: 9))
        await tests.until("the question goes to Plain's AI") { questions(recorder).count == 1 }
        #expect(chat.entries.first { $0.id == card.id }?.aiCard?.answer == .yes)
        #expect(!recorder.consents.contains { $0["state"] as? String == "yes" }, "the other device's yes is not sent again")
    }

    /// Turned off on another device: this one hears it, its line says so and nothing more goes.
    @Test func aNoElsewhereTurnsTheLine() async throws {
        let recorder = recorder("yes")
        let chat = await tests.make(recorder, consent: nil)
        chat.ask("Can it save my credit card?")
        await tests.until("the question goes to Plain's AI") { questions(recorder).count == 1 }
        recorder.onAnswer?(TeamAnswer(inReplyTo: "consent", kind: TeamAnswer.consentKind, text: "no", epoch: 99))
        #expect(chat.aiChoice == false)
        #expect(chat.entries.contains { $0.aiCard?.answer == .no } && !chat.entries.contains { $0.aiCard?.answer == .yes })
        await tests.until("the automatic answer") { chat.entries.contains { $0.text == "Yes, in Settings › AutoFill." } }
        #expect(!recorder.consents.contains { $0["state"] as? String == "yes" }, "the old yes is not sent again")
    }

    /// News in the wrong order: a no older than the yes Plain Team already told changes nothing.
    @Test func anOlderNoAfterTheYesChangesNothing() async throws {
        let recorder = recorder("none")
        let chat = await tests.make(recorder, consent: nil)
        recorder.onAnswer?(TeamAnswer(inReplyTo: "consent", kind: TeamAnswer.consentKind, text: "yes", epoch: 300))
        recorder.onAnswer?(TeamAnswer(inReplyTo: "consent", kind: TeamAnswer.consentKind, text: "no", epoch: 200))
        #expect(chat.aiChoice == true)
        recorder.onAnswer?(TeamAnswer(inReplyTo: "consent", kind: TeamAnswer.consentKind, text: "no", epoch: 301))
        #expect(chat.aiChoice == false)
    }

    /// Someone who already talked to Plain's AI with no line in the chat: it shows when the chat opens.
    @Test func anEarlierChatShowsTheLineWhenItOpens() async throws {
        let recorder = recorder("yes")
        let chat = await tests.make(recorder, consent: TeamChatTests.allowed, entries: [TeamEntry(role: .me, text: "Where is my history?")])
        await tests.until("the line") { chat.entries.contains { $0.aiCard?.answer == .yes } }
        #expect(chat.entries.filter { $0.aiCard != nil }.count == 1)
        // A new phone with only the welcome too: nothing has to be asked first.
        let fresh = await tests.make(self.recorder("yes"), consent: nil, entries: [TeamEntry(role: .assistant, text: "Hi")])
        await tests.until("the line") { fresh.entries.contains { $0.aiCard?.answer == .yes } }
    }

    /// Offline with nothing known: the card shows at once (no wait for Plain Team's word).
    @Test func offlineTheCardShowsAtOnce() async throws {
        let recorder = recorder("none")
        recorder.offline = true
        let chat = await tests.make(recorder, consent: nil)
        let start = ContinuousClock.now
        chat.ask("Can it save my credit card?")
        await tests.until("the card") { openCard(chat) != nil }
        #expect(ContinuousClock.now - start < FixedChoices.teamConsentAskWait)
        chat.answerAICard(true, entry: try #require(openCard(chat)).id)
        #expect(chat.aiChoice == true)
        await tests.until("the question is answered") { !chat.entries.contains { $0.owed == true } }
    }

    @Test func theCardSpeaksSpanishToASpanishQuestion() async throws {
        let words = TeamWording.aiCard(lang: "es")
        #expect(words.title == "¿Responder con la IA de Plain?")
        #expect(words.notNow == "Ahora no" && words.allow == "Permitir")
        #expect(words.on == "Respuestas de la IA de Plain" && words.off == "Respuestas automáticas")
        let english = TeamWording.aiCard(lang: "en")
        #expect(english.title == "Answer with Plain's AI?")
        #expect(english.body == "Your messages here go to Plain's AI so it can answer.")
        #expect(words.body == "Tus mensajes aquí van a la IA de Plain para que responda.")
        #expect(TeamWording.deviceNote(lang: "en") == "Goes to Plain's AI for today's answers.")
        #expect(TeamWording.deviceNote(lang: "es") == "Va a la IA de Plain para las respuestas de hoy.")
        #expect(english.notNow == "Not Now" && english.allow == "Allow" && english.link == "Privacy Policy")
        #expect(english.on == "Answers from Plain's AI" && english.off == "Automatic answers")
        for text in [english.title, english.body, english.on, english.off, words.title, words.body] {
            #expect(!text.localizedCaseInsensitiveContains("provider"))
        }
    }
}
