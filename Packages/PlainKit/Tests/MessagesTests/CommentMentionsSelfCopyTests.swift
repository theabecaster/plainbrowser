import BrowserCore
import Foundation
@testable import Messages
import MessagesCore
import PlainSQLite
import Testing

extension MessagesEngine {
    fileprivate var batchWaitsForTakeBack: Bool { !current.commentLateScanWaiters.isEmpty || !current.commentTakeBackWaiters.isEmpty }
    fileprivate var lateScanRunsForTest: Bool { scope?.commentLateScanRunning == true }
}

/// Comment mentions across the author's own phones, and the tap's catch-up: two engines signed in
/// to the same account, the second with the account key the first made (as iCloud Keychain carries
/// it).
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

    /// It counts toward the friend's 24 hours, although this phone holds no row of its own.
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
        let copyID = try #require(await cards(ana2, in: dm).first?.id)
        let item = try #require(await ana2.engine.messages(conversationID: dm, limit: 200).items.first { $0.id == copyID })
        #expect(item.sender.isMe)
        #expect(await rows(ana2, id) == 0)
        #expect(await ana2.engine.commentMentionCounts(accountIDs: [benID], excluding: nil) == [benID: 1])
        #expect(await ana.engine.commentMentionCounts(accountIDs: [benID], excluding: nil) == [benID: 1])
        await stop([ana, ana2, ben])
    }

    // MARK: Row 52, last case

    /// This phone, offline from Messages, deletes the comment and holds no card yet. The self copy
    /// that comes later is taken back on arrival.
    @Test func test52_aSelfCopyReachingTheDeletingPhoneAfterTheDeleteIsTakenBackOnArrival() async throws {
        let (ana, ana2, ben, benID, dm) = try await scene()
        await ana.engine.setActive(false)
        try await eventually("ana is away") { await ana.probe.connection != .connected }
        let id = newComment()
        let stored = comment(id, by: await ana2.accountID, mentioning: [benID])
        _ = await ana2.engine.postComment(draft(id, to: [benID])) { .success(stored) }
        try await eventually("ben has the card") { await mentionCards(ben, in: dm).count == 1 }
        #expect(await mentionCards(ana, in: dm).isEmpty, "the deleting phone holds no card yet")

        let tapped = Date(timeIntervalSince1970: Double(clock.now) / 1000)
        #expect(await ana.engine.deleteComment(id, host: Self.host, tappedAt: tapped) == .deleted)
        #expect(await unsentCount(ben, in: dm) == 0)

        try await online(ana)
        try await eventually("ben's card is taken back", seconds: 30) { await unsentCount(ben, in: dm) == 1 }
        #expect(await mentionCards(ben, in: dm).isEmpty)
        try await eventually("taken back on both of ana's phones", seconds: 30) {
            let first = await mentionCards(ana, in: dm).count, second = await mentionCards(ana2, in: dm).count
            return first == 0 && second == 0
        }
        await stop([ana, ana2, ben])
    }

    /// The same with the acknowledgement stalled: the open chat never shows the card it takes back.
    @Test func test52_aLateSelfCopyIsNeverShownWhileTheAcknowledgementWaits() async throws {
        let (ana, ana2, ben, benID, dm) = try await scene()
        await ana.engine.setActive(false)
        try await eventually("ana is away") { await ana.probe.connection != .connected }
        let id = newComment()
        let stored = comment(id, by: await ana2.accountID, mentioning: [benID])
        _ = await ana2.engine.postComment(draft(id, to: [benID])) { .success(stored) }
        try await eventually("ben has the card") { await mentionCards(ben, in: dm).count == 1 }
        _ = await ben.send("after the card", in: dm)
        let tapped = Date(timeIntervalSince1970: Double(clock.now) / 1000)
        #expect(await ana.engine.deleteComment(id, host: Self.host, tappedAt: tapped) == .deleted)

        let service = await MainActor.run { MessagesService(backend: ana.engine) }
        let thread = await MainActor.run { service.thread(for: dm) }
        try await eventually("the thread loaded") { await thread.isLoaded }
        let watch = Task { @MainActor in
            var sawCard = false
            while !Task.isCancelled {
                sawCard = sawCard || thread.messages.contains { if case .card = $0.content { true } else { false } }
                await Task.yield()
            }
            return sawCard
        }
        let ack = "POST /v1/queue/ack"
        await server.hold(ack, of: "ana")
        await ana.engine.setActive(true)
        try await eventually("shown while the acknowledgement waits") {
            let shown = await MainActor.run { thread.messages.contains { $0.text == "after the card" } }
            let waits = await server.waitingCount(ack) > 0
            return shown && waits
        }
        #expect(await mentionCards(ana, in: dm).isEmpty)
        await server.release(ack)
        try await eventually("ben's card is taken back") { await unsentCount(ben, in: dm) == 1 }
        watch.cancel()
        #expect(await !watch.value, "the card was shown and then taken back")
        await stop([ana, ana2, ben])
    }

    /// A pass had read its cards when another card of the comment arrives: the batch that stored it
    /// waits for the pass after. The pass is a late scan's, or the upkeep's own.
    @Test(arguments: [true, false]) func test52_aLateSelfCopyIsNeverShownBesideARunningTakeBack(isUpkeep: Bool) async throws {
        let (ana, ana2, ben, benID, dm) = try await scene()
        let cal = try await person("cal"), calID = await cal.accountID
        let other = try await ana.engine.openConversation(withAccount: calID)
        _ = await ana.send("hello cal", in: other)
        for d in [ana2, cal] {
            try await eventually("the second DM is everywhere") { await d.texts(in: other).contains("hello cal") }
        }
        await ana.engine.setActive(false)
        try await eventually("ana is away") { await ana.probe.connection != .connected }
        let id = newComment()
        let stored = comment(id, by: await ana2.accountID, mentioning: [benID, calID])
        // The cards go one at a time, in either order: the second is the late one.
        for name in ["ben", "cal"] { await server.holdBundles(to: name) }
        _ = await ana2.engine.postComment(draft(id, to: [benID, calID])) { .success(stored) }
        try await eventually("the first card waits") {
            let toBen = await server.waitingBundles(to: "ben"), toCal = await server.waitingBundles(to: "cal")
            return toBen + toCal == 1
        }
        let isBenFirst = await server.waitingBundles(to: "ben") == 1
        let late = isBenFirst ? "cal" : "ben", early = isBenFirst ? "ben" : "cal"
        let earlyDM = isBenFirst ? dm : other, lateDM = isBenFirst ? other : dm
        await server.releaseBundles(to: early)
        try await eventually("the second card waits") { await server.waitingBundles(to: late) == 1 }
        let tapped = Date(timeIntervalSince1970: Double(clock.now) / 1000)
        #expect(await ana.engine.deleteComment(id, host: Self.host, tappedAt: tapped) == .deleted)
        try await ana.failWrites(.insert, on: "outbox")
        try await online(ana)
        let passes = CommentMentionsEngineTests.PassCounter(), engine = ana.engine
        try await eventually("the first card is owed, and its batch's own pass is over") {
            let card = await mentionCards(ana, in: earlyDM).count == 1, owed = await unsendsDone(ana, id) == 0
            let scans = await engine.lateScanRunsForTest
            return card && owed && !scans
        }
        // The connect's own upkeep may start at any time. From here on it holds too, so no pass takes
        // the card back once the writes work.
        await engine.setCommentTakeBackAfterRead { await passes.enter() }
        try await eventually("no pass is past that point") {
            let holds = await passes.inside == 1, runs = await engine.commentUpkeepRunning
            return holds || !runs
        }
        try await ana.healWrites(.insert, on: "outbox")

        let service = await MainActor.run { MessagesService(backend: ana.engine) }
        let thread = await MainActor.run { service.thread(for: lateDM) }
        try await eventually("the thread loaded") { await thread.isLoaded }
        let watch = Task { @MainActor in
            var sawCard = false
            while !Task.isCancelled {
                sawCard = sawCard || thread.messages.contains { if case .card = $0.content { true } else { false } }
                await Task.yield()
            }
            return sawCard
        }
        let running = Task { if isUpkeep { await engine.commentMentionsUpkeep() } else { await engine.takeBackLateMentionCards() } }
        try await eventually("a pass holds after reading its cards") { await passes.inside == 1 }
        await server.releaseBundles(to: late)
        try await eventually("the second card is stored") { await mentionCards(ana, in: lateDM).count == 1 }
        try await eventually("its batch waits for the next pass") { await engine.batchWaitsForTakeBack }
        await passes.release()
        await running.value
        try await eventually("both cards are taken back", seconds: 30) {
            let first = await unsentCount(ben, in: dm), second = await unsentCount(cal, in: other)
            return first == 1 && second == 1
        }
        watch.cancel()
        #expect(await !watch.value, "the card was shown and then taken back")
        #expect(await unsendsDone(ana, id) == 1)
        await engine.setCommentTakeBackAfterRead(nil)
        await stop([ana, ana2, ben, cal])
    }

    private func unsendsDone(_ d: TestDevice, _ id: UUID) async -> Int64? {
        let store = await d.engine.store
        return (try? await store?.read { db in
            try Int64.fetchOne(db, sql: "SELECT unsends_done FROM comment_retraction WHERE comment_id = ?", arguments: [id.uuidString.lowercased()])
        }) ?? nil
    }

    /// This phone had taken back all it held (`unsends_done` 1). The arrival reopens the take-back
    /// before any unsend, so it stays owed until the unsend is stored.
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

        try await ana.failWrites(.insert, on: "outbox")
        try await online(ana)
        try await eventually("the self copy arrives", seconds: 30) { await mentionCards(ana, in: dm).count == 1 }
        try await eventually("the take-back is owed again") { await unsendsDone(ana, id) == 0 }
        await ana.engine.takeBackLateMentionCards()
        #expect(await unsendsDone(ana, id) == 0)
        #expect(await mentionCards(ana, in: dm).count == 1)
        #expect(await unsentCount(ben, in: dm) == 0)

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

    /// The take-back could be neither reopened nor finished, so the store says nothing is owed. The
    /// engine keeps it owed: no reconnect, no upkeep run by hand.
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

        await ana.engine.setCommentUpkeepEvery(CommentMentionsEngineTests.every)
        try await ana.failWrites(.update, on: "comment_retraction")
        try await ana.failWrites(.insert, on: "outbox")
        try await online(ana)
        try await eventually("the self copy arrives", seconds: 30) { await mentionCards(ana, in: dm).count == 1 }
        try await eventually("the upkeep is armed, with the take-back owed") {
            let owed = await ana.engine.commentLateTakeBackOwed
            return await ticker.armed >= 1 && owed
        }
        #expect(await unsendsDone(ana, id) == 1)
        #expect(await unsentCount(ben, in: dm) == 0)

        try await ana.healWrites(.update, on: "comment_retraction")
        try await ana.healWrites(.insert, on: "outbox")
        // One tick is not always enough: an upkeep the reconnect started can still run at that
        // tick, so the ticked run ends at once and the next wait is armed.
        try await eventually("ben's card is taken back by the scheduler's runs", seconds: 30) {
            await ticker.tick()
            return await unsentCount(ben, in: dm) == 1
        }
        #expect(await mentionCards(ben, in: dm).isEmpty)
        await stop([ana, ana2, ben])
        await ticker.openAll()
    }

    /// The card reached this phone only through the history log, not the queue.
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

    /// The push came, the stream did not: the look-up finds nothing until the catch-up.
    @Test func test29_test31a_theTapsCatchUpStoresACardThatCameOnlyByPush() async throws {
        let (ana, ana2, ben, benID, dm) = try await scene()
        await ana2.engine.setActive(false)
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

    /// Each one failing is no catch-up, so the tap takes the chat path.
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

    /// A settings record read but not applied is no catch-up, or a card hidden on another phone
    /// could open on stale settings.
    @Test func test31b2_c2_5_aSettingsWriteThatFailsDuringTheCatchUpIsNoCatchUp() async throws {
        let ben = try await person("ben")
        #expect(await ben.engine.commentMentionCatchUp())
        let store = try #require(await ben.engine.store)
        // Only the settings' own writes fail: the apply's transaction (it always sets the account's
        // Read Receipts) and the stored record.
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

    @Test func test31f_theCatchUpWithNoSessionIsFalse() async throws {
        let d = await make()
        #expect(await d.engine.commentMentionCatchUp() == false)
        await d.probe.stop()
    }
}
