import BrowserCore
import Foundation
@testable import Messages
import MessagesCore
import PlainSQLite
import Testing

/// Countdowns through the engine: three people on the scripted server, and what every phone folds.
@Suite(.serialized, .timeLimit(.minutes(3))) struct CountdownEngineTests {
    let server = FakeServer()
    // A real 5 ms sleep keeps the retry loops from spinning the CPU.
    static let fastSleep: @Sendable (TimeInterval) async -> Void = { _ in try? await Task.sleep(for: .milliseconds(5)) }

    private func person(_ name: String) async throws -> TestDevice {
        let d = await TestDevice.make(transport: server, baseURL: Pair.base, secret: "x", secrets: InMemorySecretStore(), sleep: Self.fastSleep)
        try await d.signUp(name: name, handle: name)
        await d.engine.setActive(true)
        try await eventually("stream") { await d.probe.connection == .connected }
        return d
    }

    private func group(of ana: TestDevice, with others: [TestDevice]) async throws -> String {
        var ids = [String]()
        for d in others {
            let id = await d.accountID
            ids.append(id)
            _ = try await ana.engine.openConversation(withAccount: id)
        }
        let group = try await ana.engine.createGroup(name: "Game night", memberAccountIDs: ids)
        for d in others { try await eventually("the group reaches everyone") { await d.probe.conversations.contains { $0.id == group } } }
        return group
    }

    private func sendCountdown(_ d: TestDevice, _ text: String, seconds: Int, in conversation: String) async -> String {
        let id = Identifiers.makeClientID(nowMs: await d.engine.nowMs).uuidString
        let countdown = OutgoingCountdown(durationS: seconds, words: "\(seconds / 60) min", emptyText: "On in \(seconds / 60) min")
        await d.engine.send(OutgoingMessage(text: text, countdown: countdown), id: id, sentAt: Date(), conversationID: conversation)
        return id
    }

    private func countdown(_ d: TestDevice, _ id: String, in conversation: String) async -> MessageCountdown? {
        await d.engine.messages(conversationID: conversation, limit: 200).items.first { $0.id == id }?.countdown
    }

    private func stop(_ devices: [TestDevice]) async { for d in devices { await d.engine.setActive(false) } }

    @Test func countdownFlowsThroughTheEngine() async throws {
        let ana = try await person("ana"), ben = try await person("ben"), cy = try await person("cy")
        let group = try await group(of: ana, with: [ben, cy])
        let id = await sendCountdown(ana, "I'm on", seconds: 600, in: group)

        // The words come without the line that old builds read.
        for d in [ana, ben, cy] {
            try await eventually("the countdown runs") { await countdown(d, id, in: group)?.phase == .running }
            #expect(await d.said(in: group).last == "I'm on")
        }
        let end = try #require(await countdown(ben, id, in: group)?.end)
        #expect(abs(end.timeIntervalSinceNow - 600) < 15)
        #expect(await countdown(ana, id, in: group)?.isMine == true)
        #expect(await countdown(ben, id, in: group)?.isMine == false)

        try await ben.engine.answerCountdown(.going, messageID: id, conversationID: group)
        try await cy.engine.answerCountdown(.late, messageID: id, conversationID: group)
        try await eventually("Ana sees the answers and Ben sees his self-copy") {
            let anaAnswers = await countdown(ana, id, in: group)?.answers.map { "\($0.person.handle ?? "")=\($0.answer.rawValue)" }
            let benMine = await countdown(ben, id, in: group)?.myAnswer
            return anaAnswers == ["ben=in", "cy=late"] && benMine == .going
        }
        #expect(await countdown(ben, id, in: group)?.myAnswer == .going)

        await #expect(throws: MessagesError.self) { try await ben.engine.changeCountdown(messageID: id, conversationID: group, change: .extend, words: "+5 min") }
        try await ana.engine.changeCountdown(messageID: id, conversationID: group, change: .extend, words: "+5 min")
        for d in [ana, ben, cy] {
            try await eventually("extended everywhere") { await countdown(d, id, in: group)?.extensions == 1 }
        }
        let later = try #require(await countdown(cy, id, in: group)?.end)
        #expect(abs(later.timeIntervalSince(end) - 300) < 2)

        try await ana.engine.changeCountdown(messageID: id, conversationID: group, change: .cancel, words: "Cancelled the countdown")
        for d in [ana, ben, cy] {
            try await eventually("cancelled everywhere") { await countdown(d, id, in: group)?.phase == .cancelled }
        }
        await #expect(throws: MessagesError.self) { try await cy.engine.answerCountdown(.going, messageID: id, conversationID: group) }
        #expect(await countdown(ana, id, in: group)?.answers.count == 2)
        // The server hears the key and the numbers, never words.
        let members = await server.countdownMembers
        #expect(members.count == 3)
        #expect(members.first?.hasPrefix("start:") == true && members.first?.hasSuffix(":600") == true)
        #expect(members.dropFirst().first?.hasPrefix("add:") == true && members.last?.hasPrefix("cancel:") == true)
        let memberKeys = Set(members.map { $0.split(separator: ":")[1] })
        #expect(memberKeys.count == 1)
        await stop([ana, ben, cy])
    }

    /// The sender has no answer; a plain reaction clears one while the countdown runs.
    @Test func plainReactionClearsAnAnswer() async throws {
        let ana = try await person("ana"), ben = try await person("ben")
        let group = try await group(of: ana, with: [ben])
        let id = await sendCountdown(ana, "Squads", seconds: 600, in: group)
        try await eventually("Ben has it") { await countdown(ben, id, in: group)?.phase == .running }
        await #expect(throws: MessagesError.self) { try await ana.engine.answerCountdown(.going, messageID: id, conversationID: group) }
        try await ben.engine.answerCountdown(.late, messageID: id, conversationID: group)
        try await eventually("Ana sees Late") { await countdown(ana, id, in: group)?.answers.first?.answer == .late }
        try await ben.engine.react(emoji: "❤️", messageID: id, conversationID: group)
        try await eventually("the heart clears it") { await countdown(ana, id, in: group)?.answers.isEmpty == true }
        await stop([ana, ben])
    }

    /// With nothing typed no line is added; with words, the line for old builds is stored, and
    /// stripped in this build.
    @Test func emptyTextAndTheLine() async throws {
        let ana = try await person("ana"), ben = try await person("ben")
        let group = try await group(of: ana, with: [ben])
        let empty = await sendCountdown(ana, "", seconds: 1200, in: group)
        try await eventually("Ben reads the empty one") { await ben.said(in: group).contains("On in 20 min") }
        #expect(await countdown(ben, empty, in: group)?.durationS == 1200)
        // A chat has one running countdown.
        try await ana.engine.changeCountdown(messageID: empty, conversationID: group, change: .cancel, words: "Cancelled the countdown")
        try await eventually("empty cancelled") { await countdown(ben, empty, in: group)?.phase == .cancelled }
        let words = await sendCountdown(ana, "Rocket League", seconds: 300, in: group)
        try await eventually("Ben reads the words") { await countdown(ben, words, in: group) != nil }
        #expect(await ben.said(in: group).last == "Rocket League")
        await stop([ana, ben])
    }

    /// A reply's quote has no line for old builds either.
    @Test func editChangesLabelOnly() async throws {
        let ana = try await person("ana"), ben = try await person("ben")
        let group = try await group(of: ana, with: [ben])
        let id = await sendCountdown(ana, "I'm on", seconds: 600, in: group)
        try await eventually("Ben has it") { await countdown(ben, id, in: group)?.phase == .running }
        let end = await countdown(ben, id, in: group)?.end
        _ = await ben.send("same", in: group, replyTo: id)
        try await eventually("the quote is the words") {
            await ben.engine.messages(conversationID: group, limit: 200).items.first { $0.text == "same" }?.reply?.text == "I'm on"
        }
        try await ana.engine.edit(messageID: id, conversationID: group, text: "I'm on now")
        try await eventually("the new words") { await ben.engine.messages(conversationID: group, limit: 200).items.first { $0.id == id }?.text == "I'm on now" }
        #expect(await countdown(ben, id, in: group)?.end == end)
        await stop([ana, ben])
    }

    /// Words that fit with a mention, but not with the mention and the line, go without the
    /// mention.
    @Test func anEditsMentionsFitWithTheLine() async throws {
        let ana = try await person("ana"), ben = try await person("ben")
        let group = try await group(of: ana, with: [ben])
        let benID = await ben.accountID
        let id = await sendCountdown(ana, "I'm on", seconds: 600, in: group)
        try await eventually("Ben has it") { await countdown(ben, id, in: group)?.phase == .running }
        let line = "\n⏱ 10 min"
        let mention = MentionRange(account: try #require(ID16(uuidString: benID)), start: 0, length: 3)
        func bytes(_ text: String, _ ranges: [MentionRange]) -> Int { BodyEncoder.editText(target: ID16(hi: 0, lo: 0), text: text, ranges: ranges).count }
        let nCandidate = (3000...(MessagesRules.maxTextScalars - 4 - line.unicodeScalars.count)).reversed().first { n in
            let words = "ben " + String(repeating: "😀", count: n)
            return bytes(words + line, [mention]) > MessagesRules.maxBodyBytes && bytes(words + line, []) <= MessagesRules.maxBodyBytes
                && bytes(words, [mention]) <= MessagesRules.maxBodyBytes
        }
        let n = try #require(nCandidate)
        let words = "ben " + String(repeating: "😀", count: n)
        try await ana.engine.edit(messageID: id, conversationID: group, text: words, mentions: [OutgoingMention(accountID: benID, range: NSRange(location: 0, length: 3))])
        try await eventually("Ben has the edit") { await ben.engine.messages(conversationID: group, limit: 200).items.first { $0.id == id }?.text == words }
        let editedPhase = await ben.engine.messages(conversationID: group, limit: 200).items.first { $0.id == id }?.countdown?.phase
        #expect(editedPhase == .running)
        await stop([ana, ben])
    }

    /// The added line must not shift their ranges.
    @Test func aCountdownMessageKeepsItsMentions() async throws {
        let ana = try await person("ana"), ben = try await person("ben"), cy = try await person("cy")
        let group = try await group(of: ana, with: [ben, cy])
        let benID = try #require(ID16(uuidString: await ben.accountID))
        let cyID = try #require(ID16(uuidString: await cy.accountID))
        let expected = [
            MentionRange(account: benID, start: 0, length: 3),
            MentionRange(account: cyID, start: 4, length: 3),
        ]
        let outgoingMentions = expected.map { OutgoingMention(accountID: $0.account.uuidString, range: $0.nsRange) }
        let id = Identifiers.makeClientID(nowMs: await ana.engine.nowMs).uuidString
        let client = try #require(ID16(uuidString: id))
        let anaStore = try #require(await ana.engine.store)
        let outgoingCountdown = OutgoingCountdown(durationS: 600, words: "10 min", emptyText: "On in 10 min")

        await server.hold("POST /v1/bundles", of: "ana")
        let captured: (body: String?, mentions: String?, outbox: Data?)
        do {
            await ana.engine.send(
                OutgoingMessage(text: "ben @cy I'm on", mentions: outgoingMentions, countdown: outgoingCountdown),
                id: id, sentAt: Date(), conversationID: group
            )
            captured = try await anaStore.read { db in
                let msg = try Row.fetchOne(db, sql: "SELECT body, mentions FROM message WHERE client_id = ?", arguments: [client.bytes])
                let out = try Data.fetchOne(db, sql: "SELECT content FROM outbox WHERE client_id = ?", arguments: [client.bytes])
                return (msg.flatMap { $0["body"] as String? }, msg.flatMap { $0["mentions"] as String? }, out)
            }
        } catch {
            await server.release("POST /v1/bundles")
            throw error
        }
        await server.release("POST /v1/bundles")

        let storedBody = try #require(captured.body)
        #expect(StoredMentions.ranges(captured.mentions, for: storedBody) == expected)
        let outbox = try JSONDecoder().decode(OutboxContent.self, from: try #require(captured.outbox))
        #expect(MessageMentions.ranges(inBody: outbox.body) == expected)
        #expect(try Body.parse(outbox.body) == .text(text: "ben @cy I'm on\n⏱ 10 min", mentions: [cyID]))
        #expect(CountdownBody.countdown(inBody: outbox.body)?.durationS == 600)
        #expect(outbox.pingAccounts == [benID.uuidString, cyID.uuidString])

        for d in [ana, ben, cy] {
            try await eventually("the countdown runs") { await countdown(d, id, in: group)?.phase == .running }
        }
        let benStore = try #require(await ben.engine.store)
        let benRow = try await benStore.read { db -> (body: String?, mentions: String?)? in
            try Row.fetchOne(db, sql: "SELECT body, mentions FROM message WHERE client_id = ?", arguments: [client.bytes])
                .map { ($0["body"] as String?, $0["mentions"] as String?) }
        }
        #expect(StoredMentions.ranges(benRow?.mentions, for: benRow?.body) == expected)
        let benItemRaw = await ben.engine.messages(conversationID: group, limit: 200).items.first { $0.id == id }
        let benItem = try #require(benItemRaw)
        #expect(benItem.text == "ben @cy I'm on")
        let benRanges = try benItem.mentions.map {
            MentionRange(account: try #require(ID16(uuidString: $0.accountID)), start: $0.start, length: $0.length)
        }
        #expect(benRanges == expected)
        #expect(benItem.mentions.first?.isMe == true)
        await stop([ana, ben, cy])
    }

    /// Even while the composer's draft holds some.
    @Test func aCountdownChangeCarriesNoMentions() async throws {
        let ana = try await person("ana"), ben = try await person("ben"), cy = try await person("cy")
        let group = try await group(of: ana, with: [ben, cy])
        let benID = try #require(ID16(uuidString: await ben.accountID))
        let cyID = try #require(ID16(uuidString: await cy.accountID))
        let id = await sendCountdown(ana, "I'm on", seconds: 600, in: group)
        let countdownClient = try #require(ID16(uuidString: id))
        try await eventually("the countdown is accepted and running") {
            let a = await countdown(ana, id, in: group), b = await countdown(ben, id, in: group)
            return a?.phase == .running && a?.isProvisional == false && b?.phase == .running
        }

        let draftText = "ben @cy wait up"
        let draftRanges = [
            MentionRange(account: benID, start: 0, length: 3),
            MentionRange(account: cyID, start: 4, length: 3),
        ]
        await ana.engine.setDraft(
            draftText,
            mentions: draftRanges.map { OutgoingMention(accountID: $0.account.uuidString, range: $0.nsRange) },
            conversationID: group
        )
        let anaStore = try #require(await ana.engine.store)
        let benStore = try #require(await ben.engine.store)

        for (change, words, expectedWire) in [
            (CountdownChange.extend, "+5 min", CountdownBody.Change.extend(target: countdownClient)),
            (CountdownChange.cancel, "Cancelled the countdown", CountdownBody.Change.cancel(target: countdownClient)),
        ] {
            await server.hold("POST /v1/bundles", of: "ana")
            let captured: (client: Data, mentions: String?, outbox: Data)?
            do {
                try await ana.engine.changeCountdown(messageID: id, conversationID: group, change: change, words: words)
                captured = try await anaStore.read { db in
                    try Row.fetchOne(
                        db,
                        sql: """
                            SELECT m.client_id, m.mentions, o.content
                            FROM outbox o JOIN message m ON m.id = o.message_id
                            WHERE o.kind = 0 AND m.reply_to_client_id = ?
                            ORDER BY m.id DESC LIMIT 1
                            """,
                        arguments: [countdownClient.bytes]
                    ).map { ($0["client_id"] as Data, $0["mentions"] as String?, $0["content"] as Data) }
                }
            } catch {
                await server.release("POST /v1/bundles")
                throw error
            }
            await server.release("POST /v1/bundles")

            let row = try #require(captured)
            let changeClient = try #require(ID16(blob: row.client))
            #expect(row.mentions == nil)
            let outbox = try JSONDecoder().decode(OutboxContent.self, from: row.outbox)
            #expect(outbox.pingAccounts.isEmpty)
            #expect(MessageMentions.ranges(inBody: outbox.body).isEmpty)
            #expect(try Body.parse(outbox.body) == .text(text: words, mentions: []))
            #expect(CountdownBody.change(inBody: outbox.body) == expectedWire)
            let raw = try #require(JSONSerialization.jsonObject(with: outbox.body) as? [String: Any])
            #expect(raw["mentions"] == nil && raw["mention_ranges"] == nil)

            for d in [ana, ben] {
                try await eventually("the change is applied") {
                    await d.engine.messages(conversationID: group, limit: 200).items.contains {
                        $0.id == changeClient.uuidString && $0.countdownChange == change
                    }
                }
            }
            let benItemRaw = await ben.engine.messages(conversationID: group, limit: 200).items.first { $0.id == changeClient.uuidString }
            let benItem = try #require(benItemRaw)
            #expect(benItem.mentions.isEmpty)
            let benStored = try await benStore.read { db -> (found: Bool, mentions: String?) in
                guard let r = try Row.fetchOne(db, sql: "SELECT mentions FROM message WHERE client_id = ?", arguments: [changeClient.bytes]) else {
                    return (false, nil)
                }
                return (true, r["mentions"] as String?)
            }
            #expect(benStored.found && benStored.mentions == nil)

            let draftRow = try await anaStore.read { db -> (body: String?, mentions: String?)? in
                try Row.fetchOne(
                    db,
                    sql: "SELECT d.body, d.mentions FROM draft d JOIN conversation c ON c.id = d.conversation_id WHERE c.server_id = ?",
                    arguments: [group]
                ).map { ($0["body"] as String?, $0["mentions"] as String?) }
            }
            #expect(draftRow?.body == draftText)
            #expect(StoredMentions.ranges(draftRow?.mentions, for: draftRow?.body) == draftRanges)
        }

        let range = MentionRange(account: benID, start: 0, length: 3)
        for wire in [CountdownBody.Change.extend(target: countdownClient), CountdownBody.Change.cancel(target: countdownClient)] {
            let encoded = BodyEncoder.text("ben +5 min", mentions: [benID], ranges: [range], change: wire)
            #expect(MessageMentions.ranges(inBody: encoded).isEmpty)
            #expect(try Body.parse(encoded) == .text(text: "ben +5 min", mentions: []))
            #expect(CountdownBody.change(inBody: encoded) == wire)
        }
        await stop([ana, ben, cy])
    }

    /// On every phone.
    @Test func newerReplacesOlder() async throws {
        let ana = try await person("ana"), ben = try await person("ben")
        let group = try await group(of: ana, with: [ben])
        let first = await sendCountdown(ana, "one", seconds: 600, in: group)
        try await eventually("first runs on both") {
            let anaPhase = await countdown(ana, first, in: group)?.phase
            let benPhase = await countdown(ben, first, in: group)?.phase
            return anaPhase == .running && benPhase == .running
        }
        let second = await sendCountdown(ana, "two", seconds: 600, in: group)
        try await eventually("second message reaches both") {
            let anaHas = await ana.engine.messages(conversationID: group, limit: 200).items.contains { $0.id == second }
            let benHas = await ben.engine.messages(conversationID: group, limit: 200).items.contains { $0.id == second }
            return anaHas && benHas
        }
        let anaFirstPhase = await countdown(ana, first, in: group)?.phase
        let benFirstPhase = await countdown(ben, first, in: group)?.phase
        let anaSecond = await countdown(ana, second, in: group)
        let benSecond = await countdown(ben, second, in: group)
        #expect(anaFirstPhase == .replaced)
        #expect(benFirstPhase == .replaced)
        #expect(anaSecond?.phase == .running)
        #expect(benSecond?.phase == .running)
        await stop([ana, ben])
    }

    /// Only an In makes a recipient's countdown armable; the sender's own always is.
    @Test func reminderInputsFollowTheAnswers() async throws {
        let ana = try await person("ana"), ben = try await person("ben")
        let group = try await group(of: ana, with: [ben])
        let id = await sendCountdown(ana, "go", seconds: 600, in: group)
        try await eventually("Ben has it") { await countdown(ben, id, in: group)?.phase == .running }
        try await ben.engine.answerCountdown(.going, messageID: id, conversationID: group)

        let nowMs = await ben.engine.serverNowMs
        let benClock = FakeClock(serverNowMs: nowMs, sampled: true, bootSession: 1)
        let anaClock = FakeClock(serverNowMs: nowMs, sampled: true, bootSession: 1)
        let benFacts = EngineCountdownFacts(engine: ben.engine, clock: benClock)
        let anaFacts = EngineCountdownFacts(engine: ana.engine, clock: anaClock)

        try await eventually("Ben's self-copy lands") {
            let snap = await benFacts.snapshot()
            guard let fold = snap.foldsByKey.values.first(where: { $0.messageID == id }) else { return false }
            return CountdownEffects.resolvedEffectiveAnswer(fold) == .going
        }
        let benSnap = await benFacts.snapshot()
        let mineRaw = benSnap.foldsByKey.values.first { $0.messageID == id }
        let mine = try #require(mineRaw)
        let effectiveAnswer = CountdownEffects.resolvedEffectiveAnswer(mine)
        #expect(effectiveAnswer == .going && mine.state == .running && mine.member && !mine.isMine)
        let benCtx = benFacts.phoneContext(from: benSnap)
        let benInput = CountdownKeyInput(key: mine.key, fold: mine, local: benSnap.localByKey[mine.key] ?? CountdownLocalState())
        let desired = CountdownEffects.desired(benInput, benCtx, totalLiveCards: 0, .default)
        #expect(desired.add == true)

        try await eventually("Ana's own") {
            let snap = await anaFacts.snapshot()
            let fold = snap.foldsByKey.values.first { $0.messageID == id }
            return fold?.isMine == true && fold?.goingNames == ["ben"]
        }

        var armed = CountdownLocalState()
        armed.rem = .armed
        armed.remFireServerMs = mine.endServerMs
        await benFacts.saveLocalState(armed, for: mine.key, accountTag: benSnap.signedInAccountTag)
        let reloaded = await benFacts.snapshot()
        #expect(reloaded.localByKey[mine.key]?.rem == .armed)
        #expect(reloaded.localByKey[mine.key]?.remFireServerMs == mine.endServerMs)
        await stop([ana, ben])
    }

    @Test func senderReminderInADMNamesTheOtherPerson() async throws {
        let ana = try await person("ana"), ben = try await person("ben")
        let dm = try await ana.engine.openConversation(withAccount: await ben.accountID)
        let id = await sendCountdown(ana, "I'm on", seconds: 600, in: dm)
        try await eventually("Ben has it") { await countdown(ben, id, in: dm)?.phase == .running }

        let nowMs = await ben.engine.serverNowMs
        let benClock = FakeClock(serverNowMs: nowMs, sampled: true, bootSession: 1)
        let anaClock = FakeClock(serverNowMs: nowMs, sampled: true, bootSession: 1)
        let benFacts = EngineCountdownFacts(engine: ben.engine, clock: benClock)
        let anaFacts = EngineCountdownFacts(engine: ana.engine, clock: anaClock)

        try await eventually("both phones fold the accepted countdown") {
            let anaSnap = await anaFacts.snapshot()
            let benSnap = await benFacts.snapshot()
            let anaFold = anaSnap.foldsByKey.values.first { $0.messageID == id }
            let benFold = benSnap.foldsByKey.values.first { $0.messageID == id }
            return anaFold?.isMine == true && anaFold?.provisional == false && benFold != nil
        }

        let anaSnap = await anaFacts.snapshot()
        let anaFoldRaw = anaSnap.foldsByKey.values.first { $0.messageID == id }
        let anaFold = try #require(anaFoldRaw)
        #expect(anaFold.isMine == true)
        #expect(anaFold.title == "ben")
        #expect(anaFold.title != "ana")

        let benSnap = await benFacts.snapshot()
        let benFoldRaw = benSnap.foldsByKey.values.first { $0.messageID == id }
        let benFold = try #require(benFoldRaw)
        #expect(benFold.isMine == false)
        #expect(benFold.title == "ana")

        let anaCtx = anaFacts.phoneContext(from: anaSnap)
        let anaInput = CountdownKeyInput(
            key: anaFold.key,
            fold: anaFold,
            local: anaSnap.localByKey[anaFold.key] ?? CountdownLocalState()
        )
        let desired = CountdownEffects.desired(anaInput, anaCtx, totalLiveCards: 0, .default)
        #expect(desired.add == true)
        let work = CountdownEffects.reminderStep(anaInput, desired, anaCtx, .default)
        if case .begin(.remAdd(let payload), _) = work {
            #expect(payload.title == "ben")
            #expect(payload.body.hasPrefix("You: "))
        } else {
            Issue.record("Expected remAdd payload for sender's DM countdown")
        }
        await stop([ana, ben])
    }

    /// From zero until it settles, the sender sees who said Late or nothing.
    @Test func nudgeTargets() async throws {
        let ana = try await person("ana"), ben = try await person("ben"), cy = try await person("cy")
        let group = try await group(of: ana, with: [ben, cy])
        let id = await sendCountdown(ana, "now-ish", seconds: 60, in: group)
        try await eventually("Ben has it") { await countdown(ben, id, in: group)?.phase == .running }
        try await ben.engine.answerCountdown(.going, messageID: id, conversationID: group)
        try await eventually("Ana sees Ben") { await countdown(ana, id, in: group)?.answers.count == 1 }
        #expect(await countdown(ana, id, in: group)?.nudgeHandles.isEmpty == true)
        await stop([ana, ben, cy])
    }

    // MARK: - L3b Step 5 Pins (Outbox, Sampled-Clock Gate, Dispatch End Check, Self-Copy Landing, Q3 & Q7)

    private func makeIsolatedEngine(
        name: String,
        server: FakeServer,
        serverTime: ServerTime,
        now: @escaping @Sendable () -> UInt64 = { UInt64(max(0, Date().timeIntervalSince1970 * 1_000)) },
        sleep: @escaping @Sendable (TimeInterval) async -> Void = CountdownEngineTests.fastSleep,
        directory: URL? = nil,
        journalDirectory: URL? = nil
    ) async throws -> (engine: MessagesEngine, secrets: InMemorySecretStore) {
        let secrets = InMemorySecretStore()
        let config = MessagesEngineConfiguration(
            server: .dev,
            baseURL: Pair.base,
            directory: directory,
            clientHeader: "ios/1/1",
            secrets: secrets,
            transport: server,
            shared: nil,
            trustNotification: nil,
            devAuthSecret: "x",
            now: now,
            sleep: sleep,
            countdownJournalDirectory: journalDirectory,
            serverTime: serverTime
        )
        let engine = MessagesEngine(config)
        try await engine.signInForDevelopment(name: name)
        try await engine.setHandle(name)
        await engine.setActive(true)
        try await eventually("\(name) stream connected") {
            let conn = await engine.connection
            return conn == .connected
        }
        return (engine, secrets)
    }

    private func makeGroupBetween(ana: MessagesEngine, ben: MessagesEngine) async throws -> String {
        let benAccountOpt = await ben.own?.account.uuidString
        let benAccount = try #require(benAccountOpt)
        _ = try await ana.openConversation(withAccount: benAccount)
        let groupID = try await ana.createGroup(name: "Squads", memberAccountIDs: [benAccount])
        try await eventually("Ben receives group") {
            let store = await ben.store
            guard let store else { return false }
            let count = (try? await store.read { db in
                try db.int("SELECT count(*) FROM conversation WHERE server_id = ?", [groupID]) ?? 0
            }) ?? 0
            return count == 1
        }
        return groupID
    }

    private func sendCountdownOn(_ engine: MessagesEngine, _ text: String, seconds: Int, in conversation: String) async -> String {
        let now = await engine.nowMs
        let id = Identifiers.makeClientID(nowMs: now).uuidString
        let cd = OutgoingCountdown(durationS: seconds, words: "\(seconds / 60) min", emptyText: "On in \(seconds / 60) min")
        await engine.send(OutgoingMessage(text: text, countdown: cd), id: id, sentAt: Date(), conversationID: conversation)
        return id
    }

    private func countdownOn(_ engine: MessagesEngine, _ id: String, in conversation: String) async -> MessageCountdown? {
        let items = await engine.messages(conversationID: conversation, limit: 200).items
        return items.first { $0.id == id }?.countdown
    }

    private func readStoredActions(on engine: MessagesEngine, key: String) async throws -> [CountdownStoredAction] {
        let storeOpt = await engine.store
        let store = try #require(storeOpt)
        let tagOpt = await engine.countdownAccountTag()
        let tag = try #require(tagOpt)
        return try await store.read { db in
            try CountdownActionStore.readStoredActions(accountTag: tag, key: key, in: db)
        }
    }

    private func readOrderFold(on engine: MessagesEngine, messageID: String, conversationID: String) async throws -> CountdownOrderFold {
        let storeOpt = await engine.store
        let store = try #require(storeOpt)
        let ownOpt = await engine.own
        let own = try #require(ownOpt)
        let tagOpt = await engine.countdownAccountTag()
        let tag = try #require(tagOpt)
        let convID = try #require(ID16(uuidString: conversationID))
        let sampledNow = await engine.sampledServerNowMs
        let foldOpt: CountdownOrderFold? = try await store.read { db in
            guard let ref = try MessagesEngine.messageRef(messageID, conversation: convID, in: db),
                  let read = try MessagesEngine.readCountdowns(
                      [ref.rowID],
                      conversationRow: ref.conversationRow,
                      me: own.account.uuidString,
                      ownDevice: own.device,
                      accountTag: tag,
                      serverNowMs: sampledNow,
                      in: db
                  )[ref.rowID]
            else { return nil }
            return read.orderFold
        }
        return try #require(foldOpt)
    }

    /// Held until `ServerTime` has a sample, then one at a time in `lc` order. A failure that may
    /// pass leaves the action queued; a refusal ends it without blocking the next.
    @Test func outboxSendsOneAtATimeInLcOrderGatedBySampledClock() async throws {
        let localServer = FakeServer()
        let anaServerTime = ServerTime()
        let benServerTime = ServerTime()

        let anaPair = try await makeIsolatedEngine(name: "ana", server: localServer, serverTime: anaServerTime)
        let ana = anaPair.engine
        // With no Date headers, Ben's `ServerTime` has no sample.
        await localServer.setSendsDateHeader(false)
        let benPair = try await makeIsolatedEngine(name: "ben", server: localServer, serverTime: benServerTime)
        let ben = benPair.engine
        defer {
            Task {
                await ana.setActive(false)
                await ben.setActive(false)
            }
        }

        let groupID = try await makeGroupBetween(ana: ana, ben: ben)
        let cdID = await sendCountdownOn(ana, "Ranked", seconds: 600, in: groupID)
        try await eventually("Ben holds Ana's countdown") {
            let phase = await countdownOn(ben, cdID, in: groupID)?.phase
            return phase == .running
        }
        let cdKeyOpt = await ben.countdownKey(messageID: cdID, conversationID: groupID)
        let cdKey = try #require(cdKeyOpt)

        let unsampledBefore = benServerTime.sampledNowMs()
        #expect(unsampledBefore == nil)

        try await ben.answerCountdown(.going, messageID: cdID, conversationID: groupID)
        try await ben.answerCountdown(.late, messageID: cdID, conversationID: groupID)
        let actionsQueued = try await readStoredActions(on: ben, key: cdKey)
        try #require(actionsQueued.count == 2)
        let firstAction = actionsQueued[0]
        let secondAction = actionsQueued[1]
        #expect(firstAction.action.lc < secondAction.action.lc)
        #expect(firstAction.action.sentState == .queued)
        #expect(secondAction.action.sentState == .queued)

        let benNow = await ben.nowMs
        let chatID = Identifiers.makeClientID(nowMs: benNow).uuidString
        await ben.send(OutgoingMessage(text: "hello unsampled"), id: chatID, sentAt: Date(), conversationID: groupID)
        try await eventually("non-countdown message still sends while unsampled") {
            let items = await ana.messages(conversationID: groupID, limit: 200).items
            return items.contains { $0.text == "hello unsampled" }
        }
        // Proves that something does not happen: a slow Mac only makes it pass.
        try await Task.sleep(for: .milliseconds(100))
        let postedWhileUnsampled = await localServer.postedBundleClientIDs
        #expect(!postedWhileUnsampled.contains(firstAction.clientID))
        #expect(!postedWhileUnsampled.contains(secondAction.clientID))

        // No `wakeOutbox()` here: the first sample must wake it.
        await localServer.hold("POST /v1/bundles", of: "ben")
        let sampleNow = await localServer.nowMs()
        benServerTime.observe(serverMs: sampleNow)

        try await eventually("first action enters POST /v1/bundles automatically on first sample") {
            let waiting = await localServer.waitingCount("POST /v1/bundles")
            return waiting == 1
        }
        // Proves that something does not happen: a slow Mac only makes it pass.
        try await Task.sleep(for: .milliseconds(100))
        let waitingDuringFirst = await localServer.waitingCount("POST /v1/bundles")
        #expect(waitingDuringFirst == 1)
        let statesDuringFirst = try await readStoredActions(on: ben, key: cdKey)
        try #require(statesDuringFirst.count == 2)
        #expect(statesDuringFirst[0].action.sentState == .inFlight)
        #expect(statesDuringFirst[1].action.sentState == .queued)
        let postedDuringFirst = await localServer.postedBundleClientIDs
        #expect(postedDuringFirst.contains(firstAction.clientID))
        #expect(!postedDuringFirst.contains(secondAction.clientID))

        await localServer.releaseOne("POST /v1/bundles")
        try await eventually("second action enters POST /v1/bundles only after first settles") {
            let statesOpt = try? await readStoredActions(on: ben, key: cdKey)
            guard let states = statesOpt, states.count == 2 else { return false }
            let firstSent: Bool
            if case .sent = states[0].action.sentState { firstSent = true } else { firstSent = false }
            let waiting = await localServer.waitingCount("POST /v1/bundles")
            return firstSent && states[1].action.sentState == .inFlight && waiting == 1
        }
        let postedOrder = await localServer.postedBundleClientIDs
        let firstIdx = try #require(postedOrder.firstIndex(of: firstAction.clientID))
        let secondIdx = try #require(postedOrder.firstIndex(of: secondAction.clientID))
        #expect(firstIdx < secondIdx)

        await localServer.release("POST /v1/bundles")
        try await eventually("second action settles sent") {
            let statesOpt = try? await readStoredActions(on: ben, key: cdKey)
            guard let states = statesOpt, states.count == 2 else { return false }
            if case .sent = states[1].action.sentState { return true }
            return false
        }

        await localServer.fail("/v1/bundles", times: 1, of: "ben")
        try await ben.answerCountdown(.out, messageID: cdID, conversationID: groupID)
        try await eventually("retryable failure recovers to sent") {
            let statesOpt = try? await readStoredActions(on: ben, key: cdKey)
            guard let states = statesOpt, states.count == 3 else { return false }
            if case .sent = states[2].action.sentState { return true }
            return false
        }
        let afterRetry = try await readStoredActions(on: ben, key: cdKey)
        try #require(afterRetry.count == 3)
        #expect(afterRetry[2].action.sentState != .refused)

        await localServer.refuse("POST /v1/bundles", times: 1, status: 403, code: "forbidden")
        try await ben.answerCountdown(.going, messageID: cdID, conversationID: groupID)
        try await eventually("refusal marks action .refused") {
            let statesOpt = try? await readStoredActions(on: ben, key: cdKey)
            guard let states = statesOpt, states.count == 4 else { return false }
            return states[3].action.sentState == .refused
        }
        try await ben.answerCountdown(.late, messageID: cdID, conversationID: groupID)
        try await eventually("later action after refusal still sends") {
            let statesOpt = try? await readStoredActions(on: ben, key: cdKey)
            guard let states = statesOpt, states.count == 5 else { return false }
            if case .sent = states[4].action.sentState { return true }
            return false
        }
    }

    /// Once promoted, the lower `lc` goes first, although its `outbox.id` is higher.
    @Test func unreadActionHoldsLaterActionsUntilPromoted() async throws {
        let localServer = FakeServer()
        let anaServerTime = ServerTime()
        let benServerTime = ServerTime()
        let anaPair = try await makeIsolatedEngine(name: "ana", server: localServer, serverTime: anaServerTime)
        let benPair = try await makeIsolatedEngine(name: "ben", server: localServer, serverTime: benServerTime)
        let ana = anaPair.engine, ben = benPair.engine
        defer {
            Task {
                await ana.setActive(false)
                await ben.setActive(false)
            }
        }

        let groupID = try await makeGroupBetween(ana: ana, ben: ben)
        let heldID = await sendCountdownOn(ana, "Held one", seconds: 600, in: groupID)
        try await eventually("Ben has held countdown") {
            let phase = await countdownOn(ben, heldID, in: groupID)?.phase
            return phase == .running
        }
        let heldKeyOpt = await ben.countdownKey(messageID: heldID, conversationID: groupID)
        let heldKey = try #require(heldKeyOpt)

        let benStoreOpt = await ben.store
        let benStore = try #require(benStoreOpt)
        let benTagOpt = await ben.countdownAccountTag()
        let benTag = try #require(benTagOpt)
        let nowMs = await ben.nowMs
        let sampledOpt = await ben.sampledServerNowMs
        let sampledNow = try #require(sampledOpt)

        let unreadKey = "unread-cd-\(UUID().uuidString)"
        let unreadClient = Identifiers.makeClientID(nowMs: nowMs)
        let unreadAction = CountdownActionRecord(
            lc: 1, key: unreadKey, clientID: unreadClient.uuidString,
            value: .going, momentServerMs: sampledNow, sentState: .queued, postEnd: false, unread: true
        )
        _ = try await CountdownActionStore.drainInsert(
            CountdownDrainInsertRequest(
                accountTag: benTag, action: unreadAction, clientID: unreadClient,
                tappedAtMs: sampledNow, heldEndServerMs: nil, outbox: nil
            ),
            in: benStore.base
        )

        try await ben.answerCountdown(.late, messageID: heldID, conversationID: groupID)
        let heldActions = try await readStoredActions(on: ben, key: heldKey)
        try #require(heldActions.count == 1)
        let heldAction = heldActions[0]
        #expect(heldAction.action.lc > unreadAction.lc)

        // Proves that something does not happen: a slow Mac only makes it pass.
        try await Task.sleep(for: .milliseconds(120))
        let postedWhileUnread = await localServer.postedBundleClientIDs
        #expect(!postedWhileUnread.contains(heldAction.clientID))
        let heldStateWhileBlocked = try await readStoredActions(on: ben, key: heldKey)
        try #require(heldStateWhileBlocked.count == 1)
        #expect(heldStateWhileBlocked[0].action.sentState == .queued)

        let groupUUID = try #require(ID16(uuidString: groupID))
        try await benStore.write { db in
            let refOpt = try MessagesEngine.messageRef(heldID, conversation: groupUUID, in: db)
            guard let ref = refOpt else { return }
            let readOpt = try MessagesEngine.readCountdowns([ref.rowID], conversationRow: ref.conversationRow, me: ref.author.uuidString, in: db)[ref.rowID]
            let endMs = readOpt?.state?.end ?? (sampledNow + 600_000)
            let content = OutboxContent(
                body: BodyEncoder.reaction(target: ref.clientID, targetAuthor: ref.author, emoji: CountdownAnswer.going.emoji, remove: false, answer: .going),
                envelopeClass: EnvelopeClass.message.rawValue, audience: .everyone, quietAccount: ref.author.uuidString
            )
            _ = try CountdownActionStore.promoteUnreadActions(
                accountTag: benTag,
                key: unreadKey,
                answerable: true,
                heldEndServerMs: endMs,
                in: db
            ) { _ in
                CountdownActionOutboxPayload(
                    content: content, conversationRow: ref.conversationRow, messageID: ref.rowID, nowMs: nowMs + 50
                )
            }
        }
        await ben.wakeOutbox()

        try await eventually("both promoted lc=1 and held lc=2 settle sent") {
            let s1Opt = try? await readStoredActions(on: ben, key: unreadKey)
            let s2Opt = try? await readStoredActions(on: ben, key: heldKey)
            guard let s1 = s1Opt, let s2 = s2Opt, s1.count == 1, s2.count == 1 else { return false }
            let sent1: Bool
            if case .sent = s1[0].action.sentState { sent1 = true } else { sent1 = false }
            let sent2: Bool
            if case .sent = s2[0].action.sentState { sent2 = true } else { sent2 = false }
            return sent1 && sent2
        }

        let postedAfterPromote = await localServer.postedBundleClientIDs
        let lc1Idx = try #require(postedAfterPromote.firstIndex(of: unreadClient))
        let lc2Idx = try #require(postedAfterPromote.firstIndex(of: heldAction.clientID))
        #expect(lc1Idx < lc2Idx)
    }

    /// Dropped only once the sampled clock reaches the end. A countdown merely cancelled before
    /// that still gets the action, which then counts as `.droppedLate`.
    @Test func dispatchAfterEndMarksDroppedAndNeverSends() async throws {
        let localServer = FakeServer()
        let anaServerTime = ServerTime()
        let benServerTime = ServerTime()
        let anaPair = try await makeIsolatedEngine(name: "ana", server: localServer, serverTime: anaServerTime)
        let benPair = try await makeIsolatedEngine(name: "ben", server: localServer, serverTime: benServerTime)
        let ana = anaPair.engine, ben = benPair.engine
        defer {
            Task {
                await ana.setActive(false)
                await ben.setActive(false)
            }
        }

        let groupID = try await makeGroupBetween(ana: ana, ben: ben)

        let cd1 = await sendCountdownOn(ana, "Ends soon", seconds: 60, in: groupID)
        try await eventually("Ben has cd1") {
            let phase = await countdownOn(ben, cd1, in: groupID)?.phase
            return phase == .running
        }
        let key1Opt = await ben.countdownKey(messageID: cd1, conversationID: groupID)
        let key1 = try #require(key1Opt)
        let fold1Before = try await readOrderFold(on: ben, messageID: cd1, conversationID: groupID)
        let endMs1 = fold1Before.endServerMs

        // Paused, so the action stays unsealed until after the end.
        await localServer.setSendsDateHeader(false)
        try await ben.closeForTest()
        try await ben.answerCountdown(.going, messageID: cd1, conversationID: groupID)
        let queued1 = try await readStoredActions(on: ben, key: key1)
        try #require(queued1.count == 1)
        let action1 = queued1[0]
        #expect(action1.action.sentState == .queued)

        benServerTime.observe(serverMs: endMs1 + 2_000)
        await ben.setActive(true)
        try await eventually("expired action marked .dropped and outbox emptied") {
            let statesOpt = try? await readStoredActions(on: ben, key: key1)
            guard let states = statesOpt, states.count == 1 else { return false }
            let store = await ben.store
            guard let store else { return false }
            let outboxCountOpt = try? await store.read { db in
                try db.int("SELECT count(*) FROM outbox WHERE client_id = ?", [action1.clientID.bytes]) ?? 0
            }
            return states[0].action.sentState == .dropped && outboxCountOpt == 0
        }
        let postedAfterEnd = await localServer.postedBundleClientIDs
        #expect(!postedAfterEnd.contains(action1.clientID))
        let fold1After = try await readOrderFold(on: ben, messageID: cd1, conversationID: groupID)
        let states1After = try await readStoredActions(on: ben, key: key1)
        try #require(states1After.count == 1)
        let eff1 = CountdownOrder.effective(actions: [states1After[0].action], fold: fold1After)
        #expect(eff1.answer == .going)

        // 2: cancelled before its end.
        await localServer.setSendsDateHeader(true)
        let benServerTime2 = ServerTime()
        let ben2Pair = try await makeIsolatedEngine(name: "cy", server: localServer, serverTime: benServerTime2)
        let cy = ben2Pair.engine
        defer { Task { await cy.setActive(false) } }
        let group2 = try await makeGroupBetween(ana: ana, ben: cy)
        let cd2 = await sendCountdownOn(ana, "Will cancel", seconds: 600, in: group2)
        try await eventually("Cy has cd2") {
            let phase = await countdownOn(cy, cd2, in: group2)?.phase
            return phase == .running
        }
        let key2Opt = await cy.countdownKey(messageID: cd2, conversationID: group2)
        let key2 = try #require(key2Opt)
        let cyStoreOpt = await cy.store
        let cyStore = try #require(cyStoreOpt)

        try await cy.closeForTest()
        try await cy.answerCountdown(.late, messageID: cd2, conversationID: group2)
        let queued2 = try await readStoredActions(on: cy, key: key2)
        try #require(queued2.count == 1)
        let action2 = queued2[0]
        #expect(action2.action.sentState == .queued)

        // Cy receives the cancel before the outbox runs.
        try await ana.changeCountdown(messageID: cd2, conversationID: group2, change: .cancel, words: "Cancelled")
        try await eventually("Ana sees cancel") {
            let phase = await countdownOn(ana, cd2, in: group2)?.phase
            return phase == .cancelled
        }
        _ = await cy.drainQueue()
        try await eventually("Cy sees cancel in store") {
            let phase = await countdownOn(cy, cd2, in: group2)?.phase
            return phase == .cancelled
        }
        await cy.setActive(true)
        try await eventually("cancelled-before-end action dispatches and settles .sent(seq)") {
            let statesOpt = try? await readStoredActions(on: cy, key: key2)
            guard let states = statesOpt, states.count == 1 else { return false }
            if case .sent(let seq) = states[0].action.sentState { return seq > 0 }
            return false
        }
        let postedAfterCancel = await localServer.postedBundleClientIDs
        #expect(postedAfterCancel.contains(action2.clientID))
        try await eventually("Cy receives self-copy of posted action on cancelled countdown") {
            let count = (try? await cyStore.read { db in
                try db.int("SELECT count(*) FROM countdown_event WHERE client_id = ?", [action2.clientID.bytes]) ?? 0
            }) ?? 0
            return count == 1
        }
        let fold2After = try await readOrderFold(on: cy, messageID: cd2, conversationID: group2)
        let states2After = try await readStoredActions(on: cy, key: key2)
        try #require(states2After.count == 1)
        let outcome2After = CountdownOrder.outcome(action: states2After[0].action, fold: fold2After)
        #expect(outcome2After == .droppedLate)
    }

    /// A 200 alone is not `.landed`: the self copy must be in the fold. A late +5 can turn
    /// `.droppedLate` into `.landed`, with `countdown_action` unchanged.
    @Test func outcomeDerivedAtReadTimeFromSelfCopyNeverStored() async throws {
        let localServer = FakeServer()
        let anaServerTime = ServerTime()
        let benServerTime = ServerTime()
        let anaPair = try await makeIsolatedEngine(name: "ana", server: localServer, serverTime: anaServerTime)
        let benPair = try await makeIsolatedEngine(name: "ben", server: localServer, serverTime: benServerTime)
        let ana = anaPair.engine, ben = benPair.engine
        defer {
            Task {
                await ana.setActive(false)
                await ben.setActive(false)
            }
        }

        let groupID = try await makeGroupBetween(ana: ana, ben: ben)
        let cd1 = await sendCountdownOn(ana, "Self copy pin", seconds: 600, in: groupID)
        try await eventually("Ben has cd1") {
            let phase = await countdownOn(ben, cd1, in: groupID)?.phase
            return phase == .running
        }
        let key1Opt = await ben.countdownKey(messageID: cd1, conversationID: groupID)
        let key1 = try #require(key1Opt)
        let benStoreOpt = await ben.store
        let benStore = try #require(benStoreOpt)

        await localServer.setHoldSelfCopies(of: "ben", true)
        try await ben.answerCountdown(.going, messageID: cd1, conversationID: groupID)
        try await eventually("HTTP 200 marks action .sent(seq)") {
            let statesOpt = try? await readStoredActions(on: ben, key: key1)
            guard let states = statesOpt, states.count == 1 else { return false }
            if case .sent(let seq) = states[0].action.sentState { return seq > 0 }
            return false
        }
        let sentStates = try await readStoredActions(on: ben, key: key1)
        try #require(sentStates.count == 1)
        let sentAction = sentStates[0]

        let eventCountBeforeSelfCopy = try await benStore.read { db in
            try db.int("SELECT count(*) FROM countdown_event WHERE client_id = ?", [sentAction.clientID.bytes]) ?? 0
        }
        #expect(eventCountBeforeSelfCopy == 0)
        let foldBeforeSelfCopy = try await readOrderFold(on: ben, messageID: cd1, conversationID: groupID)
        let outcomeBeforeSelfCopy = CountdownOrder.outcome(action: sentAction.action, fold: foldBeforeSelfCopy)
        #expect(outcomeBeforeSelfCopy == .pending)

        await localServer.flushHeldSelfCopies()
        try await eventually("self-copy lands in countdown_event") {
            let count = (try? await benStore.read { db in
                try db.int("SELECT count(*) FROM countdown_event WHERE client_id = ?", [sentAction.clientID.bytes]) ?? 0
            }) ?? 0
            return count == 1
        }
        let foldAfterSelfCopy = try await readOrderFold(on: ben, messageID: cd1, conversationID: groupID)
        let outcomeAfterSelfCopy = CountdownOrder.outcome(action: sentAction.action, fold: foldAfterSelfCopy)
        #expect(outcomeAfterSelfCopy == .landed)

        // Part 2: a cancel with an earlier seq. A chat has one running countdown, so cd1 ends
        // first.
        try await ana.changeCountdown(messageID: cd1, conversationID: groupID, change: .cancel, words: "Cancelled")
        try await eventually("Ben sees cd1 cancelled") {
            let phase = await countdownOn(ben, cd1, in: groupID)?.phase
            return phase == .cancelled
        }
        let cd2 = await sendCountdownOn(ana, "Race cancel", seconds: 600, in: groupID)
        try await eventually("Ben has cd2") {
            let phase = await countdownOn(ben, cd2, in: groupID)?.phase
            return phase == .running
        }
        let key2Opt = await ben.countdownKey(messageID: cd2, conversationID: groupID)
        let key2 = try #require(key2Opt)

        // Held after sealing, so the cancel gets the earlier seq.
        await localServer.hold("POST /v1/bundles", of: "ben")
        try await ben.answerCountdown(.going, messageID: cd2, conversationID: groupID)
        try await eventually("Ben's reaction POST is held on the wire") {
            let waiting = await localServer.waitingCount("POST /v1/bundles")
            return waiting == 1
        }
        try await ana.changeCountdown(messageID: cd2, conversationID: groupID, change: .cancel, words: "Cancelled")
        try await eventually("Ana's cancel accepted on server") {
            let phase = await countdownOn(ana, cd2, in: groupID)?.phase
            return phase == .cancelled
        }
        await localServer.release("POST /v1/bundles")
        try await eventually("Ben's raced reaction got HTTP 200") {
            let statesOpt = try? await readStoredActions(on: ben, key: key2)
            guard let states = statesOpt, states.count == 1 else { return false }
            if case .sent(let seq) = states[0].action.sentState { return seq > 0 }
            return false
        }
        await localServer.flushHeldSelfCopies()
        let racedActions = try await readStoredActions(on: ben, key: key2)
        try #require(racedActions.count == 1)
        let racedAction = racedActions[0]
        try await eventually("raced self-copy lands in countdown_event") {
            let count = (try? await benStore.read { db in
                try db.int("SELECT count(*) FROM countdown_event WHERE client_id = ?", [racedAction.clientID.bytes]) ?? 0
            }) ?? 0
            return count == 1
        }
        let foldAfterCancelRace = try await readOrderFold(on: ben, messageID: cd2, conversationID: groupID)
        let outcomeAfterCancelRace = CountdownOrder.outcome(action: racedAction.action, fold: foldAfterCancelRace)
        #expect(outcomeAfterCancelRace == .droppedLate)

        // Part 3: a late +5.
        let cd3 = await sendCountdownOn(ana, "Late extend", seconds: 600, in: groupID)
        try await eventually("Ben has cd3") {
            let phase = await countdownOn(ben, cd3, in: groupID)?.phase
            return phase == .running
        }
        let key3Opt = await ben.countdownKey(messageID: cd3, conversationID: groupID)
        let key3 = try #require(key3Opt)
        let fold3Initial = try await readOrderFold(on: ben, messageID: cd3, conversationID: groupID)
        let originalEnd3 = fold3Initial.endServerMs
        let benOwnOpt = await ben.own
        let benOwn = try #require(benOwnOpt)
        let benTagOpt = await ben.countdownAccountTag()
        let benTag = try #require(benTagOpt)
        let groupUUID = try #require(ID16(uuidString: groupID))
        let benNow3 = await ben.nowMs
        let lateClient = Identifiers.makeClientID(nowMs: benNow3)
        let extendClient = Identifiers.makeClientID(nowMs: benNow3 + 1)

        try await benStore.write { db in
            let refOpt = try MessagesEngine.messageRef(cd3, conversation: groupUUID, in: db)
            guard let ref = refOpt else { return }
            let lateAction = CountdownActionRecord(
                lc: 900, key: key3, clientID: lateClient.uuidString,
                value: .going, momentServerMs: originalEnd3 - 5_000, sentState: .sent(seq: 500)
            )
            _ = try CountdownActionStore.drainInsert(
                CountdownDrainInsertRequest(
                    accountTag: benTag, action: lateAction, clientID: lateClient,
                    tappedAtMs: originalEnd3 - 5_000, heldEndServerMs: originalEnd3, outbox: nil
                ),
                in: db
            )
            // 5 s past the first end.
            _ = try MessagesEngine.recordCountdownReaction(
                BodyEncoder.reaction(target: ref.clientID, targetAuthor: ref.author, emoji: CountdownAnswer.going.emoji, remove: false, answer: .going),
                emoji: CountdownAnswer.going.emoji, remove: false, messageID: ref.rowID,
                conversationRow: ref.conversationRow, reactor: benOwn.account, client: lateClient,
                seq: 500, at: originalEnd3 + 5_000, authorDevice: benOwn.device, in: db
            )
        }
        let fold3BeforeExtend = try await readOrderFold(on: ben, messageID: cd3, conversationID: groupID)
        let stored3Before = try await readStoredActions(on: ben, key: key3)
        try #require(stored3Before.count == 1)
        let outcome3Before = CountdownOrder.outcome(action: stored3Before[0].action, fold: fold3BeforeExtend)
        #expect(outcome3Before == .droppedLate)

        // The +5 has a seq before that end.
        try await benStore.write { db in
            let refOpt = try MessagesEngine.messageRef(cd3, conversation: groupUUID, in: db)
            guard let ref = refOpt else { return }
            let extBody = BodyEncoder.text("+5 min", change: .extend(target: ref.clientID))
            try MessagesEngine.recordCountdownChange(
                extBody, reply: ReplyTarget(clientID: ref.clientID, senderAccount: ref.author),
                conversationRow: ref.conversationRow, sender: ref.author, client: extendClient,
                seq: 499, at: originalEnd3 - 2_000, in: db
            )
        }
        let fold3AfterExtend = try await readOrderFold(on: ben, messageID: cd3, conversationID: groupID)
        let outcome3After = CountdownOrder.outcome(action: stored3Before[0].action, fold: fold3AfterExtend)
        #expect(outcome3After == .landed)
    }

    @Test func tapShowsPendingAtOnceOnBubbleAndCardAndHttp200DoesNotLand() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appending(path: "plain-cd-q3-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let localServer = FakeServer()
        let anaServerTime = ServerTime()
        let benServerTime = ServerTime()
        let benDir = tempDir.appending(path: "ben", directoryHint: .isDirectory)
        let journalDir = tempDir.appending(path: "journal", directoryHint: .isDirectory)
        let anaPair = try await makeIsolatedEngine(name: "ana", server: localServer, serverTime: anaServerTime)
        let benPair = try await makeIsolatedEngine(
            name: "ben", server: localServer, serverTime: benServerTime,
            directory: benDir, journalDirectory: journalDir
        )
        let ana = anaPair.engine, ben = benPair.engine
        defer {
            Task {
                await ana.setActive(false)
                await ben.setActive(false)
            }
        }

        let groupID = try await makeGroupBetween(ana: ana, ben: ben)
        let cdID = await sendCountdownOn(ana, "Tap frame", seconds: 600, in: groupID)
        try await eventually("Ben has countdown") {
            let phase = await countdownOn(ben, cdID, in: groupID)?.phase
            return phase == .running
        }
        let cdKeyOpt = await ben.countdownKey(messageID: cdID, conversationID: groupID)
        let cdKey = try #require(cdKeyOpt)

        let baseNowOpt = await ben.sampledServerNowMs
        let baseNow = try #require(baseNowOpt)
        let fakeClock = FakeClock(serverNowMs: baseNow, sampled: true, bootSession: 1)
        let notifications = FakeNotificationCenter(clock: fakeClock)
        let recordStore = FakeRecordStore()
        let activityKit = FakeActivityKit(clock: fakeClock, recordStore: recordStore)
        let journal = CountdownIntakeJournal(directory: journalDir)
        await ben.attachCountdownIntakeJournal(journal)
        let facts = EngineCountdownFacts(
            engine: ben,
            intakeJournal: journal,
            clock: fakeClock,
            isForeground: { true }
        )
        let runner = CountdownEffectsRunner(
            notifications: notifications,
            activityKit: activityKit,
            recordStore: recordStore,
            clock: fakeClock,
            lock: CountdownEffectLock(),
            facts: facts,
            scheduleBoundaryTimer: false
        )
        await ben.attachCountdownEffects(runner)
        await runner.handleDrained(keys: [cdKey])
        await runner.waitUntilSettled()
        let initialBubble = await countdownOn(ben, cdID, in: groupID)?.myAnswer
        #expect(initialBubble == nil)

        await localServer.hold("POST /v1/bundles", of: "ben")
        await localServer.setHoldSelfCopies(of: "ben", true)

        await runner.handleAnswer(.going, for: cdKey)

        let bubbleAtTap = await countdownOn(ben, cdID, in: groupID)?.myAnswer
        #expect(bubbleAtTap == .going)
        try await eventually("card record and queued action reflect tap while POST is held") {
            let rec = await recordStore.record(for: cdKey)
            let actionsOpt = try? await readStoredActions(on: ben, key: cdKey)
            let cards = await activityKit.liveActivities()
            let hasCard = cards.contains { $0.key == cdKey }
            return rec?.selection == .going && hasCard && actionsOpt?.count == 1
        }
        let benStoreOpt = await ben.store
        let benStore = try #require(benStoreOpt)
        let actionsAtTap = try await readStoredActions(on: ben, key: cdKey)
        try #require(actionsAtTap.count == 1)
        let tapAction = actionsAtTap[0]
        let eventsAtTap = try await benStore.read { db in
            try db.int("SELECT count(*) FROM countdown_event WHERE client_id = ?", [tapAction.clientID.bytes]) ?? 0
        }
        #expect(eventsAtTap == 0)
        let foldAtTap = try await readOrderFold(on: ben, messageID: cdID, conversationID: groupID)
        let outcomeAtTap = CountdownOrder.outcome(action: tapAction.action, fold: foldAtTap)
        #expect(outcomeAtTap == .pending)

        await localServer.release("POST /v1/bundles")
        try await eventually("HTTP 200 settles sent_state to .sent(seq)") {
            let statesOpt = try? await readStoredActions(on: ben, key: cdKey)
            guard let states = statesOpt, states.count == 1 else { return false }
            if case .sent(let seq) = states[0].action.sentState { return seq > 0 }
            return false
        }
        let actionsAfter200 = try await readStoredActions(on: ben, key: cdKey)
        try #require(actionsAfter200.count == 1)
        let foldAfter200 = try await readOrderFold(on: ben, messageID: cdID, conversationID: groupID)
        let outcomeAfter200 = CountdownOrder.outcome(action: actionsAfter200[0].action, fold: foldAfter200)
        #expect(outcomeAfter200 == .pending)
        let bubbleAfter200 = await countdownOn(ben, cdID, in: groupID)?.myAnswer
        let cardAfter200 = await recordStore.record(for: cdKey)?.selection
        #expect(bubbleAfter200 == .going)
        #expect(cardAfter200 == .going)

        await localServer.flushHeldSelfCopies()
        try await eventually("self-copy lands and outcome becomes .landed") {
            let foldOpt = try? await readOrderFold(on: ben, messageID: cdID, conversationID: groupID)
            let statesOpt = try? await readStoredActions(on: ben, key: cdKey)
            guard let fold = foldOpt, let states = statesOpt, states.count == 1 else { return false }
            return CountdownOrder.outcome(action: states[0].action, fold: fold) == .landed
        }
        await runner.stop()
    }

    @Test func droppedLateActionStandsBeforeEndUnlessOtherPhoneAnsweredLater() async throws {
        let localServer = FakeServer()
        let anaServerTime = ServerTime()
        let benServerTime = ServerTime()
        let anaPair = try await makeIsolatedEngine(name: "ana", server: localServer, serverTime: anaServerTime)
        let benPair = try await makeIsolatedEngine(name: "ben", server: localServer, serverTime: benServerTime)
        let ana = anaPair.engine, ben = benPair.engine
        defer {
            Task {
                await ana.setActive(false)
                await ben.setActive(false)
            }
        }

        let groupID = try await makeGroupBetween(ana: ana, ben: ben)
        let cdID = await sendCountdownOn(ana, "Dropped late", seconds: 600, in: groupID)
        try await eventually("Ben has countdown") {
            let phase = await countdownOn(ben, cdID, in: groupID)?.phase
            return phase == .running
        }
        let cdKeyOpt = await ben.countdownKey(messageID: cdID, conversationID: groupID)
        let cdKey = try #require(cdKeyOpt)
        let foldInitial = try await readOrderFold(on: ben, messageID: cdID, conversationID: groupID)
        let momentMs = foldInitial.endServerMs - 30_000
        let benStoreOpt = await ben.store
        let benStore = try #require(benStoreOpt)
        let benOwnOpt = await ben.own
        let benOwn = try #require(benOwnOpt)
        let benTagOpt = await ben.countdownAccountTag()
        let benTag = try #require(benTagOpt)
        let droppedClient = Identifiers.makeClientID(nowMs: momentMs)

        let droppedAction = CountdownActionRecord(
            lc: 10, key: cdKey, clientID: droppedClient.uuidString,
            value: .going, momentServerMs: momentMs, sentState: .dropped
        )
        _ = try await CountdownActionStore.drainInsert(
            CountdownDrainInsertRequest(
                accountTag: benTag, action: droppedAction, clientID: droppedClient,
                tappedAtMs: momentMs, heldEndServerMs: foldInitial.endServerMs, outbox: nil
            ),
            in: benStore.base
        )

        let facts = EngineCountdownFacts(
            engine: ben,
            clock: FakeClock(serverNowMs: momentMs + 1_000, sampled: true, bootSession: 1)
        )
        let bubbleStanding = await countdownOn(ben, cdID, in: groupID)?.myAnswer
        #expect(bubbleStanding == .going)
        let snapBeforeOther = await facts.snapshot()
        let foldBeforeOther = try #require(snapBeforeOther.foldsByKey[cdKey])
        let effBeforeOther = CountdownEffects.resolvedEffectiveAnswer(foldBeforeOther)
        #expect(effBeforeOther == .going)

        let otherDevice = ID16.random()
        let otherClient = Identifiers.makeClientID(nowMs: momentMs + 5_000)
        let groupUUID = try #require(ID16(uuidString: groupID))
        try await benStore.write { db in
            let refOpt = try MessagesEngine.messageRef(cdID, conversation: groupUUID, in: db)
            guard let ref = refOpt else { return }
            _ = try MessagesEngine.recordCountdownReaction(
                BodyEncoder.reaction(target: ref.clientID, targetAuthor: ref.author, emoji: CountdownAnswer.late.emoji, remove: false, answer: .late),
                emoji: CountdownAnswer.late.emoji, remove: false, messageID: ref.rowID,
                conversationRow: ref.conversationRow, reactor: benOwn.account, client: otherClient,
                seq: 700, at: momentMs + 5_000, authorDevice: otherDevice, in: db
            )
        }

        let bubbleAfterOther = await countdownOn(ben, cdID, in: groupID)?.myAnswer
        #expect(bubbleAfterOther == .late)
        let snapAfterOther = await facts.snapshot()
        let foldAfterOther = try #require(snapAfterOther.foldsByKey[cdKey])
        let effAfterOther = CountdownEffects.resolvedEffectiveAnswer(foldAfterOther)
        #expect(effAfterOther == .late)
    }

    /// The dispatch check at the end does not drop it either.
    @Test func postEndPlainReactionPendingDoesNotHideAnswer() async throws {
        let localServer = FakeServer()
        let clock = TestClock()
        await localServer.useClock(clock)
        let anaServerTime = ServerTime()
        let benServerTime = ServerTime()
        let anaPair = try await makeIsolatedEngine(name: "ana", server: localServer, serverTime: anaServerTime, now: { clock.now })
        let benPair = try await makeIsolatedEngine(name: "ben", server: localServer, serverTime: benServerTime, now: { clock.now })
        let ana = anaPair.engine, ben = benPair.engine
        defer {
            Task {
                await ana.setActive(false)
                await ben.setActive(false)
            }
        }

        let groupID = try await makeGroupBetween(ana: ana, ben: ben)
        let cdID = await sendCountdownOn(ana, "Post end react", seconds: 60, in: groupID)
        try await eventually("Ben has countdown") {
            let phase = await countdownOn(ben, cdID, in: groupID)?.phase
            return phase == .running
        }
        let cdKeyOpt = await ben.countdownKey(messageID: cdID, conversationID: groupID)
        let cdKey = try #require(cdKeyOpt)

        try await ben.answerCountdown(.going, messageID: cdID, conversationID: groupID)
        try await eventually("Ben's In lands") {
            let foldOpt = try? await readOrderFold(on: ben, messageID: cdID, conversationID: groupID)
            return foldOpt?.ownAnswer?.answer == .going
        }
        let foldAfterIn = try await readOrderFold(on: ben, messageID: cdID, conversationID: groupID)
        let endMs = foldAfterIn.endServerMs

        await localServer.setSendsDateHeader(false)
        clock.advance(65)
        benServerTime.observe(serverMs: endMs + 2_000)
        await localServer.hold("POST /v1/bundles", of: "ben")
        try await ben.react(emoji: "❤️", messageID: cdID, conversationID: groupID)

        let storedDuringPending = try await readStoredActions(on: ben, key: cdKey)
        try #require(storedDuringPending.count == 2)
        let postEndAction = storedDuringPending[1].action
        #expect(postEndAction.postEnd == true)
        #expect(postEndAction.value == .none)
        let foldDuringPending = try await readOrderFold(on: ben, messageID: cdID, conversationID: groupID)
        let outcomeDuringPending = CountdownOrder.outcome(action: postEndAction, fold: foldDuringPending)
        #expect(outcomeDuringPending == .pending)

        let bubbleWhilePending = await countdownOn(ben, cdID, in: groupID)?.myAnswer
        #expect(bubbleWhilePending == .going)

        await localServer.release("POST /v1/bundles")
        try await eventually("post-end plain reaction sends and lands uncounted") {
            let statesOpt = try? await readStoredActions(on: ben, key: cdKey)
            guard let states = statesOpt, states.count == 2 else { return false }
            guard case .sent(let seq) = states[1].action.sentState, seq > 0 else { return false }
            let foldOpt = try? await readOrderFold(on: ben, messageID: cdID, conversationID: groupID)
            guard let fold = foldOpt else { return false }
            return CountdownOrder.outcome(action: states[1].action, fold: fold) == .ignored
        }
        let bubbleAfterSend = await countdownOn(ben, cdID, in: groupID)?.myAnswer
        #expect(bubbleAfterSend == .going)
    }

    /// `tapped_at_ms` is for retention only, never a sampled moment.
    @Test func unsampledTapStoresTappedAtMsForRetentionAndKeepsMomentMsNull() async throws {
        let localServer = FakeServer()
        // No Date headers from the start: the countdown message itself must still send and arrive.
        await localServer.setSendsDateHeader(false)
        let anaServerTime = ServerTime()
        let benServerTime = ServerTime()
        let fixedWallMs = UInt64(max(0, Date().timeIntervalSince1970 * 1_000))

        let anaPair = try await makeIsolatedEngine(name: "ana", server: localServer, serverTime: anaServerTime)
        let benPair = try await makeIsolatedEngine(
            name: "ben", server: localServer, serverTime: benServerTime,
            now: { fixedWallMs }
        )
        let ana = anaPair.engine, ben = benPair.engine
        defer {
            Task {
                await ana.setActive(false)
                await ben.setActive(false)
            }
        }

        let groupID = try await makeGroupBetween(ana: ana, ben: ben)
        let anaSampledBeforeSend = anaServerTime.sampledNowMs()
        #expect(anaSampledBeforeSend == nil)
        let cdID = await sendCountdownOn(ana, "Unsampled Q7", seconds: 600, in: groupID)
        try await eventually("Ben has countdown") {
            let phase = await countdownOn(ben, cdID, in: groupID)?.phase
            return phase == .running
        }
        let cdKeyOpt = await ben.countdownKey(messageID: cdID, conversationID: groupID)
        let cdKey = try #require(cdKeyOpt)
        let sampledNowAtTap = benServerTime.sampledNowMs()
        #expect(sampledNowAtTap == nil)

        try await ben.answerCountdown(.going, messageID: cdID, conversationID: groupID)

        let benStoreOpt = await ben.store
        let benStore = try #require(benStoreOpt)
        let benTagOpt = await ben.countdownAccountTag()
        let benTag = try #require(benTagOpt)
        let rawRow = try await benStore.read { db -> (momentMs: Int64?, tappedAtMs: Int64, expiresAtMs: Int64)? in
            guard let row = try Row.fetchOne(
                db,
                sql: "SELECT moment_ms, tapped_at_ms, expires_at_ms FROM countdown_action WHERE account_tag = ? AND key = ?",
                arguments: [benTag, cdKey]
            ) else { return nil }
            return (row["moment_ms"], row["tapped_at_ms"], row["expires_at_ms"])
        }
        let raw = try #require(rawRow)
        #expect(raw.momentMs == nil)
        #expect(raw.tappedAtMs == Int64(fixedWallMs))
        #expect(raw.expiresAtMs > 0)

        let stored = try await readStoredActions(on: ben, key: cdKey)
        try #require(stored.count == 1)
        #expect(stored[0].action.momentServerMs == nil)
        #expect(stored[0].tappedAtMs == fixedWallMs)

        var droppedCopy = stored[0].action
        droppedCopy.sentState = .dropped
        let fold = try await readOrderFold(on: ben, messageID: cdID, conversationID: groupID)
        let eff = CountdownOrder.effective(actions: [droppedCopy], fold: fold)
        #expect(eff.answer == .none)
    }

    /// Also when `outboxTask` already exists.
    @Test func inactiveEngineHoldsOnSampleAndDispatchesOnActivation() async throws {
        let localServer = FakeServer()
        let anaServerTime = ServerTime()
        let benServerTime = ServerTime()

        let anaPair = try await makeIsolatedEngine(name: "ana", server: localServer, serverTime: anaServerTime)
        let ana = anaPair.engine
        await localServer.setSendsDateHeader(false)
        let benPair = try await makeIsolatedEngine(name: "ben", server: localServer, serverTime: benServerTime)
        let ben = benPair.engine
        defer {
            Task {
                await localServer.release("GET /v1/queue")
                await ana.setActive(false)
                await ben.setActive(false)
            }
        }

        let groupID = try await makeGroupBetween(ana: ana, ben: ben)
        let cdID = await sendCountdownOn(ana, "Activation hardening", seconds: 600, in: groupID)
        try await eventually("Ben has countdown") {
            let phase = await countdownOn(ben, cdID, in: groupID)?.phase
            return phase == .running
        }
        let cdKeyOpt = await ben.countdownKey(messageID: cdID, conversationID: groupID)
        let cdKey = try #require(cdKeyOpt)
        let unsampledBefore = benServerTime.sampledNowMs()
        #expect(unsampledBefore == nil)

        // So `outboxTask` runs and the ServerTime observer is armed.
        try await ben.answerCountdown(.going, messageID: cdID, conversationID: groupID)
        let queued = try await readStoredActions(on: ben, key: cdKey)
        try #require(queued.count == 1)
        let heldAction = queued[0]
        try await eventually("Ben arms ServerTime observer for held action") {
            let observerID = await ben.serverTimeObserverID
            return observerID != nil
        }

        // Armed again by hand, for a sample that races with `setActive(false)`.
        await ben.setActive(false)
        let existingOutboxTask = await ben.outboxTask
        #expect(existingOutboxTask != nil)
        await ben.armServerTimeObserverForOutbox()

        let sampleNow = await localServer.nowMs()
        benServerTime.observe(serverMs: sampleNow)
        try await eventually("onServerTimeSampled runs and disarms observer while inactive") {
            let observerID = await ben.serverTimeObserverID
            return observerID == nil
        }
        // Proves that something does not happen: a slow Mac only makes it pass.
        try await Task.sleep(for: .milliseconds(120))
        let postedWhileInactive = await localServer.postedBundleClientIDs
        #expect(!postedWhileInactive.contains(heldAction.clientID))
        let statesWhileInactive = try await readStoredActions(on: ben, key: cdKey)
        try #require(statesWhileInactive.count == 1)
        #expect(statesWhileInactive[0].action.sentState == .queued)

        // With the queue read held, the stream cannot wake the outbox: the activation itself must.
        await localServer.hold("GET /v1/queue", of: "ben")
        await ben.setActive(true)
        try await eventually("held action dispatches on setActive(true) even with existing outboxTask") {
            let statesOpt = try? await readStoredActions(on: ben, key: cdKey)
            guard let states = statesOpt, states.count == 1 else { return false }
            if case .sent(let seq) = states[0].action.sentState { return seq > 0 }
            return false
        }
        let postedAfterActivate = await localServer.postedBundleClientIDs
        #expect(postedAfterActivate.contains(heldAction.clientID))
    }

    /// The reset itself fails on storage. It stays owed and retries with backoff.
    @Test func f16_failedInFlightResetRetriesAndUnblocksLaterDispatch() async throws {
        final class ResetProbe: @unchecked Sendable {
            private let lock = NSLock()
            private var failureCount = 0
            private var isHealed = false

            func recordAttempt(succeeded: Bool) {
                lock.lock(); defer { lock.unlock() }
                if !succeeded { failureCount += 1 }
            }

            var failures: Int {
                lock.lock(); defer { lock.unlock() }
                return failureCount
            }

            var healed: Bool {
                get { lock.lock(); defer { lock.unlock() }; return isHealed }
                set { lock.lock(); defer { lock.unlock() }; isHealed = newValue }
            }
        }

        let probe = ResetProbe()
        let benSleep: @Sendable (TimeInterval) async -> Void = { _ in
            // Keeps the retries from spinning the CPU.
            try? await Task.sleep(for: .milliseconds(5))
            let deadline = ContinuousClock.now + .seconds(5)
            while probe.failures >= 2, !probe.healed, ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(5))
            }
        }

        let localServer = FakeServer()
        let anaServerTime = ServerTime()
        let benServerTime = ServerTime()
        let anaPair = try await makeIsolatedEngine(name: "ana", server: localServer, serverTime: anaServerTime)
        let benPair = try await makeIsolatedEngine(
            name: "ben", server: localServer, serverTime: benServerTime, sleep: benSleep
        )
        let ana = anaPair.engine, ben = benPair.engine
        let benStoreOpt = await ben.store
        let benStore = try #require(benStoreOpt)
        defer {
            probe.healed = true
            Task {
                await localServer.release("POST /v1/bundles")
                _ = try? await benStore.write { db in
                    try db.execute(sql: "DROP TRIGGER IF EXISTS temp.fail_f16_countdown_action_update")
                }
                await ana.setActive(false)
                await ben.setActive(false)
            }
        }

        let groupID = try await makeGroupBetween(ana: ana, ben: ben)
        let cdID = await sendCountdownOn(ana, "F16 reset recovery", seconds: 600, in: groupID)
        try await eventually("Ben has countdown") {
            let phase = await countdownOn(ben, cdID, in: groupID)?.phase
            return phase == .running
        }
        let cdKeyOpt = await ben.countdownKey(messageID: cdID, conversationID: groupID)
        let cdKey = try #require(cdKeyOpt)

        await ben.setOnCountdownInFlightResetAttempt { succeeded in
            probe.recordAttempt(succeeded: succeeded)
        }

        await localServer.hold("POST /v1/bundles", of: "ben")
        try await ben.answerCountdown(.going, messageID: cdID, conversationID: groupID)
        try await ben.answerCountdown(.late, messageID: cdID, conversationID: groupID)
        try await eventually("action 1 is inFlight and held on wire") {
            let statesOpt = try? await readStoredActions(on: ben, key: cdKey)
            guard let states = statesOpt, states.count == 2 else { return false }
            let waiting = await localServer.waitingCount("POST /v1/bundles")
            return states[0].action.sentState == .inFlight
                && states[1].action.sentState == .queued
                && waiting == 1
        }

        try await benStore.write { db in
            try db.execute(
                sql: """
                    CREATE TEMP TRIGGER fail_f16_countdown_action_update
                    BEFORE UPDATE ON main.countdown_action
                    BEGIN
                        SELECT RAISE(ABORT, 'injected f16 write failure');
                    END
                    """
            )
        }
        await localServer.release("POST /v1/bundles")

        try await eventually("at least two reset writes fail while obligation stays set") {
            probe.failures >= 2
        }
        let needsResetAfterFailures = await ben.needsCountdownInFlightReset
        #expect(needsResetAfterFailures == true)
        let blockedStates = try await readStoredActions(on: ben, key: cdKey)
        try #require(blockedStates.count == 2)
        #expect(blockedStates[0].action.sentState == .inFlight)
        #expect(blockedStates[1].action.sentState == .queued)

        try await benStore.write { db in
            try db.execute(sql: "DROP TRIGGER IF EXISTS temp.fail_f16_countdown_action_update")
        }
        probe.healed = true

        try await eventually("recovered reset unblocks action 1 and action 2 to settle .sent") {
            let needsReset = await ben.needsCountdownInFlightReset
            let statesOpt = try? await readStoredActions(on: ben, key: cdKey)
            guard !needsReset, let states = statesOpt, states.count == 2 else { return false }
            let sent0: Bool
            if case .sent = states[0].action.sentState { sent0 = true } else { sent0 = false }
            let sent1: Bool
            if case .sent = states[1].action.sentState { sent1 = true } else { sent1 = false }
            return sent0 && sent1
        }
        let finalStates = try await readStoredActions(on: ben, key: cdKey)
        try #require(finalStates.count == 2)
        let postedAfterRecovery = await localServer.postedBundleClientIDs
        #expect(postedAfterRecovery.contains(finalStates[0].clientID))
        #expect(postedAfterRecovery.contains(finalStates[1].clientID))
    }

    /// The first action keeps its sealed bundle and retries past the outbox's give-up time.
    @Test func f2_countdownAnswerPastGiveUpNeverStrandsAndNextAnswerSends() async throws {
        final class StepClock: @unchecked Sendable {
            private let lock = NSLock()
            private var currentMs: UInt64

            init(_ initialMs: UInt64) { currentMs = initialMs }

            var nowMs: UInt64 {
                lock.lock(); defer { lock.unlock() }
                return currentMs
            }

            func advance(byMs delta: UInt64) {
                lock.lock(); defer { lock.unlock() }
                currentMs &+= delta
            }
        }

        let startWallMs = UInt64(max(0, Date().timeIntervalSince1970 * 1_000))
        let benClock = StepClock(startWallMs)
        let benSleep: @Sendable (TimeInterval) async -> Void = { wait in
            let stepMs = max(UInt64(max(0, wait) * 1_000), 120_000)
            benClock.advance(byMs: stepMs)
            // Keeps the retries from spinning the CPU.
            try? await Task.sleep(for: .milliseconds(5))
        }

        let localServer = FakeServer()
        let anaServerTime = ServerTime()
        let benServerTime = ServerTime()
        let anaPair = try await makeIsolatedEngine(name: "ana", server: localServer, serverTime: anaServerTime)
        let benPair = try await makeIsolatedEngine(
            name: "ben",
            server: localServer,
            serverTime: benServerTime,
            now: { benClock.nowMs },
            sleep: benSleep
        )
        let ana = anaPair.engine, ben = benPair.engine
        defer {
            Task {
                await ana.setActive(false)
                await ben.setActive(false)
            }
        }

        let groupID = try await makeGroupBetween(ana: ana, ben: ben)
        let cdID = await sendCountdownOn(ana, "F2 never strand", seconds: 3600, in: groupID)
        try await eventually("Ben has countdown") {
            let phase = await countdownOn(ben, cdID, in: groupID)?.phase
            return phase == .running
        }
        let cdKeyOpt = await ben.countdownKey(messageID: cdID, conversationID: groupID)
        let cdKey = try #require(cdKeyOpt)

        // 8 failures pass both the 6-step backoff and the 10-minute `messagesOutboxGiveUpAfter`.
        await localServer.fail("/v1/bundles", times: 8, of: "ben")
        try await ben.answerCountdown(.going, messageID: cdID, conversationID: groupID)
        try await ben.answerCountdown(.late, messageID: cdID, conversationID: groupID)

        try await eventually("head answer past give-up recovers and next answer sends") {
            let statesOpt = try? await readStoredActions(on: ben, key: cdKey)
            guard let states = statesOpt, states.count == 2 else { return false }
            let sent0: Bool
            if case .sent(let seq0) = states[0].action.sentState { sent0 = seq0 > 0 } else { sent0 = false }
            let sent1: Bool
            if case .sent(let seq1) = states[1].action.sentState { sent1 = seq1 > 0 } else { sent1 = false }
            return sent0 && sent1
        }

        let finalStates = try await readStoredActions(on: ben, key: cdKey)
        try #require(finalStates.count == 2)
        let elapsedMs = benClock.nowMs - startWallMs
        #expect(elapsedMs >= UInt64(FixedChoices.messagesOutboxGiveUpAfter * 1_000))
        let benStoreOpt = await ben.store
        let benStore = try #require(benStoreOpt)
        let strandedCount = try await benStore.read { db in
            try db.int("SELECT count(*) FROM outbox WHERE countdown_action_lc IS NOT NULL AND state = 3") ?? 0
        }
        #expect(strandedCount == 0)
        let posted = await localServer.postedBundleClientIDs
        let idx0 = try #require(posted.firstIndex(of: finalStates[0].clientID))
        let idx1 = try #require(posted.firstIndex(of: finalStates[1].clientID))
        #expect(idx0 < idx1)
    }

    /// Nothing else wakes the outbox.
    @Test func transientMarkInFlightWriteFailureRetriesViaBackoffAndDeliversAutomatically() async throws {
        final class SleepRecorder: @unchecked Sendable {
            private let lock = NSLock()
            private var delays: [TimeInterval] = []

            func record(_ delay: TimeInterval) {
                lock.lock(); defer { lock.unlock() }
                delays.append(delay)
            }

            func reset() {
                lock.lock(); defer { lock.unlock() }
                delays.removeAll()
            }

            func snapshot() -> [TimeInterval] {
                lock.lock(); defer { lock.unlock() }
                return delays
            }
        }

        final class DiagnosticBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value = "<none>"

            func set(_ text: String) {
                lock.lock(); defer { lock.unlock() }
                value = text
            }

            func get() -> String {
                lock.lock(); defer { lock.unlock() }
                return value
            }
        }

        let sleepRecorder = SleepRecorder()
        let benSleep: @Sendable (TimeInterval) async -> Void = { wait in
            sleepRecorder.record(wait)
            // Keeps the retries from spinning the CPU.
            try? await Task.sleep(for: .milliseconds(5))
        }

        let localServer = FakeServer()
        let anaServerTime = ServerTime()
        let benServerTime = ServerTime()
        let anaPair = try await makeIsolatedEngine(name: "ana", server: localServer, serverTime: anaServerTime)
        let benPair = try await makeIsolatedEngine(
            name: "ben",
            server: localServer,
            serverTime: benServerTime,
            sleep: benSleep
        )
        let ana = anaPair.engine, ben = benPair.engine
        defer {
            Task {
                await ben.setCountdownMarkInFlightFailuresRemaining(0)
                await ana.setActive(false)
                await ben.setActive(false)
            }
        }

        let groupID = try await makeGroupBetween(ana: ana, ben: ben)
        let cdID = await sendCountdownOn(ana, "MarkInFlight retry", seconds: 600, in: groupID)
        try await eventually("Ben has running countdown with sampled clock") {
            let phase = await countdownOn(ben, cdID, in: groupID)?.phase
            let sampled = benServerTime.sampledNowMs()
            return phase == .running && sampled != nil
        }
        let cdKeyOpt = await ben.countdownKey(messageID: cdID, conversationID: groupID)
        let cdKey = try #require(cdKeyOpt)
        let benStoreOpt = await ben.store
        let benStore = try #require(benStoreOpt)

        // The outbox must be empty first, so nothing else wakes it.
        try await eventually("Ben outbox is idle before answer") {
            let count = (try? await benStore.read { db in
                try db.int("SELECT count(*) FROM outbox") ?? 1
            }) ?? 1
            let conn = await ben.connection
            let isDraining = await ben.draining
            let connects = await ben.connectWorks
            return count == 0 && conn == .connected && !isDraining && connects == 0
        }
        let sampledNow = benServerTime.sampledNowMs()
        try #require(sampledNow != nil)

        sleepRecorder.reset()
        await ben.setCountdownMarkInFlightFailuresRemaining(1)
        try await ben.answerCountdown(.going, messageID: cdID, conversationID: groupID)

        let describeState: @Sendable ([CountdownStoredAction]?, CountdownAnswer?) async -> String = { states, anaAnswer in
            let actionsDesc: String
            if let states {
                actionsDesc = states.map {
                    "lc=\($0.action.lc),state=\($0.action.sentState),unread=\($0.action.unread)"
                }.joined(separator: ";")
            } else {
                actionsDesc = "<read-failed>"
            }
            let needsReset = await ben.needsCountdownInFlightReset
            let remaining = await ben.countdownMarkInFlightFailuresRemaining
            let delays = sleepRecorder.snapshot()
            let conn = await ben.connection
            let isDraining = await ben.draining
            let isResting = await ben.outboxResting
            let holdOwed = await ben.countdownHoldRetryOwed
            let hasHoldTask = await ben.hasCountdownHoldRetryTask
            let outboxRows = (try? await benStore.read { db -> [String] in
                let rows = try Row.fetchAll(
                    db,
                    sql: "SELECT id, kind, state, attempts, next_attempt_at, countdown_action_lc, last_error FROM outbox ORDER BY id"
                )
                return rows.map { row in
                    let id: Int64 = row["id"]
                    let kind: Int64 = row["kind"]
                    let state: Int64 = row["state"]
                    let attempts: Int64 = row["attempts"]
                    let nextAt: Int64 = row["next_attempt_at"]
                    let lc: Int64? = row["countdown_action_lc"]
                    let err: String? = row["last_error"]
                    return "id=\(id),kind=\(kind),state=\(state),attempts=\(attempts),next=\(nextAt),lc=\(lc.map(String.init) ?? "nil"),err=\(err ?? "nil")"
                }
            }) ?? ["<read-failed>"]
            return "actions=[\(actionsDesc)] needsCountdownInFlightReset=\(needsReset) countdownMarkInFlightFailuresRemaining=\(remaining) sleepDelays=\(delays) connection=\(conn) draining=\(isDraining) outboxResting=\(isResting) holdRetryOwed=\(holdOwed) hasHoldRetryTask=\(hasHoldTask) anaAnswer=\(String(describing: anaAnswer)) outboxRows=[\(outboxRows.joined(separator: "; "))]"
        }
        let lastObserved = DiagnosticBox()

        do {
            try await eventually("held countdown answer retries via backoff and settles sent") {
                let statesOpt = try? await readStoredActions(on: ben, key: cdKey)
                let anaAnswer = await countdownOn(ana, cdID, in: groupID)?.answers.first?.answer
                if let states = statesOpt, states.count == 1 {
                    let sent: Bool
                    if case .sent(let seq) = states[0].action.sentState { sent = seq > 0 } else { sent = false }
                    if sent && anaAnswer == .going {
                        return true
                    }
                }
                let snapshot = await describeState(statesOpt, anaAnswer)
                lastObserved.set(snapshot)
                return false
            }
        } catch {
            let finalStatesOpt = try? await readStoredActions(on: ben, key: cdKey)
            let finalAnaAnswer = await countdownOn(ana, cdID, in: groupID)?.answers.first?.answer
            let atTimeout = await describeState(finalStatesOpt, finalAnaAnswer)
            let last = lastObserved.get()
            Issue.record("held countdown answer retry timed out (\(error)); lastObserved={\(last)} atTimeout={\(atTimeout)}")
            throw error
        }

        let remainingFailures = await ben.countdownMarkInFlightFailuresRemaining
        let needsReset = await ben.needsCountdownInFlightReset
        let finalStates = try await readStoredActions(on: ben, key: cdKey)
        try #require(finalStates.count == 1)
        let posted = await localServer.postedBundleClientIDs
        let wasPosted = posted.contains(finalStates[0].clientID)
        let recordedDelays = sleepRecorder.snapshot()
        let firstBackoff = try #require(CountdownChoices.countdownOutboxRetryBackoff.first)
        let usedCountdownBackoff = recordedDelays.contains(firstBackoff)
        #expect(remainingFailures == 0)
        #expect(needsReset == false)
        #expect(wasPosted == true)
        #expect(usedCountdownBackoff == true)
    }

    /// A cancelled task must not stay in `countdownHoldRetryTask`, where it would block later
    /// retries.
    @Test func countdownHoldRetryClearsStaleCancelledTaskAndRetriesToSent() async throws {
        final class SleepGate: @unchecked Sendable {
            private let lock = NSLock()
            private var entered = 0
            private var releasedThrough = 0
            private var delays: [TimeInterval] = []

            func recordAndWait(_ delay: TimeInterval) async {
                let index: Int = {
                    lock.lock(); defer { lock.unlock() }
                    entered += 1
                    delays.append(delay)
                    return entered
                }()
                let deadline = ContinuousClock.now + .seconds(10)
                while ContinuousClock.now < deadline {
                    let canProceed: Bool = {
                        lock.lock(); defer { lock.unlock() }
                        return releasedThrough >= index
                    }()
                    if canProceed || Task.isCancelled { break }
                    try? await Task.sleep(for: .milliseconds(5))
                }
                // Keeps the retries from spinning the CPU.
                try? await Task.sleep(for: .milliseconds(5))
            }

            func release(through count: Int) {
                lock.lock(); defer { lock.unlock() }
                releasedThrough = max(releasedThrough, count)
            }

            func reset() {
                lock.lock(); defer { lock.unlock() }
                entered = 0
                releasedThrough = 0
                delays.removeAll()
            }

            var enteredCount: Int {
                lock.lock(); defer { lock.unlock() }
                return entered
            }

            func recordedDelays() -> [TimeInterval] {
                lock.lock(); defer { lock.unlock() }
                return delays
            }
        }

        let gate = SleepGate()
        gate.release(through: Int.max)
        let benSleep: @Sendable (TimeInterval) async -> Void = { wait in
            await gate.recordAndWait(wait)
        }

        let localServer = FakeServer()
        let anaServerTime = ServerTime()
        let benServerTime = ServerTime()
        let anaPair = try await makeIsolatedEngine(name: "ana", server: localServer, serverTime: anaServerTime)
        let benPair = try await makeIsolatedEngine(
            name: "ben",
            server: localServer,
            serverTime: benServerTime,
            sleep: benSleep
        )
        let ana = anaPair.engine, ben = benPair.engine
        defer {
            gate.release(through: Int.max)
            Task {
                await ben.setCountdownMarkInFlightFailuresRemaining(0)
                await ana.setActive(false)
                await ben.setActive(false)
            }
        }

        let groupID = try await makeGroupBetween(ana: ana, ben: ben)
        let cdID = await sendCountdownOn(ana, "Stale retry task", seconds: 600, in: groupID)
        try await eventually("Ben has running countdown with sampled clock") {
            let phase = await countdownOn(ben, cdID, in: groupID)?.phase
            let sampled = benServerTime.sampledNowMs()
            return phase == .running && sampled != nil
        }
        let cdKeyOpt = await ben.countdownKey(messageID: cdID, conversationID: groupID)
        let cdKey = try #require(cdKeyOpt)
        let benStoreOpt = await ben.store
        let benStore = try #require(benStoreOpt)

        try await eventually("Ben outbox is idle before stale-task test") {
            let count = (try? await benStore.read { db in
                try db.int("SELECT count(*) FROM outbox") ?? 1
            }) ?? 1
            let conn = await ben.connection
            let isDraining = await ben.draining
            let connects = await ben.connectWorks
            return count == 0 && conn == .connected && !isDraining && connects == 0
        }

        gate.reset()
        await ben.setCountdownMarkInFlightFailuresRemaining(2)
        try await ben.answerCountdown(.going, messageID: cdID, conversationID: groupID)

        try await eventually("first hold retry task is armed and waiting in sleep") {
            let hasTask = await ben.hasCountdownHoldRetryTask
            return gate.enteredCount >= 1 && hasTask
        }

        await ben.cancelCountdownHoldRetryTaskDirectlyForTest()
        gate.release(through: Int.max)

        try await eventually("re-armed hold retry recovers after direct cancellation and settles sent") {
            let statesOpt = try? await readStoredActions(on: ben, key: cdKey)
            guard let states = statesOpt, states.count == 1 else { return false }
            let sent: Bool
            if case .sent(let seq) = states[0].action.sentState { sent = seq > 0 } else { sent = false }
            guard sent else { return false }
            let anaAnswer = await countdownOn(ana, cdID, in: groupID)?.answers.first?.answer
            return anaAnswer == .going
        }

        let remainingFailures = await ben.countdownMarkInFlightFailuresRemaining
        let holdOwedAfter = await ben.countdownHoldRetryOwed
        let hasTaskAfter = await ben.hasCountdownHoldRetryTask
        let delays = gate.recordedDelays()
        #expect(remainingFailures == 0)
        #expect(holdOwedAfter == false)
        #expect(hasTaskAfter == false)
        #expect(delays.count >= 2)
    }

    @Test func countdownHoldRetryReschedulesWhenWakeFindsActionBlockedByInFlight() async throws {
        final class SleepGate: @unchecked Sendable {
            private let lock = NSLock()
            private var entered = 0
            private var releasedThrough = 0
            private var delays: [TimeInterval] = []

            func recordAndWait(_ delay: TimeInterval) async {
                let index: Int = {
                    lock.lock(); defer { lock.unlock() }
                    entered += 1
                    delays.append(delay)
                    return entered
                }()
                let deadline = ContinuousClock.now + .seconds(10)
                while ContinuousClock.now < deadline {
                    let canProceed: Bool = {
                        lock.lock(); defer { lock.unlock() }
                        return releasedThrough >= index
                    }()
                    if canProceed || Task.isCancelled { break }
                    try? await Task.sleep(for: .milliseconds(5))
                }
                // Keeps the retries from spinning the CPU.
                try? await Task.sleep(for: .milliseconds(5))
            }

            func release(through count: Int) {
                lock.lock(); defer { lock.unlock() }
                releasedThrough = max(releasedThrough, count)
            }

            func reset() {
                lock.lock(); defer { lock.unlock() }
                entered = 0
                releasedThrough = 0
                delays.removeAll()
            }

            var enteredCount: Int {
                lock.lock(); defer { lock.unlock() }
                return entered
            }

            func recordedDelays() -> [TimeInterval] {
                lock.lock(); defer { lock.unlock() }
                return delays
            }
        }

        let gate = SleepGate()
        gate.release(through: Int.max)
        let benSleep: @Sendable (TimeInterval) async -> Void = { wait in
            await gate.recordAndWait(wait)
        }

        let localServer = FakeServer()
        let anaServerTime = ServerTime()
        let benServerTime = ServerTime()
        let anaPair = try await makeIsolatedEngine(name: "ana", server: localServer, serverTime: anaServerTime)
        let benPair = try await makeIsolatedEngine(
            name: "ben",
            server: localServer,
            serverTime: benServerTime,
            sleep: benSleep
        )
        let ana = anaPair.engine, ben = benPair.engine
        defer {
            gate.release(through: Int.max)
            Task {
                await ben.setCountdownMarkInFlightFailuresRemaining(0)
                await ana.setActive(false)
                await ben.setActive(false)
            }
        }

        let groupID = try await makeGroupBetween(ana: ana, ben: ben)
        let cdID = await sendCountdownOn(ana, "Blocked wake retry", seconds: 600, in: groupID)
        try await eventually("Ben has running countdown with sampled clock") {
            let phase = await countdownOn(ben, cdID, in: groupID)?.phase
            let sampled = benServerTime.sampledNowMs()
            return phase == .running && sampled != nil
        }
        let cdKeyOpt = await ben.countdownKey(messageID: cdID, conversationID: groupID)
        let cdKey = try #require(cdKeyOpt)
        let benStoreOpt = await ben.store
        let benStore = try #require(benStoreOpt)
        let benTagOpt = await ben.countdownAccountTag()
        let benTag = try #require(benTagOpt)
        let sampledNowOpt = benServerTime.sampledNowMs()
        let sampledNow = try #require(sampledNowOpt)

        try await eventually("Ben outbox is idle before blocked-wake test") {
            let count = (try? await benStore.read { db in
                try db.int("SELECT count(*) FROM outbox") ?? 1
            }) ?? 1
            let conn = await ben.connection
            let isDraining = await ben.draining
            let connects = await ben.connectWorks
            return count == 0 && conn == .connected && !isDraining && connects == 0
        }

        gate.reset()
        await ben.setCountdownMarkInFlightFailuresRemaining(1)
        try await ben.answerCountdown(.going, messageID: cdID, conversationID: groupID)

        try await eventually("first hold retry is armed after markInFlight write failure") {
            gate.enteredCount >= 1
        }
        let queuedStates = try await readStoredActions(on: ben, key: cdKey)
        try #require(queuedStates.count == 1)
        let actionLc = queuedStates[0].action.lc

        let blockerKey = "blocker-\(UUID().uuidString)"
        let blockerClient = Identifiers.makeClientID(nowMs: sampledNow)
        let blockerAction = CountdownActionRecord(
            lc: actionLc + 100,
            key: blockerKey,
            clientID: blockerClient.uuidString,
            value: .going,
            momentServerMs: sampledNow,
            sentState: .inFlight,
            postEnd: false,
            unread: false
        )
        _ = try await CountdownActionStore.drainInsert(
            CountdownDrainInsertRequest(
                accountTag: benTag,
                action: blockerAction,
                clientID: blockerClient,
                tappedAtMs: sampledNow,
                heldEndServerMs: nil,
                outbox: nil
            ),
            in: benStore.base
        )

        gate.release(through: 1)
        try await eventually("blocked wake schedules a follow-up backoff retry") {
            gate.enteredCount >= 2
        }

        // No `wakeOutbox()` here: the retry must deliver the answer by itself.
        try await benStore.write { db in
            try db.execute(
                sql: "DELETE FROM countdown_action WHERE account_tag = ? AND key = ?",
                arguments: [benTag, blockerKey]
            )
        }
        gate.release(through: Int.max)

        try await eventually("rescheduled hold retry delivers after blocker clears") {
            let statesOpt = try? await readStoredActions(on: ben, key: cdKey)
            guard let states = statesOpt, states.count == 1 else { return false }
            let sent: Bool
            if case .sent(let seq) = states[0].action.sentState { sent = seq > 0 } else { sent = false }
            guard sent else { return false }
            let anaAnswer = await countdownOn(ana, cdID, in: groupID)?.answers.first?.answer
            return anaAnswer == .going
        }

        let remainingFailures = await ben.countdownMarkInFlightFailuresRemaining
        let holdOwedAfter = await ben.countdownHoldRetryOwed
        let delays = gate.recordedDelays()
        #expect(remainingFailures == 0)
        #expect(holdOwedAfter == false)
        #expect(delays.count >= 2)
    }

    @Test func otherSenderSecondCountdownWhileRunningIsVoidAndCancelOrUnsendUnblocks() async throws {
        let ana = try await person("ana"), ben = try await person("ben")
        let group = try await group(of: ana, with: [ben])
        let anaInitialEnd = await ana.engine.runningCountdownEnd(conversationID: group)
        let benInitialEnd = await ben.engine.runningCountdownEnd(conversationID: group)
        #expect(anaInitialEnd == nil)
        #expect(benInitialEnd == nil)

        let first = await sendCountdown(ana, "Game night", seconds: 600, in: group)
        try await eventually("first runs on both") {
            let anaPhase = await countdown(ana, first, in: group)?.phase
            let benPhase = await countdown(ben, first, in: group)?.phase
            return anaPhase == .running && benPhase == .running
        }
        let anaFirstEnd = await ana.engine.runningCountdownEnd(conversationID: group)
        let benFirstEnd = await ben.engine.runningCountdownEnd(conversationID: group)
        #expect(anaFirstEnd != nil)
        #expect(benFirstEnd != nil)
        // The composer needs the account: one's own countdown is replaced, another's blocks.
        let anaAccount = await ana.accountID
        let benSeesSender = await ben.engine.runningCountdown(conversationID: group)?.sender
        #expect(benSeesSender == anaAccount.lowercased())

        let second = await sendCountdown(ben, "Mine too", seconds: 600, in: group)
        try await eventually("second message reaches both") {
            let anaHas = await ana.engine.messages(conversationID: group, limit: 200).items.contains { $0.id == second }
            let benHas = await ben.engine.messages(conversationID: group, limit: 200).items.contains { $0.id == second }
            return anaHas && benHas
        }
        let anaSecond = await countdown(ana, second, in: group)
        let benSecond = await countdown(ben, second, in: group)
        let anaFirstAfterSecond = await countdown(ana, first, in: group)?.phase
        let benFirstAfterSecond = await countdown(ben, first, in: group)?.phase
        #expect(anaSecond == nil)
        #expect(benSecond == nil)
        #expect(anaFirstAfterSecond == .running)
        #expect(benFirstAfterSecond == .running)

        try await ana.engine.changeCountdown(messageID: first, conversationID: group, change: .cancel, words: "Cancelled the countdown")
        try await eventually("first cancelled on both") {
            let anaPhase = await countdown(ana, first, in: group)?.phase
            let benPhase = await countdown(ben, first, in: group)?.phase
            return anaPhase == .cancelled && benPhase == .cancelled
        }
        let anaEndAfterCancel = await ana.engine.runningCountdownEnd(conversationID: group)
        let benEndAfterCancel = await ben.engine.runningCountdownEnd(conversationID: group)
        #expect(anaEndAfterCancel == nil)
        #expect(benEndAfterCancel == nil)

        let third = await sendCountdown(ben, "After cancel", seconds: 600, in: group)
        try await eventually("third runs on both") {
            let anaPhase = await countdown(ana, third, in: group)?.phase
            let benPhase = await countdown(ben, third, in: group)?.phase
            return anaPhase == .running && benPhase == .running
        }
        let anaThirdEnd = await ana.engine.runningCountdownEnd(conversationID: group)
        let benThirdEnd = await ben.engine.runningCountdownEnd(conversationID: group)
        #expect(anaThirdEnd != nil)
        #expect(benThirdEnd != nil)

        try await ben.engine.unsend(messageID: third, conversationID: group)
        try await eventually("third unsent on both with unsent_seq") {
            let anaUnsent = await ana.engine.messages(conversationID: group, limit: 200).items.contains { item in
                guard item.id == third else { return false }
                if case .unsent = item.content { return true }
                return false
            }
            guard anaUnsent else { return false }
            let thirdClient = ID16(uuidString: third)
            guard let thirdClient, let anaStore = await ana.engine.store, let benStore = await ben.engine.store else { return false }
            let anaSeq = (try? await anaStore.read { db in
                try db.int("SELECT unsent_seq FROM countdown WHERE client_id = ?", [thirdClient.bytes]) ?? 0
            }) ?? 0
            let benSeq = (try? await benStore.read { db in
                try db.int("SELECT unsent_seq FROM countdown WHERE client_id = ?", [thirdClient.bytes]) ?? 0
            }) ?? 0
            return anaSeq > 0 && benSeq > 0
        }
        let anaEndAfterUnsend = await ana.engine.runningCountdownEnd(conversationID: group)
        let benEndAfterUnsend = await ben.engine.runningCountdownEnd(conversationID: group)
        #expect(anaEndAfterUnsend == nil)
        #expect(benEndAfterUnsend == nil)

        let fourth = await sendCountdown(ana, "After unsend", seconds: 600, in: group)
        try await eventually("fourth runs on both") {
            let anaPhase = await countdown(ana, fourth, in: group)?.phase
            let benPhase = await countdown(ben, fourth, in: group)?.phase
            return anaPhase == .running && benPhase == .running
        }
        await stop([ana, ben])
    }

    /// A void second one never shows there.
    @Test func summaryCarriesTheRunningCountdownUntilCancelled() async throws {
        let ana = try await person("ana"), ben = try await person("ben")
        let group = try await group(of: ana, with: [ben])
        let first = await sendCountdown(ana, "Game night", seconds: 600, in: group)
        try await eventually("both rows show it") {
            let anaRow = await ana.probe.conversations.first { $0.id == group }?.runningCountdown
            let benRow = await ben.probe.conversations.first { $0.id == group }?.runningCountdown
            return anaRow?.messageID.lowercased() == first.lowercased() && benRow?.messageID.lowercased() == first.lowercased()
        }
        let row = await ben.probe.conversations.first { $0.id == group }?.runningCountdown
        let span = row.map { $0.end.timeIntervalSince($0.start) } ?? 0
        #expect(abs(span - 600) < 2)

        let second = await sendCountdown(ben, "Mine too", seconds: 1200, in: group)
        try await eventually("ben's void second reached ana") {
            await ana.engine.messages(conversationID: group, limit: 200).items.contains { $0.id == second }
        }
        await ana.engine.publishAll()
        let stillFirst = await ana.probe.conversations.first { $0.id == group }?.runningCountdown?.messageID
        #expect(stillFirst?.lowercased() == first.lowercased())

        try await ana.engine.changeCountdown(messageID: first, conversationID: group, change: .cancel, words: "Cancelled the countdown")
        try await eventually("rows drop it on both") {
            let anaRow = await ana.probe.conversations.first { $0.id == group }
            let benRow = await ben.probe.conversations.first { $0.id == group }
            return anaRow != nil && benRow != nil && anaRow?.runningCountdown == nil && benRow?.runningCountdown == nil
        }
        await stop([ana, ben])
    }

    /// Both phones agree after the ack.
    @Test func provisionalOwnSecondCountdownReplacesTheFirstBeforeAck() async throws {
        let localServer = FakeServer()
        let anaPair = try await makeIsolatedEngine(name: "ana", server: localServer, serverTime: ServerTime())
        let benPair = try await makeIsolatedEngine(name: "ben", server: localServer, serverTime: ServerTime())
        let ana = anaPair.engine, ben = benPair.engine
        defer {
            Task {
                await localServer.release("POST /v1/bundles")
                await ana.setActive(false)
                await ben.setActive(false)
            }
        }

        let groupID = try await makeGroupBetween(ana: ana, ben: ben)
        let first = await sendCountdownOn(ana, "First", seconds: 600, in: groupID)
        try await eventually("first acks on both") {
            let anaPhase = await countdownOn(ana, first, in: groupID)?.phase
            let benPhase = await countdownOn(ben, first, in: groupID)?.phase
            return anaPhase == .running && benPhase == .running
        }
        let anaRunningEnd = await ana.runningCountdownEnd(conversationID: groupID)
        #expect(anaRunningEnd != nil)

        await localServer.hold("POST /v1/bundles", of: "ana")
        let second = await sendCountdownOn(ana, "Provisional second", seconds: 600, in: groupID)
        try await eventually("second stored locally while unacked") {
            await ana.messages(conversationID: groupID, limit: 200).items.contains { $0.id == second }
        }
        let anaFirstBeforeAck = await countdownOn(ana, first, in: groupID)?.phase
        #expect(anaFirstBeforeAck == .replaced)

        await localServer.release("POST /v1/bundles")
        try await eventually("second arrives on Ben") {
            await ben.messages(conversationID: groupID, limit: 200).items.contains { $0.id == second }
        }
        let anaSecondAfterAck = await countdownOn(ana, second, in: groupID)
        let benSecondAfterAck = await countdownOn(ben, second, in: groupID)
        let anaFirstAfterAck = await countdownOn(ana, first, in: groupID)?.phase
        let benFirstAfterAck = await countdownOn(ben, first, in: groupID)?.phase
        #expect(anaSecondAfterAck?.phase == .running)
        #expect(benSecondAfterAck?.phase == .running)
        #expect(anaFirstAfterAck == .replaced)
        #expect(benFirstAfterAck == .replaced)
    }
}
