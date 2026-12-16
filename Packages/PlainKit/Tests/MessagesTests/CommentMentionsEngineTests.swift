import BrowserCore
import Foundation
@testable import Messages
import MessagesCore
import PlainSQLite
import Testing

/// Comment mentions in the engine (docs/research/comment-mentions-design.md §2.2, §2.3, §1.4, §3
/// step 3): the frozen recipients, the cards a post's answer authorizes, a lost answer settled by
/// reading the comment, a Delete within 2 minutes, the 24-hour count and Remove My Name. Each test
/// names its §6 edge-case rows. The comments server is scripted (`Remote`); Messages is the fake
/// server every engine test uses.
@Suite(.serialized, .timeLimit(.minutes(3))) struct CommentMentionsEngineTests {
    let server = FakeServer()
    let clock = TestClock()
    static let host = "nytimes.com"
    static let page = "https://www.nytimes.com/2026/12/10/climate/story.html"

    /// Holds whoever waits until opened.
    actor Counter {
        private(set) var value = 0
        func add() { value += 1 }
    }

    /// Holds whoever waits until opened. A wait gives way when its task is cancelled (the test's
    /// time limit), so a gate never opened fails the test, naming the gate, instead of hanging
    /// the run (two hangs on test Mac 1, 2026-12-14 and 12-15).
    actor Gate {
        private let name: String
        private var opened = false
        private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]

        init(_ name: String = "a gate") { self.name = name }

        func wait() async {
            if opened { return }
            let id = UUID()
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    if opened || Task.isCancelled { continuation.resume() } else { waiters[id] = continuation }
                }
            } onCancel: {
                Task { await self.giveWay(id) }
            }
            if !opened { Issue.record("cancelled while waiting for \(name) to open") }
        }

        private func giveWay(_ id: UUID) {
            waiters.removeValue(forKey: id)?.resume()
        }

        func open() {
            opened = true
            for waiter in waiters.values { waiter.resume() }
            waiters = [:]
        }
    }

    /// The comments server, scripted: what `one` finds, what each `DELETE` answers, what `mine`
    /// says, and how often each was asked.
    final class Remote: CommentMentionsRemote, @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [UUID: Messages.Comment] = [:]
        private var deletes: [CommentDeleteResult] = []
        private var mineAnswer: Bool?
        private var removeAnswer: Result<Void, CommentsError> = .success(())
        private var asked: [String: Int] = [:]
        /// Holds each DELETE until set (a request in flight).
        var deleteGate: Gate?
        /// Holds each Remove My Name until set.
        var removeGate: Gate?
        /// Hold each look-up and each `mine` until set.
        var oneGate: Gate?
        var mineGate: Gate?
        /// Runs as a DELETE is answered (the clock moving meanwhile).
        var onDelete: (@Sendable () -> Void)?
        /// What Your Name in Comments answers, and a gate that holds each read until set.
        private var namesAnswer: Result<CommentNamesPage, CommentsError> = .success(CommentNamesPage(rows: [], count: 0))
        var namesGate: Gate?
        func setNames(_ value: Result<CommentNamesPage, CommentsError>) { lock.withLock { namesAnswer = value } }

        func keep(_ comment: Messages.Comment) { lock.withLock { stored[comment.id] = comment } }
        func script(deletes: [CommentDeleteResult]) { lock.withLock { self.deletes = deletes } }
        func setMine(_ value: Bool?) { lock.withLock { mineAnswer = value } }
        func setRemove(_ value: Result<Void, CommentsError>) { lock.withLock { removeAnswer = value } }
        func count(_ call: String) -> Int { lock.withLock { asked[call] ?? 0 } }

        func one(host: String, id: UUID) async -> CommentLookup {
            lock.withLock { asked["one", default: 0] += 1 }
            if let gate = oneGate { await gate.wait() }
            return lock.withLock { stored[id].map(CommentLookup.found) ?? .notFound }
        }

        func delete(_ id: UUID) async -> CommentDeleteResult {
            let answer = lock.withLock {
                asked["delete", default: 0] += 1
                return deletes.isEmpty ? CommentDeleteResult.deleted : deletes.removeFirst()
            }
            if let gate = deleteGate { await gate.wait() }
            onDelete?()
            if answer == .deleted { lock.withLock { stored[id] = nil } }
            return answer
        }

        func mine(_ id: UUID) async -> Bool? {
            lock.withLock { asked["mine", default: 0] += 1 }
            if let gate = mineGate { await gate.wait() }
            return lock.withLock { mineAnswer }
        }

        func removeMention(_ id: UUID) async -> Result<Void, CommentsError> {
            let answer = lock.withLock {
                asked["remove", default: 0] += 1
                return removeAnswer
            }
            if let gate = removeGate { await gate.wait() }
            return answer
        }

        func names(cursor: String?) async -> Result<CommentNamesPage, CommentsError> {
            let answer = lock.withLock {
                asked["names", default: 0] += 1
                return namesAnswer
            }
            if let gate = namesGate { await gate.wait() }
            return answer
        }
    }

    /// Forwards Messages calls to `FakeServer` while serving `GET /v1/comments/mentions` and
    /// `DELETE /v1/comments/{id}/mention`, recording each request's authorization header.
    actor BannedCommentsTransport: MessagesTransport {
        struct Recorded: Sendable, Equatable {
            let method: String
            let path: String
            let authorization: String?
        }

        private let server: FakeServer
        private let namesBody: Data
        private var gate: Gate?
        private(set) var recorded: [Recorded] = []

        init(server: FakeServer, namesBody: Data) {
            self.server = server
            self.namesBody = namesBody
        }

        func setGate(_ gate: Gate?) { self.gate = gate }

        func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            let path = request.url?.path ?? ""
            let method = request.httpMethod ?? "GET"
            if method == "GET", path == "/v1/comments/mentions" {
                recorded.append(Recorded(method: method, path: path, authorization: request.value(forHTTPHeaderField: "Authorization")))
                if let gate { await gate.wait() }
                let response = HTTPURLResponse(
                    url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"]
                )!
                return (namesBody, response)
            }
            if method == "DELETE", path.hasPrefix("/v1/comments/"), path.hasSuffix("/mention") {
                recorded.append(Recorded(method: method, path: path, authorization: request.value(forHTTPHeaderField: "Authorization")))
                if let gate { await gate.wait() }
                let response = HTTPURLResponse(url: request.url!, statusCode: 204, httpVersion: nil, headerFields: nil)!
                return (Data(), response)
            }
            return try await server.data(for: request)
        }

        func stream(for request: URLRequest) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, any Error>) {
            try await server.stream(for: request)
        }
    }

    /// The upkeep's armed wait (`commentUpkeepEvery`, here `Self.every`) holds until a tick; the
    /// engine's other waits are the fast one. It counts the waits armed, so a test sees the
    /// scheduler arm the upkeep without ever running it by hand.
    actor Ticker {
        private(set) var armed = 0
        private var opened = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        func wait() async {
            armed += 1
            if opened { return }
            await withCheckedContinuation { waiters.append($0) }
        }

        /// Waits parked now (a `tick()` ends exactly these).
        var parked: Int { waiters.count }

        /// The waits armed now end.
        func tick() {
            for waiter in waiters { waiter.resume() }
            waiters = []
        }

        /// Every wait ends, now and from now on.
        func openAll() {
            opened = true
            tick()
        }
    }

    /// Not a time any other wait of the engine uses.
    static let every: TimeInterval = 4321

    static func upkeepWaits(_ ticker: Ticker) -> @Sendable (TimeInterval) async -> Void {
        { seconds in
            if seconds == every { await ticker.wait() } else { await MentionsEngineTests.fastSleep(seconds) }
        }
    }

    struct Friend {
        let device: TestDevice
        let id: String
        /// Ana's DM with them.
        let dm: String
    }

    // MARK: Support

    private func person(_ name: String, waits: (@Sendable (TimeInterval) async -> Void)? = nil) async throws -> TestDevice {
        let clock = clock
        let d = await TestDevice.make(
            transport: server, baseURL: Pair.base, secret: "x", sleep: waits ?? MentionsEngineTests.fastSleep, now: { clock.now }
        )
        try await d.signUp(name: name, handle: name)
        await d.engine.setActive(true)
        try await eventually("stream") { await d.probe.connection == .connected }
        return d
    }

    /// Ana, her friends (an accepted DM each) and the scripted comments server on her phone.
    private func scene(
        _ names: [String] = ["ben"], anaWaits: (@Sendable (TimeInterval) async -> Void)? = nil
    ) async throws -> (ana: TestDevice, friends: [Friend], remote: Remote) {
        let ana = try await person("ana", waits: anaWaits)
        let remote = Remote()
        await ana.engine.setCommentsRemote(remote)
        // The tests run each pass themselves.
        await ana.engine.setCommentUpkeepEvery(nil)
        var friends = [Friend]()
        for name in names {
            let d = try await person(name)
            let id = await d.accountID
            let dm = try await ana.engine.openConversation(withAccount: id)
            try await eventually("\(name) has the DM") { await d.probe.conversations.contains { $0.id == dm } }
            friends.append(Friend(device: d, id: id, dm: dm))
        }
        return (ana, friends, remote)
    }

    private func stop(_ devices: [TestDevice]) async {
        for d in devices {
            await d.engine.setActive(false)
            await d.probe.stop()
        }
    }

    private func newComment() -> UUID { UUID(uuidString: Identifiers.makeClientID(nowMs: clock.now).uuidString)! }

    private func comment(_ id: UUID, by author: String, mentioning: [String]?) -> Messages.Comment {
        Messages.Comment(
            id: id, authorID: author, handle: "ana", body: "hi @ben look", created: Date(),
            mentions: mentioning.map { $0.map { CommentMention(accountID: $0, handle: nil, start: 3, length: 4, name: nil) } }
        )
    }

    private func draft(_ id: UUID, _ friends: [Friend], page: String? = Self.page) -> CommentMentionDraft {
        CommentMentionDraft(commentID: id, host: Self.host, page: page, recipients: friends.map(\.id))
    }

    @discardableResult
    private func post(
        _ ana: TestDevice, _ draft: CommentMentionDraft, _ answer: @escaping @Sendable () async -> Result<Messages.Comment, CommentsError>
    ) async -> Result<Messages.Comment, CommentsError> {
        await ana.engine.postComment(draft, post: answer)
    }

    /// Each recipient's row: its state.
    private func states(_ d: TestDevice, _ id: UUID) async -> [String: CommentMentionState] {
        let store = await d.engine.store
        let rows = try? await store?.read { db in
            try Row.fetchAll(db, sql: "SELECT recipient_account, state FROM comment_mention WHERE comment_id = ?", arguments: [id.uuidString.lowercased()])
                .map { ($0["recipient_account"] as String, $0["state"] as Int64) }
        }
        var out = [String: CommentMentionState]()
        for (account, state) in rows ?? [] { out[account] = CommentMentionState(rawValue: state) }
        return out
    }

    /// Each row's card id, by recipient; nil until its card is queued.
    private func clientIDs(_ d: TestDevice, _ id: UUID) async -> [Data?] {
        let store = await d.engine.store
        return (try? await store?.read { db in
            try Row.fetchAll(db, sql: "SELECT client_id FROM comment_mention WHERE comment_id = ? ORDER BY recipient_account", arguments: [id.uuidString.lowercased()])
                .map { $0["client_id"] as Data? }
        }) ?? []
    }

    private func pages(_ d: TestDevice, _ id: UUID) async -> [String?] {
        let store = await d.engine.store
        return (try? await store?.read { db in
            try Row.fetchAll(db, sql: "SELECT page FROM comment_mention WHERE comment_id = ?", arguments: [id.uuidString.lowercased()]).map { $0["page"] as String? }
        }) ?? []
    }

    private func retraction(_ d: TestDevice, _ id: UUID) async -> (phase: Int64, needsMine: Int64)? {
        let store = await d.engine.store
        return (try? await store?.read { db in
            try Row.fetchOne(db, sql: "SELECT phase, needs_mine FROM comment_retraction WHERE comment_id = ?", arguments: [id.uuidString.lowercased()])
                .map { (phase: $0["phase"] as Int64, needsMine: $0["needs_mine"] as Int64) }
        }) ?? nil
    }

    /// The mention cards (and any other card) a device holds in a DM, in order.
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

    /// Everything Ana queued in `dm` before now has reached `friend`: a message sent after it
    /// arrives after it. A check that something did not happen reads after this.
    private func settled(_ ana: TestDevice, _ friend: Friend) async throws {
        let marker = "settled \(UUID().uuidString.prefix(8))"
        _ = await ana.send(marker, in: friend.dm)
        try await eventually("the marker arrives") { await friend.device.texts(in: friend.dm).contains(marker) }
    }

    private func tapped(_ ms: UInt64) -> Date { Date(timeIntervalSince1970: Double(ms) / 1000) }

    // MARK: Steps 1 to 4

    @Test func test19_test27_test42_theCardCarriesTheCommentAndItsPageAndNotifiesNormally() async throws {
        let (ana, friends, remote) = try await scene()
        let ben = friends[0]
        let id = newComment()
        let stored = comment(id, by: await ana.accountID, mentioning: [ben.id])
        remote.keep(stored)
        let result = await post(ana, draft(id, friends)) { .success(stored) }
        #expect((try? result.get())?.id == id)
        try await eventually("ben has the card") { await mentionCards(ben.device, in: ben.dm).count == 1 }
        let card = try #require(await mentionCards(ben.device, in: ben.dm).first)
        #expect(card.url == SiteCommentLink.url(host: Self.host, comment: id))
        #expect(card.title == Self.host && card.caption == "hi @ben look" && card.handle == "ana")
        #expect(card.commentMention?.page?.absoluteString == Self.page)
        // The sender's own copy keeps it too (stored, outbox, UI model).
        #expect(await mentionCards(ana, in: ben.dm).first?.commentMention?.page?.absoluteString == Self.page)
        #expect(await states(ana, id) == [ben.id: .queued])
        // A message as any other: `normal`.
        #expect(await server.messageNotifies.last == ["normal"])
        await stop([ana, ben.device])
    }

    @Test func test9_test10a_theCountLeavesOutTheCommentsOwnRows() async throws {
        let (ana, friends, _) = try await scene()
        let ben = friends[0]
        let me = await ana.accountID
        for _ in 0..<4 {
            let id = newComment()
            let stored = comment(id, by: me, mentioning: [ben.id])
            await post(ana, draft(id, friends)) { .success(stored) }
        }
        #expect(await ana.engine.commentMentionCounts(accountIDs: [ben.id], excluding: nil) == [ben.id: 4])
        // The fifth: frozen, its own row is its reservation, never counted against it.
        let fifth = newComment()
        await ana.engine.freezeCommentMentions(draft(fifth, friends))
        #expect(await ana.engine.commentMentionCounts(accountIDs: [ben.id], excluding: fifth) == [ben.id: 4])
        #expect(await ana.engine.commentMentionCounts(accountIDs: [ben.id], excluding: nil) == [ben.id: 5])
        let stored = comment(fifth, by: me, mentioning: [ben.id])
        await post(ana, draft(fifth, friends)) { .success(stored) }
        try await eventually("five cards") { await mentionCards(ben.device, in: ben.dm).count == 5 }
        // At 5 the strip leaves Ben out (row 9): the count says so.
        #expect(await ana.engine.commentMentionCounts(accountIDs: [ben.id.uppercased()], excluding: nil) == [ben.id: 5])
        await stop([ana, ben.device])
    }

    @Test func test10b_aFriendBlockedBeforeTheAnswerGetsNothingAndNobodyIsPromoted() async throws {
        let (ana, friends, _) = try await scene(["ben", "cy"])
        let ben = friends[0], cy = friends[1]
        let id = newComment()
        let stored = comment(id, by: await ana.accountID, mentioning: [ben.id, cy.id])
        let engine = ana.engine
        let blockedID = ben.id
        await post(ana, draft(id, friends)) {
            try? await engine.setBlocked(true, accountID: blockedID)
            return .success(stored)
        }
        #expect(await states(ana, id) == [ben.id: .cancelled, cy.id: .queued])
        try await eventually("cy has the card") { await mentionCards(cy.device, in: cy.dm).count == 1 }
        #expect(await cards(ben.device, in: ben.dm).isEmpty)
        await stop([ana, ben.device, cy.device])
    }

    @Test func test10c_test12_aRefusalLeavesRowsIdleAndTryAgainKeepsTheReservations() async throws {
        let (ana, friends, _) = try await scene(["ben", "cy"])
        let id = newComment()
        await post(ana, draft(id, friends)) { .failure(.blockedText) }
        #expect(await states(ana, id) == [friends[0].id: .idle, friends[1].id: .idle])
        // No card yet: no `client_id` yet.
        #expect(await clientIDs(ana, id) == [nil, nil])
        #expect(await cards(ana, in: friends[0].dm).isEmpty)
        // Try Again, the same draft: the same two rows, each with its card's id now.
        let stored = comment(id, by: await ana.accountID, mentioning: friends.map(\.id))
        await post(ana, draft(id, friends)) { .success(stored) }
        let after = await clientIDs(ana, id)
        #expect(after.count == 2 && after.allSatisfy { $0 != nil })
        #expect(await states(ana, id) == [friends[0].id: .queued, friends[1].id: .queued])
        try await eventually("both have one card") {
            let first = await mentionCards(friends[0].device, in: friends[0].dm).count
            let second = await mentionCards(friends[1].device, in: friends[1].dm).count
            return first == 1 && second == 1
        }
        await stop([ana] + friends.map(\.device))
    }

    @Test func test13_test16_offlineThenTryAgainAndALostAnswerSendOneCard() async throws {
        let (ana, friends, _) = try await scene()
        let ben = friends[0]
        let id = newComment()
        await post(ana, draft(id, friends)) { .failure(.offline) }
        #expect(await states(ana, id) == [ben.id: .waiting])
        let stored = comment(id, by: await ana.accountID, mentioning: [ben.id])
        await post(ana, draft(id, friends)) { .success(stored) }
        // The answer to that one lost; the retry answers the stored comment again.
        await post(ana, draft(id, friends)) { .success(stored) }
        try await eventually("ben has the card") { await mentionCards(ben.device, in: ben.dm).count == 1 }
        try await settled(ana, ben)
        #expect(await mentionCards(ben.device, in: ben.dm).count == 1)
        #expect(await mentionCards(ana, in: ben.dm).count == 1)
        await stop([ana, ben.device])
    }

    @Test func test14_test15b_aKilledPostIsReconciledByReadingTheCommentEvenWeeksLater() async throws {
        let (ana, friends, remote) = try await scene()
        let ben = friends[0]
        let id = newComment()
        // Frozen, then killed before the answer: the rows wait.
        await ana.engine.freezeCommentMentions(draft(id, friends))
        remote.keep(comment(id, by: await ana.accountID, mentioning: [ben.id]))
        // Away two weeks: `waiting` never expires. (The rows are made two weeks old: moving
        // the whole clock would age the Messages session itself.)
        let store = try #require(await ana.engine.store)
        let twoWeeks = Int64(14 * 24 * 3_600_000)
        try await store.write { db in
            try db.execute(sql: "UPDATE comment_mention SET created_at = created_at - ?, last_attempt_at = last_attempt_at - ?", arguments: [twoWeeks, twoWeeks])
        }
        await ana.engine.commentMentionsUpkeep()
        #expect(remote.count("one") == 1)
        #expect(await states(ana, id) == [ben.id: .queued])
        try await eventually("ben has the card") { await mentionCards(ben.device, in: ben.dm).count == 1 }
        await stop([ana, ben.device])
    }

    /// Review C1 item 10: the card's id was minted at Post and reused however late the
    /// reconcile; the server refuses one over 30 days old, the NSE over 7. Now the reservation
    /// has none until its card enters the outbox, and the card's id is that moment's.
    @Test func test10d_c1_10_aReservationReconciledLateGetsAFreshClientIDAtEnqueue() async throws {
        let (ana, friends, remote) = try await scene()
        let ben = friends[0]
        let id = newComment()
        await ana.engine.freezeCommentMentions(draft(id, friends))
        #expect(await clientIDs(ana, id) == [nil])
        remote.keep(comment(id, by: await ana.accountID, mentioning: [ben.id]))
        // Eight days on (the rows made that old; moving the clock that far would age the
        // Messages session), and the clock past the Post.
        let store = try #require(await ana.engine.store)
        let eightDays = Int64(8 * 24 * 3_600_000)
        try await store.write { db in
            try db.execute(sql: "UPDATE comment_mention SET created_at = created_at - ?, last_attempt_at = last_attempt_at - ?", arguments: [eightDays, eightDays])
        }
        clock.advance(FixedChoices.commentMentionUnknownAfter + 1)
        let reconciledAt = clock.now
        await ana.engine.commentMentionsUpkeep()
        #expect(await states(ana, id) == [ben.id: .queued])
        let client = try #require(await clientIDs(ana, id).first.flatMap { $0 }.flatMap { ID16(blob: $0) })
        #expect(try #require(Identifiers.clientIDTimestamp(client)) >= reconciledAt)
        try await eventually("ben has the card") { await mentionCards(ben.device, in: ben.dm).count == 1 }
        #expect(await cards(ben.device, in: ben.dm).first?.id.lowercased() == client.uuidString.lowercased())
        await stop([ana, ben.device])
    }

    /// Review C1 item 1: the answer's check, the outbox write and `queued` were separate
    /// transactions, so a Clear History and Data or a confirmed Delete in between still sent.
    @Test func test10e_c1_1_aClearOrAConfirmedDeleteBeforeTheEnqueueSendsNothing() async throws {
        let (ana, friends, remote) = try await scene()
        let ben = friends[0]
        let engine = ana.engine
        // Clear History and Data between the answer and the enqueue.
        let cleared = newComment()
        let first = comment(cleared, by: await ana.accountID, mentioning: [ben.id])
        await engine.setCommentMentionBeforeEnqueue { await engine.clearCommentMentions() }
        await post(ana, draft(cleared, friends)) { .success(first) }
        #expect(await states(ana, cleared).isEmpty)
        // A Delete confirmed there.
        let deleted = newComment()
        let second = comment(deleted, by: await ana.accountID, mentioning: [ben.id])
        remote.keep(second)
        let tap = tapped(clock.now)
        await engine.setCommentMentionBeforeEnqueue {
            _ = await engine.deleteComment(deleted, host: Self.host, tappedAt: tap)
        }
        await post(ana, draft(deleted, friends)) { .success(second) }
        #expect(await states(ana, deleted) == [ben.id: .cancelled])
        await engine.setCommentMentionBeforeEnqueue(nil)
        try await settled(ana, ben)
        #expect(await cards(ben.device, in: ben.dm).isEmpty)
        #expect(await cards(ana, in: ben.dm).isEmpty)
        await stop([ana, ben.device])
    }

    /// Review C2 item 6: the card was built from the page read with the answer, and the claim
    /// checked only the state, so a Try Again that left the page out between the answer and the
    /// enqueue was overtaken: the older delivery sent the removed page. The card now carries the
    /// reservation's page as the enqueue finds it.
    @Test func test15e2_c2_6_aPageRemovedBetweenTheAnswerAndTheEnqueueIsNeverSent() async throws {
        let (ana, friends, remote) = try await scene()
        let ben = friends[0]
        let engine = ana.engine
        let id = newComment()
        // A lost answer: the rows wait with the page, and the reconcile finds the comment.
        await post(ana, draft(id, friends)) { .failure(.offline) }
        #expect(await pages(ana, id) == [Self.page])
        let stored = comment(id, by: await ana.accountID, mentioning: [ben.id])
        remote.keep(stored)
        // Between the reconcile's selection and its enqueue, Try Again freezes the same draft
        // with the page left out.
        let retry = draft(id, friends, page: nil)
        await engine.setCommentMentionBeforeEnqueue { _ = await engine.freezeCommentMentions(retry) }
        await engine.commentMentionsUpkeep()
        await engine.setCommentMentionBeforeEnqueue(nil)
        #expect(await pages(ana, id) == [nil])
        #expect(await states(ana, id) == [ben.id: .queued])
        try await eventually("ben has the card") { await mentionCards(ben.device, in: ben.dm).count == 1 }
        let card = try #require(await mentionCards(ben.device, in: ben.dm).first)
        #expect(card.commentMention != nil && card.commentMention?.page == nil, "the removed page never leaves")
        #expect(await mentionCards(ana, in: ben.dm).first?.commentMention?.page == nil)
        // Try Again's own answer sends nothing more.
        await post(ana, retry) { .success(stored) }
        try await settled(ana, ben)
        #expect(await mentionCards(ben.device, in: ben.dm).count == 1)
        await stop([ana, ben.device])
    }

    /// Review C1 item 2: the card went in through the composer's path, which deletes the
    /// chat's saved draft.
    @Test func test10f_c1_2_aMentionCardKeepsTheDraft() async throws {
        let (ana, friends, _) = try await scene()
        let ben = friends[0]
        await ana.engine.setDraft("half a thought", conversationID: ben.dm)
        let id = newComment()
        let stored = comment(id, by: await ana.accountID, mentioning: [ben.id])
        await post(ana, draft(id, friends)) { .success(stored) }
        #expect(await states(ana, id) == [ben.id: .queued])
        #expect(await ana.engine.draft(conversationID: ben.dm) == "half a thought")
        try await eventually("ben has the card") { await mentionCards(ben.device, in: ben.dm).count == 1 }
        await stop([ana, ben.device])
    }

    /// Review C1 item 7: a failed reservation write still let the post go, publishing the
    /// name with no notification work. The post is not sent and fails with today's line.
    @Test func test10g_c1_7_aReservationWriteThatFailsSendsNoPost() async throws {
        let (ana, friends, _) = try await scene()
        let ben = friends[0]
        try await ana.failWrites(.insert, on: "comment_mention")
        let id = newComment()
        let stored = comment(id, by: await ana.accountID, mentioning: [ben.id])
        let posted = Flag()
        let result = await post(ana, draft(id, friends)) {
            posted.set()
            return .success(stored)
        }
        #expect({ if case .failure(.server) = result { true } else { false } }())
        #expect(!posted.isSet)
        // No recipients: the post goes as ever.
        let plain = newComment()
        let words = comment(plain, by: await ana.accountID, mentioning: [])
        #expect((try? await post(ana, draft(plain, [])) { .success(words) }.get())?.id == plain)
        // Written again, Try Again posts and the card goes.
        try await ana.healWrites(.insert, on: "comment_mention")
        #expect((try? await post(ana, draft(id, friends)) { .success(stored) }.get())?.id == id)
        try await eventually("ben has the card") { await mentionCards(ben.device, in: ben.dm).count == 1 }
        await stop([ana, ben.device])
    }

    @Test func test15_test15a_notFoundAfterTenMinutesGoesIdleAndTryAgainRearms() async throws {
        let (ana, friends, _) = try await scene()
        let ben = friends[0]
        let id = newComment()
        await post(ana, draft(id, friends)) { .failure(.offline) }
        await ana.engine.commentMentionsUpkeep()
        #expect(await states(ana, id) == [ben.id: .waiting])
        clock.advance(FixedChoices.commentMentionUnknownAfter + 1)
        await ana.engine.commentMentionsUpkeep()
        #expect(await states(ana, id) == [ben.id: .idle])
        #expect(await clientIDs(ana, id) == [nil])
        let stored = comment(id, by: await ana.accountID, mentioning: [ben.id])
        await post(ana, draft(id, friends)) { .success(stored) }
        #expect(await states(ana, id) == [ben.id: .queued])
        #expect(await clientIDs(ana, id).first??.isEmpty == false)
        try await eventually("ben has the card") { await mentionCards(ben.device, in: ben.dm).count == 1 }
        await stop([ana, ben.device])
    }

    @Test func test15c_idleRowsFromAnEarlierRunGoAtTheStart() async throws {
        let (ana, friends, _) = try await scene()
        let id = newComment()
        await post(ana, draft(id, friends)) { .failure(.blockedText) }
        #expect(await states(ana, id) == [friends[0].id: .idle])
        let waiting = newComment()
        await post(ana, draft(waiting, friends)) { .failure(.offline) }
        // What the engine's start runs.
        await ana.engine.dropIdleCommentMentions()
        #expect(await states(ana, id).isEmpty)
        #expect(await states(ana, waiting) == [friends[0].id: .waiting])
        await stop([ana, friends[0].device])
    }

    @Test func test15e_aPageRemovedBeforeTryAgainIsNeverSent() async throws {
        let (ana, friends, _) = try await scene()
        let ben = friends[0]
        let id = newComment()
        await post(ana, draft(id, friends)) { .failure(.offline) }
        #expect(await pages(ana, id) == [Self.page])
        let stored = comment(id, by: await ana.accountID, mentioning: [ben.id])
        await post(ana, draft(id, friends, page: nil)) { .success(stored) }
        #expect(await pages(ana, id) == [nil])
        try await eventually("ben has the card") { await mentionCards(ben.device, in: ben.dm).count == 1 }
        let card = try #require(await mentionCards(ben.device, in: ben.dm).first)
        #expect(card.commentMention != nil && card.commentMention?.page == nil)
        // A page from another thread is never kept either.
        let other = newComment()
        await post(ana, draft(other, friends, page: "https://example.com/a")) { .failure(.offline) }
        #expect(await pages(ana, other) == [nil])
        await stop([ana, ben.device])
    }

    @Test func test15f_aRefusalAfterAnUnknownOutcomeLeavesRowsWaiting() async throws {
        let (ana, friends, _) = try await scene()
        let id = newComment()
        await post(ana, draft(id, friends)) { .failure(.server) }
        await post(ana, draft(id, friends)) { .failure(.blockedText) }
        #expect(await states(ana, id) == [friends[0].id: .waiting])
        await stop([ana, friends[0].device])
    }

    @Test func test15g_test43_aCardAndItsRowCountOnceAndACardAloneCounts() async throws {
        let (ana, friends, _) = try await scene()
        let ben = friends[0]
        let id = newComment()
        let stored = comment(id, by: await ana.accountID, mentioning: [ben.id])
        await post(ana, draft(id, friends)) { .success(stored) }
        try await eventually("ben has the card") { await mentionCards(ben.device, in: ben.dm).count == 1 }
        #expect(await ana.engine.commentMentionCounts(accountIDs: [ben.id], excluding: nil) == [ben.id: 1])
        // A device holding only the card (another of the account's phones, its self copy).
        await ana.engine.clearCommentMentionRowsForTest()
        #expect(await states(ana, id).isEmpty)
        #expect(await ana.engine.commentMentionCounts(accountIDs: [ben.id], excluding: nil) == [ben.id: 1])
        // An ordinary comment card (Send in Messages) never counts.
        let link = try #require(SiteCommentLink.url(host: Self.host, comment: newComment()))
        let plain = Identifiers.makeClientID(nowMs: clock.now).uuidString
        await ana.engine.send(OutgoingMessage(text: "", card: MessageCard(url: link, title: Self.host)), id: plain, sentAt: Date(), conversationID: ben.dm)
        #expect(await ana.engine.commentMentionCounts(accountIDs: [ben.id], excluding: nil) == [ben.id: 1])
        await stop([ana, ben.device])
    }

    @Test func test17_closingTheSheetNeverStopsDelivery() async throws {
        let (ana, friends, _) = try await scene()
        let ben = friends[0]
        let id = newComment()
        let stored = comment(id, by: await ana.accountID, mentioning: [ben.id])
        let answer = Gate(), started = Flag()
        let d = draft(id, friends)
        let sheet = Task {
            await ana.engine.postComment(d) {
                started.set()
                await answer.wait()
                return .success(stored)
            }
        }
        try await eventually("posting") { started.isSet }
        sheet.cancel()
        await answer.open()
        try await eventually("ben has the card") { await mentionCards(ben.device, in: ben.dm).count == 1 }
        await stop([ana, ben.device])
    }

    @Test func test18_test18a_test52f4_onlyTheAnswersMentionsGetCards() async throws {
        let (ana, friends, _) = try await scene(["ben", "cy"])
        let ben = friends[0], cy = friends[1]
        let me = await ana.accountID
        // The server dropped Cy (not friends there, a renamed handle).
        let id = newComment()
        let stored = comment(id, by: me, mentioning: [ben.id])
        await post(ana, draft(id, friends)) { .success(stored) }
        #expect(await states(ana, id) == [ben.id: .queued, cy.id: .cancelled])
        // An answer without `mentions` (an older server answered the Post): none.
        let off = newComment()
        let plain = comment(off, by: me, mentioning: nil)
        await post(ana, draft(off, friends)) { .success(plain) }
        #expect(await states(ana, off) == [ben.id: .cancelled, cy.id: .cancelled])
        try await eventually("ben has one card") { await mentionCards(ben.device, in: ben.dm).count == 1 }
        try await settled(ana, ben)
        try await settled(ana, cy)
        #expect(await cards(cy.device, in: cy.dm).isEmpty)
        #expect(await mentionCards(ben.device, in: ben.dm).count == 1)
        await stop([ana, ben.device, cy.device])
    }

    // MARK: The recipient

    @Test func test39_theCardCountsAsOneUnreadAndTheTapLooksItUp() async throws {
        let (ana, friends, _) = try await scene()
        let ben = friends[0]
        let id = newComment()
        let stored = comment(id, by: await ana.accountID, mentioning: [ben.id])
        await post(ana, draft(id, friends)) { .success(stored) }
        try await eventually("ben has the card") { await mentionCards(ben.device, in: ben.dm).count == 1 }
        try await eventually("one unread") { await ben.device.probe.conversations.first { $0.id == ben.dm }?.unreadCount == 1 }
        let message = try #require(await cards(ben.device, in: ben.dm).first?.id)
        let tap = CommentMentionTap(accountID: ben.id, conversationID: ben.dm, messageID: message, host: Self.host, comment: id)
        let target = try #require(await ben.device.engine.commentMentionTarget(for: tap))
        #expect(target.comment == id && target.host == Self.host && target.page?.absoluteString == Self.page)
        // The tap's check reads; it marks nothing read.
        #expect(await ben.device.probe.conversations.first { $0.id == ben.dm }?.unreadCount == 1)
        // Another account, another comment, a hidden card, a blocked sender: the chat path.
        var other = tap
        other.accountID = await ana.accountID
        #expect(await ben.device.engine.commentMentionTarget(for: other) == nil)
        other = tap
        other.comment = newComment()
        #expect(await ben.device.engine.commentMentionTarget(for: other) == nil)
        _ = await ben.device.engine.setHidden(true, messageID: message, conversationID: ben.dm)
        #expect(await ben.device.engine.commentMentionTarget(for: tap) == nil)
        _ = await ben.device.engine.setHidden(false, messageID: message, conversationID: ben.dm)
        #expect(await ben.device.engine.commentMentionTarget(for: tap) != nil)
        try await ben.device.engine.setBlocked(true, accountID: await ana.accountID)
        #expect(await ben.device.engine.commentMentionTarget(for: tap) == nil)
        await stop([ana, ben.device])
    }

    /// Codex code round 3, item 1: a delete that reached this phone through the settings record
    /// removed the card but left its chat's change count as it was, so a tap's route that waited
    /// meanwhile still opened the deleted card's page. A newer message keeps the chat listed.
    @MainActor @Test func test28_c3_1_aDeleteFromTheSettingsRecordCountsAsAChangeOfTheChat() async throws {
        let (ana, friends, _) = try await scene()
        let ben = friends[0]
        let id = newComment()
        let stored = comment(id, by: await ana.accountID, mentioning: [ben.id])
        await post(ana, draft(id, friends)) { .success(stored) }
        try await eventually("ben has the card") { await mentionCards(ben.device, in: ben.dm).count == 1 }
        let message = try #require(await cards(ben.device, in: ben.dm).first?.id)
        let tap = CommentMentionTap(accountID: ben.id, conversationID: ben.dm, messageID: message, host: Self.host, comment: id)
        #expect(await ben.device.engine.commentMentionTarget(for: tap) != nil)
        // The delete reaches up to the card; a later message keeps the chat.
        let store = try #require(await ben.device.engine.store)
        let server = try #require(ID16(uuidString: ben.dm))
        let through = try #require(try await store.read { db -> Int64? in
            guard let row = try db.conversationRowID(server) else { return nil }
            return try db.int("SELECT last_seq FROM conversation WHERE id = ?", [row])
        })
        let service = MessagesService(backend: ben.device.engine)
        let thread = service.thread(for: ben.dm)
        let later = await ana.send("later", in: ben.dm)
        // The open thread reads again on each change of the chat: once it shows the later
        // message, that change has been counted.
        try await eventually("ben's thread has the later message") { await MainActor.run { thread.message(later) != nil } }
        let looked = service.messageChangeCount(for: ben.dm)
        #expect(await ben.device.engine.applySettings(["cleared": [ben.dm: NSNumber(value: through)]], pendingSeen: []))
        #expect(await ben.device.engine.commentMentionTarget(for: tap) == nil, "the card is gone")
        #expect(await ben.device.texts(in: ben.dm).contains("later"), "the chat stays")
        try await eventually("the chat's count moved", seconds: 10) {
            await MainActor.run { service.messageChangeCount(for: ben.dm) != looked }
        }
        await stop([ana, ben.device])
    }

    @Test func test51b_removeMyNameIsRememberedOnlyOnTheServersYes() async throws {
        let (ana, friends, _) = try await scene()
        let ben = friends[0]
        let benRemote = Remote()
        await ben.device.engine.setCommentsRemote(benRemote)
        let id = newComment()
        let stored = comment(id, by: await ana.accountID, mentioning: [ben.id])
        await post(ana, draft(id, friends)) { .success(stored) }
        try await eventually("ben has the card") { await mentionCards(ben.device, in: ben.dm).count == 1 }
        benRemote.setRemove(.failure(.offline))
        let failed = await ben.device.engine.removeMyName(fromComment: id)
        #expect({ if case .failure(.offline) = failed { true } else { false } }())
        #expect(await mentionCards(ben.device, in: ben.dm).first?.commentMention?.nameRemoved == false)
        benRemote.setRemove(.success(()))
        #expect((try? await ben.device.engine.removeMyName(fromComment: id).get()) != nil)
        #expect(await mentionCards(ben.device, in: ben.dm).first?.commentMention?.nameRemoved == true)
        #expect(benRemote.count("remove") == 2)
        await stop([ana, ben.device])
    }

    /// The Remove My Name mark lives with its card (design §1.4): kept while this device holds a
    /// card of that comment, pruned once the chat is deleted; Clear History and Data takes it too.
    @Test func test51f_theRemovedMarkGoesWithItsCard() async throws {
        let (ana, friends, _) = try await scene()
        let ben = friends[0]
        let benRemote = Remote()
        await ben.device.engine.setCommentsRemote(benRemote)
        benRemote.setRemove(.success(()))
        let id = newComment(), other = newComment()
        let stored = comment(id, by: await ana.accountID, mentioning: [ben.id])
        await post(ana, draft(id, friends)) { .success(stored) }
        try await eventually("ben has the card") { await mentionCards(ben.device, in: ben.dm).count == 1 }
        #expect((try? await ben.device.engine.removeMyName(fromComment: id).get()) != nil)
        // A mark for a comment this device holds no card of (removed from the thread).
        #expect((try? await ben.device.engine.removeMyName(fromComment: other).get()) != nil)
        #expect(await removedMarks(ben.device) == [id.uuidString.lowercased(), other.uuidString.lowercased()].sorted())
        await ben.device.engine.pruneCommentMentions()
        #expect(await removedMarks(ben.device) == [id.uuidString.lowercased()])
        try await ben.device.engine.deleteConversation(conversationID: ben.dm)
        await ben.device.engine.pruneCommentMentions()
        #expect(await removedMarks(ben.device).isEmpty)
        // Clear History and Data.
        #expect((try? await ben.device.engine.removeMyName(fromComment: other).get()) != nil)
        await ben.device.engine.clearCommentMentions()
        #expect(await removedMarks(ben.device).isEmpty)
        await stop([ana, ben.device])
    }

    /// Review C4, class C: Remove My Name's answer was written to whichever account was signed in
    /// when it came back. Ben signs out and Cara signs in on his phone before it does: Cara's
    /// store gets no mark (her own card would lose the item while her name is still public), and
    /// no success is reported.
    @Test func test51g_c4_removeMyNameAnsweredUnderAnotherAccountWritesNothing() async throws {
        let (ana, friends, _) = try await scene()
        let ben = friends[0]
        let benRemote = Remote()
        let gate = Gate()
        benRemote.removeGate = gate
        await ben.device.engine.setCommentsRemote(benRemote)
        let id = newComment()
        let stored = comment(id, by: await ana.accountID, mentioning: [ben.id])
        await post(ana, draft(id, friends)) { .success(stored) }
        try await eventually("ben has the card") { await mentionCards(ben.device, in: ben.dm).count == 1 }
        let engine = ben.device.engine
        let remove = Task { await engine.removeMyName(fromComment: id) }
        try await eventually("the request is on its way") { benRemote.count("remove") == 1 }
        try await engine.signOut()
        await engine.leavingTask?.value
        try await ben.device.signUp(name: "cara", handle: "cara")
        await gate.open()
        let result = await remove.value
        #expect({ if case .failure(.notSignedIn) = result { true } else { false } }(), "no success for Ben's request")
        #expect(await removedMarks(ben.device).isEmpty, "nothing in Cara's store")
        await stop([ana, ben.device])
    }

    /// Your Name in Comments (design §1.4a): the read is bound to the account that opened the
    /// list. Its answer goes back to it; once Cara is signed in, a read as Ben is never sent.
    @Test func test14a_theNamesListReadsAsTheAccountThatOpenedIt() async throws {
        let (ana, friends, _) = try await scene()
        let ben = friends[0]
        let benRemote = Remote()
        let row = CommentNameRow(commentID: newComment(), host: Self.host, authorHandle: "ana", createdAt: Date(timeIntervalSince1970: 1))
        benRemote.setNames(.success(CommentNamesPage(rows: [row], cursor: "next", count: 7)))
        await ben.device.engine.setCommentsRemote(benRemote)
        let page = try await ben.device.engine.namesInComments(cursor: nil, account: ben.id).get()
        #expect(page == CommentNamesPage(rows: [row], cursor: "next", count: 7))
        try await switchToCara(ben.device)
        let asBen = await ben.device.engine.namesInComments(cursor: nil, account: ben.id)
        #expect({ if case .failure(.notSignedIn) = asBen { true } else { false } }(), "not Ben's to read as Cara")
        #expect(benRemote.count("names") == 1, "nothing sent as Cara")
        await stop([ana, ben.device])
    }

    /// A Sign Out while the list's read is out: its answer is not given (it was Ben's), and the
    /// read reports not signed in.
    @Test func test14a_aSignOutMidReadGivesNoAnswer() async throws {
        let (ana, friends, _) = try await scene()
        let ben = friends[0]
        let benRemote = Remote()
        let gate = Gate()
        benRemote.namesGate = gate
        benRemote.setNames(.success(CommentNamesPage(rows: [
            CommentNameRow(commentID: newComment(), host: Self.host, authorHandle: "ana", createdAt: Date(timeIntervalSince1970: 1)),
        ], count: 1)))
        await ben.device.engine.setCommentsRemote(benRemote)
        let engine = ben.device.engine
        let read = Task { await engine.namesInComments(cursor: nil, account: ben.id) }
        try await eventually("the read is on its way") { benRemote.count("names") == 1 }
        try await engine.signOut()
        await engine.leavingTask?.value
        await gate.open()
        let result = await read.value
        #expect({ if case .failure(.notSignedIn) = result { true } else { false } }(), "no rows after the Sign Out")
        await stop([ana, ben.device])
    }

    /// Ana signs out and Cara signs in on her phone (the same engine).
    private func switchToCara(_ d: TestDevice) async throws {
        try await d.engine.signOut()
        await d.engine.leavingTask?.value
        try await d.signUp(name: "cara", handle: "cara")
    }

    private func rowCount(_ d: TestDevice, _ table: String) async -> Int {
        let store = await d.engine.store
        return Int((try? await store?.read { db in try db.int("SELECT count(*) FROM \(table)") } ?? 0) ?? 0)
    }

    /// Review C5 item 1 (both reviewers): Post wrote its reservations, then sent the post as
    /// whichever account was signed in by then. Ana's account changes to Cara's while they are
    /// written: nothing is sent, the post fails as not signed in, and Cara's store holds nothing.
    @Test func test2_c5_1_aSwitchOfAccountWhileTheReservationsAreWrittenSendsNothing() async throws {
        let (ana, friends, _) = try await scene()
        let reached = Gate(), gate = Gate()
        await ana.engine.setCommentMentionAfterFreeze {
            await reached.open()
            await gate.wait()
        }
        let id = newComment()
        let stored = comment(id, by: await ana.accountID, mentioning: [friends[0].id])
        let sent = Counter()
        let engine = ana.engine, request = draft(id, friends)
        let posting = Task {
            await engine.postComment(request) {
                await sent.add()
                return .success(stored)
            }
        }
        await reached.wait()
        try await switchToCara(ana)
        await gate.open()
        let result = await posting.value
        #expect({ if case .failure(.notSignedIn) = result { true } else { false } }(), "refused, not posted as Cara")
        #expect(await sent.value == 0, "the post never left")
        #expect(await rowCount(ana, "comment_mention") == 0, "nothing in Cara's store")
        await ana.engine.setCommentMentionAfterFreeze(nil)
        await stop([ana, friends[0].device])
    }

    /// Review C6 item 1: the account that tapped Post comes with the draft, and the engine checks
    /// it before it writes anything. A draft of Ana's that reaches the engine once Cara is signed
    /// in is refused: no reservation, no request. Ana's own draft posts.
    @Test func test2_c6_1_aDraftOfAnotherAccountIsRefusedBeforeAnythingIsWritten() async throws {
        let (ana, friends, _) = try await scene()
        let anaID = await ana.accountID
        let mine = newComment()
        var own = draft(mine, friends)
        own.account = anaID.uppercased()
        let ok = await post(ana, own) { .success(self.comment(mine, by: anaID, mentioning: [friends[0].id])) }
        #expect((try? ok.get()) != nil, "Ana's own draft posts (the id in any case)")
        try await switchToCara(ana)
        let id = newComment()
        var late = draft(id, friends)
        late.account = anaID
        let sent = Counter()
        let result = await post(ana, late) {
            await sent.add()
            return .success(self.comment(id, by: anaID, mentioning: [friends[0].id]))
        }
        #expect({ if case .failure(.notSignedIn) = result { true } else { false } }(), "refused")
        #expect(await sent.value == 0, "never sent")
        #expect(await rowCount(ana, "comment_mention") == 0, "nothing in Cara's store")
        await stop([ana, friends[0].device])
    }

    /// Review C6 item 2: the rows are marked possibly sent before the post leaves. A post that
    /// landed but whose answer was lost, while nothing could be written, stays unknown: Try
    /// Again's refusal proves nothing, and the reconcile finds the comment and sends the card.
    /// Before, the mark was written after the answer; that write failing let the refusal end
    /// the rows, and the card was lost.
    @Test func test13d_c6_2_aLostAnswerStaysUnknownWhenNothingCanBeWrittenAfterIt() async throws {
        let (ana, friends, remote) = try await scene()
        let ben = friends[0]
        let id = newComment()
        let stored = comment(id, by: await ana.accountID, mentioning: [ben.id])
        // The post lands; its answer is lost; from the freeze on, the rows cannot be written.
        remote.keep(stored)
        let device = ana
        await ana.engine.setCommentMentionAfterFreeze { try? await device.failWrites(.update, on: "comment_mention") }
        let first = await post(ana, draft(id, friends)) { .failure(.offline) }
        #expect({ if case .failure(.offline) = first { true } else { false } }())
        await ana.engine.setCommentMentionAfterFreeze(nil)
        try await ana.healWrites(.update, on: "comment_mention")
        #expect(await states(ana, id) == [ben.id: .waiting])
        // Try Again is refused: the lost one may have landed, so the rows still wait.
        _ = await post(ana, draft(id, friends)) { .failure(.limited(seconds: 60)) }
        #expect(await states(ana, id) == [ben.id: .waiting])
        // The reconcile reads the comment and sends the card.
        await ana.engine.reconcileCommentMentions()
        try await eventually("ben has the card") { await mentionCards(ben.device, in: ben.dm).count == 1 }
        #expect(await states(ana, id) == [ben.id: .queued])
        await stop([ana, ben.device])
    }

    /// Review C5 item 1: the post's own request is signed only as the account that tapped Post.
    /// The account changes while the post is on its way to the network: the request is refused
    /// before it leaves (not signed in), never signed as Cara. The same request with no switch
    /// is signed, so the binding refuses only the other account.
    @Test func test2_c5_1b_thePostsRequestIsSignedOnlyAsTheAccountThatTappedPost() async throws {
        let (ana, friends, _) = try await scene()
        let engine = ana.engine
        let request = URLRequest(url: Pair.base.appending(path: "v1/blocks"))
        // No switch: the post's request goes out signed.
        let first = newComment()
        let firstStored = comment(first, by: await ana.accountID, mentioning: [friends[0].id])
        let signed = Counter()
        _ = await post(ana, draft(first, friends)) {
            if let answer = try? await engine.authorizedData(for: request), answer.1.statusCode == 200 { await signed.add() }
            return .success(firstStored)
        }
        #expect(await signed.value == 1, "signed as the account that tapped Post")
        // A switch while it is on its way: refused.
        let reached = Gate(), gate = Gate()
        let refused = Counter()
        let id = newComment()
        let stored = comment(id, by: await ana.accountID, mentioning: [friends[0].id])
        let posting = Task {
            await engine.postComment(self.draft(id, friends)) {
                await reached.open()
                await gate.wait()
                do {
                    _ = try await engine.authorizedData(for: request)
                } catch MessagesError.notSignedIn {
                    await refused.add()
                } catch {}
                return .failure(.notSignedIn)
            }
        }
        await reached.wait()
        try await switchToCara(ana)
        await gate.open()
        _ = await posting.value
        #expect(await refused.value == 1, "never signed as Cara")
        // Cara's own requests are signed as Cara.
        #expect((try? await engine.authorizedData(for: request))?.1.statusCode == 200)
        await stop([ana, friends[0].device])
    }

    /// Review C4 class C, the extra guards: a `/mine` answered after a switch of account ends the
    /// run. Before, its answer ("the comment is still there") reached Cara's sheet as a Delete
    /// of hers that the server refused.
    @Test func test52f6_c5_aMineAnsweredUnderAnotherAccountTellsTheNewAccountNothing() async throws {
        let (ana, friends, remote) = try await scene()
        let store = try #require(await ana.engine.store)
        let asked = newComment()
        let tap = Int64(clock.now)
        try await store.write { db in
            try db.execute(
                sql: "INSERT INTO comment_retraction (comment_id, host, tapped_at, phase, needs_mine, last_sent_at, unknown) VALUES (?, ?, ?, 0, 1, ?, 1)",
                arguments: [asked.uuidString.lowercased(), Self.host, tap, tap]
            )
        }
        clock.advance(FixedChoices.commentMentionDeleteSettleAfter + 1)
        let gate = Gate()
        remote.mineGate = gate
        remote.setMine(true)
        let engine = ana.engine
        let run = Task { await engine.settleCommentRetractions() }
        try await eventually("the mine is on its way") { remote.count("mine") == 1 }
        try await switchToCara(ana)
        // What Cara's sheet hears from now on, up to a marker sent after the run.
        let marker = UUID()
        let subscribed = Gate()
        let heard = Task {
            var refused: [UUID] = []
            for await event in engine.events() {
                switch event {
                // A new subscriber hears the account first: from here it hears everything.
                case .account: await subscribed.open()
                case .commentDeleteRefused(let id):
                    if id == marker { return refused }
                    refused.append(id)
                default: continue
                }
            }
            return refused
        }
        await subscribed.wait()
        await gate.open()
        await run.value
        await engine.emit(.commentDeleteRefused(marker))
        #expect(await heard.value.isEmpty, "Cara hears of no Delete of Ana's")
        #expect(await rowCount(ana, "comment_retraction") == 0, "nothing in Cara's store")
        await stop([ana, friends[0].device])
    }

    /// Codex round 44, item 4: an account switch while pending retractions are read (or while an
    /// earlier row settles) must never send `GET /v1/comments/{id}/mine` for the old account's
    /// comment using the new account's session token.
    @Test func aRetractionCheckNeverAsksAsAnotherAccount() async throws {
        let (ana, friends, _) = try await scene()
        let engine = ana.engine
        // Use the real transport (`server`) so `askCommentMine` reads `engine.token` and sends
        // `GET /v1/comments/{id}/mine`.
        await engine.setCommentsRemote(nil)
        let store = try #require(await engine.store)
        let asked = newComment()
        let tap = Int64(clock.now)
        try await store.write { db in
            try db.execute(
                sql: "INSERT INTO comment_retraction (comment_id, host, tapped_at, phase, needs_mine, last_sent_at, unknown) VALUES (?, ?, ?, 0, 1, ?, 1)",
                arguments: [asked.uuidString.lowercased(), Self.host, tap, tap]
            )
        }
        clock.advance(FixedChoices.commentMentionDeleteSettleAfter + 1)
        let reached = Gate(), hold = Gate()
        await engine.setCommentRetractionBeforeRequest {
            await engine.setCommentRetractionBeforeRequest(nil)
            await reached.open()
            await hold.wait()
        }
        let run = Task { await engine.settleCommentRetractions() }
        await reached.wait()
        try await switchToCara(ana)
        #expect(await engine.token != nil, "Cara has a live token")
        await hold.open()
        await run.value
        #expect(await server.count("/v1/comments/\(asked.uuidString.lowercased())/mine") == 0, "no /mine sent with Cara's token")
        #expect(await rowCount(ana, "comment_retraction") == 0, "nothing in Cara's store")
        await stop([ana, friends[0].device])
    }

    /// Review C4 class C, the extra guards: a look-up answered after a switch of account ends the
    /// reconcile. Before, it went on reading Ana's other comments as Cara.
    @Test func test13c_c5_aLookUpAnsweredUnderAnotherAccountEndsTheReconcile() async throws {
        let (ana, friends, remote) = try await scene()
        let gate = Gate()
        remote.oneGate = gate
        // Two posts whose answers were lost: both rows wait.
        for _ in 0 ..< 2 {
            let id = newComment()
            _ = await post(ana, draft(id, friends)) { .failure(.offline) }
            #expect(await states(ana, id) == [friends[0].id: .waiting])
        }
        let engine = ana.engine
        let run = Task { await engine.reconcileCommentMentions() }
        try await eventually("the first look-up is on its way") { remote.count("one") == 1 }
        try await switchToCara(ana)
        await gate.open()
        await run.value
        #expect(remote.count("one") == 1, "the second comment was not read as Cara")
        #expect(await rowCount(ana, "comment_mention") == 0, "nothing in Cara's store")
        await stop([ana, friends[0].device])
    }

    private func removedMarks(_ d: TestDevice) async -> [String] {
        let store = await d.engine.store
        return (try? await store?.read { db in try String.fetchAll(db, sql: "SELECT comment_id FROM comment_mention_removed ORDER BY comment_id") }) ?? []
    }

    // MARK: Step 5: a Delete within 2 minutes

    /// One delivered mention card, Ben holding it.
    private func delivered(
        _ names: [String] = ["ben"], anaWaits: (@Sendable (TimeInterval) async -> Void)? = nil
    ) async throws -> (ana: TestDevice, friends: [Friend], remote: Remote, id: UUID) {
        let (ana, friends, remote) = try await scene(names, anaWaits: anaWaits)
        let id = newComment()
        let stored = comment(id, by: await ana.accountID, mentioning: friends.map(\.id))
        remote.keep(stored)
        await post(ana, draft(id, friends)) { .success(stored) }
        for f in friends {
            try await eventually("the card arrives") { await mentionCards(f.device, in: f.dm).count == 1 }
        }
        return (ana, friends, remote, id)
    }

    @Test func test52_test52d_aDeletedCommentTakesItsCardsBack() async throws {
        let (ana, friends, _, id) = try await delivered()
        let ben = friends[0]
        #expect(await ana.engine.deleteComment(id, host: Self.host, tappedAt: tapped(clock.now)) == .deleted)
        #expect(await states(ana, id) == [ben.id: .unsent])
        #expect(await retraction(ana, id)?.phase == 1)
        try await eventually("ben's card is taken back") { await unsentCount(ben.device, in: ben.dm) == 1 }
        #expect(await mentionCards(ben.device, in: ben.dm).isEmpty)
        // An unsent row still counts (the card went).
        #expect(await ana.engine.commentMentionCounts(accountIDs: [ben.id], excluding: nil) == [ben.id: 1])
        await stop([ana, ben.device])
    }

    @Test func test52a_aTapInsideTheWindowAnsweredAfterItStillTakesTheCardsBack() async throws {
        let (ana, friends, remote, id) = try await delivered()
        let ben = friends[0]
        // Inside the window at the tap (the test's own run time counts too), past it at the answer.
        clock.advance(110)
        let tap = clock.now
        let moving = clock
        remote.onDelete = { moving.advance(15) }
        #expect(await ana.engine.deleteComment(id, host: Self.host, tappedAt: tapped(tap)) == .deleted)
        try await eventually("ben's card is taken back") { await unsentCount(ben.device, in: ben.dm) == 1 }
        await stop([ana, ben.device])
    }

    @Test func test52b_test52f_anUnknownOutcomeIsSentAgainUntilDefinite() async throws {
        let (ana, friends, remote, id) = try await delivered()
        let ben = friends[0]
        remote.script(deletes: [.unknown])
        #expect(await ana.engine.deleteComment(id, host: Self.host, tappedAt: tapped(clock.now)) == .pending)
        #expect(await retraction(ana, id)?.phase == 0)
        #expect(await mentionCards(ben.device, in: ben.dm).count == 1)
        // The next run online (a killed app comes back the same way): DELETE again, `204`.
        await ana.engine.commentMentionsUpkeep()
        #expect(remote.count("delete") == 2 && remote.count("mine") == 0)
        #expect(await retraction(ana, id)?.phase == 1)
        try await eventually("ben's card is taken back") { await unsentCount(ben.device, in: ben.dm) == 1 }
        await stop([ana, ben.device])
    }

    @Test func test52b2_aFirstDeleteThatNeverLeftBringsTheCommentBack() async throws {
        let (ana, friends, remote, id) = try await delivered()
        let ben = friends[0]
        remote.script(deletes: [.notSent])
        #expect(await ana.engine.deleteComment(id, host: Self.host, tappedAt: tapped(clock.now)) == .notDeleted(.offline))
        #expect(await retraction(ana, id) == nil)
        #expect(await states(ana, id) == [ben.id: .queued])
        try await settled(ana, ben)
        #expect(await mentionCards(ben.device, in: ben.dm).count == 1)
        await stop([ana, ben.device])
    }

    @Test func test52c_anOrdinaryCommentCardStays() async throws {
        let (ana, friends, _, id) = try await delivered()
        let ben = friends[0]
        let link = try #require(SiteCommentLink.url(host: Self.host, comment: id))
        let sent = Identifiers.makeClientID(nowMs: clock.now).uuidString
        await ana.engine.send(OutgoingMessage(text: "", card: MessageCard(url: link, title: Self.host)), id: sent, sentAt: Date(), conversationID: ben.dm)
        try await eventually("ben has both") { await cards(ben.device, in: ben.dm).count == 2 }
        #expect(await ana.engine.deleteComment(id, host: Self.host, tappedAt: tapped(clock.now)) == .deleted)
        try await eventually("the mention card is taken back") { await unsentCount(ben.device, in: ben.dm) == 1 }
        let left = await cards(ben.device, in: ben.dm)
        #expect(left.count == 1 && left.first?.card.commentMention == nil)
        await stop([ana, ben.device])
    }

    @Test func test52e_aRefusedFirstDeleteEndsTheRowAndTheCardsStay() async throws {
        let (ana, friends, remote, id) = try await delivered()
        let ben = friends[0]
        remote.script(deletes: [.refused(.banned)])
        #expect(await ana.engine.deleteComment(id, host: Self.host, tappedAt: tapped(clock.now)) == .notDeleted(.banned))
        #expect(await retraction(ana, id) == nil)
        try await settled(ana, ben)
        #expect(await mentionCards(ben.device, in: ben.dm).count == 1)
        #expect(await unsentCount(ben.device, in: ben.dm) == 0)
        await stop([ana, ben.device])
    }

    @Test func test52f2_aDeleteInFlightIsNeverSentTwiceAndCardsGoOnce() async throws {
        let (ana, friends, remote, id) = try await delivered()
        let ben = friends[0]
        let gate = Gate()
        remote.deleteGate = gate
        let engine = ana.engine
        let tap = tapped(clock.now)
        let first = Task { await engine.deleteComment(id, host: Self.host, tappedAt: tap) }
        try await eventually("the DELETE is in flight") { remote.count("delete") == 1 }
        // A run meanwhile leaves it alone: it ends without sending another.
        await engine.commentMentionsUpkeep()
        #expect(remote.count("delete") == 1)
        await gate.open()
        #expect(await first.value == .deleted)
        #expect(remote.count("delete") == 1)
        try await eventually("ben's card is taken back") { await unsentCount(ben.device, in: ben.dm) == 1 }
        await stop([ana, ben.device])
    }

    @Test func test52f3_aRefusalAfterAnUnknownOutcomeAsksMineAfterTenMinutes() async throws {
        let (ana, friends, remote, id) = try await delivered()
        let ben = friends[0]
        remote.script(deletes: [.unknown, .refused(.banned)])
        #expect(await ana.engine.deleteComment(id, host: Self.host, tappedAt: tapped(clock.now)) == .pending)
        await ana.engine.commentMentionsUpkeep()
        #expect(await retraction(ana, id)?.needsMine == 1)
        // Before 10 minutes: not asked.
        await ana.engine.commentMentionsUpkeep()
        #expect(remote.count("mine") == 0)
        // A failure: asked again next run.
        clock.advance(FixedChoices.commentMentionDeleteSettleAfter + 1)
        remote.setMine(nil)
        await ana.engine.commentMentionsUpkeep()
        #expect(remote.count("mine") == 1)
        #expect(await retraction(ana, id)?.phase == 0)
        // Not present: deleted after all, the cards go.
        remote.setMine(false)
        await ana.engine.commentMentionsUpkeep()
        #expect(await retraction(ana, id)?.phase == 1)
        try await eventually("ben's card is taken back") { await unsentCount(ben.device, in: ben.dm) == 1 }
        await stop([ana, ben.device])
    }

    @Test func test52f3_aRefusalAfterAnUnknownOutcomeWithTheCommentPresentKeepsTheCards() async throws {
        let (ana, friends, remote, id) = try await delivered()
        let ben = friends[0]
        remote.script(deletes: [.unknown, .notSent])
        #expect(await ana.engine.deleteComment(id, host: Self.host, tappedAt: tapped(clock.now)) == .pending)
        await ana.engine.commentMentionsUpkeep()
        #expect(await retraction(ana, id)?.needsMine == 1)
        clock.advance(FixedChoices.commentMentionDeleteSettleAfter + 1)
        remote.setMine(true)
        await ana.engine.commentMentionsUpkeep()
        #expect(await retraction(ana, id) == nil)
        #expect(await states(ana, id) == [ben.id: .queued])
        try await settled(ana, ben)
        #expect(await mentionCards(ben.device, in: ben.dm).count == 1)
        await stop([ana, ben.device])
    }

    private func lastSent(_ d: TestDevice, _ id: UUID) async -> UInt64? {
        let store = await d.engine.store
        let value = (try? await store?.read { db in
            try Int64.fetchOne(db, sql: "SELECT last_sent_at FROM comment_retraction WHERE comment_id = ?", arguments: [id.uuidString.lowercased()])
        }) ?? nil
        return value.map { UInt64($0) }
    }

    private func unsendsDone(_ d: TestDevice, _ id: UUID) async -> Int64? {
        let store = await d.engine.store
        return (try? await store?.read { db in
            try Int64.fetchOne(db, sql: "SELECT unsends_done FROM comment_retraction WHERE comment_id = ?", arguments: [id.uuidString.lowercased()])
        }) ?? nil
    }

    /// Review C1 item 6: a repeated DELETE was recorded only once answered, so a kill while it
    /// was on its way left the older time, and `/mine` could settle against it.
    @Test func test52f5_c1_6_eachRepeatedDeleteIsRecordedBeforeItLeaves() async throws {
        let (ana, friends, remote, id) = try await delivered()
        remote.script(deletes: [.unknown, .unknown])
        let tap = clock.now
        #expect(await ana.engine.deleteComment(id, host: Self.host, tappedAt: tapped(tap)) == .pending)
        let first = try #require(await lastSent(ana, id))
        #expect(first >= tap)
        clock.advance(FixedChoices.commentMentionDeleteSettleAfter + 1)
        let repeatAt = clock.now
        let gate = Gate()
        remote.deleteGate = gate
        let engine = ana.engine
        let upkeep = Task { await engine.commentMentionsUpkeep() }
        try await eventually("the repeat is on its way") { remote.count("delete") == 2 }
        // Killed now, the row already holds when this one left.
        #expect(try #require(await lastSent(ana, id)) >= repeatAt)
        await gate.open()
        await upkeep.value
        await stop([ana, friends[0].device])
    }

    /// Review C1 item 8: the pending Deletes were published only when one changed, so after a
    /// restart a reopened thread showed a comment that must stay hidden. A new subscriber (the
    /// service of a new run) has them before the account.
    @Test func test52b3_c1_8_pendingDeletesComeBeforeTheAccountToANewSubscriber() async throws {
        let (ana, friends, remote, id) = try await delivered()
        remote.script(deletes: [.unknown])
        #expect(await ana.engine.deleteComment(id, host: Self.host, tappedAt: tapped(clock.now)) == .pending)
        var deleting: Set<UUID>?
        events: for await event in ana.engine.events() {
            switch event {
            case .commentsDeleting(let ids): if deleting == nil { deleting = ids }
            case .account: break events
            default: continue
            }
        }
        #expect(deleting == [id])
        await stop([ana, friends[0].device])
    }

    /// Review C7 item 1: two sheets tapped Delete on the same comment; each sent its own DELETE,
    /// and one's refusal ended the row while the other's `204` was still on its way, so the
    /// cards were never taken back. The second tap joins the Delete under way: one request, one
    /// outcome for both, and the cards go.
    @Test func test52f7_c7_1_aSecondDeleteOfTheSameCommentJoinsTheOneUnderWay() async throws {
        let (ana, friends, remote, id) = try await delivered()
        let ben = friends[0]
        let gate = Gate()
        remote.deleteGate = gate
        let engine = ana.engine, tap = tapped(clock.now)
        let first = Task { await engine.deleteComment(id, host: Self.host, tappedAt: tap) }
        try await eventually("the first DELETE is on its way") { remote.count("delete") == 1 }
        let second = Task { await engine.deleteComment(id, host: Self.host, tappedAt: tap) }
        try await eventually("the second tap joined it") { await engine.commentDeleteJoins == 1 }
        await gate.open()
        #expect(await first.value == .deleted)
        #expect(await second.value == .deleted)
        #expect(remote.count("delete") == 1, "one request")
        try await eventually("ben's card is taken back") { await unsentCount(ben.device, in: ben.dm) == 1 }
        await stop([ana, ben.device])
    }

    /// Review C7 item 2: the upkeep's check of what is owed failed to read, and that counted as
    /// nothing owed: no wait was armed, and a lost answer waited for a reconnect. A failed check
    /// counts as owed; the scheduler alone sends the card.
    @Test func test13e_c7_2_aCheckThatFailsToReadKeepsTheUpkeepArmed() async throws {
        let ticker = Ticker()
        let (ana, friends, remote) = try await scene(anaWaits: Self.upkeepWaits(ticker))
        let ben = friends[0]
        await ana.engine.setCommentUpkeepEvery(Self.every)
        let failures = Counter()
        await ana.engine.setCommentOwedCheck { store in
            if await failures.value == 0 {
                await failures.add()
                throw StoreWriteFailed()
            }
            return try await MessagesEngine.commentWorkOwed(store)
        }
        let id = newComment()
        let stored = comment(id, by: await ana.accountID, mentioning: [ben.id])
        remote.keep(stored)
        // The post landed; its answer was lost.
        _ = await post(ana, draft(id, friends)) { .failure(.offline) }
        #expect(await states(ana, id) == [ben.id: .waiting])
        try await eventually("the upkeep is armed") { await ticker.armed >= 1 }
        #expect(await failures.value == 1, "its check failed")
        await ticker.tick()
        try await eventually("ben has the card") { await mentionCards(ben.device, in: ben.dm).count == 1 }
        await ana.engine.setCommentOwedCheck(nil)
        await finish(ticker, [ana, ben.device])
    }

    /// What a subscriber (a sheet's service) hears of the pending Deletes from now on, up to a
    /// marker emitted after `body`.
    private func pendingDeletesHeard(_ engine: MessagesEngine, during body: () async throws -> Void) async rethrows -> [Set<UUID>] {
        let marker: Set<UUID> = [UUID()]
        let subscribed = Gate("the subscriber's first account event")
        let heard = Task {
            var all: [Set<UUID>] = []
            var ready = false
            for await event in engine.events() {
                switch event {
                case .account: if !ready { ready = true; await subscribed.open() }
                case .commentsDeleting(let ids):
                    if ids == marker { return all }
                    if ready { all.append(ids) }
                default: continue
                }
            }
            return all
        }
        await subscribed.wait()
        try await body()
        await engine.emit(.commentsDeleting(marker))
        // A marker never heard ends with the test's time limit, never as a hang.
        return await withTaskCancellationHandler { await heard.value } onCancel: { heard.cancel() }
    }

    /// Review I4 item 2: a publication of the pending Deletes read before a Sign Out was emitted
    /// after it, so Cara's sheet hid Ana's comment. A publication begun before a switch of
    /// account is dropped.
    @Test(.timeLimit(.minutes(1))) func test52b5_i4_2_aPublicationReadBeforeASwitchOfAccountIsDropped() async throws {
        let (ana, friends, remote, id) = try await delivered()
        remote.script(deletes: [.unknown])
        #expect(await ana.engine.deleteComment(id, host: Self.host, tappedAt: tapped(clock.now)) == .pending)
        let engine = ana.engine
        // The Delete's own publication ends first: still reading, it would run the hook below,
        // and a subscriber with no last word yet would read too and wait on `hold` before its
        // first account event, which the test waits for (the hang of 2026-12-14 and 12-15).
        try await eventually("every publication has ended") { await engine.commentsDeletingUnderWay == 0 }
        let read = Gate("the older publication's read"), hold = Gate("the hold on the older publication")
        await engine.setCommentsDeletingAfterRead {
            await read.open()
            await hold.wait()
        }
        let heard = try await pendingDeletesHeard(engine) {
            await engine.publishCommentsDeleting()
            await read.wait()
            try await switchToCara(ana)
            await engine.setCommentsDeletingAfterRead(nil)
            await hold.open()
            try await eventually("every publication has ended") { await engine.commentsDeletingUnderWay == 0 }
        }
        #expect(!heard.contains { $0.contains(id) }, "Cara never hears of Ana's pending Delete")
        await stop([ana, friends[0].device])
    }

    /// Review I4 item 2: two publications of the pending Deletes, the older one's read coming back
    /// last, put the older state back: a comment whose Delete was confirmed stayed hidden. The
    /// older one is dropped.
    @Test(.timeLimit(.minutes(1))) func test52b6_i4_2_anOlderPublicationThatComesBackLastIsDropped() async throws {
        let (ana, friends, remote, id) = try await delivered()
        let ben = friends[0]
        remote.script(deletes: [.unknown])
        #expect(await ana.engine.deleteComment(id, host: Self.host, tappedAt: tapped(clock.now)) == .pending)
        let engine = ana.engine
        // The Delete's own publication ends first: still reading, it would run the hook below,
        // and a subscriber with no last word yet would read too and wait on `hold` before its
        // first account event, which the test waits for (the hang of 2026-12-14 and 12-15).
        try await eventually("every publication has ended") { await engine.commentsDeletingUnderWay == 0 }
        let read = Gate("the older publication's read"), hold = Gate("the hold on the older publication")
        await engine.setCommentsDeletingAfterRead {
            await read.open()
            await hold.wait()
        }
        let heard = try await pendingDeletesHeard(engine) {
            // The older one reads the Delete as pending, and waits.
            await engine.publishCommentsDeleting()
            await read.wait()
            await engine.setCommentsDeletingAfterRead(nil)
            // The upkeep sends the DELETE again and it is confirmed: the newer one says nothing
            // is pending.
            await engine.commentMentionsUpkeep()
            await hold.open()
            try await eventually("every publication has ended") { await engine.commentsDeletingUnderWay == 0 }
        }
        #expect(heard.last == [], "the latest word is that nothing is pending")
        #expect(!heard.dropFirst(heard.firstIndex(of: []) ?? heard.count).contains { $0.contains(id) }, "never hidden again")
        try await eventually("ben's card is taken back") { await unsentCount(ben.device, in: ben.dm) == 1 }
        await stop([ana, ben.device])
    }

    /// Review C8 item 1: a DELETE whose answer was lost while nothing could be written left the
    /// row saying no request may have landed, so a second tap's refusal ended it and brought the
    /// comment back while it was gone: its cards were never taken back. Each DELETE is marked
    /// possibly sent before it leaves; the second tap's refusal proves nothing, and `/mine`
    /// settles it.
    @Test func test52f8_c8_1_aLostAnswerWithNothingWrittenAfterItKeepsTheRowUnknown() async throws {
        let (ana, friends, remote, id) = try await delivered()
        let ben = friends[0]
        remote.script(deletes: [.unknown, .refused(.banned)])
        let gate = Gate()
        remote.deleteGate = gate
        let engine = ana.engine, tap = tapped(clock.now)
        let first = Task { await engine.deleteComment(id, host: Self.host, tappedAt: tap) }
        try await eventually("the DELETE is on its way") { remote.count("delete") == 1 }
        // From here nothing can be written to the row; the answer is lost.
        try await ana.failWrites(.update, on: "comment_retraction")
        await gate.open()
        #expect(await first.value == .pending)
        try await ana.healWrites(.update, on: "comment_retraction")
        // A second tap is refused: the first may have landed, so the row stays.
        #expect(await engine.deleteComment(id, host: Self.host, tappedAt: tap) == .pending)
        #expect(await retraction(ana, id)?.needsMine == 1)
        // The comment is gone: `/mine` says so, and the card goes.
        clock.advance(FixedChoices.commentMentionDeleteSettleAfter + 1)
        remote.setMine(false)
        await engine.commentMentionsUpkeep()
        try await eventually("ben's card is taken back") { await unsentCount(ben.device, in: ben.dm) == 1 }
        await stop([ana, ben.device])
    }

    /// Review C8 item 2: a new subscriber's pending Deletes were read with no check, so a read
    /// begun before a switch of account reached it after the switch's "nothing pending". It is
    /// read again for the account signed in now.
    @Test func test52b7_c8_2_aNewSubscribersReadOvertakenByASwitchIsReadAgain() async throws {
        let (ana, friends, remote, id) = try await delivered()
        remote.script(deletes: [.unknown])
        let engine = ana.engine
        // Nothing published is kept: every read fails until the subscriber's.
        let failing = Counter()
        await engine.setCommentsDeletingReadFails { await failing.value == 0 }
        #expect(await engine.deleteComment(id, host: Self.host, tappedAt: tapped(clock.now)) == .pending)
        try await eventually("every publication has ended") { await engine.commentsDeletingUnderWay == 0 }
        await failing.add()
        await engine.setCommentsDeletingReadFails(nil)
        // The subscriber's read comes back after the switch.
        let read = Gate(), hold = Gate()
        let held = Counter()
        await engine.setCommentsDeletingAfterRead {
            guard await held.value == 0 else { return }
            await held.add()
            await read.open()
            await hold.wait()
        }
        let heard = Task {
            var all: [Set<UUID>] = []
            for await event in engine.events() {
                switch event {
                case .commentsDeleting(let ids): all.append(ids)
                case .account: return all
                default: continue
                }
            }
            return all
        }
        await read.wait()
        try await switchToCara(ana)
        await hold.open()
        let seen = await heard.value
        #expect(!seen.contains { $0.contains(id) }, "Ana's pending Delete never reaches Cara's subscriber")
        await engine.setCommentsDeletingAfterRead(nil)
        await stop([ana, friends[0].device])
    }

    /// Review C8 item 3: a read of the pending Deletes that failed was published as "nothing
    /// pending", so a reopened thread showed a comment whose Delete may have landed. The last
    /// word stands, the upkeep is armed, and the scheduler alone publishes them again.
    @Test func test52b8_c8_3_aFailedReadKeepsTheLastWordAndThePublicationIsRetried() async throws {
        let ticker = Ticker()
        let (ana, friends, remote, id) = try await delivered(anaWaits: Self.upkeepWaits(ticker))
        remote.script(deletes: [.unknown, .unknown])
        let engine = ana.engine
        #expect(await engine.deleteComment(id, host: Self.host, tappedAt: tapped(clock.now)) == .pending)
        try await eventually("every publication has ended") { await engine.commentsDeletingUnderWay == 0 }
        await engine.setCommentUpkeepEvery(Self.every)
        let fails = Counter()
        await engine.setCommentsDeletingReadFails { await fails.value == 0 }
        let heard = try await pendingDeletesHeard(engine) {
            await engine.publishCommentsDeleting()
            try await eventually("every publication has ended") { await engine.commentsDeletingUnderWay == 0 }
        }
        #expect(!heard.contains([]), "never \"nothing pending\"")
        try await eventually("the upkeep is armed") { await ticker.armed >= 1 }
        await fails.add()
        let again = try await pendingDeletesHeard(engine) {
            await ticker.tick()
            try await eventually("published again") { await engine.commentsDeletingStale == false }
            try await eventually("every publication has ended") { await engine.commentsDeletingUnderWay == 0 }
        }
        #expect(again.contains([id]), "the pending Delete is published again")
        await engine.setCommentsDeletingReadFails(nil)
        await finish(ticker, [ana, friends[0].device])
    }

    /// Review I5 item 2: Clear History and Data said it was done when its rows could not be
    /// removed. It answers false, the rows stay, and the pending Deletes are published as they
    /// still stand (never "nothing pending").
    @Test func test46b_i5_2_aClearThatCannotRemoveTheRowsSaysSo() async throws {
        let (ana, friends, remote, id) = try await delivered()
        remote.script(deletes: [.unknown])
        let engine = ana.engine
        #expect(await engine.deleteComment(id, host: Self.host, tappedAt: tapped(clock.now)) == .pending)
        try await eventually("every publication has ended") { await engine.commentsDeletingUnderWay == 0 }
        try await ana.failWrites(.delete, on: "comment_mention")
        let heard = try await pendingDeletesHeard(engine) {
            #expect(await engine.clearCommentMentions() == false)
            try await eventually("every publication has ended") { await engine.commentsDeletingUnderWay == 0 }
        }
        #expect(!heard.contains([]), "never \"nothing pending\"")
        #expect(await retraction(ana, id)?.phase == 0, "the row stays")
        try await ana.healWrites(.delete, on: "comment_mention")
        #expect(await engine.clearCommentMentions())
        #expect(await retraction(ana, id) == nil)
        await stop([ana, friends[0].device])
    }

    /// The refusals every open sheet hears from now on, up to a marker sent after `body`.
    private func refusalsHeard(_ engine: MessagesEngine, during body: () async throws -> Void) async rethrows -> [UUID] {
        let marker = UUID()
        let subscribed = Gate()
        let heard = Task {
            var refused: [UUID] = []
            for await event in engine.events() {
                switch event {
                case .account: await subscribed.open()
                case .commentDeleteRefused(let id):
                    if id == marker { return refused }
                    refused.append(id)
                default: continue
                }
            }
            return refused
        }
        await subscribed.wait()
        try await body()
        await engine.emit(.commentDeleteRefused(marker))
        return await heard.value
    }

    /// Review C9 item 1: a first DELETE's definite failure answered only the sheet that tapped,
    /// so another sheet that had hidden the comment kept it hidden. Every open sheet hears it.
    @Test func test52b9_c9_1_aFirstDeletesRefusalIsHeardByEverySheet() async throws {
        let (ana, friends, remote, id) = try await delivered()
        remote.script(deletes: [.refused(.banned)])
        let engine = ana.engine
        let heard = await refusalsHeard(engine) {
            guard case .notDeleted = await engine.deleteComment(id, host: Self.host, tappedAt: tapped(clock.now)) else {
                Issue.record("a definite refusal")
                return
            }
        }
        #expect(heard == [id])
        #expect(await retraction(ana, id) == nil)
        await stop([ana, friends[0].device])
    }

    /// Review C9 item 2, independent round 6 item 3: `/mine` said the comment is still there but
    /// the row could not be ended, and the refusal was announced all the same, so the comment
    /// came back and later hid again. Nothing is said until the row is ended; the next run ends
    /// it and says so.
    @Test func test52f9_c9_2_aRefusalIsAnnouncedOnlyOnceItsRowIsEnded() async throws {
        let (ana, friends, remote, id) = try await delivered()
        remote.script(deletes: [.unknown, .refused(.banned)])
        let engine = ana.engine
        #expect(await engine.deleteComment(id, host: Self.host, tappedAt: tapped(clock.now)) == .pending)
        await engine.commentMentionsUpkeep()
        #expect(await retraction(ana, id)?.needsMine == 1)
        clock.advance(FixedChoices.commentMentionDeleteSettleAfter + 1)
        remote.setMine(true)
        try await ana.failWrites(.delete, on: "comment_retraction")
        let before = try await refusalsHeard(engine) {
            await engine.commentMentionsUpkeep()
            try await eventually("every publication has ended") { await engine.commentsDeletingUnderWay == 0 }
        }
        #expect(before.isEmpty, "nothing said while the row stands")
        #expect(await retraction(ana, id)?.phase == 0)
        try await ana.healWrites(.delete, on: "comment_retraction")
        let after = await refusalsHeard(engine) { await engine.commentMentionsUpkeep() }
        #expect(after == [id])
        #expect(await retraction(ana, id) == nil)
        await stop([ana, friends[0].device])
    }

    /// Independent round 6 item 1: a repeated DELETE was answered `account_banned`; the ban stops
    /// Messages' loops, and the upkeep ran only while connected, so the Delete never settled and
    /// the comment stayed hidden. A banned account's Deletes are still settled by the scheduler.
    @Test func test52f10_i6_1_aBannedAccountsDeleteIsStillSettled() async throws {
        let ticker = Ticker()
        let (ana, friends, remote, id) = try await delivered(anaWaits: Self.upkeepWaits(ticker))
        let engine = ana.engine
        await engine.setCommentUpkeepEvery(Self.every)
        remote.script(deletes: [.unknown, .refused(.banned)])
        #expect(await engine.deleteComment(id, host: Self.host, tappedAt: tapped(clock.now)) == .pending)
        try await eventually("the upkeep is armed") { await ticker.armed >= 1 }
        // The account is banned, as any banned answer does it: the loops stop.
        let token = await engine.token
        await engine.handleSessionError(APIError.http(status: 403, code: "account_banned", body: Data(), retryAfter: nil), token: token)
        try await eventually("messages is off") { await engine.connection != .connected }
        await ticker.tick()
        try await eventually("the repeat was refused: /mine decides") { await retraction(ana, id)?.needsMine == 1 }
        try await eventually("armed again") { await ticker.armed >= 2 }
        clock.advance(FixedChoices.commentMentionDeleteSettleAfter + 1)
        remote.setMine(false)
        await ticker.tick()
        try await eventually("the Delete is settled") { await retraction(ana, id)?.phase == 1 }
        await finish(ticker, [ana, friends[0].device])
    }

    /// Review C10 item 2, independent round 7 item 1: a banned account's pending Delete settled
    /// only while an armed wait survived; after Plain went to the background, or a relaunch,
    /// nothing ran it again (Messages does not connect while banned). Each activation runs it.
    @Test func test52f11_c10_2_aBannedAccountsDeleteSettlesOnEachActivation() async throws {
        let (ana, friends, remote, id) = try await delivered()
        let engine = ana.engine
        remote.script(deletes: [.unknown, .refused(.banned)])
        #expect(await engine.deleteComment(id, host: Self.host, tappedAt: tapped(clock.now)) == .pending)
        let token = await engine.token
        await engine.handleSessionError(APIError.http(status: 403, code: "account_banned", body: Data(), retryAfter: nil), token: token)
        await engine.setActive(false)
        // Back in front, still banned: the repeat goes, is refused, and `/mine` will decide.
        await engine.setActive(true)
        try await eventually("the repeat was refused: /mine decides") { await retraction(ana, id)?.needsMine == 1 }
        clock.advance(FixedChoices.commentMentionDeleteSettleAfter + 1)
        remote.setMine(false)
        await engine.setActive(false)
        await engine.setActive(true)
        try await eventually("the Delete is settled") { await retraction(ana, id)?.phase == 1 }
        await stop([ana, friends[0].device])
    }

    /// Independent round 7 item 2 / Codex round 53, item 2: Remove My Name's answer was a success
    /// even when this phone could not keep it, so the card went on offering it. It is a failure the
    /// person can try again; the server's removal answers the same each time, and the next try keeps
    /// it. Meanwhile, the server-confirmed removal is still published to open comment sheets so they
    /// drop the mention without waiting for the local mark write.
    @Test func test51h_i7_2_aRemovalThisPhoneCouldNotKeepIsAFailureToTryAgain() async throws {
        let (ana, friends, _) = try await scene()
        let ben = friends[0]
        await ben.device.engine.setCommentsRemote(Remote())
        let service = await MainActor.run { MessagesService(backend: ben.device.engine) }
        try await eventually("ben's service is ready") {
            await MainActor.run { service.account.isReady }
        }
        let reader = await MainActor.run { service.beginReadingCommentNameRemovals() }
        let id = newComment()
        let stored = comment(id, by: await ana.accountID, mentioning: [ben.id])
        await post(ana, draft(id, friends)) { .success(stored) }
        try await eventually("ben has the card") { await mentionCards(ben.device, in: ben.dm).count == 1 }
        let before = await MainActor.run { service.commentNameRemovalCount }
        try await ben.device.failWrites(.insert, on: "comment_mention_removed")
        let failed = await ben.device.engine.removeMyName(fromComment: id)
        #expect({ if case .failure = failed { true } else { false } }(), "not kept: a failure")
        #expect(await removedMarks(ben.device).isEmpty)
        try await eventually("confirmed server removal published to open sheets despite local write failure") {
            await MainActor.run { service.commentNameRemovalCount > before }
        }
        let published = await MainActor.run { service.readCommentNameRemovals(reader) }
        #expect(published == [CommentNameRemoval(commentID: id, accountID: ben.id.lowercased())])
        try await ben.device.healWrites(.insert, on: "comment_mention_removed")
        #expect((try? await ben.device.engine.removeMyName(fromComment: id).get()) != nil)
        #expect(await removedMarks(ben.device) == [id.uuidString.lowercased()])
        await MainActor.run { service.endReadingCommentNameRemovals(reader) }
        await stop([ana, ben.device])
    }

    /// Review C13 item 1: Remove My Name and the Delete within the window were bound to
    /// whichever account was signed in when they reached Messages, not to the one that tapped.
    /// Ben taps, Cara is signed in before the engine runs it: nothing is sent, nothing written.
    @Test func test51i_c13_1_anActionReachingMessagesAfterAnAccountSwitchSendsNothing() async throws {
        let (ana, friends, remote, id) = try await delivered()
        let ben = friends[0]
        let benRemote = Remote()
        await ben.device.engine.setCommentsRemote(benRemote)
        try await switchToCara(ben.device)
        let removed = await ben.device.engine.removeMyName(fromComment: id, account: ben.id)
        #expect({ if case .failure(.notSignedIn) = removed { true } else { false } }(), "not Ben's to send as Cara")
        #expect(benRemote.count("remove") == 0)
        #expect(await removedMarks(ben.device).isEmpty)
        // Ana's Delete, with Dora signed in on Ana's phone.
        let anaID = await ana.accountID
        try await ana.engine.signOut()
        await ana.engine.leavingTask?.value
        try await ana.signUp(name: "dora", handle: "dora")
        #expect(await ana.engine.deleteComment(id, host: Self.host, tappedAt: tapped(clock.now), account: anaID) == .notDeleted(.notSignedIn))
        #expect(remote.count("delete") == 0)
        #expect(await retraction(ana, id) == nil, "nothing written in the other account's store")
        await stop([ana, ben.device])
    }

    /// Review C13 item 2: a Remove My Name answer that came after a Clear History and Data wrote
    /// its mark again. A Clear begun before the answer is written leaves no mark.
    @Test func test51j_c13_2_aRemovalAnsweredAfterAClearLeavesNoMark() async throws {
        let (ana, friends, _) = try await scene()
        let ben = friends[0]
        let benRemote = Remote()
        let gate = Gate()
        benRemote.removeGate = gate
        await ben.device.engine.setCommentsRemote(benRemote)
        let id = newComment()
        let stored = comment(id, by: await ana.accountID, mentioning: [ben.id])
        await post(ana, draft(id, friends)) { .success(stored) }
        try await eventually("ben has the card") { await mentionCards(ben.device, in: ben.dm).count == 1 }
        let engine = ben.device.engine
        let remove = Task { await engine.removeMyName(fromComment: id, account: ben.id) }
        try await eventually("the request is on its way") { benRemote.count("remove") == 1 }
        #expect(await engine.clearCommentMentions())
        await gate.open()
        #expect((try? await remove.value.get()) != nil, "the server removed the name")
        #expect(await removedMarks(ben.device).isEmpty, "no mark outlives the Clear")
        await stop([ana, ben.device])
    }

    /// Review C14 item 2: the check against a Clear came before the mark's write was submitted,
    /// so a Clear that committed in between was overtaken by the write. The check is inside the
    /// write: a Clear between the answer and the write leaves no mark.
    @Test func test51k_c14_2_aClearBetweenTheAnswerAndTheWriteLeavesNoMark() async throws {
        let (ana, friends, _) = try await scene()
        let ben = friends[0]
        await ben.device.engine.setCommentsRemote(Remote())
        let id = newComment()
        let stored = comment(id, by: await ana.accountID, mentioning: [ben.id])
        await post(ana, draft(id, friends)) { .success(stored) }
        try await eventually("ben has the card") { await mentionCards(ben.device, in: ben.dm).count == 1 }
        let engine = ben.device.engine
        let cleared = Counter()
        await engine.setCommentRemovalBeforeWrite {
            if await engine.clearCommentMentions() { await cleared.add() }
        }
        #expect((try? await engine.removeMyName(fromComment: id, account: ben.id).get()) != nil)
        #expect(await cleared.value == 1)
        #expect(await removedMarks(ben.device).isEmpty, "no mark outlives the Clear")
        // Without a Clear, the mark is kept.
        await engine.setCommentRemovalBeforeWrite(nil)
        #expect((try? await engine.removeMyName(fromComment: id, account: ben.id).get()) != nil)
        #expect(await removedMarks(ben.device) == [id.uuidString.lowercased()])
        await stop([ana, ben.device])
    }

    /// Independent round 14: a banned account's card offered Remove My Name and always failed,
    /// because the account it acts as was read from a state that names no account while banned.
    /// The session's account stays published through the ban (design §1.4: the card's menu still
    /// works for a banned account), and the removal it is bound to goes through.
    @MainActor @Test func test51l_i14_1_aBannedAccountRemovesItsName() async throws {
        let (ana, friends, _) = try await scene()
        let ben = friends[0]
        let benRemote = Remote()
        await ben.device.engine.setCommentsRemote(benRemote)
        benRemote.setRemove(.success(()))
        let id = newComment()
        let stored = comment(id, by: await ana.accountID, mentioning: [ben.id])
        await post(ana, draft(id, friends)) { .success(stored) }
        try await eventually("ben has the card") { await mentionCards(ben.device, in: ben.dm).count == 1 }
        let service = MessagesService(backend: ben.device.engine)
        await server.ban("ben", rule: 3)
        await server.endStreams(with: "revoked")
        try await eventually("banned") { await ben.device.probe.account == .banned }
        try await eventually("the service has the session's account while banned") {
            await MainActor.run { service.account == .banned && service.sessionAccountID?.lowercased() == ben.id.lowercased() }
        }
        let account = await MainActor.run { service.sessionAccountID }
        #expect((try? await ben.device.engine.removeMyName(fromComment: id, account: account).get()) != nil)
        #expect(await mentionCards(ben.device, in: ben.dm).first?.commentMention?.nameRemoved == true)
        #expect(benRemote.count("remove") == 1)
        await stop([ana, ben.device])
    }

    /// Codex round 45, item 2: a banned account signed in on a fresh install has no enrolled
    /// store, yet can list and remove its name with its session token alone; an account change
    /// while either request is in flight answers `.notSignedIn`.
    @Test func aBannedAccountWithNoStoreListsAndRemovesItsName() async throws {
        let initial = try await person("ben")
        let benID = await initial.accountID
        await stop([initial])
        await server.ban("ben", rule: 3)

        let commentID = newComment()
        let namesJSON = Data("""
        {"mentions":[{"comment_id":"\(commentID.uuidString.lowercased())","host":"\(Self.host)","author_handle":"ana","created_at":\(clock.now)}],"cursor":null,"count":1}
        """.utf8)
        let transport = BannedCommentsTransport(server: server, namesBody: namesJSON)
        let clock = clock
        let engine = MessagesEngine(MessagesEngineConfiguration(
            server: .dev,
            baseURL: Pair.base,
            directory: nil,
            clientHeader: "ios/1/1",
            secrets: InMemorySecretStore(),
            transport: transport,
            shared: nil,
            trustNotification: nil,
            devAuthSecret: "x",
            now: { clock.now },
            sleep: MentionsEngineTests.fastSleep,
            enrollRetryDelay: nil
        ))
        await engine.setActive(true)
        try await engine.signInForDevelopment(name: "ben")
        try await eventually("banned fresh install") {
            let session = await engine.session
            return session?.banned == true && session?.bannedRule == 3
        }
        #expect(await engine.store == nil, "fresh install, enrollment refused: no store")
        let benToken = try #require(await engine.token)

        let page = try await engine.namesInComments(cursor: nil, account: benID).get()
        #expect(page.count == 1)
        #expect(page.rows.map(\.commentID) == [commentID])
        #expect(page.rows.first?.host == Self.host)
        #expect(page.rows.first?.authorHandle == "ana")
        #expect(await transport.recorded.last == BannedCommentsTransport.Recorded(
            method: "GET", path: "/v1/comments/mentions", authorization: "Bearer " + benToken
        ))

        try await engine.removeMyName(fromComment: commentID, account: benID).get()
        #expect(await transport.recorded.last == BannedCommentsTransport.Recorded(
            method: "DELETE", path: "/v1/comments/\(commentID.uuidString.lowercased())/mention",
            authorization: "Bearer " + benToken
        ))

        // Account change while `namesInComments` is in flight: answers `.notSignedIn`.
        let namesGate = Gate()
        await transport.setGate(namesGate)
        let beforeNames = await transport.recorded.count
        let namesTask = Task { await engine.namesInComments(cursor: nil, account: benID) }
        try await eventually("GET /v1/comments/mentions in flight") { await transport.recorded.count == beforeNames + 1 }
        #expect(await transport.recorded.last?.authorization == "Bearer " + benToken)
        try await engine.signOut()
        await engine.leavingTask?.value
        try await engine.signInForDevelopment(name: "cara")
        await namesGate.open()
        let namesResult = await namesTask.value
        #expect({ if case .failure(.notSignedIn) = namesResult { true } else { false } }(), "token changed during namesInComments")

        // Account change while `removeMyName` is in flight: answers `.notSignedIn`.
        try await engine.signOut()
        await engine.leavingTask?.value
        await transport.setGate(nil)
        try await engine.signInForDevelopment(name: "ben")
        try await eventually("banned again with no store") {
            let session = await engine.session
            let store = await engine.store
            return session?.banned == true && store == nil
        }
        let secondBenToken = try #require(await engine.token)
        let removeGate = Gate()
        await transport.setGate(removeGate)
        let beforeRemove = await transport.recorded.count
        let removeTask = Task { await engine.removeMyName(fromComment: commentID, account: benID) }
        try await eventually("DELETE mention in flight") { await transport.recorded.count == beforeRemove + 1 }
        #expect(await transport.recorded.last?.authorization == "Bearer " + secondBenToken)
        try await engine.signOut()
        await engine.leavingTask?.value
        try await engine.signInForDevelopment(name: "cara")
        await removeGate.open()
        let removeResult = await removeTask.value
        #expect({ if case .failure(.notSignedIn) = removeResult { true } else { false } }(), "token changed during removeMyName")
        await engine.setActive(false)
    }

    /// Review C11 item 1: the upkeep read its pending Deletes once, then repeated each across
    /// suspensions; a Clear while the first was on its way removed the rest, yet their claims
    /// (an update of no row) still sent DELETEs. A repeat needs its row still pending.
    @Test func test52h2_c11_1_aClearDuringTheUpkeepStopsTheRepeatsAfterIt() async throws {
        let (ana, friends, remote, first) = try await delivered()
        let engine = ana.engine
        let second = newComment()
        let stored = comment(second, by: await ana.accountID, mentioning: [friends[0].id])
        remote.keep(stored)
        await post(ana, draft(second, friends)) { .success(stored) }
        remote.script(deletes: [.unknown, .unknown])
        let tap = tapped(clock.now)
        #expect(await engine.deleteComment(first, host: Self.host, tappedAt: tap) == .pending)
        #expect(await engine.deleteComment(second, host: Self.host, tappedAt: tap) == .pending)
        #expect(remote.count("delete") == 2)
        let gate = Gate()
        remote.deleteGate = gate
        let upkeep = Task { await engine.commentMentionsUpkeep() }
        try await eventually("the first repeat is on its way") { remote.count("delete") == 3 }
        #expect(await engine.clearCommentMentions())
        await gate.open()
        await upkeep.value
        #expect(remote.count("delete") == 3, "nothing repeated after the Clear")
        await stop([ana, friends[0].device])
    }

    /// Review C12 item 1: the Clear moved its mark only after its rows were gone, so a repeat
    /// claimed before it could still leave after its rows went and before the mark moved. A
    /// Clear begun between the claim and the request's turn (running, or done): it does not leave.
    @Test(arguments: [false, true]) func test52h3_c12_1_aClearAfterARepeatsClaimStopsItsRequest(wholeClear: Bool) async throws {
        let (ana, friends, remote, id) = try await delivered()
        let engine = ana.engine
        remote.script(deletes: [.unknown])
        #expect(await engine.deleteComment(id, host: Self.host, tappedAt: tapped(clock.now)) == .pending)
        #expect(remote.count("delete") == 1)
        let cleared = Counter()
        await engine.setCommentDeleteAfterClaim {
            await engine.setCommentDeleteAfterClaim(nil)
            if wholeClear {
                if await engine.clearCommentMentions() { await cleared.add() }
                return
            }
            // The Clear begins and is still on its way (its rows going or gone) when the
            // request's turn comes.
            Task { if await engine.clearCommentMentions() { await cleared.add() } }
            try? await eventually("the Clear began") {
                let running = await engine.commentClearsRunning
                let done = await cleared.value
                return running == 1 || done == 1
            }
        }
        await engine.commentMentionsUpkeep()
        try await eventually("the Clear ended") { await cleared.value == 1 }
        #expect(remote.count("delete") == 1, "the claimed repeat never left (whole Clear: \(wholeClear))")
        #expect(await retraction(ana, id) == nil)
        await stop([ana, friends[0].device])
    }

    /// Review C12 item 1: a sheet's first DELETE had no check before it left, so a Clear between
    /// its claim and its request sent it with no row to record it. A Delete tapped across a
    /// Clear is not lost: it claims its row again once the Clear has ended, then goes, and
    /// settles against that row.
    @Test func test52h4_c12_1_aDeleteTappedAcrossAClearGoesWithItsRow() async throws {
        let (ana, friends, remote, id) = try await delivered()
        let engine = ana.engine
        let cleared = Counter()
        let sentBeforeClear = Counter()
        await engine.setCommentDeleteAfterClaim {
            await engine.setCommentDeleteAfterClaim(nil)
            if remote.count("delete") > 0 { await sentBeforeClear.add() }
            if await engine.clearCommentMentions() { await cleared.add() }
        }
        #expect(await engine.deleteComment(id, host: Self.host, tappedAt: tapped(clock.now)) == .deleted)
        #expect(await cleared.value == 1, "the Clear ran between the claim and the request")
        #expect(await sentBeforeClear.value == 0)
        #expect(remote.count("delete") == 1, "one request, after the Clear")
        #expect(await retraction(ana, id)?.phase == 1, "it left with its row, which it confirmed")
        await stop([ana, friends[0].device])
    }

    /// Review C12 item 1: a Sign Out, and Cara signing in on the same phone, between a Delete's
    /// claim and its request: the request does not leave as Cara.
    @Test func test52h5_c12_1_aSignOutAfterTheClaimStopsTheRequest() async throws {
        let (ana, friends, remote, id) = try await delivered()
        let engine = ana.engine
        await engine.setCommentDeleteAfterClaim {
            await engine.setCommentDeleteAfterClaim(nil)
            try? await engine.signOut()
            await engine.leavingTask?.value
            try? await ana.signUp(name: "cara", handle: "cara")
        }
        #expect(await engine.deleteComment(id, host: Self.host, tappedAt: tapped(clock.now)) == .notDeleted(.notSignedIn))
        #expect(remote.count("delete") == 0)
        await stop([ana, friends[0].device])
    }

    /// Review I9 item 1: Clear History and Data answered done while a launch was still opening
    /// the store, so its rows survived and resumed. It waits for the store; and a store whose
    /// files are there but would not open is a failure, never a success.
    @Test func test46c_i9_1_aClearWaitsForTheStoreAndFailsWhenItCannotOpen() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-cm-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let secrets = InMemorySecretStore()
        let clock = clock
        let first = await TestDevice.make(
            transport: server, baseURL: Pair.base, secret: "x", secrets: secrets, directory: directory,
            sleep: MentionsEngineTests.fastSleep, now: { clock.now }
        )
        try await first.signUp(name: "ana", handle: "ana")
        let key = MessagesEngine.commentKey(newComment())
        let host = Self.host
        let stored: Void? = await first.engine.store?.attempt("test.retraction") { db in
            try db.execute(sql: "INSERT INTO comment_retraction (comment_id, host, tapped_at) VALUES (?, ?, 1)", arguments: [key, host])
        }
        #expect(stored != nil)
        await stop([first])
        await first.engine.store?.close()

        // The next launch, its store still opening when Clear History and Data asks.
        let gate = Gate()
        let second = await TestDevice.make(
            transport: server, baseURL: Pair.base, secret: "x", secrets: secrets, directory: directory,
            sleep: MentionsEngineTests.fastSleep, now: { clock.now }, bootHold: { await gate.wait() }
        )
        let clear = Task { await second.engine.clearCommentMentions() }
        await gate.open()
        #expect(await clear.value, "the rows went")
        let left = try? await second.engine.store?.read { db in try db.int("SELECT count(*) FROM comment_retraction", []) }
        #expect(left == 0, "none survives the Clear")
        await stop([second])
        await second.engine.store?.close()

        // A launch whose store would not open: its files stay, so the Clear failed.
        for name in ["messages.sqlite-wal", "messages.sqlite-shm"] { try? FileManager.default.removeItem(at: directory.appending(path: name)) }
        try Data(repeating: 0x5A, count: 4096).write(to: directory.appending(path: "messages.sqlite"))
        let third = await TestDevice.make(
            transport: server, baseURL: Pair.base, secret: "x", secrets: secrets, directory: directory,
            sleep: MentionsEngineTests.fastSleep, now: { clock.now }
        )
        #expect(await third.engine.clearCommentMentions() == false)
        #expect(await third.engine.store == nil)
        await stop([third])
    }


    /// Review C1 item 9: an unsend that failed (here its outbox write) still marked the
    /// take-back done, and no run tried it again. It stays owed until every card has its unsend.
    @Test func test52g2_c1_9_aFailedUnsendKeepsTheTakeBackOwed() async throws {
        let (ana, friends, _, id) = try await delivered()
        let ben = friends[0]
        // The card has its `seq`: its unsend is an outbox row.
        try await eventually("the card left ana's outbox") { await ana.probe.unsent == 0 }
        try await ana.failWrites(.insert, on: "outbox")
        #expect(await ana.engine.deleteComment(id, host: Self.host, tappedAt: tapped(clock.now)) == .deleted)
        #expect(await retraction(ana, id)?.phase == 1)
        #expect(await unsendsDone(ana, id) == 0)
        // No unsend could be queued (every outbox write fails): Ben keeps the card for now.
        #expect(await mentionCards(ben.device, in: ben.dm).count == 1)
        // Writes work again: the next run takes the card back, once.
        try await ana.healWrites(.insert, on: "outbox")
        await ana.engine.commentMentionsUpkeep()
        #expect(await unsendsDone(ana, id) == 1)
        try await eventually("ben's card is taken back") { await unsentCount(ben.device, in: ben.dm) == 1 }
        await stop([ana, ben.device])
    }

    /// Codex code round 40, item 1: a late card's pass reopened the take-back and its unsend
    /// failed, then an older pass, which had read the cards before the late one arrived, marked
    /// it done in the store. The late card stays owed in memory, and a run takes it back.
    @Test func test52g5_c40_1_anOlderPassMarkingDoneLeavesTheLateCardOwed() async throws {
        let (ana, friends, _, id) = try await delivered()
        let ben = friends[0]
        try await eventually("the card left ana's outbox") { await ana.probe.unsent == 0 }
        try await ana.failWrites(.insert, on: "outbox")
        #expect(await ana.engine.deleteComment(id, host: Self.host, tappedAt: tapped(clock.now)) == .deleted)
        #expect(await unsendsDone(ana, id) == 0)
        // The late card's pass: it reopens the take-back, and its unsend fails.
        await ana.engine.takeBackLateMentionCards()
        // The older pass, which read the cards first, marks the take-back done after it.
        let store = try #require(await ana.engine.store)
        let key = id.uuidString.lowercased()
        try await store.write { db in try db.execute(sql: "UPDATE comment_retraction SET unsends_done = 1 WHERE comment_id = ?", arguments: [key]) }
        #expect(await ana.engine.commentLateTakeBackOwed, "owed in memory whatever the store says")
        #expect(await mentionCards(ben.device, in: ben.dm).count == 1)
        try await ana.healWrites(.insert, on: "outbox")
        await ana.engine.commentMentionsUpkeep()
        try await eventually("ben's card is taken back") { await unsentCount(ben.device, in: ben.dm) == 1 }
        #expect(await !ana.engine.commentLateTakeBackOwed)
        await stop([ana, ben.device])
    }

    /// Codex code round 41: two take-back passes overlapped, and an older one's outcome cleared
    /// what a newer one owed. Passes now run one at a time: a scan asked while one holds after
    /// reading the cards never runs beside it, but after it, and the card is taken back once.
    @Test func test52g6_c41_takeBackPassesNeverOverlap() async throws {
        let (ana, friends, _, id) = try await delivered()
        let ben = friends[0]
        try await eventually("the card left ana's outbox") { await ana.probe.unsent == 0 }
        try await ana.failWrites(.insert, on: "outbox")
        #expect(await ana.engine.deleteComment(id, host: Self.host, tappedAt: tapped(clock.now)) == .deleted)
        #expect(await unsendsDone(ana, id) == 0)
        try await ana.healWrites(.insert, on: "outbox")
        let passes = PassCounter()
        await ana.engine.setCommentTakeBackAfterRead { await passes.enter() }
        let engine = ana.engine
        let first = Task { await engine.takeBackLateMentionCards() }
        try await eventually("the first pass holds after reading the cards") { await passes.inside == 1 }
        // A second scan while the first holds: it does not run beside it.
        await engine.takeBackLateMentionCards()
        #expect(await passes.inside == 1)
        #expect(await passes.most == 1, "never two passes at once")
        await passes.release()
        await first.value
        #expect(await passes.most == 1)
        try await eventually("ben's card is taken back") { await unsentCount(ben.device, in: ben.dm) == 1 }
        #expect(await unsendsDone(ana, id) == 1)
        #expect(await !ana.engine.commentLateTakeBackOwed)
        await ana.engine.setCommentTakeBackAfterRead(nil)
        await stop([ana, ben.device])
    }

    /// Counts the take-back passes inside their hold, and the most at once; the first holds
    /// until released.
    actor PassCounter {
        private(set) var inside = 0
        private(set) var most = 0
        private var held = true
        private var waiters: [CheckedContinuation<Void, Never>] = []

        func enter() async {
            inside += 1
            most = max(most, inside)
            if held { await withCheckedContinuation { waiters.append($0) } }
            inside -= 1
        }

        func release() {
            held = false
            waiters.forEach { $0.resume() }
            waiters = []
        }
    }

    /// Ends a test that armed the upkeep: Ana stops first, so the wait it ends runs nothing.
    private func finish(_ ticker: Ticker, _ devices: [TestDevice]) async {
        await stop(devices)
        await ticker.openAll()
    }

    /// Review C4, class A: an unsend whose write failed left the take-back owed with no upkeep
    /// armed, so the card stayed with Ben until a reconnect (his 24 hours for the unsend could
    /// run out meanwhile). The scheduler alone takes it back once writes work again: no
    /// reconnect, no upkeep run by hand.
    @Test func test52g3_c4_aFailedUnsendIsTriedAgainByTheSchedulerAlone() async throws {
        let ticker = Ticker()
        let (ana, friends, _, id) = try await delivered(anaWaits: Self.upkeepWaits(ticker))
        let ben = friends[0]
        try await eventually("the card left ana's outbox") { await ana.probe.unsent == 0 }
        // The connect's upkeep found nothing owed; from now on the scheduler runs it.
        await ana.engine.setCommentUpkeepEvery(Self.every)
        try await ana.failWrites(.insert, on: "outbox")
        #expect(await ana.engine.deleteComment(id, host: Self.host, tappedAt: tapped(clock.now)) == .deleted)
        #expect(await unsendsDone(ana, id) == 0)
        try await eventually("the upkeep is armed") { await ticker.armed >= 1 }
        try await ana.healWrites(.insert, on: "outbox")
        await ticker.tick()
        try await eventually("the take-back is done") { await unsendsDone(ana, id) == 1 }
        try await eventually("ben's card is taken back") { await unsentCount(ben.device, in: ben.dm) == 1 }
        await finish(ticker, [ana, ben.device])
    }

    /// Review C4, class A: the first DELETE succeeded but its confirmation could not be stored,
    /// and nothing armed the upkeep. The scheduler alone sends it again (a `204` again) and takes
    /// the card back.
    @Test func test52g4_c4_aConfirmationThatFailedToStoreIsFinishedByTheSchedulerAlone() async throws {
        let ticker = Ticker()
        let (ana, friends, remote, id) = try await delivered(anaWaits: Self.upkeepWaits(ticker))
        let ben = friends[0]
        await ana.engine.setCommentUpkeepEvery(Self.every)
        let gate = Gate()
        remote.deleteGate = gate
        let engine = ana.engine, tap = tapped(clock.now)
        let delete = Task { await engine.deleteComment(id, host: Self.host, tappedAt: tap) }
        try await eventually("the DELETE is in flight") { remote.count("delete") == 1 }
        // The server deletes the comment; the phone cannot store that.
        try await ana.failWrites(.update, on: "comment_retraction")
        await gate.open()
        #expect(await delete.value == .deleted)
        #expect(await retraction(ana, id)?.phase == 0)
        #expect(await states(ana, id) == [ben.id: .queued])
        try await eventually("the upkeep is armed") { await ticker.armed >= 1 }
        try await ana.healWrites(.update, on: "comment_retraction")
        await ticker.tick()
        try await eventually("ben's card is taken back") { await unsentCount(ben.device, in: ben.dm) == 1 }
        #expect(await retraction(ana, id)?.phase == 1)
        #expect(await states(ana, id) == [ben.id: .unsent])
        #expect(remote.count("delete") == 2)
        await finish(ticker, [ana, ben.device])
    }

    /// Review C4, class A: a first DELETE that never left ends its row; when that end cannot be
    /// stored, the row is still `deleting`, so the Delete is reported pending (never "Couldn't
    /// delete." while the upkeep is about to send it again), and the scheduler alone sends it.
    @Test func test52b4_c4_aRowThatCouldNotEndStaysPendingAndTheSchedulerSendsIt() async throws {
        let ticker = Ticker()
        let (ana, friends, remote, id) = try await delivered(anaWaits: Self.upkeepWaits(ticker))
        let ben = friends[0]
        await ana.engine.setCommentUpkeepEvery(Self.every)
        remote.script(deletes: [.notSent])
        let gate = Gate()
        remote.deleteGate = gate
        let engine = ana.engine, tap = tapped(clock.now)
        let delete = Task { await engine.deleteComment(id, host: Self.host, tappedAt: tap) }
        try await eventually("the DELETE is on its way") { remote.count("delete") == 1 }
        try await ana.failWrites(.delete, on: "comment_retraction")
        await gate.open()
        #expect(await delete.value == .pending)
        #expect(await retraction(ana, id)?.phase == 0)
        try await eventually("the upkeep is armed") { await ticker.armed >= 1 }
        try await ana.healWrites(.delete, on: "comment_retraction")
        await ticker.tick()
        try await eventually("ben's card is taken back") { await unsentCount(ben.device, in: ben.dm) == 1 }
        #expect(remote.count("delete") == 2)
        await finish(ticker, [ana, ben.device])
    }

    /// Review C4, class A: a post answered `201` whose card could not be put in the outbox left
    /// its row `waiting` with no upkeep armed. The scheduler alone reads the comment and sends
    /// the card once writes work again.
    @Test func test13b_c4_aCardWhoseEnqueueFailedIsSentByTheSchedulerAlone() async throws {
        let ticker = Ticker()
        let (ana, friends, remote) = try await scene(anaWaits: Self.upkeepWaits(ticker))
        let ben = friends[0]
        await ana.engine.setCommentUpkeepEvery(Self.every)
        let id = newComment()
        let stored = comment(id, by: await ana.accountID, mentioning: [ben.id])
        remote.keep(stored)
        try await ana.failWrites(.insert, on: "outbox")
        let posted = await post(ana, draft(id, friends)) { .success(stored) }
        #expect((try? posted.get()) != nil)
        #expect(await states(ana, id) == [ben.id: .waiting])
        try await eventually("the upkeep is armed") { await ticker.armed >= 1 }
        try await ana.healWrites(.insert, on: "outbox")
        await ticker.tick()
        try await eventually("ben has the card") { await mentionCards(ben.device, in: ben.dm).count == 1 }
        #expect(await states(ana, id) == [ben.id: .queued])
        await finish(ticker, [ana, ben.device])
    }

    @Test func test52g_killedInConfirmedBeforeTheUnsendsRunsThemWithoutASecondDelete() async throws {
        let (ana, friends, remote, id) = try await delivered()
        let ben = friends[0]
        let key = id.uuidString.lowercased(), tap = Int64(clock.now)
        let store = try #require(await ana.engine.store)
        try await store.write { db in
            try db.execute(
                sql: "INSERT INTO comment_retraction (comment_id, host, tapped_at, phase) VALUES (?, ?, ?, 1)", arguments: [key, Self.host, tap]
            )
        }
        await ana.engine.commentMentionsUpkeep()
        #expect(remote.count("delete") == 0)
        try await eventually("ben's card is taken back") { await unsentCount(ben.device, in: ben.dm) == 1 }
        await stop([ana, ben.device])
    }

    @Test func test53_aDeleteAfterTwoMinutesTakesNothingBack() async throws {
        let (ana, friends, remote, id) = try await delivered()
        let ben = friends[0]
        clock.advance(FixedChoices.commentMentionDeleteWindow + 1)
        #expect(await ana.engine.deleteComment(id, host: Self.host, tappedAt: tapped(clock.now)) == .outsideWindow)
        #expect(remote.count("delete") == 0)
        #expect(await retraction(ana, id) == nil)
        try await settled(ana, ben)
        #expect(await mentionCards(ben.device, in: ben.dm).count == 1)
        await stop([ana, ben.device])
    }

    // MARK: The account's data

    @Test func test46_test52h_signOutAndClearHistoryEndEveryRow() async throws {
        let (ana, friends, remote, id) = try await delivered()
        remote.script(deletes: [.unknown])
        #expect(await ana.engine.deleteComment(id, host: Self.host, tappedAt: tapped(clock.now)) == .pending)
        let waiting = newComment()
        await post(ana, draft(waiting, friends)) { .failure(.offline) }
        // Clear History and Data.
        await ana.engine.clearCommentMentions()
        #expect(await states(ana, id).isEmpty)
        #expect(await states(ana, waiting).isEmpty)
        #expect(await retraction(ana, id) == nil)
        // Sign Out: the store goes with everything in it.
        await post(ana, draft(waiting, friends)) { .failure(.offline) }
        #expect(await states(ana, waiting).count == 1)
        try await ana.engine.signOut()
        #expect(await ana.engine.store == nil)
        #expect(await ana.engine.commentDeletesInFlight.isEmpty)
        #expect(await ana.engine.commentPostsInFlight.isEmpty)
        await stop([ana, friends[0].device])
    }

    /// Codex round 46, item 1: an incoming unsend bumps the conversation's `messageChangeCount`
    /// as soon as the row commits, before the queue acknowledgement completes, so a waiting
    /// mention tap cannot open the unsent card's page.
    @Test func aChangeCountMovesWhenAnUnsendIsWrittenNotWhenItIsAcknowledged() async throws {
        let (ana, friends, remote) = try await scene()
        let ben = friends[0]
        let service = await MainActor.run { MessagesService(backend: ben.device.engine) }
        let thread = await MainActor.run { service.thread(for: ben.dm) }
        try await eventually("ben's thread loaded") {
            await MainActor.run { thread.isLoaded && service.conversations.contains { $0.id == ben.dm } }
        }
        let id = newComment()
        let stored = comment(id, by: await ana.accountID, mentioning: [ben.id])
        remote.keep(stored)
        await post(ana, draft(id, friends)) { .success(stored) }
        try await eventually("ana has the card") { await cards(ana, in: ben.dm).first?.id != nil }
        let cardID = try #require(await cards(ana, in: ben.dm).first?.id)
        // Wait until the card's batch finished acknowledging and `.messagesChanged` reloaded the
        // thread, so nothing from the card's delivery can bump the count afterwards.
        try await eventually("ben's thread has the card") {
            await MainActor.run { thread.messages.contains { $0.id == cardID } }
        }
        try await eventually("queues acked before unsend") {
            let benQueued = await server.queuedEnvelopes("ben")
            let anaQueued = await server.queuedEnvelopes("ana")
            return benQueued == 0 && anaQueued == 0
        }
        let before = await MainActor.run { service.messageChangeCount(for: ben.dm) }
        await server.holdAnswers("/v1/queue/ack")
        do {
            try await ana.engine.unsend(messageID: cardID, conversationID: ben.dm)
            try await eventually("ben committed the unsend and blocked on ack") {
                let unsent = await unsentCount(ben.device, in: ben.dm)
                let waiting = await server.answersWaiting("/v1/queue/ack")
                return unsent == 1 && waiting >= 1
            }
            try await eventually("change count moved while ack is held", seconds: 5) {
                await MainActor.run { service.messageChangeCount(for: ben.dm) > before }
            }
            #expect(await server.answersWaiting("/v1/queue/ack") >= 1, "the change count moved before the ack returned")
            let afterCommit = await MainActor.run { service.messageChangeCount(for: ben.dm) }
            await server.releaseAnswers("/v1/queue/ack")
            try await eventually("messagesChanged bumps again and reloads") {
                await MainActor.run {
                    service.messageChangeCount(for: ben.dm) > afterCommit
                        && thread.messages.contains { item in
                            guard item.id == cardID else { return false }
                            if case .unsent = item.content { return true }
                            return false
                        }
                }
            }
            await stop([ana, ben.device])
        } catch {
            await server.releaseAnswers("/v1/queue/ack")
            await stop([ana, ben.device])
            throw error
        }
    }

    /// Codex round 47, item 1: an incoming unsend bumps the conversation's `messageChangeCount`
    /// right after its transaction commits, before post-commit async work or the rest of the
    /// batch finishes, so a waiting mention tap cannot open the retracted card's page during
    /// that wait.
    @Test func aChangeCountMovesWhenAnUnsendCommitsBeforeTheBatchEnds() async throws {
        let (ana, friends, remote) = try await scene()
        let ben = friends[0]
        let service = await MainActor.run { MessagesService(backend: ben.device.engine) }
        let thread = await MainActor.run { service.thread(for: ben.dm) }
        try await eventually("ben's thread loaded") {
            await MainActor.run { thread.isLoaded && service.conversations.contains { $0.id == ben.dm } }
        }
        let id = newComment()
        let stored = comment(id, by: await ana.accountID, mentioning: [ben.id])
        remote.keep(stored)
        await post(ana, draft(id, friends)) { .success(stored) }
        try await eventually("ana has the card") { await cards(ana, in: ben.dm).first?.id != nil }
        let cardID = try #require(await cards(ana, in: ben.dm).first?.id)
        try await eventually("ben's thread has the card") {
            await MainActor.run { thread.messages.contains { $0.id == cardID } }
        }
        try await eventually("queues acked before unsend") {
            let benQueued = await server.queuedEnvelopes("ben")
            let anaQueued = await server.queuedEnvelopes("ana")
            return benQueued == 0 && anaQueued == 0
        }
        let before = await MainActor.run { service.messageChangeCount(for: ben.dm) }
        let committed = Gate(), release = Gate()
        let benEngine = ben.device.engine
        let benDevice = ben.device
        let dm = ben.dm
        await benEngine.setApplyAfterCommit {
            guard await benDevice.texts(in: dm).contains("<unsent>") else { return }
            await benEngine.setApplyAfterCommit(nil)
            await committed.open()
            await release.wait()
        }
        do {
            try await ana.engine.unsend(messageID: cardID, conversationID: ben.dm)
            await committed.wait()
            #expect(await unsentCount(ben.device, in: ben.dm) == 1, "the unsend transaction committed")
            try await eventually("change count moved while apply is held before batch ends", seconds: 5) {
                await MainActor.run { service.messageChangeCount(for: ben.dm) > before }
            }
            #expect(await server.queuedEnvelopes("ben") >= 1, "the batch has not finished or acknowledged yet")
            await release.open()
            try await eventually("the batch finishes and reloads the thread") {
                await MainActor.run {
                    thread.messages.contains { item in
                        guard item.id == cardID else { return false }
                        if case .unsent = item.content { return true }
                        return false
                    }
                }
            }
            await stop([ana, ben.device])
        } catch {
            await benEngine.setApplyAfterCommit(nil)
            await release.open()
            await stop([ana, ben.device])
            throw error
        }
    }

    /// Independent round 44, item 3: a post whose answer was lost is reconciled and delivers its
    /// card; after 24 hours `pruneCommentMentions` removes the `queued` row; a very late retry
    /// with the same comment id skips inserting a new row because this device already holds the
    /// outgoing mention card in that DM, so no second card is queued.
    @Test func row_i44_3_aRetryAfterPruneSendsNoSecondCard() async throws {
        let (ana, friends, remote) = try await scene()
        let ben = friends[0]
        let id = newComment()
        let stored = comment(id, by: await ana.accountID, mentioning: [ben.id])
        remote.keep(stored)

        await post(ana, draft(id, friends)) { .failure(.offline) }
        #expect(await states(ana, id) == [ben.id: .waiting])

        await ana.engine.reconcileCommentMentions()
        #expect(await states(ana, id) == [ben.id: .queued])
        try await eventually("ben has the first card") { await mentionCards(ben.device, in: ben.dm).count == 1 }
        #expect(await mentionCards(ana, in: ben.dm).count == 1)

        clock.advance(FixedChoices.commentMentionWindow + 1)
        await ana.engine.pruneCommentMentions()
        #expect(await states(ana, id).isEmpty, "the queued row was pruned past 24 hours")

        let retry = await post(ana, draft(id, friends)) { .success(stored) }
        #expect((try? retry.get())?.id == id)
        #expect(await states(ana, id).isEmpty, "freeze skipped the recipient whose card is already in the DM")
        try await settled(ana, ben)
        #expect(await mentionCards(ana, in: ben.dm).count == 1, "no second card queued")
        #expect(await mentionCards(ben.device, in: ben.dm).count == 1, "no second card delivered")
        await stop([ana, ben.device])
    }

    /// Codex round 48, item 1: history passes that unsend or delete a message emit
    /// `.messagesCommitted` right after their store write commits, so `messageChangeCount` moves
    /// before post-commit async work or `publishHistory` finishes.
    @Test func aHistoryUnsendMovesTheChangeCountAtCommit() async throws {
        let (ana, friends, remote) = try await scene()
        let ben = friends[0]
        let service = await MainActor.run { MessagesService(backend: ben.device.engine) }
        let thread = await MainActor.run { service.thread(for: ben.dm) }
        try await eventually("ben's thread loaded") {
            await MainActor.run { thread.isLoaded && service.conversations.contains { $0.id == ben.dm } }
        }
        let id = newComment()
        let stored = comment(id, by: await ana.accountID, mentioning: [ben.id])
        remote.keep(stored)
        await post(ana, draft(id, friends)) { .success(stored) }
        try await eventually("ana has the card") { await cards(ana, in: ben.dm).first?.id != nil }
        let cardID = try #require(await cards(ana, in: ben.dm).first?.id)
        try await eventually("ben's thread has the card") {
            await MainActor.run { thread.messages.contains { $0.id == cardID } }
        }
        try await eventually("queues acked before history unsend") {
            let benQueued = await server.queuedEnvelopes("ben")
            let anaQueued = await server.queuedEnvelopes("ana")
            return benQueued == 0 && anaQueued == 0
        }
        let benEngine = ben.device.engine
        await benEngine.flushHistory()
        await benEngine.readHistory()

        let conversation = try #require(ID16(uuidString: ben.dm))
        let author = try #require(ID16(uuidString: await ana.accountID))
        let client = try #require(ID16(uuidString: cardID))
        let keys = try #require(await benEngine.accountDataKeys())
        let unsentRecord = try keys.sealRecord(.unsent(.init(
            conversation: conversation, seq: 1, at: clock.now, author: author, client: client
        )))
        await server.restoreHistory("ben", [(unsentRecord.id, unsentRecord.blob)])

        let beforeUnsend = await MainActor.run { service.messageChangeCount(for: ben.dm) }
        let unsendCommitted = Gate(), unsendRelease = Gate()
        let deleteCommitted = Gate(), deleteRelease = Gate()
        await benEngine.setApplyAfterCommit {
            await benEngine.setApplyAfterCommit(nil)
            await unsendCommitted.open()
            await unsendRelease.wait()
        }
        do {
            let unsendPass = Task { await benEngine.readHistory() }
            await unsendCommitted.wait()
            #expect(await unsentCount(ben.device, in: ben.dm) == 1, "the history unsend committed")
            try await eventually("change count moved while history unsend is held at commit", seconds: 5) {
                await MainActor.run { service.messageChangeCount(for: ben.dm) > beforeUnsend }
            }
            await unsendRelease.open()
            _ = await unsendPass.value
            try await eventually("ben's thread reloads the unsent card") {
                await MainActor.run {
                    thread.messages.contains { item in
                        guard item.id == cardID else { return false }
                        if case .unsent = item.content { return true }
                        return false
                    }
                }
            }
            await benEngine.flushHistory()

            let deletedRecord = try keys.sealRecord(.deleted(.init(
                conversation: conversation, seq: 1, at: clock.now, author: author, client: client
            )))
            await server.restoreHistory("ben", [(deletedRecord.id, deletedRecord.blob)])
            let beforeDelete = await MainActor.run { service.messageChangeCount(for: ben.dm) }
            await benEngine.setApplyAfterCommit {
                await benEngine.setApplyAfterCommit(nil)
                await deleteCommitted.open()
                await deleteRelease.wait()
            }
            let deletePass = Task { await benEngine.readHistory() }
            await deleteCommitted.wait()
            try await eventually("change count moved while history delete is held at commit", seconds: 5) {
                await MainActor.run { service.messageChangeCount(for: ben.dm) > beforeDelete }
            }
            await deleteRelease.open()
            _ = await deletePass.value
            try await eventually("ben's thread drops the deleted card") {
                await MainActor.run { !thread.messages.contains { $0.id == cardID } }
            }
            await stop([ana, ben.device])
        } catch {
            await benEngine.setApplyAfterCommit(nil)
            await unsendRelease.open()
            await deleteRelease.open()
            await stop([ana, ben.device])
            throw error
        }
    }

    /// Independent round 45, item 2: a successful Remove My Name (such as from Passport) publishes
    /// the `(commentID, accountID)` pair through `MessagesService` so every open comment sheet can
    /// drop the mention without waiting for a reload.
    @Test func row_i45_2_removeMyNamePublishesThePairToOpenReaders() async throws {
        let (ana, friends, remote) = try await scene()
        let ben = friends[0]
        await ben.device.engine.setCommentsRemote(remote)
        let service = await MainActor.run { MessagesService(backend: ben.device.engine) }
        try await eventually("ben's service is ready") {
            await MainActor.run { service.account.isReady }
        }
        let id = newComment()
        let reader1 = await MainActor.run { service.beginReadingCommentNameRemovals() }
        let reader2 = await MainActor.run { service.beginReadingCommentNameRemovals() }
        let before = await MainActor.run { service.commentNameRemovalCount }
        try await service.removeMyName(fromComment: id, as: ben.id)
        try await eventually("removal published to service") {
            await MainActor.run { service.commentNameRemovalCount > before }
        }
        let expected = [CommentNameRemoval(commentID: id, accountID: ben.id.lowercased())]
        let seen1 = await MainActor.run { service.readCommentNameRemovals(reader1) }
        let seen2 = await MainActor.run { service.readCommentNameRemovals(reader2) }
        let empty1 = await MainActor.run { service.readCommentNameRemovals(reader1) }
        #expect(seen1 == expected)
        #expect(seen2 == expected, "each open sheet reads its own copy")
        #expect(empty1.isEmpty, "reading advances only that reader's cursor")
        await MainActor.run {
            service.endReadingCommentNameRemovals(reader1)
            service.endReadingCommentNameRemovals(reader2)
        }
        await stop([ana, ben.device])
    }

    /// Codex round 49, item 2: a confirmed Delete publishes through `MessagesService`'s
    /// confirmation reader once to each open reader (including readers begun before the Delete),
    /// skips readers opened afterwards, and prunes once every reader has read it.
    @Test func row_c49_2_confirmedDeleteDeliversOnceToEachOpenReader() async throws {
        let (ana, friends, remote) = try await scene()
        let ben = friends[0]
        let service = await MainActor.run { MessagesService(backend: ana.engine) }
        try await eventually("ana's service is ready") {
            await MainActor.run { service.account.isReady }
        }
        // Reader 1 begins before the comment is even posted or deleted.
        let reader1 = await MainActor.run { service.beginReadingCommentDeleteConfirmations() }

        let id = newComment()
        let anaID = await ana.accountID
        let stored = comment(id, by: anaID, mentioning: [ben.id])
        remote.keep(stored)
        await post(ana, draft(id, friends)) { .success(stored) }
        try await eventually("ana has the card") { await cards(ana, in: ben.dm).count == 1 }

        // Reader 2 also begins before the confirmation arrives.
        let reader2 = await MainActor.run { service.beginReadingCommentDeleteConfirmations() }
        let before = await MainActor.run { service.commentDeleteConfirmCount }
        let outcome = await service.deleteComment(id, host: Self.host, tappedAt: tapped(clock.now), as: anaID)
        #expect(outcome == .deleted)
        try await eventually("confirmation published to service") {
            await MainActor.run { service.commentDeleteConfirmCount > before }
        }

        // Reader 3 opens after the confirmation: it must not see earlier confirmations.
        let reader3 = await MainActor.run { service.beginReadingCommentDeleteConfirmations() }
        let seen1 = await MainActor.run { service.readCommentDeleteConfirmations(reader1) }
        let again1 = await MainActor.run { service.readCommentDeleteConfirmations(reader1) }
        let keptForReader2 = await MainActor.run { service.commentDeleteConfirms.count }
        let seen2 = await MainActor.run { service.readCommentDeleteConfirmations(reader2) }
        let again2 = await MainActor.run { service.readCommentDeleteConfirmations(reader2) }
        let seen3 = await MainActor.run { service.readCommentDeleteConfirmations(reader3) }
        let pruned = await MainActor.run { service.commentDeleteConfirms.isEmpty }
        #expect(seen1 == [id], "reader begun before the confirmation receives it")
        #expect(again1.isEmpty, "delivered once per reader")
        #expect(keptForReader2 == 1, "kept until every open reader has read it")
        #expect(seen2 == [id], "each open reader gets its own copy")
        #expect(again2.isEmpty)
        #expect(seen3.isEmpty, "reader begun after confirmation does not see earlier events")
        #expect(pruned, "pruned once all readers have read it")

        await MainActor.run {
            service.endReadingCommentDeleteConfirmations(reader1)
            service.endReadingCommentDeleteConfirmations(reader2)
            service.endReadingCommentDeleteConfirmations(reader3)
        }
        #expect(await MainActor.run { service.commentDeleteConfirmReaders.isEmpty })
        await stop([ana, ben.device])
    }

    /// Codex round 49, item 4: a local Delete for Me emits `.messagesCommitted` right after its
    /// local deletion commits, so `messageChangeCount` moves before attachment cleanup or
    /// `publishAll` finishes.
    @Test func aDeleteForMeMovesTheChangeCountAtCommit() async throws {
        let (ana, friends, remote) = try await scene()
        let ben = friends[0]
        let service = await MainActor.run { MessagesService(backend: ben.device.engine) }
        let thread = await MainActor.run { service.thread(for: ben.dm) }
        try await eventually("ben's thread loaded") {
            await MainActor.run { thread.isLoaded && service.conversations.contains { $0.id == ben.dm } }
        }
        let id = newComment()
        let stored = comment(id, by: await ana.accountID, mentioning: [ben.id])
        remote.keep(stored)
        await post(ana, draft(id, friends)) { .success(stored) }
        try await eventually("ana has the card") { await cards(ana, in: ben.dm).first?.id != nil }
        let cardID = try #require(await cards(ana, in: ben.dm).first?.id)
        try await eventually("ben's thread has the card") {
            await MainActor.run { thread.messages.contains { $0.id == cardID } }
        }

        let benEngine = ben.device.engine
        let before = await MainActor.run { service.messageChangeCount(for: ben.dm) }
        let committed = Gate(), release = Gate()
        await benEngine.setApplyAfterCommit {
            await benEngine.setApplyAfterCommit(nil)
            await committed.open()
            await release.wait()
        }
        do {
            let deletion = Task { await benEngine.deleteLocally(messageID: cardID, conversationID: ben.dm) }
            await committed.wait()
            try await eventually("change count moved while Delete for Me is held at commit", seconds: 5) {
                await MainActor.run { service.messageChangeCount(for: ben.dm) > before }
            }
            await release.open()
            await deletion.value
            try await eventually("ben's thread drops the deleted card") {
                await MainActor.run { !thread.messages.contains { $0.id == cardID } }
            }
            await stop([ana, ben.device])
        } catch {
            await benEngine.setApplyAfterCommit(nil)
            await release.open()
            await stop([ana, ben.device])
            throw error
        }
    }

    /// Codex round 50, item 1: a remote block row emits `.messagesCommitted` for the blocked
    /// sender's DM right after the block commits, before any suspension or `publishAll`, so a
    /// waiting mention tap cannot open the blocked sender's page.
    @Test func aRemoteBlockMovesTheDMsChangeCountAtCommit() async throws {
        let (ana, friends, remote) = try await scene()
        let ben = friends[0]
        let anaID = await ana.accountID
        let ben2Secrets = InMemorySecretStore()
        let benAccount = try #require(ID16(uuidString: ben.id))
        try ben2Secrets.store(try #require(try ben.device.secrets.accountKey(benAccount)), account: benAccount)
        let clock = clock
        let ben2 = await TestDevice.make(
            transport: server, baseURL: Pair.base, secret: "x", secrets: ben2Secrets,
            sleep: MentionsEngineTests.fastSleep, now: { clock.now }
        )
        try await ben2.engine.signInForDevelopment(name: "ben")
        try await eventually("ben2 ready") { await ben2.probe.account.isReady }
        await ben2.engine.setActive(true)
        try await eventually("ben2 connected with DM") {
            let connected = await ben2.probe.connection == .connected
            let hasDM = await ben2.probe.conversations.contains { $0.id == ben.dm }
            return connected && hasDM
        }

        let service = await MainActor.run { MessagesService(backend: ben.device.engine) }
        let thread = await MainActor.run { service.thread(for: ben.dm) }
        try await eventually("ben's thread loaded") {
            await MainActor.run { thread.isLoaded && service.conversations.contains { $0.id == ben.dm } }
        }
        let id = newComment()
        let stored = comment(id, by: anaID, mentioning: [ben.id])
        remote.keep(stored)
        await post(ana, draft(id, friends)) { .success(stored) }
        try await eventually("ana has the card") { await cards(ana, in: ben.dm).first?.id != nil }
        let cardID = try #require(await cards(ana, in: ben.dm).first?.id)
        try await eventually("ben's thread has the card") {
            await MainActor.run { thread.messages.contains { $0.id == cardID } }
        }
        try await eventually("queues acked before remote block") {
            let benQueued = await server.queuedEnvelopes("ben")
            let anaQueued = await server.queuedEnvelopes("ana")
            return benQueued == 0 && anaQueued == 0
        }
        let tap = CommentMentionTap(accountID: ben.id, conversationID: ben.dm, messageID: cardID, host: Self.host, comment: id)
        #expect(await ben.device.engine.commentMentionTarget(for: tap) != nil)

        let benEngine = ben.device.engine
        let benStore = try #require(await benEngine.store)
        let before = await MainActor.run { service.messageChangeCount(for: ben.dm) }
        let committed = Gate(), release = Gate()
        await benEngine.setApplyAfterCommit {
            let blocked = (try? await benStore.read { db in
                try db.int("SELECT 1 FROM block WHERE account_id = ?", [anaID]) != nil
            }) ?? false
            guard blocked else { return }
            await benEngine.setApplyAfterCommit(nil)
            await committed.open()
            await release.wait()
        }
        do {
            try await ben2.engine.setBlocked(true, accountID: anaID)
            await committed.wait()
            #expect(await benEngine.commentMentionTarget(for: tap) == nil, "the block row committed before any suspension")
            try await eventually("change count moved while remote block is held at commit", seconds: 5) {
                await MainActor.run { service.messageChangeCount(for: ben.dm) > before }
            }
            #expect(await MainActor.run { !service.blockedAccountIDs.contains(anaID) }, "publishAll has not run yet")
            await release.open()
            try await eventually("publishAll updates blockedAccountIDs") {
                await MainActor.run { service.blockedAccountIDs.contains(anaID) }
            }
            await stop([ana, ben.device, ben2])
        } catch {
            await benEngine.setApplyAfterCommit(nil)
            await release.open()
            await stop([ana, ben.device, ben2])
            throw error
        }
    }

    /// Codex round 53, item 3: Clear History and Data discarding pending deletes publishes an
    /// explicit cancellation to every open reader so open sheets release local hiding and re-read.
    @Test func row_c53_3_clearHistoryPublishesCancelledPendingDeletesToOpenReaders() async throws {
        let (ana, friends, remote, id) = try await delivered()
        let service = await MainActor.run { MessagesService(backend: ana.engine) }
        try await eventually("ana's service is ready") {
            await MainActor.run { service.account.isReady }
        }
        let reader1 = await MainActor.run { service.beginReadingCommentDeleteCancellations() }
        let reader2 = await MainActor.run { service.beginReadingCommentDeleteCancellations() }

        remote.script(deletes: [.unknown])
        #expect(await ana.engine.deleteComment(id, host: Self.host, tappedAt: tapped(clock.now)) == .pending)
        try await eventually("delete is pending") {
            await MainActor.run { service.commentsDeleting.contains(id) }
        }

        // A failed Clear publishes no cancellation and keeps the retraction pending.
        let before = await MainActor.run { service.commentDeleteCancelCount }
        try await ana.failWrites(.delete, on: "comment_retraction")
        #expect(!(await ana.engine.clearCommentMentions()))
        #expect(await MainActor.run { service.commentDeleteCancelCount == before })
        try await ana.healWrites(.delete, on: "comment_retraction")

        // A successful Clear publishes the discarded id to every open reader and clears pending.
        #expect(await ana.engine.clearCommentMentions())
        try await eventually("cancellation published") {
            await MainActor.run { service.commentDeleteCancelCount > before && service.commentsDeleting.isEmpty }
        }
        let seen1 = await MainActor.run { service.readCommentDeleteCancellations(reader1) }
        let seen2 = await MainActor.run { service.readCommentDeleteCancellations(reader2) }
        let empty1 = await MainActor.run { service.readCommentDeleteCancellations(reader1) }
        let pruned = await MainActor.run { service.commentDeleteCancels.isEmpty }
        #expect(seen1 == [id])
        #expect(seen2 == [id], "each open sheet reads its own copy")
        #expect(empty1.isEmpty)
        #expect(pruned, "pruned once all readers have read it")

        await MainActor.run {
            service.endReadingCommentDeleteCancellations(reader1)
            service.endReadingCommentDeleteCancellations(reader2)
        }
        await stop([ana, friends[0].device])
    }

    /// Sequenced remote for M1: gives each DELETE call its own start/release gates so a test can
    /// replace the session between call 1 and call 2 and deterministically let call 1 complete
    /// while call 2 is in flight.
    actor SequencedDeleteRemote: CommentMentionsRemote {
        private(set) var deleteCalls = 0
        let started1 = Gate()
        let release1 = Gate()
        let started2 = Gate()
        let release2 = Gate()

        func one(host: String, id: UUID) async -> CommentLookup { .notFound }

        func delete(_ id: UUID) async -> CommentDeleteResult {
            deleteCalls += 1
            let call = deleteCalls
            if call == 1 {
                await started1.open()
                await release1.wait()
            } else if call == 2 {
                await started2.open()
                await release2.wait()
            }
            return .deleted
        }

        func mine(_ id: UUID) async -> Bool? { nil }
        func removeMention(_ id: UUID) async -> Result<Void, CommentsError> { .success(()) }
        func names(cursor: String?) async -> Result<CommentNamesPage, CommentsError> {
            .success(CommentNamesPage(rows: [], count: 0))
        }
    }

    /// Transport wrapper for M2 that intercepts `/v1/comments` requests to record their
    /// `Authorization` headers while forwarding all Messages calls to `FakeServer`.
    actor RecordingCommentsTransport: MessagesTransport {
        private let server: FakeServer
        private(set) var commentAuthorizations: [String?] = []

        init(server: FakeServer) {
            self.server = server
        }

        func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            let path = request.url?.path ?? ""
            if path.hasPrefix("/v1/comments") {
                commentAuthorizations.append(request.value(forHTTPHeaderField: "Authorization"))
                let response = HTTPURLResponse(
                    url: request.url!, statusCode: 201, httpVersion: nil, headerFields: ["Content-Type": "application/json"]
                )!
                return (Data("{}".utf8), response)
            }
            return try await server.data(for: request)
        }

        func stream(for request: URLRequest) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, any Error>) {
            try await server.stream(for: request)
        }
    }

    /// Thread-safe box for capturing an error observed inside a `@Sendable` post closure.
    actor ErrorBox {
        private(set) var value: MessagesError?
        func set(_ error: MessagesError) { value = error }
    }

    /// Round 6 M1: `deleteComment` must bind coalescing, task creation, and completion cleanup to
    /// its originating session so a retired delete finishing after session replacement never clears
    /// the successor session's `commentDeletesInFlight` or `commentDeleteTasks`, and a new delete
    /// in the successor session still coalesces onto the successor's in-flight delete.
    @Test(.timeLimit(.minutes(2)))
    func deleteCommentCompletionAfterSessionReplacementNeverTouchesSuccessorBookkeeping() async throws {
        let (ana, friends, _) = try await scene()
        let remote = SequencedDeleteRemote()
        await ana.engine.setCommentsRemote(remote)

        let id = newComment()
        let key = MessagesEngine.commentKey(id)
        let tap = tapped(clock.now)

        // Start delete 1 in session 1 and hold it inside `sendCommentDelete`.
        let session1Key = await ana.engine.currentSessionKey
        let delete1 = Task { await ana.engine.deleteComment(id, host: Self.host, tappedAt: tap) }
        await remote.started1.wait()
        let inFlight1 = await ana.engine.commentDeletesInFlight
        let tasks1 = await ana.engine.commentDeleteTasks
        #expect(inFlight1.contains(key))
        #expect(tasks1[key] != nil)

        // Replace Ana's session with a fresh session for the same account (same store).
        try await within("same-account session replacement during in-flight comment delete") {
            try await ana.engine.signInForDevelopment(name: "ana")
        }
        try await eventually("replacement session ready and connected") {
            let ready = await ana.probe.account.isReady
            let conn = await ana.probe.connection
            return ready && conn == .connected
        }
        let session2Key = await ana.engine.currentSessionKey
        #expect(session2Key != session1Key)

        // Start delete 2 for the same comment id in session 2 and hold it in flight.
        let delete2 = Task { await ana.engine.deleteComment(id, host: Self.host, tappedAt: tap) }
        await remote.started2.wait()
        let inFlight2Before = await ana.engine.commentDeletesInFlight
        let task2Before = await ana.engine.commentDeleteTasks[key]
        #expect(inFlight2Before.contains(key))
        #expect(task2Before?.run == 1)

        // Let the retired session 1 delete complete while session 2's delete is still in flight.
        await remote.release1.open()
        let outcome1 = await delete1.value
        #expect(outcome1 == .notDeleted(.notSignedIn))

        // Session 2's bookkeeping for `key` must be completely untouched.
        let inFlight2After = await ana.engine.commentDeletesInFlight
        let task2After = await ana.engine.commentDeleteTasks[key]
        #expect(inFlight2After.contains(key))
        #expect(task2After?.run == 1)

        // A third tap in session 2 must still coalesce onto delete 2 instead of sending another DELETE.
        let joinsBefore = await ana.engine.commentDeleteJoins
        let delete3 = Task { await ana.engine.deleteComment(id, host: Self.host, tappedAt: tap) }
        try await eventually("delete 3 coalesces onto session 2's in-flight delete") {
            let joins = await ana.engine.commentDeleteJoins
            return joins == joinsBefore + 1
        }
        let callsWhileCoalesced = await remote.deleteCalls
        #expect(callsWhileCoalesced == 2)

        // Release delete 2: both session 2 callers finish cleanly and session 2 bookkeeping empties.
        await remote.release2.open()
        let outcome2 = await delete2.value
        let outcome3 = await delete3.value
        #expect(outcome2 == .deleted)
        #expect(outcome3 == .deleted)
        let inFlightFinal = await ana.engine.commentDeletesInFlight
        let tasksFinal = await ana.engine.commentDeleteTasks
        #expect(inFlightFinal.isEmpty)
        #expect(tasksFinal.isEmpty)

        await stop([ana, friends[0].device])
    }

    /// Round 6 M2: `postComment` must bind its task to the originating session before freezing
    /// reservations and keep that binding through authorization, delivery, and cleanup (including
    /// posts with no store). After a same-store session replacement, retired work never uses the
    /// successor's token and writes nothing under the successor's lease.
    @Test(.timeLimit(.minutes(2)))
    func postCommentAfterSameStoreSessionReplacementNeverUsesSuccessorTokenOrLease() async throws {
        // Part 1: enrolled session with a store and frozen reservations replaced with a new session
        // sharing the exact same `MessagesStore`.
        let recorder = RecordingCommentsTransport(server: server)
        let clock = clock
        let ana = await TestDevice.make(
            transport: recorder, baseURL: Pair.base, secret: "x", sleep: MentionsEngineTests.fastSleep, now: { clock.now }
        )
        try await ana.signUp(name: "ana", handle: "ana")
        await ana.engine.setActive(true)
        try await eventually("ana stream connected") {
            let conn = await ana.probe.connection
            return conn == .connected
        }
        await ana.engine.setCommentUpkeepEvery(nil)

        let benDevice = try await person("ben")
        let benID = await benDevice.accountID
        let benDM = try await ana.engine.openConversation(withAccount: benID)
        try await eventually("ben has DM") {
            let convs = await benDevice.probe.conversations
            return convs.contains { $0.id == benDM }
        }
        let ben = Friend(device: benDevice, id: benID, dm: benDM)

        let anaID = await ana.accountID
        let oldKey = await ana.engine.currentSessionKey
        let oldTokenOpt = await ana.engine.token
        let oldToken = try #require(oldTokenOpt)
        let oldStoreOpt = await ana.engine.store
        let oldStore = try #require(oldStoreOpt)

        let id1 = newComment()
        let id2 = newComment()
        let key1 = MessagesEngine.commentKey(id1)
        let key2 = MessagesEngine.commentKey(id2)
        let stored1 = comment(id1, by: anaID, mentioning: [ben.id])
        let stored2 = comment(id2, by: anaID, mentioning: [ben.id])

        let entered1 = Gate(), release1 = Gate()
        let entered2 = Gate(), release2 = Gate()
        let authError1 = ErrorBox()

        let post1 = Task {
            await ana.engine.postComment(draft(id1, [ben])) {
                await entered1.open()
                await release1.wait()
                var request = URLRequest(url: Pair.base.appending(path: "/v1/comments"))
                request.httpMethod = "POST"
                do {
                    _ = try await ana.engine.authorizedData(for: request)
                    return .success(stored1)
                } catch let error as MessagesError {
                    await authError1.set(error)
                    return .failure(.notSignedIn)
                } catch {
                    return .failure(.server)
                }
            }
        }
        let post2 = Task {
            await ana.engine.postComment(draft(id2, [ben])) {
                await entered2.open()
                await release2.wait()
                return .success(stored2)
            }
        }
        await entered1.wait()
        await entered2.wait()
        let postsBefore = await ana.engine.commentPostsInFlight
        #expect(postsBefore[key1] == 1)
        #expect(postsBefore[key2] == 1)

        // Replace Ana's session while keeping the exact same `MessagesStore`.
        try await within("same-store session replacement during in-flight comment posts") {
            try await ana.engine.signInForDevelopment(name: "ana")
        }
        try await eventually("replacement session ready and connected") {
            let ready = await ana.probe.account.isReady
            let conn = await ana.probe.connection
            return ready && conn == .connected
        }
        let newKey = await ana.engine.currentSessionKey
        let newTokenOpt = await ana.engine.token
        let newToken = try #require(newTokenOpt)
        let newStoreOpt = await ana.engine.store
        let newStore = try #require(newStoreOpt)
        #expect(newKey != oldKey)
        #expect(newToken != oldToken)
        #expect(newStore.base === oldStore.base)

        // Release both retired posts: neither may authorize with `newToken` nor deliver/write
        // under the successor's lease.
        await release1.open()
        await release2.open()
        let result1 = await post1.value
        _ = await post2.value
        let observedAuthError1 = await authError1.value
        let auths1 = await recorder.commentAuthorizations
        if case .failure(.notSignedIn) = result1 {} else { Issue.record("expected .failure(.notSignedIn), got \(result1)") }
        #expect(observedAuthError1 == .notSignedIn)
        #expect(!auths1.contains("Bearer \(newToken)"))
        #expect(auths1.isEmpty)

        // Delivery and cleanup must not touch the successor's store or bookkeeping.
        let states2 = await states(ana, id2)
        let anaCards = await mentionCards(ana, in: ben.dm)
        let benCards = await mentionCards(ben.device, in: ben.dm)
        let postsAfter = await ana.engine.commentPostsInFlight
        #expect(states2 == [ben.id: .waiting])
        #expect(anaCards.isEmpty)
        #expect(benCards.isEmpty)
        #expect(postsAfter.isEmpty)

        await stop([ana, ben.device])

        // Part 2: a post begun under a session with NO store (`store == nil`) must still check its
        // session key and never authorize with a later enrolled successor's token.
        let recorder2 = RecordingCommentsTransport(server: server)
        let storeless = await TestDevice.make(
            transport: recorder2, baseURL: Pair.base, secret: "x", sleep: MentionsEngineTests.fastSleep, now: { clock.now }
        )
        try await storeless.engine.signInForDevelopment(name: "storeless")
        let storeBefore = await storeless.engine.store
        let storelessKey = await storeless.engine.currentSessionKey
        #expect(storeBefore == nil)

        let id3 = newComment()
        let entered3 = Gate(), release3 = Gate()
        let authError3 = ErrorBox()
        let post3 = Task {
            await storeless.engine.postComment(
                CommentMentionDraft(commentID: id3, host: Self.host, page: Self.page, recipients: [])
            ) {
                await entered3.open()
                await release3.wait()
                var request = URLRequest(url: Pair.base.appending(path: "/v1/comments"))
                request.httpMethod = "POST"
                do {
                    _ = try await storeless.engine.authorizedData(for: request)
                    return .failure(.server)
                } catch let error as MessagesError {
                    await authError3.set(error)
                    return .failure(.notSignedIn)
                } catch {
                    return .failure(.server)
                }
            }
        }
        await entered3.wait()

        // Replace with a new enrolled session that has a live token and store.
        try await within("replace storeless session and enroll successor") {
            try await storeless.engine.signInForDevelopment(name: "storeless")
            try await storeless.engine.setHandle("storeless")
        }
        await storeless.engine.setActive(true)
        try await eventually("enrolled successor ready and connected") {
            let ready = await storeless.probe.account.isReady
            let conn = await storeless.probe.connection
            return ready && conn == .connected
        }
        let enrolledKey = await storeless.engine.currentSessionKey
        let enrolledStore = await storeless.engine.store
        let enrolledTokenOpt = await storeless.engine.token
        let enrolledToken = try #require(enrolledTokenOpt)
        #expect(enrolledKey != storelessKey)
        #expect(enrolledStore != nil)

        await release3.open()
        let result3 = await post3.value
        let observedAuthError3 = await authError3.value
        let auths3 = await recorder2.commentAuthorizations
        if case .failure(.notSignedIn) = result3 {} else { Issue.record("expected .failure(.notSignedIn), got \(result3)") }
        #expect(observedAuthError3 == .notSignedIn)
        #expect(!auths3.contains("Bearer \(enrolledToken)"))
        #expect(auths3.isEmpty)

        await stop([storeless])
    }
}

extension MessagesEngine {
    /// A device that holds only the cards (another of the account's phones).
    func clearCommentMentionRowsForTest() async {
        await store?.attempt("test.commentMentionRows") { db -> Void in try db.execute(sql: "DELETE FROM comment_mention") }
    }
}
