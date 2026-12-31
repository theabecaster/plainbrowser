import BrowserCore
import Foundation
@testable import Messages
import MessagesCore
import PlainSQLite
import Testing

/// Receipts go after what a person waits for, and are never held back for good (storage S6.17).
@Suite(.serialized) struct ReceiptOrderTests {
    private static let bundles = "POST /v1/bundles"

    /// Ben's first text is on its way and not answered, and three receipts are the oldest behind it.
    private static func busy() async throws -> (pair: Pair, hi: String, receipts: [ID16], postedBefore: Int) {
        let pair = try await Pair.make()
        let hi = await pair.ana.send("hi", in: pair.conversation)
        try await eventually("Ben has hi") { await pair.ben.texts(in: pair.conversation) == ["hi"] }
        try await eventually("Ana hears of it") { await pair.ana.item("hi", in: pair.conversation)?.delivery == .delivered }
        try await eventually("Ben has nothing to send") { await waiting(pair.ben).isEmpty }
        let postedBefore = await pair.server.postedBundleClientIDs.count
        await pair.server.hold(bundles, of: "ben")
        _ = await pair.ben.send("first", in: pair.conversation)
        try await eventually("on its way") { await pair.server.waitingCount(bundles) == 1 }
        let receipts = try await addReceipts(3, to: pair, about: hi)
        return (pair, hi, receipts, postedBefore)
    }

    private static func addReceipts(_ count: Int, to pair: Pair, about hi: String, age: TimeInterval = 0) async throws -> [ID16] {
        let store = try #require(await pair.ben.engine.store), now = pair.clock.now
        let ana = await pair.ana.accountID
        let target = try #require(ID16(uuidString: hi))
        let receipts = (0..<count).map { _ in Identifiers.makeClientID(nowMs: now) }
        try await store.write { db in
            let chat = try #require(try db.int("SELECT id FROM conversation WHERE server_id = ?", [pair.conversation]))
            for id in receipts {
                try MessagesEngine.enqueue(
                    OutboxContent(
                        body: BodyEncoder.receipt(.delivered, targets: [target]), envelopeClass: EnvelopeClass.control.rawValue,
                        audience: .account, toAccount: ana
                    ),
                    kind: .receipt, clientID: id, conversationRow: chat, messageID: nil, nowMs: now - UInt64(age * 1000), in: db
                )
            }
        }
        return receipts
    }

    /// Client id and kind of what waits, oldest first.
    private static func waiting(_ d: TestDevice) async -> [(id: ID16, kind: Int64)] {
        let store = await d.engine.store
        return (try? await store?.read { db in
            try Row.fetchAll(db, sql: "SELECT client_id, kind FROM outbox WHERE state != 5 ORDER BY id")
                .compactMap { r in ID16(blob: r["client_id"] as Data).map { (id: $0, kind: r["kind"] as Int64) } }
        }) ?? []
    }

    /// Lets everything go and returns the order Ben's items reached the server in.
    private static func order(_ pair: Pair, of items: [(id: ID16, kind: Int64)], after before: Int) async throws -> [ID16] {
        await pair.server.release(bundles)
        try await eventually("all went") { await waiting(pair.ben).isEmpty }
        let ids = Set(items.map(\.id))
        return await pair.server.postedBundleClientIDs.dropFirst(before).filter { ids.contains($0) }
    }

    /// Texts, a reaction, an edit and an unsend keep their order; the older receipts follow.
    @Test func receiptsWaitForWhatAPersonSent() async throws {
        let (pair, hi, receipts, before) = try await Self.busy()
        _ = await pair.ben.send("second", in: pair.conversation)
        try await pair.ben.engine.react(emoji: "👍", messageID: hi, conversationID: pair.conversation)
        _ = await pair.ben.send("third", in: pair.conversation)
        try await eventually("all wait") { await Self.waiting(pair.ben).count == 7 }
        let items = await Self.waiting(pair.ben)
        #expect(items.map(\.kind) == [0, 4, 4, 4, 0, 3, 0])
        let order = try await Self.order(pair, of: items, after: before)
        #expect(order == items.filter { $0.kind != 4 }.map(\.id) + receipts)
        try await eventually("Ana has them in order") { await pair.ana.texts(in: pair.conversation) == ["hi", "first", "second", "third"] }
        await pair.stop()
    }

    @Test func aLongRunOfTextsLetsReceiptsThrough() async throws {
        let (pair, _, receipts, before) = try await Self.busy()
        for n in 0..<12 { _ = await pair.ben.send("text \(n)", in: pair.conversation) }
        try await eventually("all wait") { await Self.waiting(pair.ben).count == 16 }
        let items = await Self.waiting(pair.ben)
        let order = try await Self.order(pair, of: items, after: before)
        let run = FixedChoices.messagesSendsBeforeReceipt
        #expect(receipts.map { order.firstIndex(of: $0) } == [run, 2 * run + 1, order.count - 1])
        #expect(order.filter { !receipts.contains($0) } == items.filter { $0.kind != 4 }.map(\.id))
        #expect(Set(order).count == order.count)
        await pair.stop()
    }

    /// It waited behind texts for longer than a receipt lives: its first failure is not its last.
    @Test(arguments: [1, 1_000]) func anOldReceiptGetsItsTries(failures: Int) async throws {
        let (pair, hi, receipts, before) = try await Self.busy()
        await pair.server.release(Self.bundles)
        try await eventually("nothing waits") { await Self.waiting(pair.ben).isEmpty }
        #expect(await receipts.allSatisfy(pair.server.postedBundleClientIDs.dropFirst(before).contains))
        await pair.server.fail("/v1/bundles", times: failures, of: "ben")
        let old = try await Self.addReceipts(1, to: pair, about: hi, age: FixedChoices.messagesOutboxGiveUpAfter + 60)[0]
        await pair.ben.engine.wakeOutbox()
        try await eventually("it went or was dropped") { await Self.waiting(pair.ben).isEmpty }
        let tries = await pair.server.postedBundleClientIDs.filter { $0 == old }.count
        #expect(tries == min(failures + 1, FixedChoices.messagesOutboxBackoff.count))
        await pair.stop()
    }

    @Test func receiptsAloneGoAtOnceInTheirOrder() async throws {
        let (pair, _, receipts, before) = try await Self.busy()
        let items = await Self.waiting(pair.ben)
        let order = try await Self.order(pair, of: items, after: before)
        #expect(order == items.map(\.id))
        #expect(order.suffix(3) == receipts[...])
        await pair.stop()
    }
}
