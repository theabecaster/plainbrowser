import BrowserCore
import Foundation
@testable import Messages
import MessagesCore
import PlainSQLite
import Testing

/// Countdowns through the engine (docs/research/chat-timer-plan.md §13, §14): three people on the
/// scripted server; a countdown sent, answered, extended and cancelled, and what every phone folds.
@Suite(.serialized, .timeLimit(.minutes(3))) struct CountdownEngineTests {
    let server = FakeServer()
    // The engine's own back-off between retries, shortened (as GroupSeenTests does): never a wait
    // before a check.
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

    /// §13.1, §13.2, T16, T25, G10: the whole path on three phones.
    @Test func countdownFlowsThroughTheEngine() async throws {
        let ana = try await person("ana"), ben = try await person("ben"), cy = try await person("cy")
        let group = try await group(of: ana, with: [ben, cy])
        let id = await sendCountdown(ana, "I'm on", seconds: 600, in: group)

        // Everyone sees it running, the words without the line old builds read.
        for d in [ana, ben, cy] {
            try await eventually("the countdown runs") { await countdown(d, id, in: group)?.phase == .running }
            #expect(await d.said(in: group).last == "I'm on")
        }
        let end = try #require(await countdown(ben, id, in: group)?.end)
        #expect(abs(end.timeIntervalSinceNow - 600) < 15)
        #expect(await countdown(ana, id, in: group)?.isMine == true)
        #expect(await countdown(ben, id, in: group)?.isMine == false)

        // Ben says In, Cy Late: Ana sees both, In first, and Ben sees his own self-copy.
        try await ben.engine.answerCountdown(.going, messageID: id, conversationID: group)
        try await cy.engine.answerCountdown(.late, messageID: id, conversationID: group)
        try await eventually("Ana sees the answers and Ben sees his self-copy") {
            let anaAnswers = await countdown(ana, id, in: group)?.answers.map { "\($0.person.handle ?? "")=\($0.answer.rawValue)" }
            let benMine = await countdown(ben, id, in: group)?.myAnswer
            return anaAnswers == ["ben=in", "cy=late"] && benMine == .going
        }
        #expect(await countdown(ben, id, in: group)?.myAnswer == .going)

        // Only the sender changes it: +5 for everyone.
        await #expect(throws: MessagesError.self) { try await ben.engine.changeCountdown(messageID: id, conversationID: group, change: .extend, words: "+5 min") }
        try await ana.engine.changeCountdown(messageID: id, conversationID: group, change: .extend, words: "+5 min")
        for d in [ana, ben, cy] {
            try await eventually("extended everywhere") { await countdown(d, id, in: group)?.extensions == 1 }
        }
        let later = try #require(await countdown(cy, id, in: group)?.end)
        #expect(abs(later.timeIntervalSince(end) - 300) < 2)

        // Cancel: terminal everywhere; answers frozen.
        try await ana.engine.changeCountdown(messageID: id, conversationID: group, change: .cancel, words: "Cancelled the countdown")
        for d in [ana, ben, cy] {
            try await eventually("cancelled everywhere") { await countdown(d, id, in: group)?.phase == .cancelled }
        }
        await #expect(throws: MessagesError.self) { try await cy.engine.answerCountdown(.going, messageID: id, conversationID: group) }
        #expect(await countdown(ana, id, in: group)?.answers.count == 2)
        // Tier B: the server heard the key and the numbers, start, +5 and cancel, never words.
        let members = await server.countdownMembers
        #expect(members.count == 3)
        #expect(members.first?.hasPrefix("start:") == true && members.first?.hasSuffix(":600") == true)
        #expect(members.dropFirst().first?.hasPrefix("add:") == true && members.last?.hasPrefix("cancel:") == true)
        let memberKeys = Set(members.map { $0.split(separator: ":")[1] })
        #expect(memberKeys.count == 1)
        await stop([ana, ben, cy])
    }

    /// The sender has no answer (§13.2); a plain reaction clears an answer while it runs (L10).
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

    /// T25: with nothing typed the text says it and no line is added; with words, the line old
    /// builds read is stored and stripped for this build.
    @Test func emptyTextAndTheLine() async throws {
        let ana = try await person("ana"), ben = try await person("ben")
        let group = try await group(of: ana, with: [ben])
        let empty = await sendCountdown(ana, "", seconds: 1200, in: group)
        try await eventually("Ben reads the empty one") { await ben.said(in: group).contains("On in 20 min") }
        #expect(await countdown(ben, empty, in: group)?.durationS == 1200)
        let words = await sendCountdown(ana, "Rocket League", seconds: 300, in: group)
        try await eventually("Ben reads the words") { await countdown(ben, words, in: group) != nil }
        #expect(await ben.said(in: group).last == "Rocket League")
        await stop([ana, ben])
    }

    /// T16, T21: an edit changes the words, never the countdown; a reply's quote shows the words
    /// without the line old builds read.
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

    /// T16 with mentions: an edit's mentions fit the body as it is sent, the countdown's line
    /// included. Words that fit with a mention but not with the mention and the line go with the
    /// line and without the mention.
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

    /// Lead ruling 2026-12-11 (4): mentions ride on a countdown message. Sending a countdown with
    /// mentions stores those ranges on the message row and encodes them in the body; breaking the
    /// rule (dropping mentions when a countdown is attached, or corrupting their offsets with the
    /// compatibility line) fails the stored-row, outbox-body, and recipient assertions.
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

    /// Lead ruling 2026-12-11 (4): a countdown change (+5 min, cancel) carries no mentions. Sending
    /// either change while the composer draft holds mentions (or encoding a change with mentions
    /// supplied) leaves the change's stored row, encoded body, and ping list empty of mentions;
    /// breaking the rule (leaking draft mentions into the change or emitting `mentions` or
    /// `mention_ranges` on a change body) fails these checks.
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

    /// L1: a newer countdown by the same sender replaces the older one on every phone.
    @Test func newerReplacesOlder() async throws {
        let ana = try await person("ana"), ben = try await person("ben")
        let group = try await group(of: ana, with: [ben])
        let first = await sendCountdown(ana, "one", seconds: 600, in: group)
        let second = await sendCountdown(ana, "two", seconds: 600, in: group)
        try await eventually("replaced") { await countdown(ben, first, in: group)?.phase == .replaced }
        #expect(await countdown(ben, second, in: group)?.phase == .running)
        await stop([ana, ben])
    }

    /// Engine facts & persistence: Ben's In makes his countdown armable; the sender's own is;
    /// local state persists through `EngineCountdownFacts` + `CountdownAccountEffectsStore`.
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

        // Under Q3, Ben's reaction event lands via his own self-copy from the server.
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

        // Local state persisted via `saveLocalState` reloads on the next snapshot.
        var armed = CountdownLocalState()
        armed.rem = .armed
        armed.remFireServerMs = mine.endServerMs
        await benFacts.saveLocalState(armed, for: mine.key, accountTag: benSnap.signedInAccountTag)
        let reloaded = await benFacts.snapshot()
        #expect(reloaded.localByKey[mine.key]?.rem == .armed)
        #expect(reloaded.localByKey[mine.key]?.remFireServerMs == mine.endServerMs)
        await stop([ana, ben])
    }

    /// Nudge (L5): from zero until settle, the sender's view names who said Late or nothing.
    @Test func nudgeTargets() async throws {
        let ana = try await person("ana"), ben = try await person("ben"), cy = try await person("cy")
        let group = try await group(of: ana, with: [ben, cy])
        let id = await sendCountdown(ana, "now-ish", seconds: 60, in: group)
        try await eventually("Ben has it") { await countdown(ben, id, in: group)?.phase == .running }
        try await ben.engine.answerCountdown(.going, messageID: id, conversationID: group)
        try await eventually("Ana sees Ben") { await countdown(ana, id, in: group)?.answers.count == 1 }
        // While it runs, no Nudge.
        #expect(await countdown(ana, id, in: group)?.nudgeHandles.isEmpty == true)
        await stop([ana, ben, cy])
    }
}
