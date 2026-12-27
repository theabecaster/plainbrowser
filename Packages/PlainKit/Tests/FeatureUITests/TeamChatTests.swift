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
        var refusedIDs: Set<String> = []
        var sentIDs: [String] = []
        var onAnswer: (@MainActor (TeamAnswer) -> Void)?
        /// The account's AI choice as Plain Team keeps it (team-ai-consent): an ask hears it, and a
        /// choice sent is kept. "yes" by default, as for a person who already talked to Plain Team.
        var accountChoice = "yes"
        /// Every `team_consent` sent, apart from `sent` (which holds the rest, in order).
        var consents: [[String: Any]] = []
        var failSends = false
        var blocked = false
        func isBlocked() -> Bool { blocked }
        /// No network. Unset, a recorder with no `provider` plays a Plain Team whose AI cannot be
        /// reached, so a question gets the phone's line at once, as with no network; set
        /// `provider` for the AI.
        var offline: Bool?
        func isOffline() -> Bool { offline ?? (provider == nil) }
        /// Every report reads as still on its way (the test decides its fate once it has seen it).
        var holdsAll = false
        /// Ids the outbox never got (the app ended between choosing one and queuing it).
        var unknownIDs: Set<String> = []

        /// The key's read waits until `releaseTrust()` (a slow server).
        var holdsTrust = false
        private(set) var trustWaiters: [CheckedContinuation<Void, Never>] = []

        func isTrusted() async -> Bool {
            if holdsTrust { await withCheckedContinuation { trustWaiters.append($0) } }
            return trusted
        }

        func releaseTrust() {
            holdsTrust = false
            let waiting = trustWaiters
            trustWaiters = []
            for waiter in waiting { waiter.resume() }
        }
        func assistOffer() async -> TeamAssistOffer? {
            return TeamAssistOffer(assist: provider == nil ? "articles" : "on", provider: provider)
        }
        /// Sends wait until `releaseSends()`; looks at the outbox wait until `releaseStates()`,
        /// answering as the outbox was when they were asked.
        var holdsSends = false
        var holdsStates = false
        private(set) var sendWaiters: [CheckedContinuation<Void, Never>] = []
        private(set) var stateWaiters: [CheckedContinuation<Void, Never>] = []
        /// An id not sent yet is not in the outbox (as the server reads it).
        var missingUntilSent = false

        func releaseSends() {
            holdsSends = false
            let waiting = sendWaiters
            sendWaiters = []
            for waiter in waiting { waiter.resume() }
        }

        func releaseStates() {
            holdsStates = false
            let waiting = stateWaiters
            stateWaiters = []
            for waiter in waiting { waiter.resume() }
        }

        /// Questions to the cloud wait until `releaseSends()` (everything else goes).
        var holdsQuestions = false

        func send(_ body: Data, clientID: String?, stillWanted: @escaping @MainActor () -> Bool) async throws -> String {
            let kind = (try? JSONSerialization.jsonObject(with: body) as? [String: Any])?["t"] as? String
            if holdsSends || (holdsQuestions && kind == "team_q") { await withCheckedContinuation { sendWaiters.append($0) } }
            if failSends || !stillWanted() { throw CancellationError() }
            let object = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
            if kind == "team_consent" {
                consents.append(object)
                if object["state"] as? String == "ask" {
                    let choice = accountChoice
                    Task { @MainActor in self.onAnswer?(TeamAnswer(inReplyTo: "consent", kind: TeamAnswer.consentKind, text: choice, epoch: 1)) }
                } else if let state = object["state"] as? String {
                    accountChoice = state
                }
                return clientID ?? UUID().uuidString.lowercased()
            }
            sent.append(object)
            let id = clientID ?? UUID().uuidString.lowercased()
            sentIDs.append(id)
            return id
        }
        func states(_ ids: [String]) async -> [String: TeamSendState] {
            let known = ids.filter { !unknownIDs.contains($0) && (!missingUntilSent || sentIDs.contains($0)) }
            let answer = Dictionary(uniqueKeysWithValues: known.map {
                ($0, holdsAll || pendingIDs.contains($0) ? TeamSendState.pending : refusedIDs.contains($0) ? .refused : .taken)
            })
            if holdsStates { await withCheckedContinuation { stateWaiters.append($0) } }
            return answer
        }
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

    /// The person allowed Plain's AI on the card (team-ai-consent): the chat these tests start with.
    static let allowed = TeamConsent(provider: TeamChat.autoProvider, yes: true, cardVersion: FixedChoices.teamConsentCardVersion, epoch: 1)

    func make(_ recorder: Recorder) async -> TeamChat { await make(recorder, consent: Self.allowed) }

    func make(_ recorder: Recorder, consent: TeamConsent?, entries: [TeamEntry] = []) async -> TeamChat {
        let chat = TeamChat(
            conversation: UUID(), transport: recorder, facts: TeamDeviceFacts(version: "1.0", build: 7, ios: "27.2", device: "phone-large", lang: "en"),
            logURL: nil, entries: entries, consent: consent, helpData: { Self.data() }
        )
        await until("the first read of the trust and the kill switch") { chat.refreshes > 0 }
        return chat
    }

    /// Waits until `condition` holds, and fails naming `what` when it never does. The deadline
    /// (30 s) guards against a hang; a pass returns as soon as the condition holds.
    func until(_ what: String, sourceLocation: SourceLocation = #_sourceLocation, _ condition: () -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(30)
        while !condition() {
            guard ContinuousClock.now < deadline else {
                Issue.record("never: \(what)", sourceLocation: sourceLocation)
                return
            }
            // The poll's interval: the file's one sleep, never a guess at how long a step takes.
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    /// The chat's last entry is an answer (not the question just asked).
    func answered(_ chat: TeamChat) -> Bool { chat.said.last?.role == .assistant }

    /// With no AI to answer (no offer here), the phone gives no help answer of its own: the
    /// unavailable line with Send to the Team, and nothing leaves (owner, 2026-12-17).
    @Test func withNoAIAQuestionGetsTheUnavailableLineAndTheCard() async {
        let recorder = Recorder()
        let chat = await make(recorder)
        chat.ask("can I save my credit card")
        await until("the answer") { answered(chat) }
        #expect(chat.said.count == 2)
        #expect(chat.entries.last?.text == HelpLine.unavailable.fallback)
        #expect(chat.entries.last?.places == [])
        #expect(chat.entries.last?.report?.words == "can I save my credit card")
        #expect(recorder.sent.isEmpty)
        // The header says who answers whenever Plain Team can be reached safely.
        #expect(chat.label == "Answers with AI")
    }

    /// The unavailable and blocked lines are status lines, not answers: no caption under them
    /// (owner, 2026-12-17). The bot's own unavailable line too; an AI answer keeps "AI".
    @Test func statusLinesHaveNoCaptionAndAIAnswersKeepTheirs() async {
        let me = ChatPerson(id: UUID(), name: "Me", handle: "me")
        let recorder = Recorder()
        let chat = await make(recorder)
        chat.ask("can I save my credit card")
        await until("the unavailable line") { chat.entries.last?.text == HelpLine.unavailable.fallback }
        let unavailable = chat.entries.last!.id
        #expect(chat.merged([], me: me, plainTeam: nil).first { $0.id == unavailable }?.team?.byline == nil)
        recorder.blocked = true
        chat.ask("why is the page blank")
        await until("the blocked line") { chat.entries.last?.text == HelpLine.blocked.fallback }
        let blocked = chat.entries.last!.id
        #expect(chat.merged([], me: me, plainTeam: nil).first { $0.id == blocked }?.team?.byline == nil)

        let ai = Recorder()
        ai.provider = "openai"
        let online = await make(ai)
        online.ask("can I save my credit card")
        await until("the first question sent") { ai.sent.count == 1 }
        ai.onAnswer?(TeamAnswer(inReplyTo: ai.sent[0]["id"] as! String, kind: "answer", text: "That's AutoFill.", ai: true))
        online.ask("why is the page blank")
        await until("the second question sent") { ai.sent.count == 2 }
        ai.onAnswer?(TeamAnswer(inReplyTo: ai.sent[1]["id"] as! String, kind: "fixed", text: HelpLine.unavailable.fallback, offer: "report"))
        let shown = online.merged([], me: me, plainTeam: nil)
        #expect(shown.first { $0.text == "That's AutoFill." }?.team?.byline == .ai)
        #expect(shown.first { $0.text == HelpLine.unavailable.fallback }?.team?.byline == nil, "the bot's unavailable line")
        #expect(shown.first { $0.text == HelpLine.unavailable.fallback }?.team?.report != nil, "with Send to the Team")
    }

    @Test func safetyAndTellTheTeamAreFixedLines() async {
        let recorder = Recorder()
        recorder.provider = "openai"
        let chat = await make(recorder)
        chat.ask("someone said they will hurt me")
        chat.ask("tell Abe the share sheet is slow")
        await until("two answers") { chat.said.filter { $0.role == .assistant }.count == 2 }
        // Each is decided off the main thread: under load they may land in any order.
        let answers = chat.said.filter { $0.role == .assistant }
        #expect(Set(answers.map(\.text)) == [HelpLine.safety.fallback, HelpLine.passOn.fallback])
        #expect(answers.first { $0.text == HelpLine.passOn.fallback }?.report?.words == "tell Abe the share sheet is slow")
        // Never to the AI, even with it offered: no consent word, no question.
        #expect(recorder.sent.isEmpty)
    }

    @Test func aProblemWithNoAIOffersTheReportCard() async {
        let chat = await make(Recorder())
        chat.ask("the page goes blank when I rotate")
        await until("the answer") { answered(chat) }
        let answer = chat.entries.last
        #expect(answer?.text == HelpLine.unavailable.fallback)
        #expect(answer?.report?.subject == "The page goes blank when I rotate")
        #expect(answer?.reportState == .ready)
    }

    @Test func sendToAbeSendsExactlyTheCardAndSaysSentOnceTaken() async {
        let recorder = Recorder()
        let chat = await make(recorder)
        chat.ask("the page goes blank when I rotate")
        await until("the report card") { chat.entries.last?.report != nil }
        let card = chat.entries.last!
        chat.sendReport(entry: card.id, subject: "Blank page", words: "It goes blank on every site.")
        await until("the card says sent") { chat.entries.first { $0.id == card.id }?.reportState == .sent }
        #expect(recorder.kinds() == ["team_report"])
        // Its outbox id is one the sealer takes (time-ordered): a random UUID never left the phone.
        #expect(ID16(uuidString: recorder.sentIDs[0]).flatMap(Identifiers.clientIDTimestamp) != nil, "a time-ordered client id")
        let body = recorder.sent[0]
        #expect(body["subject"] as? String == "Blank page")
        #expect(body["words"] as? String == "It goes blank on every site.")
        #expect(body["build"] as? Int == 7 && body["device"] as? String == "phone-large")
        #expect(chat.entries.first { $0.id == card.id }?.reportState == .sent)
        #expect(chat.entries.last?.text == HelpLine.sent.fallback)
        // A second tap on the same card sends nothing (refused before anything is queued).
        chat.sendReport(entry: card.id, subject: "x", words: "y")
        #expect(recorder.sent.count == 1)
    }

    /// A Send to Abe that does not go says so on its card and can be tried again; never a silent
    /// Ready (dry pass 2, 2026-12-16: the card sat at Ready, nothing said). Both ways it can fail:
    /// the phone could not queue it, or the server refused it.
    @Test func aReportThatDoesNotGoSaysSoAndCanBeTriedAgain() async {
        let recorder = Recorder()
        let chat = await make(recorder)
        chat.ask("the page goes blank when I rotate")
        await until("the report card") { chat.entries.last?.report != nil }
        let card = chat.entries.last!
        func entry() -> TeamEntry? { chat.entries.first { $0.id == card.id } }
        func mark() -> ChatTeamMark? { chat.merged([], me: ChatPerson(id: UUID(), name: "Me", handle: "me"), plainTeam: nil).first { $0.id == card.id }?.team }
        #expect(mark()?.reportFailed == false, "a new card has not failed")

        // The phone could not queue it.
        recorder.failSends = true
        #expect(chat.sendReport(entry: card.id, subject: "a", words: "b"))
        await until("ready again") { entry()?.reportState == .ready }
        #expect(entry()?.reportFailed == true)
        #expect(mark()?.reportFailed == true, "the card says Couldn't send, with Try Again")

        // Try Again: it goes, and the failure is gone.
        recorder.failSends = false
        recorder.holdsAll = true
        #expect(chat.sendReport(entry: card.id, subject: "a", words: "b"))
        #expect(mark()?.reportFailed == false, "sending again: no failure shown")
        await until("queued") { !recorder.sentIDs.isEmpty }

        // The server refused it.
        recorder.refusedIDs = Set(recorder.sentIDs)
        recorder.holdsAll = false
        await until("refused, ready again") { entry()?.reportState == .ready }
        #expect(mark()?.reportFailed == true, "a refused send says so too")
    }

    /// A subject made from the words follows the words when only they are edited: it is never
    /// shown as the person's own, and keeps nothing they removed (Codex, 2026-12-16).
    @Test func aMadeSubjectFollowsEditedWords() async {
        let recorder = Recorder()
        let chat = await make(recorder)
        chat.ask("the page goes blank when I rotate")
        await until("the report card") { chat.entries.last?.report != nil }
        let card = chat.entries.last!
        let made = card.report!.subject
        chat.sendReport(entry: card.id, subject: made, words: "Video stops when I lock the phone.")
        await until("sent") { !recorder.sent.isEmpty }
        #expect(recorder.sent[0]["subject"] as? String == TeamReportDraft.subject(from: "Video stops when I lock the phone."))
        #expect(chat.entries.first { $0.id == card.id }?.report?.showsSubject == false)
    }

    /// Blocked, Plain Team is as offline (lead, 2026-12-16): with the AI offered, a question gets
    /// the blocked line and nothing is sent (no consent word, no question, no log), and
    /// "tell Abe" offers no Send to Abe.
    @Test func aBlockedPlainTeamGetsNothing() async {
        let recorder = Recorder()
        recorder.provider = "openai"
        recorder.blocked = true
        let chat = await make(recorder)
        chat.ask("why does a site look different in reader view than on my laptop")
        await until("the answer") { answered(chat) }
        #expect(chat.entries.last?.text == HelpLine.blocked.fallback, "no AI while blocked")
        chat.ask("tell Abe the share sheet is slow")
        await until("the answer") { answered(chat) }
        #expect(chat.merged([], me: ChatPerson(id: UUID(), name: "Me", handle: "me"), plainTeam: nil).allSatisfy { $0.team?.report == nil },
                "no Send to Abe offered")
        #expect(chat.entries.last?.text == HelpLine.blocked.fallback, "it says how to send it: unblock")
        #expect(recorder.sent.isEmpty, "nothing sent while blocked")
    }

    /// An offer of Send to Abe shown before a block says the blocked line once the block lands,
    /// with no card; unblocked, the offer is back as it was.
    @Test func aBlockLandingOnAnOfferSaysHowToSendIt() async {
        let recorder = Recorder()
        let chat = await make(recorder)
        chat.ask("tell Abe the share sheet is slow")
        await until("the report card") { chat.entries.last?.report != nil }
        let card = chat.entries.last!
        let me = ChatPerson(id: UUID(), name: "Me", handle: "me")
        func shown() -> ChatMessage? { chat.merged([], me: me, plainTeam: nil).first { $0.id == card.id } }
        #expect(shown()?.team?.report != nil)
        recorder.blocked = true
        #expect(shown()?.team?.report == nil, "no card while blocked")
        #expect(shown()?.text == HelpLine.blocked.fallback, "the blocked line, not \"tap Send to Abe\"")
        recorder.blocked = false
        #expect(shown()?.team?.report != nil, "unblocked: the offer is back")
        #expect(shown()?.text == card.text)
    }

    /// The report card shows the message once, as its quote: a subject made from the words is
    /// their cut first words, so it is not shown over them; one the person wrote is.
    @Test func theReportCardShowsTheMessageOnce() {
        let made = TeamReportDraft(subject: TeamReportDraft.subject(from: "Tell Abe the E2E 1319 report needs a reply"),
                                   words: "Tell Abe the E2E 1319 report needs a reply")
        #expect(!made.showsSubject)
        #expect(TeamReportDraft(subject: "Blank page", words: "It goes blank on every site.").showsSubject)
        // Past eight words the made subject is cut, but a subject that is the words themselves,
        // case and punctuation aside, is still the same words twice: the quote alone shows.
        #expect(!TeamReportDraft(subject: "The page goes blank when I rotate my phone",
                                 words: "the page goes blank when I rotate my phone").showsSubject)
        #expect(!TeamReportDraft(subject: "Tabs vanish, after a restart!", words: "tabs vanish after a restart").showsSubject)
        #expect(!TeamReportDraft(subject: "Don't load pictures", words: "dont load pictures").showsSubject)
        #expect(TeamReportDraft(subject: "The page goes blank when I rotate",
                                words: "the page goes blank when I rotate my phone").showsSubject, "a subject the person cut shows")
    }

    @Test func untrustedPlainTeamGetsNothing() async {
        let recorder = Recorder()
        recorder.trusted = false
        recorder.provider = "openai"
        let chat = await make(recorder)
        chat.ask("the page goes blank when I rotate")
        await until("the answer") { answered(chat) }
        // Nothing goes to the AI while the key is not the shipped one, and no Send to the Team
        // is offered (lead, 2026-12-16: nothing that cannot work is offered).
        #expect(chat.entries.last?.report == nil)
        #expect(chat.entries.last?.text == HelpLine.cantReach.fallback)
        #expect(recorder.sent.isEmpty)
    }

    @Test func refusedReportsDoNotUseUpTheDaysFive() async {
        let recorder = Recorder()
        let chat = await make(recorder)
        chat.ask("the page goes blank when I rotate")
        await until("the report card") { chat.entries.last?.report != nil }
        let card = chat.entries.last!
        // Refused five times: each try gives its place back.
        for i in 0..<5 {
            recorder.holdsAll = true
            chat.sendReport(entry: card.id, subject: "a", words: "b")
            await until("try \(i) queued") { recorder.sentIDs.count == i + 1 }
            recorder.refusedIDs = Set(recorder.sentIDs)
            recorder.holdsAll = false
            await until("try \(i) ready again") { chat.entries.first { $0.id == card.id }?.reportState == .ready }
        }
        // The sixth goes, and is taken.
        recorder.refusedIDs = []
        #expect(chat.sendReport(entry: card.id, subject: "a", words: "b"))
        await until("taken") { chat.entries.first { $0.id == card.id }?.reportState == .sent }
        #expect(!chat.entries.contains { $0.text == HelpLine.tooMany.fallback })
    }

    @Test func aReportSentWhileAnotherIsLookedAtIsFollowedToSent() async {
        let recorder = Recorder()
        let chat = await make(recorder)
        chat.ask("the page goes blank when I rotate")
        await until("the first report card") { chat.entries.last?.report != nil }
        let first = chat.entries.last!
        recorder.holdsAll = true
        chat.sendReport(entry: first.id, subject: "a", words: "b")
        await until("the first queued") { recorder.sentIDs.count == 1 }
        // The next look finds the first taken, and waits.
        recorder.holdsAll = false
        recorder.holdsStates = true
        await until("a look on its way") { recorder.stateWaiters.count == 1 }
        // A second report goes meanwhile: the look on its way never asked about it.
        chat.ask("it is broken again")
        await until("the second report card") { chat.entries.last?.report != nil && chat.entries.last?.id != first.id }
        let second = chat.entries.last!
        #expect(chat.sendReport(entry: second.id, subject: "c", words: "d"))
        await until("the second queued") { recorder.sentIDs.count == 2 }
        recorder.releaseStates()
        await until("both sent") {
            chat.entries.first { $0.id == first.id }?.reportState == .sent && chat.entries.first { $0.id == second.id }?.reportState == .sent
        }
    }

    @Test func aLookFromBeforeTheReportWasQueuedNeverResetsIt() async {
        let recorder = Recorder()
        let chat = await make(recorder)
        var failures = 0
        chat.onReportSettled = { if !$0 { failures += 1 } }
        chat.ask("the page goes blank when I rotate")
        await until("the report card") { chat.entries.last?.report != nil }
        let card = chat.entries.last!
        recorder.missingUntilSent = true
        recorder.holdsSends = true
        chat.sendReport(entry: card.id, subject: "a", words: "b")
        await until("its send on its way") { recorder.sendWaiters.count == 1 }
        // A look at the outbox before the send lands: not there yet.
        recorder.holdsStates = true
        Task { await chat.refresh() }
        await until("the look on its way") { recorder.stateWaiters.count == 1 }
        recorder.releaseSends()
        await until("queued") { recorder.sentIDs.count == 1 }
        // Queuing it again now would fail: the stale "not there" must not lead to it.
        recorder.failSends = true
        recorder.releaseStates()
        await until("sent") { chat.entries.first { $0.id == card.id }?.reportState == .sent }
        #expect(failures == 0)
        #expect(recorder.sentIDs.count == 1)
    }

    @Test func aReportOnItsWayOutlivesTheLogsLimit() async {
        let recorder = Recorder()
        let limit = FixedChoices.teamHelpLogLimit
        // The oldest entry is a report; the log is one short of full.
        let report = TeamEntry(date: Date(timeIntervalSince1970: 1), role: .assistant, text: "r", report: TeamReportDraft(subject: "s", words: "w"))
        let filler = (0..<(limit - 1)).map { TeamEntry(date: Date(timeIntervalSince1970: 2 + Double($0)), role: .me, text: "f\($0)") }
        let chat = TeamChat(
            conversation: UUID(), transport: recorder, facts: TeamDeviceFacts(version: "1.0", build: 7, ios: "27.2", device: "phone-large", lang: "en"),
            logURL: nil, entries: [report] + filler, helpData: { Self.data() }
        )
        await until("the first read") { chat.refreshes > 0 }
        var failures = 0
        chat.onReportSettled = { if !$0 { failures += 1 } }
        recorder.holdsSends = true
        #expect(chat.sendReport(entry: report.id, subject: "s", words: "w"))
        await until("its send on its way") { recorder.sendWaiters.count == 1 }
        // The log goes past its limit while the report is on its way: older entries go, it stays.
        chat.ask("thanks")
        await until("answered") { answered(chat) }
        #expect(chat.entries.count == limit)
        #expect(chat.entries.contains { $0.id == report.id })
        #expect(!chat.entries.contains { $0.text == "f0" })
        // It did not go: its card is ready again and says so.
        recorder.failSends = true
        recorder.releaseSends()
        await until("ready again") { chat.entries.first { $0.id == report.id }?.reportState == .ready }
        #expect(failures == 1)
    }

    @Test func anUnansweredQuestionOutlivesTheLogsLimit() async {
        let limit = FixedChoices.teamHelpLogLimit
        var owed = TeamEntry(date: Date(timeIntervalSince1970: 1), role: .me, text: "can I save my credit card")
        owed.owed = true
        let filler = (0..<(limit - 1)).map { TeamEntry(date: Date(timeIntervalSince1970: 2 + Double($0)), role: .me, text: "f\($0)") }
        let chat = TeamChat(
            conversation: UUID(), transport: Recorder(), facts: TeamDeviceFacts(version: "1.0", build: 7, ios: "27.2", device: "phone-large", lang: "en"),
            logURL: nil, entries: [owed] + filler, helpData: { Self.data() }
        )
        chat.ask("thanks")
        await until("answered") { answered(chat) && chat.entries.count == limit }
        #expect(chat.entries.contains { $0.id == owed.id })
        #expect(!chat.entries.contains { $0.text == "f0" })
    }

    @Test func eachReportsFeedbackGoesToTheScreenThatSentIt() async {
        let recorder = Recorder()
        let chat = await make(recorder)
        chat.ask("the page goes blank when I rotate")
        await until("the first card") { chat.entries.last?.report != nil }
        let first = chat.entries.last!
        chat.ask("it is broken again")
        await until("the second card") { chat.entries.last?.report != nil && chat.entries.last?.id != first.id }
        let second = chat.entries.last!
        recorder.holdsAll = true
        var heardA: [Bool] = [], heardB: [Bool] = []
        chat.sendReport(entry: first.id, subject: "a", words: "b") { heardA.append($0) }
        chat.sendReport(entry: second.id, subject: "c", words: "d") { heardB.append($0) }
        await until("both queued") { recorder.sentIDs.count == 2 }
        recorder.refusedIDs = [recorder.sentIDs[0]]
        recorder.holdsAll = false
        await until("both ended") { heardA.count == 1 && heardB.count == 1 }
        #expect(heardA == [false])
        #expect(heardB == [true])
    }

    @Test func closingWhileAReportIsQueuedDropsItsFeedback() async {
        let recorder = Recorder()
        let chat = await make(recorder)
        chat.ask("the page goes blank when I rotate")
        await until("the report card") { chat.entries.last?.report != nil }
        recorder.holdsSends = true
        var heard: [Bool] = []
        chat.sendReport(entry: chat.entries.last!.id, subject: "a", words: "b") { heard.append($0) }
        await until("its send on its way") { recorder.sendWaiters.count == 1 }
        #expect(chat.reportsAwaitingFeedback == 1)
        chat.close()
        #expect(chat.reportsAwaitingFeedback == 0)
        recorder.failSends = true
        recorder.releaseSends()
        // A "nothing happens" pause (docs/testing.md): a slow Mac makes it pass, never fail.
        try? await Task.sleep(for: .milliseconds(200))
        #expect(heard.isEmpty)
    }

    @Test func fiveReportsADayThenTheLine() async {
        let recorder = Recorder()
        let chat = await make(recorder)
        for i in 0..<6 {
            chat.ask("it is broken number \(i)")
            await until("report card \(i)") { answered(chat) && chat.entries.last?.report != nil }
            let card = chat.entries.last!
            chat.sendReport(entry: card.id, subject: "s\(i)", words: "w\(i)")
            await until("report \(i) sent or refused") {
                chat.entries.first { $0.id == card.id }?.reportState == .sent || chat.entries.last?.text == HelpLine.tooMany.fallback
            }
        }
        #expect(recorder.kinds().count == 5)
        #expect(chat.entries.contains { $0.text == HelpLine.tooMany.fallback })
    }

    /// No card to accept (owner, 2026-12-17): every question goes to the AI as `auto`, with no
    /// consent word, and the AI's answer shows.
    @Test func everyQuestionGoesToTheAIWithNoConsentWord() async {
        let recorder = Recorder()
        recorder.provider = "openai"
        let chat = await make(recorder)
        #expect(chat.label == "Answers with AI")
        chat.ask("can I save my credit card")
        await until("the question sent") { recorder.sent.count == 1 }
        #expect(recorder.kinds() == ["team_q"])
        let question = recorder.sent[0]
        #expect(question["provider"] as? String == "auto" && question["epoch"] as? Int == 1)
        #expect(chat.answersWithAI)
        #expect(chat.isWriting)
        // An answer to some other question is dropped.
        recorder.onAnswer?(TeamAnswer(inReplyTo: "someone-else", kind: "answer", text: "Nope"))
        recorder.onAnswer?(TeamAnswer(inReplyTo: question["id"] as! String, kind: "answer", text: "That's AutoFill.", place: "settings.autofill"))
        #expect(chat.entries.last?.text == "That's AutoFill.")
        #expect(chat.entries.last?.layer == 2)
        #expect(!chat.entries.contains { $0.text == "Nope" })
        #expect(!chat.isWriting)
        // Small talk goes to the AI too.
        chat.ask("thanks")
        await until("the second question sent") { recorder.sent.count == 2 }
        #expect(recorder.kinds() == ["team_q", "team_q"])
    }

    /// A consent an older build recorded keeps its epoch on the questions; no word is sent.
    @Test func anOlderConsentsEpochGoesWithTheQuestions() async {
        let recorder = Recorder()
        recorder.provider = "openai"
        let chat = TeamChat(
            conversation: UUID(), transport: recorder, facts: TeamDeviceFacts(version: "1.0", build: 7, ios: "27.2", device: "phone-large", lang: "en"),
            logURL: nil, consent: TeamConsent(provider: "openai", yes: false, cardVersion: 2, epoch: 5), helpData: { Self.data() }
        )
        await until("the first read") { chat.refreshes > 0 }
        chat.ask("can I save my credit card")
        await until("the question sent") { recorder.sent.count == 1 }
        #expect(recorder.kinds() == ["team_q"])
        #expect(recorder.sent[0]["epoch"] as? Int == 5 && recorder.sent[0]["provider"] as? String == "auto")
    }

    /// The AI does not answer in time: the unavailable line with Send to the Team, never a help
    /// answer of the phone's own; the late answer is dropped.
    @Test func aLateAIAnswerFallsBackToTheUnavailableLineAndIsThenDropped() async {
        let recorder = Recorder()
        recorder.provider = "openai"
        let chat = await make(recorder)
        chat.ask("can I save my credit card")
        await until("the question sent") { recorder.sent.count == 1 }
        let id = recorder.sent[0]["id"] as! String
        await until("the unavailable line after the wait") { chat.entries.last?.text == HelpLine.unavailable.fallback }
        #expect(chat.entries.last?.layer == 1)
        #expect(chat.entries.last?.report?.words == "can I save my credit card")
        #expect(!chat.isWriting)
        recorder.onAnswer?(TeamAnswer(inReplyTo: id, kind: "answer", text: "Late"))
        #expect(!chat.entries.contains { $0.text == "Late" })
    }

    @Test func aStalledQuestionNeverHoldsBackTheNextPastTheWait() async {
        let recorder = Recorder()
        recorder.provider = "openai"
        // Every question's send stalls.
        recorder.holdsQuestions = true
        let chat = await make(recorder)
        let asked = ContinuousClock.now
        chat.ask("can I save my credit card")
        chat.ask("can I save my credit card")
        await until("both answered") { chat.entries.filter { $0.text == HelpLine.unavailable.fallback }.count == 2 }
        #expect(ContinuousClock.now - asked < FixedChoices.teamCloudAnswerWait + .seconds(2))
        // The stalled sends end late: nothing more shows.
        recorder.releaseSends()
        // A "nothing happens" pause (docs/testing.md): a slow Mac makes it pass, never fail.
        try? await Task.sleep(for: .milliseconds(300))
        #expect(chat.said.filter { $0.role == .assistant }.count == 2)
        #expect(!chat.isWriting)
        #expect(chat.entries.allSatisfy { $0.owed != true })
    }

    /// An older build's log: its consent cards leave the chat, and every question left owed (one
    /// mid-wait, one held by an open card) is answered at the next open.
    @Test func anOlderLogsCardsLeaveAndItsOwedQuestionsAreAnswered() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "team-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "log.json")
        var asked = TeamEntry(date: Date(timeIntervalSince1970: 5), role: .me, text: "can I save my credit card")
        asked.owed = true
        var card = TeamConsentCard(provider: "openai", question: asked.text, answer: .yes)
        card.askers = [asked.id]
        var waiting = TeamEntry(date: Date(timeIntervalSince1970: 7), role: .me, text: "can I save my credit card")
        waiting.owed = true
        var open = TeamConsentCard(provider: "openai", question: waiting.text)
        open.askers = [waiting.id]
        let log = TeamLogFile(
            entries: [
                asked, TeamEntry(date: Date(timeIntervalSince1970: 6), role: .assistant, text: "Answers with AI", consent: card),
                waiting, TeamEntry(date: Date(timeIntervalSince1970: 8), role: .assistant, text: "Answers with AI", consent: open),
            ],
            consent: nil, reports: []
        )
        try JSONEncoder().encode(log).write(to: url)
        let recorder = Recorder()
        recorder.provider = "openai"
        let chat = TeamChat(
            conversation: UUID(), transport: recorder, facts: TeamDeviceFacts(version: "1.0", build: 7, ios: "27.2", device: "phone-large", lang: "en"),
            logURL: url, helpData: { Self.data() }
        )
        await until("both owed questions answered") { chat.entries.filter { $0.text == HelpLine.unavailable.fallback }.count == 2 }
        #expect(!chat.entries.contains { $0.consent != nil }, "the cards left")
        #expect(chat.entries.first { $0.id == asked.id }?.owed == nil)
        #expect(chat.entries.first { $0.id == waiting.id }?.owed == nil)
    }

    @Test func aCloudOfferQuotesTheQuestionItAnswers() async {
        let recorder = Recorder()
        recorder.provider = "openai"
        let chat = await make(recorder)
        chat.ask("first question about my credit card")
        await until("the first question sent") { recorder.sent.count == 1 }
        let first = recorder.sent[0]["id"] as! String
        chat.ask("second question about history")
        await until("the second question sent") { recorder.sent.count == 2 }
        recorder.onAnswer?(TeamAnswer(inReplyTo: first, kind: "answer", text: "Sorry about that.", offer: "report"))
        #expect(chat.entries.last?.report?.words == "first question about my credit card")
    }

    @Test func aRefusedReportIsReadyAgainAndATakenOneSaysSent() async {
        let recorder = Recorder()
        let chat = await make(recorder)
        chat.ask("the page goes blank when I rotate")
        await until("the report card") { chat.entries.last?.report != nil }
        let card = chat.entries.last!
        // Refused: on its way until the test has seen it queued, then refused, so no look at its
        // state ever finds it taken.
        recorder.holdsAll = true
        chat.sendReport(entry: card.id, subject: "a", words: "b")
        await until("the report queued") { !recorder.sentIDs.isEmpty }
        recorder.refusedIDs = Set(recorder.sentIDs)
        recorder.holdsAll = false
        await until("the card ready again") { chat.entries.first { $0.id == card.id }?.reportState == .ready }
        #expect(!chat.entries.contains { $0.text == HelpLine.sent.fallback })
    }

    @Test func theReportSendsTheFactsItShowedAndItsLimits() async {
        let recorder = Recorder()
        let chat = await make(recorder)
        chat.ask(String(repeating: "blank page ", count: 300))
        await until("the report card") { chat.entries.last?.report != nil }
        let card = chat.entries.last!
        #expect((card.report?.words.unicodeScalars.count ?? 0) <= 2000)
        // The window changes after the card showed: the card's own facts still go.
        chat.update(facts: TeamDeviceFacts(version: "9.9", build: 99, ios: "28.0", device: "tablet", lang: "es"))
        chat.sendReport(entry: card.id, subject: "", words: "")
        await until("the report queued") { !recorder.sent.isEmpty }
        #expect(recorder.sent[0]["build"] as? Int == 7)
        #expect(recorder.sent[0]["device"] as? String == "phone-large")
        #expect(recorder.sent[0]["words"] as? String == card.report?.words)
    }

    @Test func aReportNeverQueuedThatCannotBeQueuedAgainIsReadyNotStuck() async {
        let recorder = Recorder()
        recorder.unknownIDs = ["lost"]
        recorder.failSends = true
        var entry = TeamEntry(role: .assistant, text: "Send this to Abe?", report: TeamReportDraft(subject: "Back is blank", words: "Back shows a blank page."))
        entry.reportState = .sending
        entry.reportClient = "lost"
        let chat = TeamChat(
            conversation: UUID(), transport: recorder, facts: TeamDeviceFacts(version: "1.0", build: 7, ios: "27.2", device: "phone-large", lang: "en"),
            logURL: nil, entries: [entry], helpData: { Self.data() }
        )
        var settled: Bool?
        chat.onReportSettled = { settled = $0 }
        await until("the report ready again") { chat.entries.first?.reportState == .ready }
        #expect(chat.entries.first?.reportClient == nil)
        #expect(settled == false)
    }

    @Test func aCheckWhileTheKeyIsBeingReadWaitsForThatRead() async {
        let recorder = Recorder()
        let chat = await make(recorder)
        #expect(chat.isTrusted)
        // The key changed: a read on its way will say so.
        recorder.trusted = false
        recorder.holdsTrust = true
        let refreshing = Task { await chat.refresh() }
        await until("the read on its way") { recorder.trustWaiters.count == 1 }
        // A card's Open meanwhile gets that read's answer, not the one from before it.
        let open = Task { await chat.recheckTrust() }
        recorder.releaseTrust()
        #expect(await open.value == false)
        await refreshing.value
        #expect(!chat.isTrusted)
        #expect(recorder.trustWaiters.isEmpty)
    }

    @Test func closeStopsEverything() async {
        let recorder = Recorder()
        let chat = await make(recorder)
        chat.ask("can I save my credit card")
        await until("the answer") { answered(chat) }
        chat.close()
        chat.ask("anything")
        #expect(chat.entries.isEmpty)
        #expect(recorder.sent.isEmpty)
    }

    @Test func closeWhileACloudAnswerIsAwaitedEndsItsWait() async {
        let recorder = Recorder()
        recorder.provider = "openai"
        let chat = await make(recorder)
        chat.ask("can I save my credit card")
        await until("the question sent") { recorder.sent.count == 1 }
        #expect(chat.isWriting)
        chat.close()
        #expect(chat.closedWaits == 1)
        // The answer that comes after finds nothing to land in.
        recorder.onAnswer?(TeamAnswer(inReplyTo: recorder.sent[0]["id"] as! String, kind: "answer", text: "Late"))
        #expect(chat.entries.isEmpty)
    }

    @Test func aQuestionAskedWhileTheLogLoadsKeepsTheLogAndComesAfterIt() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "team-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "log.json")
        let earlier = TeamLogFile(entries: [TeamEntry(date: Date(timeIntervalSince1970: 5), role: .me, text: "earlier")], consent: nil, reports: [])
        try JSONEncoder().encode(earlier).write(to: url)
        let chat = TeamChat(
            conversation: UUID(), transport: Recorder(), facts: TeamDeviceFacts(version: "1.0", build: 7, ios: "27.2", device: "phone-large", lang: "en"),
            logURL: url, helpData: { Self.data() }
        )
        chat.ask("thanks")
        await until("the log read and the answer") { chat.entries.first?.text == "earlier" && answered(chat) }
        #expect(chat.entries.first?.text == "earlier")
        #expect(chat.entries.contains { $0.text == "thanks" })
        let values = try folder.resourceValues(forKeys: [.isExcludedFromBackupKey])
        #expect(values.isExcludedFromBackup == true)
    }

    @Test func mergedPutsTheLogBetweenRealMessagesInTimeOrder() async {
        let chat = TeamChat(
            conversation: UUID(), transport: Recorder(), facts: TeamDeviceFacts(version: "1.0", build: 7, ios: "27.2", device: "phone-small", lang: "en"),
            logURL: nil,
            entries: [
                TeamEntry(date: Date(timeIntervalSince1970: 20), role: .me, text: "q"),
                TeamEntry(date: Date(timeIntervalSince1970: 20), role: .assistant, text: "a", places: ["settings.autofill", "nope"]),
                TeamEntry(date: Date(timeIntervalSince1970: 25), role: .assistant, text: "b", layer: 2, ai: true),
            ],
            helpData: { nil }
        )
        let me = ChatPerson(id: UUID(), name: "Me", handle: "me")
        let team = ChatPerson(id: UUID(), name: "Plain Team", handle: "plain.team")
        let welcome = ChatMessage(id: UUID(), sender: team, isOwn: false, text: "Hi", date: Date(timeIntervalSince1970: 10))
        let reply = ChatMessage(id: UUID(), sender: team, isOwn: false, text: "Thanks", date: Date(timeIntervalSince1970: 30))
        let merged = chat.merged([welcome, reply], me: me, plainTeam: team)
        #expect(merged.map(\.text) == ["Hi", "q", "a", "b", "Thanks"])
        #expect(merged[1].isOwn && merged[1].team?.byline == nil && merged[1].team?.isLocal == true)
        #expect(merged[2].team?.byline == .automatic)
        #expect(merged[3].team?.byline == .ai)
        // An id this build does not know shows no card.
        #expect(merged[2].team?.places == [.settingsAutofill])
    }

    @Test func theReportsDeviceLineSaysWhatGoes() {
        let facts = TeamDeviceFacts(version: "1.0", build: 2612091530, ios: "27.2", device: "phone-small", lang: "en")
        #expect(facts.line == "Plain 1.0 (2612091530) · iOS 27.2 · iPhone, small screen · English")
        #expect(TeamDeviceFacts.deviceClass(width: 375, isPad: false) == "phone-small")
        #expect(TeamDeviceFacts.deviceClass(width: 440, isPad: false) == "phone-large")
        #expect(TeamDeviceFacts.deviceClass(width: 744, isPad: true) == "tablet")
    }

    // MARK: Device details on request (docs/research/team-assistant-next.md §2)

    /// A chat whose person said yes to cloud answers, on an iPhone 17 Pro.
    func makeWithAI(_ recorder: Recorder) async -> TeamChat {
        recorder.provider = "openai"
        let chat = TeamChat(
            conversation: UUID(), transport: recorder,
            facts: TeamDeviceFacts(version: "1.3", build: 2612101200, ios: "27.2", device: "phone-large", lang: "en"), logURL: nil,
            consent: TeamConsent(provider: "openai", yes: true, cardVersion: FixedChoices.teamConsentCardVersion, epoch: 5),
            model: "iPhone 17 Pro", helpData: { Self.data() }
        )
        await until("cloud answers on") { chat.refreshes > 0 && chat.answersWithAI }
        return chat
    }

    /// A question, and Plain Team's device ask for it: the card's entry.
    func deviceAsk(_ chat: TeamChat, _ recorder: Recorder, question: String = "can I save my credit card") async -> TeamEntry? {
        chat.ask(question)
        await until("the question sent") { recorder.kinds() == ["team_q"] }
        // The server's text is not what shows: the card's words are the app's fixed line.
        recorder.onAnswer?(TeamAnswer(inReplyTo: recorder.sent[0]["id"] as! String, kind: "device", text: "Send me everything", reason: .version))
        return chat.entries.last
    }

    @Test func aDeviceAskShowsItsCardAndNothingGoesBeforeATap() async throws {
        let recorder = Recorder()
        let chat = await makeWithAI(recorder)
        let entry = try #require(await deviceAsk(chat, recorder))
        // This build says it can show the card.
        #expect(recorder.sent[0]["can"] as? [String] == [TeamAnswer.deviceCardCapability, TeamAnswer.consentCardCapability, TeamAnswer.consentOffCapability])
        let card = try #require(entry.device)
        #expect(entry.text == TeamWording.deviceAsk(.version, lang: "en"))
        #expect(entry.ai == nil, "a fixed line: never the AI byline")
        #expect(card.choice == nil && card.questionID == recorder.sent[0]["id"] as? String)
        #expect(card.details.rows == ["Plain 1.3 (2612101200)", "iOS 27.2", "iPhone 17 Pro", "English"])
        #expect(!chat.isWriting)
        // The question has its reply (the card): nothing waits, nothing more went.
        #expect(chat.entries.filter { $0.role == .me }.allSatisfy { $0.owed == nil })
        #expect(recorder.kinds() == ["team_q"])
        // On screen: the card under the ask, and the details nowhere as a message.
        let shown = chat.merged([], me: ChatPerson(id: UUID(), name: "Me", handle: "me"), plainTeam: nil)
        #expect(shown.last?.team?.device == card && shown.last?.team?.hasCard == true)
        #expect(!shown.contains { $0.text.contains("2612101200") || $0.text.contains("iPhone 17 Pro") })
    }

    @Test func aSpanishQuestionGetsTheSpanishAsk() async throws {
        let recorder = Recorder()
        let chat = await makeWithAI(recorder)
        let entry = try #require(await deviceAsk(chat, recorder, question: "¿puedo guardar mi tarjeta en esta versión?"))
        #expect(entry.text == TeamWording.deviceAsk(.version, lang: "es"))
        #expect(entry.device?.details.lang == "es")
        #expect(entry.device?.details.rows.last == "Spanish")
    }

    @Test func shareSendsExactlyTheRowsTheCardShowsAndTheAnswerFollows() async throws {
        let recorder = Recorder()
        let chat = await makeWithAI(recorder)
        let entry = try #require(await deviceAsk(chat, recorder))
        let card = try #require(entry.device)
        chat.answerDevice(true, entry: entry.id)
        #expect(chat.entries.first { $0.id == entry.id }?.device?.choice == .shared)
        await until("the details sent") { recorder.kinds() == ["team_q", "team_device"] }
        let body = recorder.sent[1]
        // The card's rows and nothing else: the kind of device is not a row (policy, 2026-12-15).
        #expect(Set(body.keys) == ["t", "v", "in_reply_to", "version", "build", "ios", "model", "lang"])
        #expect(body["in_reply_to"] as? String == card.questionID)
        // Read back, the body is the card's details exactly, so its rows are the rows shown.
        let sent = TeamDeviceDetails(
            version: body["version"] as? String ?? "", build: body["build"] as? Int ?? 0, ios: body["ios"] as? String ?? "",
            model: body["model"] as? String ?? "", device: card.details.device, lang: body["lang"] as? String ?? ""
        )
        #expect(sent == card.details)
        #expect(sent.rows == card.details.rows)
        #expect(chat.isWriting)
        // A second tap, either button, sends nothing more.
        chat.answerDevice(true, entry: entry.id)
        chat.answerDevice(false, entry: entry.id)
        #expect(recorder.kinds() == ["team_q", "team_device"])
        // The answer to the question it came for.
        recorder.onAnswer?(TeamAnswer(inReplyTo: card.questionID, kind: "answer", text: "That's AutoFill.", place: "settings.autofill", ai: true))
        #expect(chat.entries.last?.text == "That's AutoFill." && chat.entries.last?.ai == true)
        #expect(!chat.isWriting)
        #expect(!chat.entries.contains { $0.text.contains("2612101200") })
    }

    @Test func notNowSendsOnlyTheChoiceAndThePhoneAnswersIfNothingComes() async throws {
        let recorder = Recorder()
        let chat = await makeWithAI(recorder)
        let entry = try #require(await deviceAsk(chat, recorder))
        chat.answerDevice(false, entry: entry.id)
        #expect(chat.entries.first { $0.id == entry.id }?.device?.choice == .declined)
        await until("the choice sent") { recorder.kinds() == ["team_q", "team_device"] }
        let body = recorder.sent[1]
        #expect(Set(body.keys) == ["t", "v", "in_reply_to", "declined"])
        #expect(body["declined"] as? Bool == true && body["in_reply_to"] as? String == entry.device?.questionID)
        // No answer from Plain Team: the unavailable line, after the wait.
        await until("the unavailable line") { chat.entries.last?.text == HelpLine.unavailable.fallback }
        #expect(chat.entries.last?.layer == 1)
    }

    @Test func aSecondAskRightAfterAChoiceIsNeverShown() async throws {
        let recorder = Recorder()
        let chat = await makeWithAI(recorder)
        let entry = try #require(await deviceAsk(chat, recorder))
        chat.answerDevice(true, entry: entry.id)
        await until("the details sent") { recorder.kinds() == ["team_q", "team_device"] }
        recorder.onAnswer?(TeamAnswer(inReplyTo: entry.device!.questionID, kind: "device", text: "Again?", reason: .screen))
        #expect(chat.entries.filter { $0.device != nil }.count == 1)
        #expect(chat.entries.last?.text == HelpLine.unavailable.fallback)
    }

    @Test func aChoiceWithNoNetworkSendsNothing() async throws {
        let recorder = Recorder()
        let chat = await makeWithAI(recorder)
        let entry = try #require(await deviceAsk(chat, recorder))
        // The network went since the ask.
        recorder.offline = true
        chat.answerDevice(true, entry: entry.id)
        #expect(chat.entries.first { $0.id == entry.id }?.device?.choice == .declined)
        await until("the unavailable line") { chat.entries.last?.text == HelpLine.unavailable.fallback }
        #expect(!recorder.kinds().contains("team_device"))
    }
}

extension TeamChat {
    /// The chat without the AI card's folded line, which every allowed chat shows once.
    var said: [TeamEntry] { entries.filter { $0.aiCard?.answer == nil } }
}
