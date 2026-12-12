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

        // Ben says In, Cy Late: Ana sees both, In first.
        try await ben.engine.answerCountdown(.going, messageID: id, conversationID: group)
        try await cy.engine.answerCountdown(.late, messageID: id, conversationID: group)
        try await eventually("Ana sees the answers") {
            await countdown(ana, id, in: group)?.answers.map { "\($0.person.handle ?? "")=\($0.answer.rawValue)" } == ["ben=in", "cy=late"]
        }
        // Ben's own answer counts on his phone at once.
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
        #expect(Set(members.map { $0.split(separator: ":")[1] }).count == 1)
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
        let n = try #require((3000...(MessagesRules.maxTextScalars - 4 - line.unicodeScalars.count)).reversed().first { n in
            let words = "ben " + String(repeating: "😀", count: n)
            return bytes(words + line, [mention]) > MessagesRules.maxBodyBytes && bytes(words + line, []) <= MessagesRules.maxBodyBytes
                && bytes(words, [mention]) <= MessagesRules.maxBodyBytes
        })
        let words = "ben " + String(repeating: "😀", count: n)
        try await ana.engine.edit(messageID: id, conversationID: group, text: words, mentions: [OutgoingMention(accountID: benID, range: NSRange(location: 0, length: 3))])
        try await eventually("Ben has the edit") { await ben.engine.messages(conversationID: group, limit: 200).items.first { $0.id == id }?.text == words }
        #expect(await ben.engine.messages(conversationID: group, limit: 200).items.first { $0.id == id }?.countdown?.phase == .running)
        await stop([ana, ben])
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

    /// The reminder inputs: Ben's In makes his countdown remindable; the sender's own is.
    @Test func reminderInputsFollowTheAnswers() async throws {
        let ana = try await person("ana"), ben = try await person("ben")
        let group = try await group(of: ana, with: [ben])
        let id = await sendCountdown(ana, "go", seconds: 600, in: group)
        try await eventually("Ben has it") { await countdown(ben, id, in: group)?.phase == .running }
        try await ben.engine.answerCountdown(.going, messageID: id, conversationID: group)
        let inputs = await ben.engine.countdownReminderInputs()
        let mine = try #require(inputs.first { $0.messageID == id })
        #expect(mine.myAnswer == .going && mine.phase == .running && mine.member && !mine.isMine)
        let plan = CountdownReminderPlanner.plan(inputs, serverNowMs: await ben.engine.serverNowMs, pending: [], delivered: [])
        #expect(plan.schedule.count == 1)
        try await eventually("Ana's own") { await ana.engine.countdownReminderInputs().first { $0.messageID == id }?.isMine == true }
        // A tap's consent: noted, then the planner's records come back.
        await ben.engine.noteCountdownReminders(armed: [mine.key: mine.endServerMs], cleared: [], consumed: [], suppressed: [])
        #expect(await ben.engine.countdownReminderInputs().first { $0.key == mine.key }?.armed == true)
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
