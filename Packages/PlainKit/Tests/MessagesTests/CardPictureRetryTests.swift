import BrowserCore
import Foundation
@testable import Messages
import MessagesCore
import PlainSQLite
import Testing

/// A card's picture that failed for a passing reason is tried again within the run (owner,
/// 2026-12-16: "a person on a train sees a card without its picture until the next launch").
/// Before, one try per run: a lost fetch left the stand-in until Plain started again.
@Suite(.serialized) struct CardPictureRetryTests {
    let server = FakeServer()
    let root = FileManager.default.temporaryDirectory.appending(path: "plain-card-retry-\(UUID().uuidString)")

    /// The waits the engine asked for, kept short here.
    final class Waits: @unchecked Sendable {
        private let lock = NSLock()
        private var asked: [TimeInterval] = []
        private var held: [CheckedContinuation<Void, Never>] = []
        private var holding = false
        var all: [TimeInterval] { lock.withLock { asked } }
        /// Waits as long as a card picture's first retry are held until `release()`.
        func holdRetries() { lock.withLock { holding = true } }
        func release() {
            let waiting = lock.withLock { holding = false; let w = held; held = []; return w }
            for c in waiting { c.resume() }
        }
        func wait(_ seconds: TimeInterval) async {
            lock.withLock { asked.append(seconds) }
            let first = FixedChoices.messagesCardPictureRetryDelays[0], jitter = FixedChoices.messagesCardPictureRetryJitter
            let hold = lock.withLock { holding && seconds >= first * (1 - jitter) && seconds <= first * (1 + jitter) }
            if hold {
                await withCheckedContinuation { c in
                    let now = lock.withLock { () -> Bool in
                        guard holding else { return true }
                        held.append(c)
                        return false
                    }
                    if now { c.resume() }
                }
            }
            await Task.yield()
        }
    }

    private func device(_ waits: Waits) async -> TestDevice {
        await TestDevice.make(
            transport: server, baseURL: Pair.base, secret: "x", directory: root.appending(path: UUID().uuidString),
            sleep: { await waits.wait($0) }
        )
    }

    private func online(_ d: TestDevice) async throws {
        await d.engine.setActive(true)
        try await eventually("connected", seconds: 30) { await d.probe.connection == .connected }
    }

    private func card(_ d: TestDevice, _ conversation: String) async -> MessageCard? {
        let item = await d.engine.messages(conversationID: conversation, limit: 50).items.last
        if case .card(let card, _)? = item?.content { return card }
        return nil
    }

    /// Ana and Ben in a chat; Ana sends a card with its picture. Returns Ben and the chat.
    private func setUp(_ waits: Waits) async throws -> (TestDevice, TestDevice, String) {
        let ana = await device(Waits())
        try await ana.signUp(name: "ana", handle: "ana")
        try await online(ana)
        let ben = await device(waits)
        try await ben.signUp(name: "ben", handle: "ben")
        try await online(ben)
        let conversation = try await ana.engine.openConversation(withAccount: await ben.accountID)
        _ = await ana.send("hi", in: conversation)
        try await eventually("Ben has hi", seconds: 30) { await ben.texts(in: conversation) == ["hi"] }
        return (ana, ben, conversation)
    }

    private func sendCard(_ ana: TestDevice, _ conversation: String) async throws {
        // The picks' folder lives as long as `picks` does: read the photo while it is there.
        let picks = MediaTests.Picks()
        let jpeg = try Data(contentsOf: picks.photo(600, 400))
        withExtendedLifetime(picks) {}
        let link = MessageCard(url: URL(string: "https://example.com/trail")!, title: "The trail", imageAspect: 1.5)
        let id = Identifiers.makeClientID(nowMs: await ana.engine.nowMs).uuidString
        #expect(await ana.engine.send(OutgoingMessage(text: "this one", card: link, cardImage: jpeg), id: id, sentAt: Date(), conversationID: conversation))
    }

    /// The state of the card picture's row on `d` (0 waiting, 2 fetched, 3 failed for good).
    private func pictureState(_ d: TestDevice) async -> Int64? {
        guard let store = await d.engine.store else { return nil }
        return try? await store.read { db in try db.int("SELECT state FROM attachment WHERE kind = 2 AND direction = 0 ORDER BY id DESC LIMIT 1") }
    }

    private func stop(_ devices: TestDevice...) async {
        for d in devices { await d.engine.setActive(false); await d.probe.stop() }
        try? FileManager.default.removeItem(at: root)
    }

    @Test func aLostFetchIsTriedAgainInTheRun() async throws {
        let waits = Waits()
        let (ana, ben, conversation) = try await setUp(waits)
        await server.fail("GET /bucket/", times: 1)
        try await sendCard(ana, conversation)
        try await eventually("Ben shows the picture after a retry", seconds: 30) { await card(ben, conversation)?.imageFile != nil }
        let first = try #require(FixedChoices.messagesCardPictureRetryDelays.first)
        let jitter = FixedChoices.messagesCardPictureRetryJitter
        #expect(waits.all.contains { $0 >= first * (1 - jitter) && $0 <= first * (1 + jitter) }, "the first retry's wait: \(waits.all)")
        #expect(await server.count("GET /bucket/") == 2)
        await stop(ana, ben)
    }

    @Test func aRateLimitIsWaitedOut() async throws {
        let waits = Waits()
        let (ana, ben, conversation) = try await setUp(waits)
        await server.refuse("GET /v1/attachments/", times: 1, status: 429, code: "rate_limited", retryAfter: 30)
        try await sendCard(ana, conversation)
        try await eventually("Ben shows the picture after the wait", seconds: 30) { await card(ben, conversation)?.imageFile != nil }
        // The server's wait in full: jitter never shortens it.
        #expect(waits.all.contains { $0 >= 30 && $0 <= 31 }, "Retry-After waited out: \(waits.all)")
        await stop(ana, ben)
    }

    @Test func aGonePictureIsFinal() async throws {
        let waits = Waits()
        let (ana, ben, conversation) = try await setUp(waits)
        await server.refuse("GET /bucket/", times: 5, status: 404, code: "not_found")
        try await sendCard(ana, conversation)
        try await eventually("Ben has the card", seconds: 30) { await card(ben, conversation) != nil }
        try await eventually("Ben asked once", seconds: 30) { await server.count("GET /bucket/") == 1 }
        // Final: the picture's row says so, and no retry is armed or asked for.
        try await eventually("the picture is final", seconds: 30) { await pictureState(ben) == 3 }
        let first = try #require(FixedChoices.messagesCardPictureRetryDelays.first)
        #expect(await ben.engine.cardImageRetriesArmed == 0)
        #expect(await server.count("GET /bucket/") == 1)
        #expect(!waits.all.contains { $0 >= first * 0.7 && $0 <= first * 1.3 }, "no retry wait: \(waits.all)")
        #expect(await card(ben, conversation)?.imageFile == nil)
        await stop(ana, ben)
    }

    @Test func signingOutEndsTheRetries() async throws {
        let waits = Waits()
        let (ana, ben, conversation) = try await setUp(waits)
        await server.fail("GET /bucket/", times: 1)
        waits.holdRetries()
        try await sendCard(ana, conversation)
        try await eventually("Ben's first fetch failed", seconds: 30) { await server.count("GET /bucket/") == 1 }
        try await eventually("its retry is armed", seconds: 30) { await ben.engine.cardImageRetriesArmed == 1 }
        try await ben.engine.signOut()
        #expect(await ben.engine.cardImageRetriesArmed == 0, "the sign-out ended the retry")
        #expect(await server.count("GET /bucket/") == 1, "a fetch after the sign-out")
        waits.release()
        await stop(ana, ben)
    }
}
