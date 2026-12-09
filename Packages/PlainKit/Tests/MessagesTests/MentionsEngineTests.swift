import BrowserCore
import Foundation
@testable import Messages
import MessagesCore
import PlainSQLite
import Testing

/// Group mentions (docs/research/group-mentions-design.md): a picked name goes as a range with
/// its words, pings only the person it names, reads as their current name, and survives edits
/// and old-format messages; the sender's text rules keep every range on its name.
@Suite(.serialized, .timeLimit(.minutes(2))) struct MentionsEngineTests {
    let server = FakeServer()
    static let fastSleep: @Sendable (TimeInterval) async -> Void = { _ in try? await Task.sleep(for: .milliseconds(5)) }

    private func person(_ name: String) async throws -> TestDevice {
        let d = await TestDevice.make(transport: server, baseURL: Pair.base, secret: "x", sleep: Self.fastSleep)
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
        let group = try await ana.engine.createGroup(name: "Trip", memberAccountIDs: ids)
        for d in others {
            try await eventually("the group reaches everyone") { await d.probe.conversations.contains { $0.id == group } }
        }
        return group
    }

    private func send(_ d: TestDevice, _ text: String, mentions: [OutgoingMention], in group: String) async -> String {
        let id = Identifiers.makeClientID(nowMs: await d.engine.nowMs).uuidString
        await d.engine.send(OutgoingMessage(text: text, mentions: mentions), id: id, sentAt: Date(), conversationID: group)
        return id
    }

    private func item(_ d: TestDevice, _ id: String, in group: String) async -> MessageItem? {
        await d.engine.messages(conversationID: group, limit: 200).items.first { $0.id == id }
    }

    private func unreadMentions(_ d: TestDevice, _ group: String) async -> Int {
        await d.probe.conversations.first { $0.id == group }?.unreadMentions ?? -1
    }

    private func stop(_ devices: [TestDevice]) async {
        for d in devices {
            await d.engine.setActive(false)
            await d.probe.stop()
        }
    }

    @Test func aPickedNamePingsOnlyThatPersonAndReadsAsTheirName() async throws {
        let ana = try await person("ana"), ben = try await person("ben"), cy = try await person("cy")
        let group = try await group(of: ana, with: [ben, cy])
        let benID = await ben.accountID
        let id = await send(ana, "ben, you in?", mentions: [OutgoingMention(accountID: benID, range: NSRange(location: 0, length: 3))], in: group)
        try await eventually("Ben has it") { await item(ben, id, in: group) != nil }
        try await eventually("Cy has it") { await item(cy, id, in: group) != nil }
        let atBen = try #require(await item(ben, id, in: group))
        #expect(atBen.text == "ben, you in?")
        #expect(atBen.mentions.map(\.accountID) == [benID] && atBen.mentions.first?.start == 0 && atBen.mentions.first?.length == 3)
        #expect(atBen.mentions.first?.currentName == "ben")
        try await eventually("Ben's chat counts a mention") { await unreadMentions(ben, group) == 1 }
        // Cy sees Ben mentioned and is not pinged.
        #expect(await item(cy, id, in: group)?.mentions.map(\.accountID) == [benID])
        #expect(await unreadMentions(cy, group) == 0)
        // The sender's own bubble shows the same.
        #expect(await item(ana, id, in: group)?.mentions.map(\.accountID) == [benID])
        await stop([ana, ben, cy])
    }

    @Test func aTypedUsernameIsAMentionAndOtherWordsNeverAlert() async throws {
        let ana = try await person("ana"), ben = try await person("ben"), cy = try await person("cy")
        let group = try await group(of: ana, with: [ben, cy])
        let benID = await ben.accountID, cyID = await cy.accountID
        let typed = await send(ana, "@cy and ana@mail.com", mentions: [], in: group)
        try await eventually("Cy has it") { await item(cy, typed, in: group) != nil }
        #expect(await item(cy, typed, in: group)?.mentions.map(\.accountID) == [cyID])
        try await eventually("Cy is pinged") { await unreadMentions(cy, group) == 1 }
        // A range over words that are not Ben's name: shown as sent, styled, never a ping.
        let spoof = await send(ana, "pay now please", mentions: [OutgoingMention(accountID: benID, range: NSRange(location: 0, length: 7))], in: group)
        try await eventually("Ben has it") { await item(ben, spoof, in: group) != nil }
        let m = try #require(await item(ben, spoof, in: group)?.mentions.first)
        #expect(m.currentName == nil && m.accountID == benID)
        #expect(await unreadMentions(ben, group) == 0)
        await stop([ana, ben, cy])
    }

    @Test func anEditReplacesTheRangesAndNeverPings() async throws {
        let ana = try await person("ana"), ben = try await person("ben"), cy = try await person("cy")
        let group = try await group(of: ana, with: [ben, cy])
        let benID = await ben.accountID, cyID = await cy.accountID
        let id = await send(ana, "ben hi", mentions: [OutgoingMention(accountID: benID, range: NSRange(location: 0, length: 3))], in: group)
        try await eventually("Cy has it") { await item(cy, id, in: group) != nil }
        try await ana.engine.edit(
            messageID: id, conversationID: group, text: "hi cy", mentions: [OutgoingMention(accountID: cyID, range: NSRange(location: 3, length: 2))]
        )
        try await eventually("the edit lands") { await item(ben, id, in: group)?.text == "hi cy" }
        #expect(await item(ben, id, in: group)?.mentions.map(\.accountID) == [cyID])
        // An edit is never a ping: Cy's count stays 0.
        #expect(await unreadMentions(cy, group) == 0)
        // An edit with no names takes the old ones away.
        try await ana.engine.edit(messageID: id, conversationID: group, text: "hi all")
        try await eventually("the second edit lands") { await item(ben, id, in: group)?.text == "hi all" }
        #expect(await item(ben, id, in: group)?.mentions.isEmpty == true)
        await stop([ana, ben, cy])
    }

    @Test func aDMSendsNoMentionAndNoPing() async throws {
        let ana = try await person("ana"), ben = try await person("ben")
        let benID = await ben.accountID
        let dm = try await ana.engine.openConversation(withAccount: benID)
        // What Ana's phone stores and queues is what goes: no range, no `ping`.
        let id = await send(ana, "@ben hi", mentions: [OutgoingMention(accountID: benID, range: NSRange(location: 0, length: 4))], in: dm)
        try await eventually("Ana has it") { await item(ana, id, in: dm) != nil }
        #expect(await item(ana, id, in: dm)?.mentions.isEmpty == true)
        let store = await ana.engine.store
        let pinged = try await store?.read { db in
            try Row.fetchAll(db, sql: "SELECT content FROM outbox").compactMap { try? JSONDecoder().decode(OutboxContent.self, from: $0["content"] as Data) }
                .contains { !$0.pingAccounts.isEmpty }
        }
        #expect(pinged != true)
        await stop([ana, ben])
    }

    @Test func anEditCanMentionSomeoneAddedSince() async throws {
        let ana = try await person("ana"), ben = try await person("ben"), cy = try await person("cy")
        let group = try await group(of: ana, with: [ben])
        let cyID = await cy.accountID
        let id = await send(ana, "hi all", mentions: [], in: group)
        try await eventually("Ben has it") { await item(ben, id, in: group) != nil }
        _ = try await ana.engine.openConversation(withAccount: cyID)
        try await ana.engine.changeGroup(conversationID: group, change: .add([cyID]))
        try await eventually("Cy is in") { await cy.probe.conversations.contains { $0.id == group } }
        try await ana.engine.edit(messageID: id, conversationID: group, text: "hi cy", mentions: [OutgoingMention(accountID: cyID, range: NSRange(location: 3, length: 2))])
        try await eventually("Ben sees Cy named") { await item(ben, id, in: group)?.mentions.map(\.accountID) == [cyID] }
        // The edit's acknowledgement keeps the version its ranges were checked at: Ana's own
        // bubble still names Cy, who joined after the message went.
        try? await Task.sleep(for: .milliseconds(300))
        #expect(await item(ana, id, in: group)?.mentions.map(\.accountID) == [cyID])
        await stop([ana, ben, cy])
    }

    @Test func aMentionOfSomeoneWhoLeftIsPlainText() async throws {
        let ana = try await person("ana"), ben = try await person("ben"), cy = try await person("cy")
        let group = try await group(of: ana, with: [ben, cy])
        let benID = await ben.accountID
        let id = await send(ana, "ben hi", mentions: [OutgoingMention(accountID: benID, range: NSRange(location: 0, length: 3))], in: group)
        try await eventually("Cy has it") { await item(cy, id, in: group)?.mentions.count == 1 }
        try await ana.engine.changeGroup(conversationID: group, change: .remove([benID]))
        try await eventually("Cy's copy turns plain") { await item(cy, id, in: group)?.mentions.isEmpty == true }
        await stop([ana, ben, cy])
    }
}

/// The sender's text rules (design §4.2), without a server.
@Suite struct MentionedTextTests {
    let ana = ID16(uuidString: "01a23e59-d788-77ed-85e7-19a7d552df44")!
    let leo = ID16(uuidString: "01a23e59-d788-77ed-85e7-19a7d552df45")!

    func m(_ id: ID16, _ s: Int, _ l: Int) -> OutgoingMention { OutgoingMention(accountID: id.uuidString, range: NSRange(location: s, length: l)) }

    @Test func spacesAroundNamesStay() {
        let made = MentionedText.make(raw: "Ana and Leo", mentions: [m(ana, 0, 3), m(leo, 8, 3)])
        #expect(made.text == "Ana and Leo")
        #expect(made.ranges == [MentionRange(account: ana, start: 0, length: 3), MentionRange(account: leo, start: 8, length: 3)])
    }

    @Test func eachPieceIsCleanedAndOffsetsCountTheCleanText() {
        // A bidi control before the name is stripped: the range still covers "Ana".
        let made = MentionedText.make(raw: "\u{202E}hi Ana", mentions: [m(ana, 4, 3)])
        #expect(made.text == "hi Ana" && made.ranges == [MentionRange(account: ana, start: 3, length: 3)])
        // Decomposed accents compose; "Lucía" keeps its range.
        let decomposed = "hola Luci\u{301}a"
        let made2 = MentionedText.make(raw: decomposed, mentions: [m(leo, 5, (decomposed as NSString).length - 5)])
        #expect(made2.text == "hola Lucía" && made2.ranges == [MentionRange(account: leo, start: 5, length: 5)])
    }

    @Test func aMarkThatComposesIntoANameDropsOnlyThatName() {
        // "e" + combining acute right after Leo's name joins it: Leo goes plain, Ana stays.
        let raw = "Ana Leo\u{301} hi"
        let made = MentionedText.make(raw: raw, mentions: [m(ana, 0, 3), m(leo, 4, 3)])
        #expect(made.ranges == [MentionRange(account: ana, start: 0, length: 3)])
        #expect(made.text == MessageText.sanitized(raw.precomposedStringWithCanonicalMapping))
    }

    @Test func badRangesAreLeftOutNeverACrash() {
        let made = MentionedText.make(raw: "hi", mentions: [m(ana, -1, 2), m(ana, 1, 5), m(leo, Int.max - 1, 2)])
        #expect(made.text == "hi" && made.ranges.isEmpty)
    }

    @Test func theLimitCutsANameToPlainWords() {
        let made = MentionedText.make(raw: "abc Ana", mentions: [m(ana, 4, 3)], limit: 5)
        #expect(made.text == "abc A" && made.ranges.isEmpty)
    }

    @Test func storedRangesBelongToTheirTextOnly() {
        let ranges = [MentionRange(account: ana, start: 0, length: 3)]
        let stored = StoredMentions.bind(ranges, to: "Ana hi")
        #expect(StoredMentions.ranges(stored, for: "Ana hi") == ranges)
        // Another text (a path that changed the body without its ranges): none.
        #expect(StoredMentions.ranges(stored, for: "Ana hello").isEmpty)
        // A stored start near Int.max never overflows.
        let hostile = #"{"h":"\#(StoredMentions.hash("Ana hi"))","r":[["\#(ana.uuidString)","9223372036854775807","3","1"]]}"#
        #expect(StoredMentions.ranges(hostile, for: "Ana hi").isEmpty)
    }

    @Test func pickedNamesComeBeforeTypedOnesAndBlockedPeopleNever() {
        let message = OutgoingMessage(text: "Ana @leo @cy", mentions: [m(ana, 0, 3)])
        let cy = ID16(uuidString: "01a23e59-d788-77ed-85e7-19a7d552df46")!
        // Cy is not mentionable (blocked, or not a member): `@cy` stays words.
        let made = MessagesEngine.mentions(
            in: message, mentionable: .init(allowed: [ana, leo], handles: [(ana, "ana"), (leo, "leo")]), own: cy, limit: 4000
        )
        #expect(made.ranges.map(\.account) == [ana, leo])
        // A picked person who may not be mentioned is dropped.
        let notAllowed = MessagesEngine.mentions(in: message, mentionable: .init(allowed: [leo], handles: [(leo, "leo")]), own: cy, limit: 4000)
        #expect(notAllowed.ranges.map(\.account) == [leo])
    }

    @Test func aTextBodyListsOnlyTypedHandles() throws {
        let ranges = [MentionRange(account: ana, start: 0, length: 3), MentionRange(account: leo, start: 4, length: 4)]
        let body = BodyEncoder.text("Ana @leo", mentions: BodyEncoder.handleIDs(ranges, in: "Ana @leo"), ranges: ranges)
        guard case .text(let text, let mentions) = try Body.parse(body) else { Issue.record("not text"); return }
        #expect(text == "Ana @leo" && mentions == [leo])
        #expect(MessageMentions.ranges(inBody: body) == ranges)
    }

    @Test func theBudgetDropsTypedHandlesFirst() {
        let text = String(repeating: "字", count: 4000) + " Ana @leo"
        let ns = text as NSString
        let ranges = [
            MentionRange(account: ana, start: ns.range(of: "Ana").location, length: 3),
            MentionRange(account: leo, start: ns.range(of: "@leo").location, length: 4),
        ]
        // Make the room for exactly one range.
        let bare = BodyEncoder.text(text).count
        let one = BodyEncoder.text(text, ranges: [ranges[0]]).count - bare
        let fitted = BodyEncoder.fitting(ranges, text: text, reserve: MessagesRules.maxBodyBytes - bare - one) { BodyEncoder.text(text, ranges: $0) }
        #expect(fitted.ranges == [ranges[0]])
    }
}
