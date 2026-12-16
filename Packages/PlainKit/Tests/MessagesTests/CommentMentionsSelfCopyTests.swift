import BrowserCore
import Foundation
@testable import Messages
import MessagesCore
import PlainSQLite
import Testing

/// Comment mentions across the author's own phones (docs/research/comment-mentions-design.md
/// §2.2 step 5, §2.3) and the tap's catch-up (§3 step 2): two engines signed in to the same
/// account in this process, the second with the account key the first made (as iCloud Keychain
/// carries it). Each test names its §6 edge-case rows.
@Suite(.serialized, .timeLimit(.minutes(3))) struct CommentMentionsSelfCopyTests {
    typealias Remote = CommentMentionsEngineTests.Remote

    let server = FakeServer()
    let clock = TestClock()
    static let host = "nytimes.com"
    static let page = "https://www.nytimes.com/2026/12/10/climate/story.html"

    // MARK: Support

    private func make(
        _ secrets: InMemorySecretStore = InMemorySecretStore(), waits: (@Sendable (TimeInterval) async -> Void)? = nil
    ) async -> TestDevice {
        let clock = clock
        return await TestDevice.make(
            transport: server, baseURL: Pair.base, secret: "x", secrets: secrets, sleep: waits ?? MentionsEngineTests.fastSleep,
            now: { clock.now }
        )
    }

    private func online(_ d: TestDevice) async throws {
        await d.engine.setActive(true)
        try await eventually("stream") { await d.probe.connection == .connected }
    }

    private func person(_ name: String, waits: (@Sendable (TimeInterval) async -> Void)? = nil) async throws -> TestDevice {
        let d = await make(waits: waits)
        try await d.signUp(name: name, handle: name)
        try await online(d)
        return d
    }

    /// Another phone of `first`'s account: the account key came through iCloud Keychain.
    private func otherPhone(of first: TestDevice, name: String) async throws -> TestDevice {
        let secrets = InMemorySecretStore()
        let account = try #require(ID16(uuidString: await first.accountID))
        try secrets.store(try #require(try first.secrets.accountKey(account)), account: account)
        let d = await make(secrets)
        try await d.engine.signInForDevelopment(name: name)
        try await eventually("the other phone is ready", seconds: 30) { await d.probe.account.isReady }
        try await online(d)
        return d
    }

    /// Ana's two phones and Ben, with an accepted DM between Ana and Ben on all three.
    private func scene(
        anaWaits: (@Sendable (TimeInterval) async -> Void)? = nil
    ) async throws -> (ana: TestDevice, ana2: TestDevice, ben: TestDevice, benID: String, dm: String) {
        let ana = try await person("ana", waits: anaWaits)
        let ben = try await person("ben")
        let benID = await ben.accountID
        let dm = try await ana.engine.openConversation(withAccount: benID)
        try await eventually("ben has the DM") { await ben.probe.conversations.contains { $0.id == dm } }
        _ = await ana.send("hello", in: dm)
        try await eventually("ben has the first message") { await ben.texts(in: dm).contains("hello") }
        let ana2 = try await otherPhone(of: ana, name: "ana")
        try await eventually("ana's other phone has the DM", seconds: 30) { await ana2.probe.conversations.contains { $0.id == dm } }
        for d in [ana, ana2] {
            await d.engine.setCommentsRemote(Remote())
            await d.engine.setCommentUpkeepEvery(nil)
        }
        return (ana, ana2, ben, benID, dm)
    }

    private func stop(_ devices: [TestDevice]) async {
        for d in devices {
            await d.engine.setActive(false)
            await d.probe.stop()
        }
    }

    private func newComment() -> UUID { UUID(uuidString: Identifiers.makeClientID(nowMs: clock.now).uuidString)! }

    private func comment(_ id: UUID, by author: String, mentioning: [String]) -> Messages.Comment {
        Messages.Comment(
            id: id, authorID: author, handle: "ana", body: "hi @ben look", created: Date(),
            mentions: mentioning.map { CommentMention(accountID: $0, handle: nil, start: 3, length: 4, name: nil) }
        )
    }

    private func draft(_ id: UUID, to recipients: [String]) -> CommentMentionDraft {
        CommentMentionDraft(commentID: id, host: Self.host, page: Self.page, recipients: recipients)
    }

    private func cards(_ d: TestDevice, in dm: String) async -> [(card: MessageCard, id: String)] {
        await d.engine.messages(conversationID: dm, limit: 200).items.compactMap { item in
            if case .card(let card, _) = item.content { return (card: card, id: item.id) }
            return nil
        }
    }

    private func mentionCards(_ d: TestDevice, in dm: String) async -> [MessageCard] {
        await cards(d, in: dm).map(\.card).filter { $0.commentMention != nil }
    }

    private func unsentCount(_ d: TestDevice, in dm: String) async -> Int {
        await d.texts(in: dm).filter { $0 == "<unsent>" }.count
    }

    private func rows(_ d: TestDevice, _ id: UUID) async -> Int {
        let store = await d.engine.store
        return (try? await store?.read { db in
            try db.int("SELECT count(*) FROM comment_mention WHERE comment_id = ?", [id.uuidString.lowercased()])
        }).flatMap { $0 }.map(Int.init) ?? 0
    }

    // MARK: Row 43

    /// The author's other phone gets the card as a sent message (its self copy), with the page,
    /// and counts it toward the friend's 24 hours although it holds no row of its own.
    @Test func test43_theAuthorsOtherPhoneGetsTheSelfCopyAndCountsIt() async throws {
        let (ana, ana2, ben, benID, dm) = try await scene()
        let id = newComment()
        let stored = comment(id, by: await ana.accountID, mentioning: [benID])
        _ = await ana.engine.postComment(draft(id, to: [benID])) { .success(stored) }
        try await eventually("ben has the card") { await mentionCards(ben, in: dm).count == 1 }
        try await eventually("the self copy reaches ana's other phone", seconds: 30) { await mentionCards(ana2, in: dm).count == 1 }
        let copy = try #require(await mentionCards(ana2, in: dm).first)
        #expect(copy.url == SiteCommentLink.url(host: Self.host, comment: id))
        #expect(copy.commentMention?.page?.absoluteString == Self.page)
        #expect(copy.commentMention?.nameRemoved == false)
        // Sent by this account: never offered Remove My Name, and the item is the author's.
        let copyID = try #require(await cards(ana2, in: dm).first?.id)
        let item = try #require(await ana2.engine.messages(conversationID: dm, limit: 200).items.first { $0.id == copyID })
        #expect(item.sender.isMe)
        // No row on this phone: the card alone counts, once.
        #expect(await rows(ana2, id) == 0)
        #expect(await ana2.engine.commentMentionCounts(accountIDs: [benID], excluding: nil) == [benID: 1])
        #expect(await ana.engine.commentMentionCounts(accountIDs: [benID], excluding: nil) == [benID: 1])
        await stop([ana, ana2, ben])
    }

    // MARK: Row 52, last case

    /// The comment is posted from Ana's other phone; this phone, offline from Messages, deletes it
    /// within 2 minutes and holds no card yet. When the self copy reaches it later, it is taken
    /// back on arrival: Ben's card is unsent.
    @Test func test52_aSelfCopyReachingTheDeletingPhoneAfterTheDeleteIsTakenBackOnArrival() async throws {
        let (ana, ana2, ben, benID, dm) = try await scene()
        // This phone hears nothing from Messages until it comes back.
        await ana.engine.setActive(false)
        try await eventually("ana is away") { await ana.probe.connection != .connected }
        let id = newComment()
        let stored = comment(id, by: await ana2.accountID, mentioning: [benID])
        _ = await ana2.engine.postComment(draft(id, to: [benID])) { .success(stored) }
        try await eventually("ben has the card") { await mentionCards(ben, in: dm).count == 1 }
        #expect(await mentionCards(ana, in: dm).isEmpty, "the deleting phone holds no card yet")

        // Delete within the window, on this phone: confirmed, nothing of its own to take back.
        let tapped = Date(timeIntervalSince1970: Double(clock.now) / 1000)
        #expect(await ana.engine.deleteComment(id, host: Self.host, tappedAt: tapped) == .deleted)
        #expect(await unsentCount(ben, in: dm) == 0)

        // Back online: the self copy arrives and is taken back at once.
        try await online(ana)
        try await eventually("ben's card is taken back", seconds: 30) { await unsentCount(ben, in: dm) == 1 }
        #expect(await mentionCards(ben, in: dm).isEmpty)
        try await eventually("taken back on both of ana's phones", seconds: 30) {
            let first = await mentionCards(ana, in: dm).count, second = await mentionCards(ana2, in: dm).count
            return first == 0 && second == 0
        }
        await stop([ana, ana2, ben])
    }

    private func unsendsDone(_ d: TestDevice, _ id: UUID) async -> Int64? {
        let store = await d.engine.store
        return (try? await store?.read { db in
            try Int64.fetchOne(db, sql: "SELECT unsends_done FROM comment_retraction WHERE comment_id = ?", arguments: [id.uuidString.lowercased()])
        }) ?? nil
    }

    /// Review C2 item 7: the deleting phone had taken back all it held (`unsends_done` 1), so a
    /// self copy arriving later whose unsend failed was lost: nothing reopened the take-back and
    /// the upkeep retries only open ones. The arrival reopens it before any unsend; it stays
    /// owed until the unsend is stored, and the upkeep takes the card back.
    @Test func test52g3_c2_7_aLateSelfCopysFailedUnsendStaysOwedAndTheUpkeepRetriesIt() async throws {
        let (ana, ana2, ben, benID, dm) = try await scene()
        await ana.engine.setActive(false)
        try await eventually("ana is away") { await ana.probe.connection != .connected }
        let id = newComment()
        let stored = comment(id, by: await ana2.accountID, mentioning: [benID])
        _ = await ana2.engine.postComment(draft(id, to: [benID])) { .success(stored) }
        try await eventually("ben has the card") { await mentionCards(ben, in: dm).count == 1 }
        let tapped = Date(timeIntervalSince1970: Double(clock.now) / 1000)
        #expect(await ana.engine.deleteComment(id, host: Self.host, tappedAt: tapped) == .deleted)
        #expect(await unsendsDone(ana, id) == 1, "nothing on this phone to take back yet")

        // Every unsend this phone queues fails (its outbox write), then the self copy arrives.
        try await ana.failWrites(.insert, on: "outbox")
        try await online(ana)
        try await eventually("the self copy arrives", seconds: 30) { await mentionCards(ana, in: dm).count == 1 }
        try await eventually("the take-back is owed again") { await unsendsDone(ana, id) == 0 }
        // One more pass while it still fails: still owed, and Ben keeps the card for now.
        await ana.engine.takeBackLateMentionCards()
        #expect(await unsendsDone(ana, id) == 0)
        #expect(await mentionCards(ana, in: dm).count == 1)
        #expect(await unsentCount(ben, in: dm) == 0)

        // Writes work again: the upkeep takes the card back.
        try await ana.healWrites(.insert, on: "outbox")
        // A run already going when called (the connect's) returns at once: run until it is done.
        try await eventually("the upkeep takes it back") {
            await ana.engine.commentMentionsUpkeep()
            return await unsendsDone(ana, id) == 1
        }
        try await eventually("ben's card is taken back", seconds: 30) { await unsentCount(ben, in: dm) == 1 }
        #expect(await mentionCards(ben, in: dm).isEmpty)
        await stop([ana, ana2, ben])
    }

    /// Review C5 item 2: a late self copy whose take-back could be neither reopened (its write
    /// failed) nor finished (its unsend's write failed) left the store saying nothing was owed,
    /// so the scheduler armed nothing and Ben kept the card until another arrival or a
    /// reconnect. The engine keeps it owed; the scheduler alone takes the card back once writes
    /// work again: no reconnect, no upkeep run by hand.
    @Test func test52g5_c5_2_aLateTakeBackThatCouldNotBeReopenedIsFinishedByTheSchedulerAlone() async throws {
        let ticker = CommentMentionsEngineTests.Ticker()
        let (ana, ana2, ben, benID, dm) = try await scene(anaWaits: CommentMentionsEngineTests.upkeepWaits(ticker))
        await ana.engine.setActive(false)
        try await eventually("ana is away") { await ana.probe.connection != .connected }
        let id = newComment()
        let stored = comment(id, by: await ana2.accountID, mentioning: [benID])
        _ = await ana2.engine.postComment(draft(id, to: [benID])) { .success(stored) }
        try await eventually("ben has the card") { await mentionCards(ben, in: dm).count == 1 }
        let tapped = Date(timeIntervalSince1970: Double(clock.now) / 1000)
        #expect(await ana.engine.deleteComment(id, host: Self.host, tappedAt: tapped) == .deleted)
        #expect(await unsendsDone(ana, id) == 1, "nothing on this phone to take back yet")

        // From now on the scheduler runs the upkeep. The reopen and every unsend fail.
        await ana.engine.setCommentUpkeepEvery(CommentMentionsEngineTests.every)
        try await ana.failWrites(.update, on: "comment_retraction")
        try await ana.failWrites(.insert, on: "outbox")
        try await online(ana)
        try await eventually("the self copy arrives", seconds: 30) { await mentionCards(ana, in: dm).count == 1 }
        // The store says nothing is owed; the scheduler is armed all the same: the late take-back
        // is held in memory, no upkeep runs, and one wait is parked for the scheduler's next run.
        // (In full runs the upkeep the reconnect starts was still running at the tick: the ticked
        // run then ends at once, and the running one arms a wait no tick here ever ended.)
        try await eventually("the upkeep is armed, with the take-back owed and nothing running") {
            let owed = await ana.engine.commentLateTakeBackOwed, running = await ana.engine.commentUpkeepRunning
            let armed = await ticker.armed, parked = await ticker.parked
            return armed >= 1 && parked == 1 && owed && !running
        }
        #expect(await unsendsDone(ana, id) == 1)
        #expect(await unsentCount(ben, in: dm) == 0)

        try await ana.healWrites(.update, on: "comment_retraction")
        try await ana.healWrites(.insert, on: "outbox")
        await ticker.tick()
        try await eventually("ben's card is taken back", seconds: 30) { await unsentCount(ben, in: dm) == 1 }
        #expect(await mentionCards(ben, in: dm).isEmpty)
        await stop([ana, ana2, ben])
        await ticker.openAll()
    }

    /// Independent round 6 item 2: a late mention card that reached this phone only through the
    /// account's history log (not the queue) was never taken back: the take-back ran only for
    /// queue batches, and this phone's Delete had nothing left to do. The history import takes
    /// it back too.
    @Test func test52g6_i6_2_aLateCardFromTheHistoryLogIsTakenBack() async throws {
        let (ana, ana2, ben, benID, dm) = try await scene()
        await ana.engine.setActive(false)
        try await eventually("ana is away") { await ana.probe.connection != .connected }
        let id = newComment()
        let stored = comment(id, by: await ana2.accountID, mentioning: [benID])
        _ = await ana2.engine.postComment(draft(id, to: [benID])) { .success(stored) }
        try await eventually("ben has the card") { await mentionCards(ben, in: dm).count == 1 }
        let tapped = Date(timeIntervalSince1970: Double(clock.now) / 1000)
        #expect(await ana.engine.deleteComment(id, host: Self.host, tappedAt: tapped) == .deleted)
        #expect(await unsendsDone(ana, id) == 1, "nothing on this phone to take back yet")
        // The card goes up to the account's history log from the other phone; this phone, still
        // away from the queue, reads only the log.
        await ana2.engine.flushHistory()
        #expect(await ana.engine.readHistory())
        try await eventually("the card from the log is taken back here", seconds: 30) {
            let shown = await mentionCards(ana, in: dm).count, unsent = await unsentCount(ana, in: dm)
            return shown == 0 && unsent == 1
        }
        #expect(await unsendsDone(ana, id) == 1)
        await stop([ana, ana2, ben])
    }

    // MARK: The tap's catch-up (§3 step 2; row 29)

    /// A tap that comes before the card is stored (the push came, the stream did not): the
    /// look-up finds nothing; after the catch-up it finds the card.
    @Test func test29_test31a_theTapsCatchUpStoresACardThatCameOnlyByPush() async throws {
        let (ana, ana2, ben, benID, dm) = try await scene()
        await ana2.engine.setActive(false)
        // Ben's stream is down; only the queue has what came meanwhile.
        await ben.engine.setActive(false)
        try await eventually("ben is away") { await ben.probe.connection != .connected }
        let id = newComment()
        let stored = comment(id, by: await ana.accountID, mentioning: [benID])
        _ = await ana.engine.postComment(draft(id, to: [benID])) { .success(stored) }
        try await eventually("ana's own copy") { await mentionCards(ana, in: dm).count == 1 }
        try await eventually("the card left ana's outbox") { await ana.probe.unsent == 0 }
        let message = try #require(await cards(ana, in: dm).first?.id)
        let tap = CommentMentionTap(accountID: benID, conversationID: dm, messageID: message, host: Self.host, comment: id)
        #expect(await ben.engine.commentMentionTarget(for: tap) == nil, "not stored yet")
        #expect(await ben.engine.commentMentionCatchUp())
        let target = try #require(await ben.engine.commentMentionTarget(for: tap))
        #expect(target.comment == id && target.page?.absoluteString == Self.page)
        await stop([ana, ana2, ben])
    }

    /// Review C1 item 4: a block, settings or history read that fails made a catch-up all the
    /// same. Each one failing is no catch-up (the tap takes the chat path); each back, it is.
    @Test func test31b_c1_4_aFailedBlockSettingsOrHistoryReadIsNoCatchUp() async throws {
        let ben = try await person("ben")
        #expect(await ben.engine.commentMentionCatchUp())
        for path in ["/v1/blocks", "/v1/account/settings", "/v1/history/records"] {
            await server.fail(path, times: 1_000, of: "ben")
            #expect(await ben.engine.commentMentionCatchUp() == false, "\(path) failing")
            await server.fail(path, times: 0, of: "ben")
            #expect(await ben.engine.commentMentionCatchUp(), "\(path) back")
        }
        await stop([ben])
    }

    /// Review C2 item 5: the settings record was read but its write failed, and the catch-up
    /// still counted it, so a card hidden on another phone could open on stale settings. A
    /// record read and not applied (the apply's transaction or the record's own write failing)
    /// is no catch-up; written again, it is.
    @Test func test31b2_c2_5_aSettingsWriteThatFailsDuringTheCatchUpIsNoCatchUp() async throws {
        let ben = try await person("ben")
        #expect(await ben.engine.commentMentionCatchUp())
        let store = try #require(await ben.engine.store)
        // Only the settings' own writes fail: the apply's transaction (it always sets the
        // account's Read Receipts) and the stored record. Nothing else the catch-up reads writes
        // these.
        let failing = [
            "CREATE TEMP TRIGGER fail_settings_apply BEFORE UPDATE OF read_receipts ON main.account BEGIN SELECT RAISE(ABORT, 'injected write failure'); END",
            """
            CREATE TEMP TRIGGER fail_settings_record BEFORE INSERT ON main.engine_value WHEN NEW.key = 'settings.record'
            BEGIN SELECT RAISE(ABORT, 'injected write failure'); END
            """,
        ]
        for (trigger, sql) in zip(["fail_settings_apply", "fail_settings_record"], failing) {
            try await store.write { db in try db.execute(sql: sql) }
            #expect(await ben.engine.syncSettings() == false, "\(trigger): read, not applied")
            #expect(await ben.engine.commentMentionCatchUp() == false, "\(trigger): no catch-up")
            try await store.write { db in try db.execute(sql: "DROP TRIGGER temp.\(trigger)") }
            #expect(await ben.engine.commentMentionCatchUp(), "\(trigger): written again")
        }
        await stop([ben])
    }

    /// Signed out, the catch-up has nothing to read: false, so the tap takes the chat path.
    @Test func test31f_theCatchUpWithNoSessionIsFalse() async throws {
        let d = await make()
        #expect(await d.engine.commentMentionCatchUp() == false)
        await d.probe.stop()
    }
}
