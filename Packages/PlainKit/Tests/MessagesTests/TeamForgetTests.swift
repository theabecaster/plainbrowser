import BrowserCore
import Foundation
@testable import Messages
import MessagesCore
import PlainSQLite
import Testing

/// Deleting the Plain Team chat tells Plain Team, which deletes its copy: a `team_forget` sealed to
/// Plain Team alone, from the deleting phone, kept until the server took it.
@Suite(.serialized) struct TeamForgetTests {
    struct Phones {
        let server: FakeServer
        let team: TestDevice
        let ben: TestDevice
        let ana: TestDevice
        let anaSecrets: InMemorySecretStore
        let directory: URL
        let teamChat: String
        let benChat: String
        let clock: TestClock
        let sleep: @Sendable (TimeInterval) async -> Void
        let anchor: @Sendable (inout MessagesEngineConfiguration) -> Void
    }

    /// The engine's own waits pass on the test clock, so the outbox's retry ladder runs in
    /// milliseconds. The short real pause only yields; no check follows it.
    private static func clockPause(_ clock: TestClock) -> @Sendable (TimeInterval) async -> Void {
        { seconds in
            clock.advance(seconds)
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    /// Ana, with a DM with Plain Team and one with Ben. Her phone keeps its folder and Keychain, so
    /// it can be launched again.
    private func phones() async throws -> Phones {
        let server = FakeServer()
        let clock = TestClock()
        let sleep = Self.clockPause(clock)
        let team = await TestDevice.make(transport: server, baseURL: Pair.base, secret: "x", sleep: sleep, now: { clock.now })
        let ben = await TestDevice.make(transport: server, baseURL: Pair.base, secret: "x", sleep: sleep, now: { clock.now })
        try await team.signUp(name: "team", handle: "team")
        try await ben.signUp(name: "ben", handle: "ben")
        let teamID = await team.accountID
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-forget-\(UUID().uuidString)")
        let secrets = InMemorySecretStore()
        let first = await TestDevice.make(
            transport: server, baseURL: Pair.base, secret: "x", secrets: secrets, directory: directory, sleep: sleep, now: { clock.now }
        )
        try await first.signUp(name: "ana", handle: "ana")
        let teamChat = try await first.engine.openConversation(withAccount: teamID)
        let teamAccount = try #require(ID16(uuidString: teamID))
        let pinned = await first.engine.trust[teamAccount]?.pinnedKey.raw
        let key = try #require(pinned)
        try await first.engine.closeForTest()
        await first.probe.stop()
        let anchor: @Sendable (inout MessagesEngineConfiguration) -> Void = { config in
            config.plainTeam = ID16(uuidString: teamID)
            config.plainTeamKey = key
        }
        let ana = try await launch(server, secrets, directory, sleep, clock, anchor)
        let benChat = try await ana.engine.openConversation(withAccount: await ben.accountID)
        return Phones(
            server: server, team: team, ben: ben, ana: ana, anaSecrets: secrets, directory: directory, teamChat: teamChat, benChat: benChat,
            clock: clock, sleep: sleep, anchor: anchor
        )
    }

    private func launch(
        _ server: FakeServer, _ secrets: InMemorySecretStore, _ directory: URL, _ sleep: @escaping @Sendable (TimeInterval) async -> Void,
        _ clock: TestClock, _ anchor: @escaping @Sendable (inout MessagesEngineConfiguration) -> Void
    ) async throws -> TestDevice {
        let ana = await TestDevice.make(
            transport: server, baseURL: Pair.base, secret: "x", secrets: secrets, directory: directory, sleep: sleep, now: { clock.now },
            configure: anchor
        )
        try await eventually("Ana is ready") { await ana.probe.account.isReady }
        await ana.engine.setActive(true)
        return ana
    }

    private func stop(_ p: Phones, _ devices: TestDevice...) async {
        for d in [p.team, p.ben] + devices {
            await d.engine.setActive(false)
            await d.probe.stop()
        }
        try? FileManager.default.removeItem(at: p.directory)
    }

    private func notices(_ d: TestDevice) async -> [(client: String, state: Int64, content: OutboxContent)] {
        guard let store = await d.engine.store else { return [] }
        let rows = try? await store.read { db in
            try Row.fetchAll(db, sql: "SELECT client_id, state, content FROM outbox WHERE kind = 5")
                .map { ($0["client_id"] as Data, $0["state"] as Int64, $0["content"] as Data) }
        }
        return (rows ?? []).compactMap { blob, state, data in
            guard let content = try? JSONDecoder().decode(OutboxContent.self, from: data),
                  let body = try? JSONSerialization.jsonObject(with: content.body) as? [String: Any], body["t"] as? String == "team_forget",
                  let client = ID16(blob: blob)?.uuidString
            else { return nil }
            return (client, state, content)
        }
    }

    /// -1 when it cannot be read.
    private func count(_ d: TestDevice, _ sql: String) async -> Int64 {
        guard let store = await d.engine.store, let n = try? await store.read({ db in try db.int(sql) ?? 0 }) else { return -1 }
        return n
    }

    /// 1 taken, 2 refused.
    private func teamSend(_ d: TestDevice, _ client: String?) async -> Int64? {
        guard let id = client.flatMap(ID16.init(uuidString:)), let store = await d.engine.store else { return nil }
        let state = try? await store.read { db in try db.int("SELECT state FROM team_send WHERE client_id = ?", [id.bytes]) }
        return state ?? nil
    }

    @Test func theBodyIsJustTheKind() throws {
        let body = try #require(JSONSerialization.jsonObject(with: TeamBodies.forget()) as? [String: Any])
        #expect(body.count == 2 && body["t"] as? String == "team_forget" && body["v"] as? Int == 1)
        #expect(TeamBodies.personKinds.contains("team_forget"))
    }

    // MARK: Reporting its answers (team-report)

    private func date(_ p: Phones) -> Date { Date(timeIntervalSince1970: Double(p.clock.now) / 1000) }

    /// As the bot does: a control body to her devices.
    private func answer(_ p: Phones, _ body: Data) async throws {
        let ana = await p.ana.accountID, chat = p.teamChat, now = p.clock.now
        let store = try #require(await p.team.engine.store)
        try await eventually("Plain Team has the chat") {
            await (try? store.read { db in try db.int("SELECT id FROM conversation WHERE server_id = ?", [chat]) }) ?? nil != nil
        }
        try await store.write { db in
            let row = try #require(try db.int("SELECT id FROM conversation WHERE server_id = ?", [chat]))
            let content = OutboxContent(body: body, envelopeClass: EnvelopeClass.control.rawValue, audience: .account, toAccount: ana)
            try MessagesEngine.enqueue(
                content, kind: .control, clientID: Identifiers.makeClientID(nowMs: now), conversationRow: row, messageID: nil, nowMs: now, in: db
            )
        }
        await p.team.engine.wakeOutbox()
    }

    /// The network fails once, so the report stays on Ana's phone to read.
    private func reported(_ p: Phones, chat: String, about: String, _ answers: [ReportedAnswer]) async throws -> [Wire.ReportRequest.Item] {
        p.clock.advance(1)
        await p.server.fail("/v1/reports", times: 1)
        _ = try await p.ana.engine.report(
            conversationID: chat, category: 4, note: "", reportedAccountIDs: [about], chosenMessageIDs: answers.map(\.id), contextMessageIDs: [],
            seenThroughSeq: nil, answers: answers
        )
        let store = try #require(await p.ana.engine.store)
        let bytes = try #require(try await store.read { db in try Data.fetchOne(db, sql: "SELECT request FROM report_outbox ORDER BY created_at DESC") })
        return try Wire.decode(Wire.ReportRequest.self, from: bytes).items
    }

    /// As Plain Team signed it; the account's AI choice keeps none.
    @Test func anAnswerIsReportedByItsOwnEnvelope() async throws {
        let p = try await phones()
        let events = p.ana.engine.events()
        let heard = Task { () -> [TeamAnswer] in
            var answers: [TeamAnswer] = []
            for await case .teamAnswer(let answer) in events {
                answers.append(answer)
                if answers.count == 2 { break }
            }
            return answers
        }
        let body = Data(#"{"ai":true,"in_reply_to":"q1","kind":"answer","t":"team_a","text":"Open More.","v":1}"#.utf8)
        try await answer(p, Data(#"{"epoch":1,"in_reply_to":"q0","kind":"consent","t":"team_a","text":"yes","v":1}"#.utf8))
        try await answer(p, body)
        let answers = await heard.value
        #expect(answers.first { $0.kind == "consent" }?.evidence == nil, "never shown, never kept")
        let evidence = try #require(answers.first { $0.kind == "answer" }?.evidence)

        let team = await p.team.accountID
        let shown = ReportedAnswer(id: "a1", text: "Open More.", ai: true, shownAt: date(p), evidence: evidence)
        let item = try #require(try await reported(p, chat: p.teamChat, about: team, [shown]).first)
        #expect(item.role == .chosen && item.body.data == body)
        var reader = ByteReader(item.h.data)
        let header = try EnvelopeHeader(reading: &reader)
        #expect(header.senderAccount == ID16(uuidString: team) && header.envelopeClass == .control)
        let key = try #require(await p.team.engine.deviceKey).publicKey
        #expect(Crypto.verify(signature: item.sig.data, over: Envelope.signedBytes(header: item.h.data), key: key))

        // Other words than the envelope's (the chat shows its blocked line instead): what was shown
        // goes, as this phone's own word.
        let other = ReportedAnswer(id: "a1", text: "You blocked Plain Team.", ai: false, shownAt: date(p), evidence: evidence)
        let second = try #require(try await reported(p, chat: p.teamChat, about: team, [other]).first)
        #expect(second.body.data == other.shownBody)
        await stop(p, p.ana)
    }

    /// A line the app made itself is signed by this phone, under the label no envelope has; only in
    /// Plain Team's chat and about it alone.
    @Test func aLineOfThePhonesOwnIsReportedAsShown() async throws {
        let p = try await phones()
        let team = await p.team.accountID, me = await p.ana.accountID
        let shown = ReportedAnswer(id: "a1", text: "Open Favorites.", ai: false, shownAt: date(p) - 60, evidence: nil)
        let item = try #require(try await reported(p, chat: p.teamChat, about: team, [shown]).first)
        #expect(item.body.data == shown.shownBody)
        var reader = ByteReader(item.h.data)
        let header = try EnvelopeHeader(reading: &reader)
        let own = try #require(await p.ana.engine.own)
        #expect(header.senderAccount == ID16(uuidString: me) && header.recipientAccount == ID16(uuidString: me) && header.senderDevice == own.device)
        #expect(header.envelopeClass == .control && header.notify == .none && header.conversationID == ID16(uuidString: p.teamChat))
        #expect(header.senderTs == UInt64(shown.shownAt.timeIntervalSince1970 * 1000))
        #expect(Identifiers.clientIDTimestamp(header.clientID) == header.senderTs)
        #expect(header.bodyLen == UInt32(shown.shownBody.count) && header.bodyHash == Crypto.sha256(shown.shownBody))
        let key = try #require(await p.ana.engine.deviceKey).publicKey
        #expect(Crypto.verify(signature: item.sig.data, over: ReportedAnswer.signedBytes(header: item.h.data), key: key))
        #expect(!Crypto.verify(signature: item.sig.data, over: Envelope.signedBytes(header: item.h.data), key: key), "never an envelope")

        let ben = await p.ben.accountID
        for (chat, about) in [(p.benChat, ben), (p.benChat, team), (p.teamChat, ben)] {
            await #expect(throws: MessagesError.self) {
                _ = try await p.ana.engine.report(
                    conversationID: chat, category: 4, note: "", reportedAccountIDs: [about], chosenMessageIDs: ["a1"], contextMessageIDs: [],
                    seenThroughSeq: nil, answers: [shown]
                )
            }
        }
        await stop(p, p.ana)
    }

    @Test func deletingThePlainTeamChatTellsPlainTeam() async throws {
        let p = try await phones()
        await p.server.holdBundles(of: "ana", true)
        let turn = try #require(p.ana.engine.teamLogGate).turn
        try await p.ana.engine.deleteConversation(conversationID: p.teamChat)
        // The delete moved the help log's gate: a help chat made before it never opens after it.
        #expect(p.ana.engine.teamLogGate?.turn == turn + 1)
        try await eventually("the notice is queued") { await notices(p.ana).count == 1 }
        let notice = try #require(await notices(p.ana).first)
        let team = await p.team.accountID
        #expect(notice.content.audience == .account && notice.content.toAccount.flatMap(ID16.init(uuidString:)) == ID16(uuidString: team))
        #expect(notice.content.envelopeClass == EnvelopeClass.control.rawValue)
        #expect(await p.ana.engine.pendingTeamForget() == notice.client)
        await p.server.holdBundles(of: "ana", false)
        await p.ana.engine.wakeOutbox()
        try await eventually("the server took it") { await teamSend(p.ana, notice.client) == 1 }
        await p.ana.engine.flushTeamForget()
        #expect(await p.ana.engine.pendingTeamForget() == nil)
        #expect(await notices(p.ana).isEmpty)
        await stop(p, p.ana)
    }

    @Test func deletingAnotherChatSendsNothing() async throws {
        let p = try await phones()
        try await p.ana.engine.deleteConversation(conversationID: p.benChat)
        #expect(await notices(p.ana).isEmpty)
        #expect(await p.ana.engine.pendingTeamForget() == nil)
        // The delete's own copy for Ana's other phones goes; still nothing for Plain Team.
        try await eventually("the outbox is empty") { await count(p.ana, "SELECT count(*) FROM outbox") == 0 }
        #expect(await count(p.ana, "SELECT count(*) FROM team_send") == 0)
        await stop(p, p.ana)
    }

    /// Even by the store path a share import or a notification takes, which skips the send's own
    /// check. Ben's chat takes the same file.
    @Test func plainTeamsChatStoresNoFile() async throws {
        let p = try await phones()
        let url = FileManager.default.temporaryDirectory.appending(path: "plain-forget-file-\(UUID().uuidString).txt")
        try Data("hello".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let file = OutgoingMessage(text: "", attachments: [OutgoingAttachment(kind: .file, file: url, name: "notes.txt")])
        let messages = await count(p.ana, "SELECT count(*) FROM message")
        let teamID = Identifiers.makeClientID(nowMs: await p.ana.engine.nowMs).uuidString
        #expect(await p.ana.engine.storeOutcome(file, id: teamID, conversationID: p.teamChat) == .failed)
        #expect(await count(p.ana, "SELECT count(*) FROM message") == messages)
        #expect(await count(p.ana, "SELECT count(*) FROM attachment") == 0)
        #expect(await count(p.ana, "SELECT count(*) FROM outbox WHERE kind = 0") == 0)
        let benID = Identifiers.makeClientID(nowMs: await p.ana.engine.nowMs).uuidString
        #expect(await p.ana.engine.storeOutcome(file, id: benID, conversationID: p.benChat) == .stored)
        #expect(await count(p.ana, "SELECT count(*) FROM attachment") == 1)
        await stop(p, p.ana)
    }

    /// The app had no anchor for Plain Team when the message was queued. Retry fails it before it
    /// is posted, whether or not a bundle was kept.
    @Test func aMessageFromBeforeTheAnchorNeverGoesToPlainTeam() async throws {
        let server = FakeServer()
        let clock = TestClock()
        let sleep = Self.clockPause(clock)
        let team = await TestDevice.make(transport: server, baseURL: Pair.base, secret: "x", sleep: sleep, now: { clock.now })
        try await team.signUp(name: "team", handle: "team")
        let teamID = await team.accountID
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-forget-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let secrets = InMemorySecretStore()
        let first = await TestDevice.make(
            transport: server, baseURL: Pair.base, secret: "x", secrets: secrets, directory: directory, sleep: sleep, now: { clock.now }
        )
        try await first.signUp(name: "ana", handle: "ana")
        let chat = try await first.engine.openConversation(withAccount: teamID)
        // Without the anchor the DM is an ordinary one.
        await server.refuse("/v1/bundles", times: 1, status: 400, code: "malformed")
        let id = await first.send("hello", in: chat)
        try await eventually("Not Delivered") { await first.item("hello", in: chat)?.delivery == .failed }
        let teamAccount = try #require(ID16(uuidString: teamID))
        let pinned = await first.engine.trust[teamAccount]?.pinnedKey.raw
        let key = try #require(pinned)
        try await first.engine.closeForTest()
        await first.probe.stop()
        let ana = try await launch(server, secrets, directory, sleep, clock) { config in
            config.plainTeam = ID16(uuidString: teamID)
            config.plainTeamKey = key
        }
        await ana.engine.retry(messageID: id, conversationID: chat)
        try await eventually("refused before any post") {
            await count(ana, "SELECT count(*) FROM outbox WHERE kind = 0 AND state = 3 AND last_error = 'plain_team'") == 1
        }
        #expect(await ana.item("hello", in: chat)?.delivery == .failed)
        #expect(await team.texts(in: chat).isEmpty)
        for d in [team, ana] {
            await d.engine.setActive(false)
            await d.probe.stop()
        }
    }

    /// Queued before the phone knew the DM as Plain Team's, then refused (`plain_team`): each
    /// leaves the outbox, the reaction leaves the message, and the text goes back to what was sent.
    @Test func anEditOrReactionPlainTeamRefusesIsTakenBack() async throws {
        let server = FakeServer()
        let clock = TestClock()
        // The phones' clock stands still (their waits move another one), so the edit stays inside
        // its 15 minutes.
        let sleep = Self.clockPause(TestClock())
        let team = await TestDevice.make(transport: server, baseURL: Pair.base, secret: "x", sleep: sleep, now: { clock.now })
        try await team.signUp(name: "team", handle: "team")
        let teamID = await team.accountID
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-forget-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let secrets = InMemorySecretStore()
        let first = await TestDevice.make(
            transport: server, baseURL: Pair.base, secret: "x", secrets: secrets, directory: directory, sleep: sleep, now: { clock.now }
        )
        try await first.signUp(name: "ana", handle: "ana")
        let chat = try await first.engine.openConversation(withAccount: teamID)
        let id = await first.send("hello", in: chat)
        try await eventually("sent") { await first.item("hello", in: chat)?.delivery ?? .sending >= .sent }
        let teamAccount = try #require(ID16(uuidString: teamID))
        let key = try #require(await first.engine.trust[teamAccount]?.pinnedKey.raw)
        try await first.engine.closeForTest()
        await first.probe.stop()
        let ana = try await launch(server, secrets, directory, sleep, clock) { config in
            config.plainTeam = ID16(uuidString: teamID)
            config.plainTeamKey = key
        }
        try await ana.engine.edit(messageID: id, conversationID: chat, text: "hello again")
        try await eventually("the edit is refused and taken back") {
            let queued = await count(ana, "SELECT count(*) FROM outbox WHERE kind = 1")
            let back = await ana.item("hello", in: chat) != nil
            return queued == 0 && back
        }
        try await ana.engine.react(emoji: "👍", messageID: id, conversationID: chat)
        try await eventually("the reaction is refused and goes") {
            let queued = await count(ana, "SELECT count(*) FROM outbox WHERE kind = 3")
            let shown = await count(ana, "SELECT count(*) FROM reaction")
            return queued == 0 && shown == 0
        }
        #expect(await count(ana, "SELECT edit_count FROM message WHERE body = 'hello'") == 0)
        #expect(await count(ana, "SELECT count(*) FROM message_edit") == 0)
        #expect(await ana.item("hello", in: chat)?.reactions.isEmpty == true)

        // Two edits an earlier build kept as refused (marked only): the next connect takes both
        // back.
        await ana.engine.setActive(false)
        await ana.engine.stopLoops()
        try await ana.engine.edit(messageID: id, conversationID: chat, text: "hello twice")
        try await ana.engine.edit(messageID: id, conversationID: chat, text: "hello thrice")
        _ = try await ana.engine.store?.write { db in
            try db.execute(sql: "UPDATE outbox SET state = 3, last_error = 'plain_team' WHERE kind = 1")
        }
        #expect(await ana.item("hello thrice", in: chat) != nil)
        await ana.engine.didConnect()
        #expect(await ana.item("hello", in: chat) != nil)
        #expect(await count(ana, "SELECT count(*) FROM outbox WHERE kind = 1") == 0)
        #expect(await count(ana, "SELECT count(*) FROM message_edit") == 0)
        #expect(await count(ana, "SELECT max(edit_count) FROM message") == 0)
        for d in [team, ana] {
            await d.engine.setActive(false)
            await d.probe.stop()
        }
    }

    /// Her first phone learns of the delete from its sync.
    @Test func theDeletingPhoneTellsAndHerOtherPhoneDoesNot() async throws {
        let p = try await phones()
        let secrets = InMemorySecretStore()
        let account = try #require(ID16(uuidString: await p.ana.accountID))
        try secrets.store(try #require(try p.anaSecrets.accountKey(account)), account: account)
        let ana2 = await TestDevice.make(
            transport: p.server, baseURL: Pair.base, secret: "x", secrets: secrets, sleep: p.sleep, now: { p.clock.now }, configure: p.anchor
        )
        try await ana2.engine.signInForDevelopment(name: "ana")
        try await eventually("Ana's second phone is ready") { await ana2.probe.account.isReady }
        await ana2.engine.setActive(true)
        try await eventually("it is connected") { await ana2.probe.connection == .connected }
        // The copy for her own phones brings the chat to the second.
        _ = await p.ana.send("hello", in: p.teamChat)
        try await eventually("it has the chat") { await ana2.probe.conversations.contains { $0.id == p.teamChat } }

        try await ana2.engine.deleteConversation(conversationID: p.teamChat)
        let client = try #require(await ana2.engine.pendingTeamForget())
        try await eventually("the server took it") { await teamSend(ana2, client) == 1 }
        try await eventually("gone on her first phone") { await p.ana.probe.conversations.contains { $0.id == p.teamChat } == false }
        await p.ana.engine.flushTeamForget()
        #expect(await p.ana.engine.pendingTeamForget() == nil)
        #expect(await notices(p.ana).isEmpty)
        #expect(await count(p.ana, "SELECT count(*) FROM team_send") == 0)
        await stop(p, p.ana, ana2)
    }

    /// The outbox alone retries only within a day.
    @Test func aNoticeQueuedOfflineGoesAfterARelaunchDaysLater() async throws {
        let p = try await phones()
        await p.server.holdBundles(of: "ana", true)
        try await p.ana.engine.deleteConversation(conversationID: p.teamChat)
        try await eventually("the notice gave up for now") { await notices(p.ana).first?.state == StoredOutboxState.failed.rawValue }
        let client = await notices(p.ana).first?.client
        try await p.ana.engine.closeForTest()
        await p.ana.probe.stop()
        p.clock.advance(2 * 24 * 60 * 60)
        await p.server.holdBundles(of: "ana", false)

        let back = try await launch(p.server, p.anaSecrets, p.directory, p.sleep, p.clock, p.anchor)
        try await eventually("the server took it", seconds: 30) { await teamSend(back, client) == 1 }
        await back.engine.flushTeamForget()
        #expect(await back.engine.pendingTeamForget() == nil)
        await stop(p, back)
    }

    /// The server would drop it.
    @Test func aBlockHoldsTheNoticeUntilUnblocked() async throws {
        let p = try await phones()
        let team = await p.team.accountID
        try await p.ana.engine.setBlocked(true, accountID: team)
        try await p.ana.engine.deleteConversation(conversationID: p.teamChat)
        let client = try #require(await p.ana.engine.pendingTeamForget())
        #expect(await notices(p.ana).isEmpty)
        try await p.ana.engine.setBlocked(false, accountID: team)
        try await eventually("the server took it") { await teamSend(p.ana, client) == 1 }
        await stop(p, p.ana)
    }

    /// The server drops the notice and says it took it, so it goes again under a new id (the server
    /// would take the old one as sent).
    @Test func aBlockWhileTheNoticeIsOnItsWaySendsItAgainAfterTheUnblock() async throws {
        let p = try await phones()
        await p.server.modelBlocks(true)
        let team = await p.team.accountID
        await p.server.holdBundles(to: "team")
        try await p.ana.engine.deleteConversation(conversationID: p.teamChat)
        let first = try #require(await p.ana.engine.pendingTeamForget())
        try await eventually("the notice is on its way") { await p.server.waitingBundles(to: "team") == 1 }
        try await p.ana.engine.setBlocked(true, accountID: team)
        await p.server.releaseBundles(to: "team")
        try await eventually("the server answered it") { await teamSend(p.ana, first) == 2 }
        #expect(await p.server.deliveredClients(to: "team").isEmpty, "the block let it through")
        try await p.ana.engine.setBlocked(false, accountID: team)
        try await eventually("Plain Team got the notice", seconds: 15) { await !p.server.deliveredClients(to: "team").isEmpty }
        let delivered = await p.server.deliveredClients(to: "team")
        #expect(delivered.count == 1 && delivered.first != first)
        try await eventually("it is settled") { await p.ana.engine.pendingTeamForget() == nil }
        await stop(p, p.ana)
    }

    /// The block voids the notice if Plain Team had not read it yet, which the phone cannot see.
    @Test func aBlockSoonAfterTheNoticeWasTakenSendsItAgain() async throws {
        let p = try await phones()
        await p.server.modelBlocks(true)
        let team = await p.team.accountID
        // Plain Team's device is closed, so the notice stays queued for it: a block voids only what
        // is queued.
        try await p.team.engine.closeForTest()
        try await p.ana.engine.deleteConversation(conversationID: p.teamChat)
        let first = try #require(await p.ana.engine.pendingTeamForget())
        try await eventually("the server took it") { await teamSend(p.ana, first) == 1 }
        #expect(await p.server.deliveredClients(to: "team") == [first])
        p.clock.advance(60 * 60)
        try await p.ana.engine.setBlocked(true, accountID: team)
        #expect(await p.server.deliveredClients(to: "team").isEmpty, "the block did not void it")
        try await p.ana.engine.setBlocked(false, accountID: team)
        try await eventually("Plain Team got the notice again", seconds: 15) { await !p.server.deliveredClients(to: "team").isEmpty }
        let delivered = await p.server.deliveredClients(to: "team")
        #expect(delivered.count == 1 && delivered.first != first)
        await stop(p, p.ana)
    }

    /// Longer ago than `teamForgetUnsureAfter`: a second notice would delete a newer chat.
    @Test func aBlockLongAfterTheNoticeWasTakenSendsNothingMore() async throws {
        let p = try await phones()
        await p.server.modelBlocks(true)
        let team = await p.team.accountID
        // Plain Team's device is closed, so the notice stays queued for it: a block voids only what
        // is queued.
        try await p.team.engine.closeForTest()
        try await p.ana.engine.deleteConversation(conversationID: p.teamChat)
        let first = try #require(await p.ana.engine.pendingTeamForget())
        try await eventually("the server took it") { await teamSend(p.ana, first) == 1 }
        p.clock.advance(2 * 24 * 60 * 60) // past `FixedChoices.teamForgetUnsureAfter` (a day)
        try await p.ana.engine.setBlocked(true, accountID: team)
        try await p.ana.engine.setBlocked(false, accountID: team)
        #expect(await p.ana.engine.pendingTeamForget() == nil)
        #expect(await notices(p.ana).isEmpty)
        #expect(await p.server.deliveredClients(to: "team").isEmpty)
        await stop(p, p.ana)
    }

    // MARK: A Send to Abe queued before a block (Codex, 2026-12-16)

    /// A report's device card, as the help chat queues it: it says Sent only once the server took
    /// it.
    private func queueTeamBody(_ p: Phones) async throws -> String {
        try await p.ana.engine.sendTeamBody(TeamBodies.deviceDeclined(inReplyTo: "r1"), conversationID: p.teamChat)
    }

    /// The server takes the post and drops it between blocked accounts, so the phone must not call
    /// it sent.
    @Test func aTeamBodyOnItsWayWhenPlainTeamIsBlockedIsNotSent() async throws {
        let p = try await phones()
        await p.server.modelBlocks(true)
        let team = await p.team.accountID
        await p.server.holdBundles(to: "team")
        let client = try await queueTeamBody(p)
        try await eventually("it is on its way") { await p.server.waitingBundles(to: "team") == 1 }
        try await p.ana.engine.setBlocked(true, accountID: team)
        let taken = await p.server.acceptedBundles
        await p.server.releaseBundles(to: "team")
        // The phone's late "taken" must not turn the withdrawn body into Sent.
        try await eventually("the server took it") { await p.server.acceptedBundles > taken }
        // A later body goes after it in the same outbox: once that one settled, so had the first.
        let later = try await p.ana.engine.sendTeamBody(TeamBodies.deviceDeclined(inReplyTo: "r2"), conversationID: p.teamChat)
        try await eventually("the later body settled") { await p.ana.engine.teamSendStates([later])[later] != .pending }
        #expect(await p.ana.engine.teamSendStates([later])[later] == .refused, "a body answered while Plain Team is blocked showed Sent")
        try await eventually("it is settled") { await p.ana.engine.teamSendStates([client])[client] != .pending }
        #expect(await p.ana.engine.teamSendStates([client])[client] == .refused, "Sent for a body Plain Team never got")
        #expect(await p.server.deliveredClients(to: "team").isEmpty)
        await stop(p, p.ana)
    }

    /// The server would drop it and say it took it, so it never goes, not after the unblock either.
    @Test func aTeamBodyQueuedOfflineIsWithdrawnByABlock() async throws {
        let p = try await phones()
        await p.server.modelBlocks(true)
        let team = await p.team.accountID
        await p.server.fail("/v1/bundles", times: Int.max, of: "ana")
        let client = try await queueTeamBody(p)
        try await eventually("a try failed") { await count(p.ana, "SELECT count(*) FROM outbox WHERE kind = 5 AND attempts > 0") > 0 }
        try await p.ana.engine.setBlocked(true, accountID: team)
        try await eventually("it is withdrawn") { await p.ana.engine.teamSendStates([client])[client] == .refused }
        await p.server.fail("/v1/bundles", times: 0, of: "ana")
        await p.ana.engine.setActive(false)
        await p.ana.engine.setActive(true)
        try await eventually("connected") { await p.ana.probe.connection == .connected }
        try await p.ana.engine.setBlocked(false, accountID: team)
        // Something after it goes, so the outbox had its turn.
        let after = try await queueTeamBody(p)
        try await eventually("the later body went") { await p.ana.engine.teamSendStates([after])[after] == .taken }
        #expect(await p.ana.engine.teamSendStates([client])[client] == .refused)
        let delivered = await p.server.deliveredClients(to: "team")
        #expect(delivered.contains(after) && !delivered.contains(client), "the withdrawn body went after all: \(delivered)")
        await stop(p, p.ana)
    }

    // MARK: The help log on Ana's other phone (review r20)

    private func secondPhone(_ p: Phones) async throws -> TestDevice {
        let secrets = InMemorySecretStore()
        let account = try #require(ID16(uuidString: await p.ana.accountID))
        try secrets.store(try #require(try p.anaSecrets.accountKey(account)), account: account)
        let ana2 = await TestDevice.make(
            transport: p.server, baseURL: Pair.base, secret: "x", secrets: secrets, sleep: p.sleep, now: { p.clock.now }, configure: p.anchor
        )
        try await ana2.engine.signInForDevelopment(name: "ana")
        try await eventually("Ana's second phone is ready") { await ana2.probe.account.isReady }
        await ana2.engine.setActive(true)
        try await eventually("it is connected") { await ana2.probe.connection == .connected }
        return ana2
    }

    /// As the app keeps it (inside Messages' folder).
    private func helpLog(_ p: Phones) async throws -> (folder: URL, file: URL) {
        let folder = p.directory.appending(path: "PlainTeam-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "\(await p.ana.accountID.lowercased()).json")
        try Data(#"{"entries":[],"reports":[]}"#.utf8).write(to: file)
        return (folder, file)
    }

    /// Plain Team's and Ben's phones closed: a receipt from either takes a newer seq in the chat,
    /// which could reach Ana's first phone after her second phone's delete point and keep the chat
    /// there.
    private func quietPeers(_ p: Phones) async throws {
        try await p.team.engine.closeForTest()
        try await p.ben.engine.closeForTest()
    }

    /// For a failure message.
    private func chatRecord(_ d: TestDevice, _ chat: String) async -> String {
        let listed = await d.probe.conversations.first { $0.id == chat }
        let entry = listed.map { "listed (waiting \($0.isWaitingForAccept), preview \($0.preview ?? "nil"))" } ?? "not listed"
        guard let store = await d.engine.store else { return "no store; \(entry)" }
        let row = try? await store.read { db -> String in
            guard let row = try Row.fetchOne(
                db, sql: "SELECT id, state, last_seq, ingest_seq, cleared_seq FROM conversation WHERE server_id = ?", arguments: [chat]
            ) else { return "no row" }
            let seqs = try Row.fetchAll(
                db, sql: "SELECT seq FROM message WHERE conversation_id = ? AND seq IS NOT NULL ORDER BY seq", arguments: [row["id"] as Int64]
            ).map { $0["seq"] as Int64 }
            return "state \(row["state"] as Int64), last \(row["last_seq"] as Int64), ingest \(row["ingest_seq"] as Int64), "
                + "cleared \(row["cleared_seq"] as Int64), seqs \(seqs)"
        }
        return "\(row ?? "read failed"); \(entry)"
    }

    /// As `deleteConversation` reckons it.
    private func deleteThrough(_ d: TestDevice, _ chat: String) async -> Int64 {
        guard let store = await d.engine.store else { return 0 }
        let through = try? await store.read { db -> Int64 in
            guard let row = try Row.fetchOne(db, sql: "SELECT id, last_seq, ingest_seq FROM conversation WHERE server_id = ?", arguments: [chat])
            else { return 0 }
            let newest = try db.int("SELECT max(seq) FROM message WHERE conversation_id = ?", [row["id"] as Int64]) ?? 0
            return max(row["last_seq"] as Int64, row["ingest_seq"] as Int64, newest)
        }
        return through ?? 0
    }

    /// Whether a delete on `d` would cover everything `other` holds of `chat`: `d` knows its newest
    /// seq, and `other` has nothing unsent there (the server would give it a seq past the delete
    /// point).
    private func covers(_ d: TestDevice, _ chat: String, _ other: TestDevice) async -> Bool {
        let theirs = await deleteThrough(other, chat)
        guard theirs > 0, await unsent(other, chat) == 0 else { return false }
        return await deleteThrough(d, chat) >= theirs
    }

    private func seqOf(_ d: TestDevice, _ id: String, in chat: String) async -> Int64? {
        guard let store = await d.engine.store, let client = ID16(uuidString: id) else { return nil }
        let seq = try? await store.read { db -> Int64? in
            try db.int(
                "SELECT seq FROM message WHERE client_id = ? AND conversation_id = (SELECT id FROM conversation WHERE server_id = ?)",
                [client.bytes, chat]
            )
        }
        return seq ?? nil
    }

    private func unsent(_ d: TestDevice, _ chat: String) async -> Int64 {
        guard let store = await d.engine.store else { return -1 }
        let n = try? await store.read { db -> Int64 in
            try db.int(
                "SELECT count(*) FROM message WHERE seq IS NULL AND conversation_id = (SELECT id FROM conversation WHERE server_id = ?)", [chat]
            ) ?? 0
        }
        return n ?? -1
    }

    /// Deleting another chat there leaves the log.
    @MainActor @Test func aDeleteOnAnotherPhoneErasesThisPhonesHelpLog() async throws {
        let p = try await phones()
        let ana2 = try await secondPhone(p)
        try await quietPeers(p)
        let (folder, file) = try await helpLog(p)
        var service: MessagesService? = MessagesService(backend: p.ana.engine)
        service?.teamHelpDirectory = folder
        _ = await p.ana.send("hello", in: p.teamChat)
        let hi = await p.ana.send("hi", in: p.benChat)
        // A delete covers what the deleting phone knows of the chat, so one made before it knew of
        // "hi" would rightly leave the chat here: the second phone must hold "hi"'s own seq.
        try await eventually("the second phone knows both chats' messages, \"hi\" included") {
            let team = await covers(ana2, p.teamChat, p.ana), ben = await covers(ana2, p.benChat, p.ana)
            guard team, ben, let seq = await seqOf(p.ana, hi, in: p.benChat) else { return false }
            return await deleteThrough(ana2, p.benChat) >= seq
        }
        try await ana2.engine.deleteConversation(conversationID: p.benChat)
        do {
            try await eventually("Ben's chat is gone on the first phone") { await p.ana.probe.conversations.contains { $0.id == p.benChat } == false }
        } catch {
            let first = await chatRecord(p.ana, p.benChat), second = await chatRecord(ana2, p.benChat)
            Issue.record("Ben's chat on the first phone: \(first); on the second: \(second)")
            throw error
        }
        #expect(FileManager.default.fileExists(atPath: file.path), "another chat's delete erased the help log")

        try await ana2.engine.deleteConversation(conversationID: p.teamChat)
        try await eventually("Plain Team's chat is gone on the first phone") { await p.ana.probe.conversations.contains { $0.id == p.teamChat } == false }
        try await eventually("the help log is erased", seconds: 15) { !FileManager.default.fileExists(atPath: file.path) }
        service = nil
        await stop(p, p.ana, ana2)
    }

    /// Plain is closed before the erase runs.
    @MainActor @Test func aDeleteOnAnotherPhoneErasesTheHelpLogAfterARelaunch() async throws {
        let p = try await phones()
        let ana2 = try await secondPhone(p)
        try await quietPeers(p)
        let (folder, file) = try await helpLog(p)
        _ = await p.ana.send("hello", in: p.teamChat)
        try await eventually("the second phone knows the chat's message") { await covers(ana2, p.teamChat, p.ana) }
        try await ana2.engine.deleteConversation(conversationID: p.teamChat)
        try await eventually("gone on the first phone") { await p.ana.probe.conversations.contains { $0.id == p.teamChat } == false }
        #expect(FileManager.default.fileExists(atPath: file.path))
        try await p.ana.engine.closeForTest()
        await p.ana.probe.stop()

        let back = try await launch(p.server, p.anaSecrets, p.directory, p.sleep, p.clock, p.anchor)
        var service: MessagesService? = MessagesService(backend: back.engine)
        service?.teamHelpDirectory = folder
        try await eventually("the help log is erased", seconds: 15) { !FileManager.default.fileExists(atPath: file.path) }
        service = nil
        await stop(p, back, ana2)
    }

    /// The engine's gate is open before the account's first event, so a help chat reads its saved
    /// log and can save again.
    @MainActor @Test func aRelaunchedAccountOpensItsHelpLog() async throws {
        let p = try await phones()
        let (folder, file) = try await helpLog(p)
        try await p.ana.engine.closeForTest()
        await p.ana.probe.stop()

        let back = try await launch(p.server, p.anaSecrets, p.directory, p.sleep, p.clock, p.anchor)
        let service = MessagesService(backend: back.engine)
        service.teamHelpDirectory = folder
        try await eventually("the account is ready") { await MainActor.run { service.account.isReady } }
        let (data, lease) = await service.teamLog.open(file, account: service.teamLog.account)
        #expect(data != nil, "the saved help log was not read after the relaunch")
        #expect(lease > 0, "the help chat cannot save after the relaunch")
        await stop(p, back)
    }

    /// Here a folder the phone may not write. Once the removal can work, a retry erases the log
    /// with no new delete.
    @MainActor @Test func aFailedHelpLogRemovalStaysOwed() async throws {
        let p = try await phones()
        let ana2 = try await secondPhone(p)
        try await quietPeers(p)
        let (folder, file) = try await helpLog(p)
        let service = MessagesService(backend: p.ana.engine)
        service.teamHelpDirectory = folder
        service.teamHelpEraseRetries = [.milliseconds(500), .seconds(1), .seconds(2), .seconds(4), .seconds(8)]
        let cleared = ClearCount()
        service.onTeamChatCleared = { _ in cleared.n += 1 }
        _ = await p.ana.send("hello", in: p.teamChat)
        try await eventually("the second phone knows the chat's message") { await covers(ana2, p.teamChat, p.ana) }
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path) }
        try await ana2.engine.deleteConversation(conversationID: p.teamChat)
        try await eventually("gone on the first phone") { await p.ana.probe.conversations.contains { $0.id == p.teamChat } == false }
        try await eventually("the erase was tried") {
            let tried = await MainActor.run { cleared.n >= 1 }
            guard tried else { return false }
            return await service.teamLog.isErasing
        }
        #expect(FileManager.default.fileExists(atPath: file.path), "the setup's removal did not fail")
        #expect(await p.ana.engine.teamHelpEraseOwed() != nil, "a failed removal cleared the erase owed")
        // A help chat opened meanwhile never reads the deleted log back.
        #expect(await service.teamLog.open(file).data == nil, "a help chat opened while the erase is owed read the deleted log")

        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
        try await eventually("the help log is erased on a retry, with no new delete", seconds: 20) { !FileManager.default.fileExists(atPath: file.path) }
        try await eventually("no erase is owed any more") { await p.ana.engine.teamHelpEraseOwed() == nil }
        await stop(p, p.ana, ana2)
    }
}

extension TeamForgetTests {
    /// The old log is never read meanwhile.
    @MainActor @Test func aDeleteHereWhoseRemovalFailsStaysOwed() async throws {
        let p = try await phones()
        let (folder, file) = try await helpLog(p)
        let service = MessagesService(backend: p.ana.engine)
        service.teamHelpDirectory = folder
        service.teamHelpEraseRetries = [.milliseconds(500), .seconds(1), .seconds(2), .seconds(4), .seconds(8)]
        let cleared = ClearCount()
        service.onTeamChatCleared = { _ in cleared.n += 1 }
        try await eventually("the service knows the account") { await MainActor.run { service.account.isReady } }
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path) }
        try await service.deleteConversation(p.teamChat)
        try await eventually("the erase was tried") {
            let tried = await MainActor.run { cleared.n >= 1 }
            guard tried else { return false }
            return await service.teamLog.isErasing
        }
        #expect(FileManager.default.fileExists(atPath: file.path), "the setup's removal did not fail")
        #expect(await p.ana.engine.teamHelpEraseOwed() != nil, "a delete here whose removal failed owes no erase")
        #expect(await service.teamLog.open(file).data == nil, "a help chat opened while the erase is owed read the deleted log")

        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
        try await eventually("the help log is erased on a retry, with no new delete", seconds: 20) { !FileManager.default.fileExists(atPath: file.path) }
        try await eventually("no erase is owed any more") { await p.ana.engine.teamHelpEraseOwed() == nil }
        await stop(p, p.ana)
    }

    /// Help entries take no seq, so the second delete clears nothing new.
    @Test func aSecondDeleteWithTheSameCutoffOwesTheEraseAgain() async throws {
        let p = try await phones()
        let ana2 = try await secondPhone(p)
        try await quietPeers(p)
        _ = await p.ana.send("hello", in: p.teamChat)
        try await eventually("the second phone knows the chat's message") { await covers(ana2, p.teamChat, p.ana) }
        let turn = try #require(p.ana.engine.teamLogGate).turn
        try await ana2.engine.deleteConversation(conversationID: p.teamChat)
        try await eventually("the first phone owes the erase") { await p.ana.engine.teamHelpEraseOwed() != nil }
        #expect((p.ana.engine.teamLogGate?.turn ?? turn) > turn)
        let first = try #require(await p.ana.engine.teamHelpEraseOwed())
        await p.ana.engine.teamHelpErased(first)
        #expect(await p.ana.engine.teamHelpEraseOwed() == nil)
        #expect(await p.ana.engine.teamHelpEraseState() == .none)
        // The cutoff may be the one already cleared (help entries take no seq): a delete's sync
        // message owes the erase anyway; the settings record does not.
        let team = try #require(ID16(uuidString: await p.team.accountID))
        let store = try #require(await p.ana.engine.store)
        let chat = p.teamChat
        let owes: (sync: Bool, record: Bool) = try await store.write { db in
            guard let row = try db.int("SELECT id FROM conversation WHERE server_id = ?", [chat]),
                  let cleared = try db.int("SELECT cleared_seq FROM conversation WHERE id = ?", [row])
            else { return (false, true) }
            let record = try MessagesEngine.oweTeamHelpErase(row, through: UInt64(max(0, cleared)), team: team, nowMs: 1, in: db)
            let sync = try MessagesEngine.oweTeamHelpErase(row, through: UInt64(max(0, cleared)), team: team, nowMs: 2, repeated: true, in: db)
            return (sync, record)
        }
        #expect(owes.sync, "a delete with the cutoff already cleared owes no erase")
        #expect(!owes.record, "the settings record owes an erase for nothing new")
        let owedBySync = try #require(await p.ana.engine.teamHelpEraseOwed())
        await p.ana.engine.teamHelpErased(owedBySync)
        try await ana2.engine.deleteConversation(conversationID: p.teamChat)
        try await eventually("the first phone owes the erase again") {
            guard let again = await p.ana.engine.teamHelpEraseOwed() else { return false }
            return again != first && again != owedBySync
        }
        await stop(p, p.ana, ana2)
    }

    /// One delete reaches another phone twice, by the settings record and by its sync, in either
    /// order, and owes the erase once, by its id: a chat reopened between the two keeps its
    /// entries. A second delete with the same cutoff has its own id. Without ids (an older sender)
    /// the sync always owes it, and the record only when it clears more.
    @Test func oneDeleteSeenTwiceOwesTheEraseOnce() async throws {
        let p = try await phones()
        let team = try #require(ID16(uuidString: await p.team.accountID))
        let store = try #require(await p.ana.engine.store)
        let chat = p.teamChat
        let got: [Bool] = try await store.write { db in
            guard let row = try db.int("SELECT id FROM conversation WHERE server_id = ?", [chat]),
                  let cleared = try db.int("SELECT cleared_seq FROM conversation WHERE id = ?", [row])
            else { return [] }
            let x = UInt64(max(0, cleared)) + 10
            // As the record and the sync do.
            func clear() throws { try db.execute(sql: "UPDATE conversation SET cleared_seq = ? WHERE id = ?", arguments: [Int64(x), row]) }
            func record(_ id: String?) throws -> Bool {
                defer { try? clear() }
                return try MessagesEngine.oweTeamHelpErase(row, through: x, team: team, nowMs: 1_000, deleteID: id, in: db)
            }
            func sync(_ id: String?) throws -> Bool {
                defer { try? clear() }
                return try MessagesEngine.oweTeamHelpErase(row, through: x, team: team, nowMs: 2_000, repeated: true, deleteID: id, in: db)
            }
            return [
                try record("delete-1"), try sync("delete-1"), // record first, then its sync: once
                try sync("delete-2"), try record("delete-2"), // a second delete, same cutoff: sync first, then its record
                try sync("delete-3"),                         // a third, whose record never came
                try record(nil), try sync(nil),               // an older sender: the record owes nothing new, the sync owes
            ]
        }
        #expect(got == [true, false, true, false, true, false, true])
        let token = try #require(await p.ana.engine.teamHelpEraseOwed())
        #expect(TeamEraseToken.serial(token) == 4, "four erases owed, counted in order")
        await stop(p, p.ana)
    }

    @Test func deletingAnotherChatHereOwesNoErase() async throws {
        let p = try await phones()
        let turn = p.ana.engine.teamLogGate?.turn
        try await p.ana.engine.deleteConversation(conversationID: p.benChat)
        #expect(await p.ana.engine.teamHelpEraseOwed() == nil)
        #expect(p.ana.engine.teamLogGate?.turn == turn, "another chat's delete moved the help log's gate")
        await stop(p, p.ana)
    }
}

@MainActor final class ClearCount { var n = 0 }
