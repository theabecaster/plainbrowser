import BrowserCore
import Foundation
import MessagesCore
import Testing
@testable import FeatureUI

/// Abe reads every Plain Team chat (TeamChat+Log.swift): nothing goes for him before the welcome
/// that says so was on screen on this device, and only questions asked after it.
@MainActor
@Suite(.serialized) struct TeamChatLogTests {
    typealias Recorder = TeamChatTests.Recorder

    func make(_ recorder: Recorder, entries: [TeamEntry] = [], logURL: URL? = nil) async -> TeamChat {
        let chat = TeamChat(
            conversation: UUID(), transport: recorder, facts: TeamDeviceFacts(version: "1.0", build: 7, ios: "27.2", device: "phone-large", lang: "en"),
            logURL: logURL, entries: entries, consent: TeamChatTests.allowed, helpData: { TeamChatTests.data() }
        )
        await until("the first read of the trust and the kill switch") { chat.refreshes > 0 }
        return chat
    }

    func until(_ what: String, sourceLocation: SourceLocation = #_sourceLocation, _ condition: () -> Bool) async {
        await TeamChatTests().until(what, sourceLocation: sourceLocation, condition)
    }

    /// Asks and waits for the answer on screen.
    func ask(_ chat: TeamChat, _ text: String) async {
        let before = chat.said.count
        chat.ask(text)
        await until("the answer to \(text)") { chat.said.count >= before + 2 && chat.said.last?.role == .assistant }
    }

    /// Lets anything queued after an answer reach the transport: a send starts in a task on the
    /// main actor, a few hops from the answer.
    func settle() async {
        for _ in 0..<200 { await Task.yield() }
    }

    /// The list's row says the newest words of the log, also from its bytes with the chat unopened;
    /// never the AI card, which has none.
    @Test func theListsLineIsTheNewestWords() async throws {
        let asked = Date(timeIntervalSince1970: 1_000)
        let question = TeamEntry(date: asked, role: .me, text: "Where is my history?")
        let card = TeamEntry(date: asked + 1, role: .assistant, text: "", aiCard: TeamAICard(lang: "en", held: [question.id]))
        let answer = TeamEntry(date: asked + 2, role: .assistant, text: "Open More,\n\nthen History.")
        #expect(TeamLatestLine([]) == nil)
        let waiting = try #require(TeamLatestLine([question, card]))
        #expect(waiting.text == "Where is my history?" && waiting.isOwn && waiting.date == asked)
        let file = FileManager.default.temporaryDirectory.appending(path: "team-line-\(UUID().uuidString)/log.json")
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let store = TeamLogStore()
        #expect(await store.peek(file, account: store.account) == nil)
        #expect(!FileManager.default.fileExists(atPath: file.deletingLastPathComponent().path), "a look makes no folder")
        let lease = await store.open(file).lease
        await store.write(TeamLogFile(entries: [question, card, answer], reports: []), to: file, lease: lease)
        let turn = store.account
        let line = try #require(await store.peek(file, account: turn).flatMap(TeamLatestLine.init(log:)))
        #expect(line.text == "Open More, then History." && !line.isOwn && line.date == asked + 2)
        store.leave()
        #expect(await store.peek(file, account: turn) == nil, "the account left")
        let owed = TeamLogStore(eraseState: { .owed("1.a") })
        #expect(await owed.peek(file, account: owed.account) == nil, "a deleted log is never read")
    }

    /// Codex r29, r30: a chat opens its log only after the service's calls queued before it was
    /// made (here a sign-out's retire, held back): the retire never ends the new chat's lease, and
    /// the chat saves.
    @Test func aChatOpensItsLogAfterTheServicesQueuedCalls() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "team-queue-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "PlainTeam/log.json")
        let store = TeamLogStore()
        let (held, release) = AsyncStream<Void>.makeStream()
        store.leave()
        let queued = Task {
            for await _ in held { break }
            await store.retire(left: true)
        }
        let chat = TeamChat(
            conversation: UUID(), transport: Recorder(), facts: TeamDeviceFacts(version: "1.0", build: 7, ios: "27.2", device: "phone-large", lang: "en"),
            logURL: file, logStore: store, logAfter: queued, helpData: { TeamChatTests.data() }
        )
        for _ in 0..<500 { await Task.yield() }
        #expect(chat.logLease == 0, "the chat opened its log before the service's queued calls ran")
        release.yield()
        release.finish()
        await until("the log opened") { chat.logLease > 0 }
        await ask(chat, "where is my history")
        await until("the chat saved") { FileManager.default.fileExists(atPath: file.path) }
    }

    /// Seed 2124687589 of TeamHelpLogRemovalTests' class test: the help chat is deleted while a
    /// chat's open waits. The chat held the deleted chat: it ends, and what was asked meanwhile is
    /// never saved.
    @Test func aChatWhoseOpenWaitsAcrossADeleteEndsAndSavesNothing() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "team-delete-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "PlainTeam/log.json")
        let store = TeamLogStore()
        let (held, release) = AsyncStream<Void>.makeStream()
        let queued = Task { for await _ in held { break } }
        let chat = TeamChat(
            conversation: UUID(), transport: Recorder(), facts: TeamDeviceFacts(version: "1.0", build: 7, ios: "27.2", device: "phone-large", lang: "en"),
            logURL: file, logStore: store, logAfter: queued, helpData: { TeamChatTests.data() }
        )
        chat.ask("where is my history")
        store.gate.chatDeleted()
        release.yield()
        release.finish()
        await until("the chat ended") { chat.isClosed }
        #expect(chat.logLease == 0)
        await settle()
        #expect(!FileManager.default.fileExists(atPath: file.path), "what was asked before the delete was saved")
    }

    /// team-report: every answer the chat shows can be reported, the AI's with the envelope it came
    /// in, the phone's own as it reads; never the question, the AI card or the account's choice.
    @Test func everyAnswerShownCanBeReportedAndNothingElse() async throws {
        let recorder = Recorder()
        recorder.provider = "x"
        let chat = await make(recorder)
        chat.ask("my own words about history")
        await until("the question sent") { recorder.kinds() == ["team_q"] }
        var answer = TeamAnswer(inReplyTo: try #require(recorder.sent[0]["id"] as? String), kind: "answer", text: "Open More.", ai: true)
        answer.evidence = Data("envelope".utf8)
        recorder.onAnswer?(answer)
        chat.ask("someone said they will hurt me")
        await until("the phone's line") { chat.entries.last?.text == HelpLine.safety.fallback }
        let shown = chat.shownAnswers()
        #expect(shown.map(\.text) == ["Open More.", HelpLine.safety.fallback])
        #expect(shown.map(\.ai) == [true, false] && shown.map(\.evidence) == [Data("envelope".utf8), nil])
        let ids = Set(chat.entries.filter { $0.role == .assistant && $0.aiCard == nil }.map { $0.id.uuidString.lowercased() })
        #expect(Set(shown.map(\.id)) == ids, "the ids the chat's rows have")

        // Not Now: the phone's own answer is reported, the card that asked is not.
        let asked = Recorder()
        asked.provider = "x"
        asked.accountChoice = "none"
        let card = TeamEntry(role: .assistant, text: "", aiCard: TeamAICard(lang: "en", held: []))
        let fresh = await make(asked, entries: [TeamEntry(role: .me, text: "my question"), card, TeamEntry(role: .assistant, text: "Swipe up.")])
        #expect(fresh.shownAnswers().map(\.text) == ["Swipe up."])
    }

    /// The envelope lives in the log beside its answer (storage D6): back after a relaunch, gone
    /// after 30 days while the words stay, gone with the chat.
    @Test func anAnswersEnvelopeIsKeptThirtyDaysAndGoesWithTheChat() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "team-evidence-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "log.json")
        var young = TeamEntry(date: Date() - 29 * 24 * 3600, role: .assistant, text: "Young.", layer: 2, ai: true)
        young.evidence = Data("young".utf8)
        var old = TeamEntry(date: Date() - 31 * 24 * 3600, role: .assistant, text: "Old.", layer: 2, ai: true)
        old.evidence = Data("old".utf8)
        // An answer from before envelopes were kept: still listed, with none.
        let before = TeamEntry(date: Date() - 24 * 3600, role: .assistant, text: "Before.", layer: 2, ai: true)
        let seeder = TeamLogStore()
        await seeder.write(TeamLogFile(entries: [old, young, before], reports: []), to: file, lease: await seeder.open(file).lease)

        let store = TeamLogStore()
        let chat = TeamChat(
            conversation: UUID(), transport: Recorder(), facts: TeamDeviceFacts(version: "1.0", build: 7, ios: "27.2", device: "phone-large", lang: "en"),
            logURL: file, logStore: store, helpData: { TeamChatTests.data() }
        )
        await chat.whenLoaded()
        #expect(chat.shownAnswers().map(\.text) == ["Old.", "Young.", "Before."])
        #expect(chat.shownAnswers().map(\.evidence) == [nil, Data("young".utf8), nil])
        func stored() -> [Data?] { ((try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(TeamLogFile.self, from: $0) }?.entries ?? []).map(\.evidence) }
        await until("the log without the old envelope") { stored() == [nil, Data("young".utf8), nil] }
        // Held open past its day: gone from the chat and from the log, the words stay.
        chat.expireEvidence()
        #expect(chat.shownAnswers()[1].evidence != nil, "not before its day")
        chat.expireEvidence(now: Date() + 2 * 24 * 3600)
        #expect(chat.shownAnswers().map(\.evidence) == [nil, nil, nil] && chat.shownAnswers().count == 3)
        await until("the log without any") { stored() == [nil, nil, nil] }
        chat.close()
        await store.erase(file)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(chat.shownAnswers().isEmpty)
    }

    @Test func aDeviceThatNeverShowedTheNoticeSendsNothing() async {
        let recorder = Recorder()
        let chat = await make(recorder)
        await ask(chat, "can I save my credit card")
        // An older welcome's notice (none, or 1) is not the one.
        chat.noticeShown(1)
        await ask(chat, "where is my history")
        await settle()
        #expect(recorder.sent.isEmpty)
        #expect(!chat.keepsForAbe)
        #expect(chat.entries.allSatisfy { $0.log == nil })
    }

    @Test func aNewChatKeepsEachQuestionForAbeOnceTheNoticeShowed() async throws {
        let recorder = Recorder()
        let chat = await make(recorder)
        chat.noticeShown(TeamChat.readingNotice)
        await ask(chat, "can I save my credit card")
        await until("the log sent") { recorder.sent.count == 1 }
        let log = try #require(recorder.sent.first)
        let asked = try #require(chat.entries.first { $0.role == .me })
        #expect(log["t"] as? String == "team_log" && log["v"] as? Int == 1)
        #expect(log["id"] as? String == asked.id.uuidString.lowercased())
        #expect(log["q"] as? String == "can I save my credit card")
        #expect(log["a"] as? String == HelpLine.unavailable.fallback)
        #expect(abs((log["at"] as? Int ?? 0) - Int(asked.date.timeIntervalSince1970)) <= 1)
        #expect(Set(log.keys) == ["t", "v", "id", "q", "a", "at"])
    }

    @Test func anExistingChatKeepsOnlyWhatIsAskedAfterTheNoticeShowed() async {
        let recorder = Recorder()
        let earlier = [
            TeamEntry(date: Date(timeIntervalSinceNow: -3600), role: .me, text: "where are my tabs"),
            TeamEntry(date: Date(timeIntervalSinceNow: -3600), role: .assistant, text: "Swipe up.", places: ["tabs.switcher"]),
        ]
        let chat = await make(recorder, entries: earlier)
        await ask(chat, "where is my history")
        await settle()
        #expect(recorder.sent.isEmpty)
        // The new welcome comes into view: shown once, noted once.
        chat.noticeShown(TeamChat.readingNotice)
        let shownAt = chat.noticeAt
        chat.noticeShown(TeamChat.readingNotice)
        #expect(chat.noticeAt == shownAt)
        await ask(chat, "can I save my credit card")
        await until("the log sent") { recorder.sent.count == 1 }
        await settle()
        #expect(recorder.sent.map { $0["q"] as? String } == ["can I save my credit card"])
        #expect(chat.entries.filter { $0.log == true }.map(\.text) == ["can I save my credit card"])
    }

    @Test func theNoticeIsRememberedOnThisDevice() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "plain-team-log-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "account.json")
        let recorder = Recorder()
        let first = await make(recorder, logURL: url)
        first.noticeShown(TeamChat.readingNotice)
        await until("the log written") {
            (try? JSONDecoder().decode(TeamLogFile.self, from: Data(contentsOf: url)))?.notice == TeamChat.readingNotice
        }
        // The next launch reads it back: what is asked then is kept.
        let recorder2 = Recorder()
        let next = await make(recorder2, logURL: url)
        await until("the log read") { next.keepsForAbe }
        await ask(next, "can I save my credit card")
        await until("the log sent") { recorder2.sent.count == 1 }
        #expect(recorder2.kinds() == ["team_log"])
        #expect(recorder.sent.isEmpty)
    }

    /// The cloud's answer goes to Abe's reading log only once the chat showed it (docs/privacy.md,
    /// "the answer shown"): a team_log with the words shown and "ai", under the cloud question's id.
    @Test func aCloudQuestionIsKeptAndItsAnswerGoesOnceShown() async throws {
        let recorder = Recorder()
        recorder.provider = "openai"
        let chat = await make(recorder)
        chat.noticeShown(TeamChat.readingNotice)
        chat.ask("can I save my credit card")
        await until("the question sent") { recorder.sent.count == 1 }
        let question = recorder.sent[0]
        #expect(question["t"] as? String == "team_q" && question["log"] as? Bool == true)
        recorder.onAnswer?(TeamAnswer(inReplyTo: question["id"] as! String, kind: "answer", text: "That's AutoFill.", ai: true))
        #expect(chat.entries.last?.text == "That's AutoFill.")
        // The same answer again (a repeat delivery) is no answer: nothing more goes.
        recorder.onAnswer?(TeamAnswer(inReplyTo: question["id"] as! String, kind: "answer", text: "That's AutoFill.", ai: true))
        await until("the shown answer sent") { recorder.kinds() == ["team_q", "team_log"] }
        await settle()
        #expect(recorder.kinds() == ["team_q", "team_log"], "one log for one answer shown")
        let log = try #require(recorder.sent.last)
        #expect(log["id"] as? String == question["id"] as? String)
        #expect(log["q"] as? String == "can I save my credit card" && log["a"] as? String == "That's AutoFill." && log["ai"] as? Bool == true)
    }

    /// After Share or Not Now on a device card, the phone's line (no answer in time, or no network
    /// since) goes to Abe's reading log with the question it answers, under the cloud
    /// question's id, so he reads what the person saw (Codex r20, A-swift 3).
    @Test func aDeviceCardsFallbackAnswerReachesTheReadingLog() async throws {
        for stopped in [false, true] {
            let recorder = Recorder()
            recorder.provider = "openai"
            let chat = TeamChat(
                conversation: UUID(), transport: recorder,
                facts: TeamDeviceFacts(version: "1.0", build: 7, ios: "27.2", device: "phone-large", lang: "en"), logURL: nil,
                consent: TeamConsent(provider: "openai", yes: true, cardVersion: FixedChoices.teamConsentCardVersion, epoch: 5),
                model: "iPhone 17 Pro", helpData: { TeamChatTests.data() }
            )
            await until("cloud answers on") { chat.refreshes > 0 && chat.answersWithAI }
            chat.noticeShown(TeamChat.readingNotice)
            chat.ask("can I save my credit card")
            await until("the question sent") { recorder.kinds() == ["team_q"] }
            let qid = try #require(recorder.sent[0]["id"] as? String)
            #expect(recorder.sent[0]["log"] as? Bool == true)
            recorder.onAnswer?(TeamAnswer(inReplyTo: qid, kind: "device", text: "Send me everything", reason: .version))
            let card = try #require(chat.entries.last { $0.device != nil })
            if stopped { recorder.offline = true }
            chat.answerDevice(false, entry: card.id)
            // No answer comes (or none may): the phone answers, and Abe's log gets it.
            await until("the unavailable line") { chat.entries.last?.text == HelpLine.unavailable.fallback }
            await until("the log sent") { recorder.kinds().contains("team_log") }
            let log = try #require(recorder.sent.first { $0["t"] as? String == "team_log" })
            #expect(log["id"] as? String == qid, "stopped: \(stopped)")
            #expect(log["q"] as? String == "can I save my credit card")
            #expect(log["a"] as? String == HelpLine.unavailable.fallback)
        }
    }

    @Test func aQuestionFromBeforeTheNoticeGoesToTheCloudWithoutLog() async {
        let recorder = Recorder()
        recorder.provider = "openai"
        let chat = await make(recorder)
        chat.ask("can I save my credit card")
        await until("the question sent") { recorder.sent.count == 1 }
        #expect(recorder.sent[0]["log"] == nil)
    }

    // MARK: Bylines come from the bot's mark only

    @Test func abesOwnWordsInTheChatShowNoByline() throws {
        func mark(_ by: String, _ kind: String, notice: String = "") throws -> TeamMark {
            try #require(TeamMark.of(textBody: Data(#"{"t":"text","text":"x","team":{"v":1,"by":"\#(by)","kind":"\#(kind)"\#(notice)}}"#.utf8)))
        }
        #expect(ChatTeamMark.byline(for: try mark("owner", "chat")) == nil)
        #expect(ChatTeamMark.byline(for: try mark("assistant", "chat")) == nil)
        // No byline anywhere on what Abe wrote (owner, 2026-12-10).
        #expect(ChatTeamMark.byline(for: try mark("owner", "reply")) == nil)
        #expect(ChatTeamMark.byline(for: try mark("owner", "fixed")) == nil)
        #expect(ChatTeamMark.byline(for: try mark("owner", "welcome")) == nil)
        #expect(ChatTeamMark.byline(for: try mark("assistant", "notice")) == .automatic)
        #expect(ChatTeamMark(team: try mark("owner", "chat")).byline == nil)
        // The notice is read on Abe's welcome only.
        #expect(ChatTeamMark(team: try mark("owner", "welcome", notice: #","notice":2"#)).notice == 2)
        #expect(ChatTeamMark(team: try mark("owner", "chat", notice: #","notice":2"#)).notice == nil)
        #expect(ChatTeamMark(team: try mark("assistant", "welcome", notice: #","notice":2"#)).notice == nil)
        // An older build that does not know `chat` reads no mark: plain text, no byline.
        #expect(TeamMark.of(textBody: Data(#"{"t":"text","text":"x","team":{"v":1,"by":"owner","kind":"chatty"}}"#.utf8)) == nil)
    }

    @Test func anAnswerShowsOnlyAutomaticOrAIAndAnAIAnswerKeepsItsByline() async {
        // Whatever a team_a carries, it shows as an answer: never Abe's, never without a byline.
        let body = #"{"t":"team_a","v":1,"in_reply_to":"q1","kind":"chat","text":"Abe here.","by":"owner","team":{"v":1,"by":"owner","kind":"chat"},"ai":true}"#
        let parsed = TeamAnswer.parse(Data(body.utf8))
        #expect(parsed?.ai == true && parsed?.kind == "chat")

        let recorder = Recorder()
        recorder.provider = "openai"
        let chat = await make(recorder)
        chat.ask("can I save my credit card")
        await until("the question sent") { recorder.sent.count == 1 }
        let id = recorder.sent[0]["id"] as! String
        recorder.onAnswer?(TeamAnswer(inReplyTo: id, kind: "chat", text: "Abe here.", ai: true))
        let team = ChatPerson(id: UUID(), name: "Plain Team", handle: "plain.team")
        let me = ChatPerson(id: UUID(), name: "Me", handle: "me")
        let shown = chat.merged([], me: me, plainTeam: team)
        #expect(shown.last?.text == "Abe here.")
        #expect(shown.last?.team?.byline == .ai)
        for message in shown where !message.isOwn && chat.said.contains(where: { $0.id == message.id }) {
            #expect(message.team?.byline == .ai || message.team?.byline == .automatic)
        }
    }

    @Test func theBodiesCarryTheLogBounded() throws {
        let q = TeamBodies.question(id: "q", text: "x", build: 1, lang: "en", provider: "openai", epoch: 1, expires: 1, max: 500)
        #expect(String(decoding: q, as: UTF8.self).contains(#""log""#) == false)
        let logged = TeamBodies.question(id: "q", text: "x", build: 1, lang: "en", provider: "openai", epoch: 1, expires: 1, max: 500, log: true)
        #expect(String(decoding: logged, as: UTF8.self).contains(#""log":true"#))
        let body = TeamBodies.log(
            id: "i", question: String(repeating: "q", count: 600), answer: String(repeating: "a", count: 2100), place: nil, at: 5,
            questionMax: 500, answerMax: 2000
        )
        let object = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect((object["q"] as? String)?.count == 500 && (object["a"] as? String)?.count == 2000 && object["place"] == nil)
        #expect(TeamBodies.personKinds.contains("team_log"))
    }
}
