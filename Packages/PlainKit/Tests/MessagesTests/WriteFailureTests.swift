import BrowserCore
import Foundation
@testable import Messages
import MessagesCore
import PlainSQLite
import Testing

/// A write to `messages.sqlite` that fails (a full disk, an I/O error, a lock held past its wait)
/// rolls back whole. These tests make one kind of write fail on one phone, the way SQLite would,
/// and check that nothing the person sees or the server holds is lost: the work waits, or says
/// it failed, and goes through once writes work again.
@Suite(.serialized) struct WriteFailureTests {
    /// Waits for work the engine does on its own, with nothing to poll for.
    private func settle() async throws { try await Task.sleep(for: .milliseconds(600)) }

    /// A message the phone could not store is not acknowledged: the server keeps it, and it
    /// arrives once the store takes writes again.
    @Test func aMessageThatCannotBeStoredStaysOnTheServer() async throws {
        let pair = try await Pair.make()
        _ = await pair.ana.send("one", in: pair.conversation)
        try await eventually("one arrives") { await pair.ben.texts(in: pair.conversation) == ["one"] }
        try await eventually("one is acknowledged") { await pair.server.queuedEnvelopes("ben") == 0 }

        try await pair.ben.failWrites(.insert, on: "message")
        _ = await pair.ana.send("two", in: pair.conversation)
        try await eventually("the server took two") { await pair.ana.item("two", in: pair.conversation)?.delivery ?? .sending >= .sent }
        try await settle()
        #expect(await pair.ben.texts(in: pair.conversation) == ["one"])
        #expect(await pair.server.queuedEnvelopes("ben") > 0, "a row the phone could not store was acknowledged")

        try await pair.ben.healWrites(.insert, on: "message")
        _ = await pair.ana.send("three", in: pair.conversation)
        try await eventually("two and three arrive, in order") { await pair.ben.texts(in: pair.conversation) == ["one", "two", "three"] }
        try await eventually("acknowledged at last") { await pair.server.queuedEnvelopes("ben") == 0 }
    }

    /// The server took a message, and the phone could not store that: it stays Sending and goes
    /// again with the same sealed bundle, so Ben has it once, and it is marked sent at last.
    @Test func aSendWhoseAnswerCannotBeStoredGoesAgainOnce() async throws {
        let pair = try await Pair.make()
        try await pair.ana.failWrites(.delete, on: "outbox")
        _ = await pair.ana.send("two", in: pair.conversation)
        try await eventually("Ben has two") { await pair.ben.texts(in: pair.conversation) == ["two"] }
        try await eventually("it went again") { await pair.server.duplicateBundles > 0 }
        #expect(await pair.ana.item("two", in: pair.conversation)?.delivery == .sending)
        // It waits before going again, instead of sending in a tight loop while writes fail.
        #expect(pair.sleeps.all.contains(FixedChoices.messagesWriteRetryDelay))

        try await pair.ana.healWrites(.delete, on: "outbox")
        try await eventually("sent at last") { await pair.ana.item("two", in: pair.conversation)?.delivery ?? .sending >= .sent }
        #expect(await pair.ben.texts(in: pair.conversation) == ["two"])
        #expect(await pair.server.reusedIDs == 0, "the retry sealed the message again")
    }

    /// Read marks: a mark that was not stored leaves the badge as it was, and the next open of
    /// the conversation marks it.
    @Test func aReadMarkThatCannotBeStoredLeavesTheBadge() async throws {
        let pair = try await Pair.make()
        _ = await pair.ana.send("one", in: pair.conversation)
        try await eventually("unread") { await pair.ben.unread(pair.conversation) == 1 }

        try await pair.ben.failWrites(.update, on: "conversation")
        await pair.ben.engine.markRead(conversationID: pair.conversation)
        try await settle()
        #expect(await pair.ben.unread(pair.conversation) == 1)

        try await pair.ben.healWrites(.update, on: "conversation")
        await pair.ben.engine.markRead(conversationID: pair.conversation)
        try await eventually("read") { await pair.ben.unread(pair.conversation) == 0 }
    }

    /// Delete for Me that was not stored keeps the message, and records nothing to forget.
    @Test func aDeleteForMeThatCannotBeStoredKeepsTheMessage() async throws {
        let pair = try await Pair.make()
        let id = await pair.ana.send("one", in: pair.conversation)
        try await eventually("sent") { await pair.ana.item("one", in: pair.conversation)?.delivery ?? .sending >= .sent }

        // The deletion's own record cannot be stored: the message stays, with nothing half done.
        try await pair.ana.failWrites(.insert, on: "message_deleted")
        await pair.ana.engine.deleteLocally(messageID: id, conversationID: pair.conversation)
        #expect(await pair.ana.texts(in: pair.conversation) == ["one"])

        try await pair.ana.healWrites(.insert, on: "message_deleted")
        await pair.ana.engine.deleteLocally(messageID: id, conversationID: pair.conversation)
        try await eventually("deleted") { await pair.ana.texts(in: pair.conversation).isEmpty }
    }

    /// Read receipts turned off: when that cannot be stored the setting says so and stays on,
    /// rather than showing Off while receipts still go.
    @Test func readReceiptsOffThatCannotBeStoredThrows() async throws {
        let pair = try await Pair.make()
        #expect(await pair.ana.engine.readReceiptsOn())
        try await pair.ana.failWrites(.insert, on: "engine_value")
        await #expect(throws: (any Error).self) { try await pair.ana.engine.setReadReceipts(false) }
        #expect(await pair.ana.engine.readReceiptsOn())

        try await pair.ana.healWrites(.insert, on: "engine_value")
        try await pair.ana.engine.setReadReceipts(false)
        #expect(await !pair.ana.engine.readReceiptsOn())
    }

    /// A server's error code reaches a public log only when it is the server's own short
    /// constant; any other text it sent (it may echo what was asked) is left out.
    @Test func onlyShortServerCodesAreLoggedInPublic() {
        #expect(MessagesEngine.publicCode("history_full") == "history_full")
        #expect(MessagesEngine.publicCode(nil) == "?")
        #expect(MessagesEngine.publicCode("") == "?")
        #expect(MessagesEngine.publicCode("Hello Ana, see you at 5") == "?")
        #expect(MessagesEngine.publicCode(String(repeating: "a", count: 41)) == "?")
    }
}

/// A SQLite statement kind a test makes fail.
enum FailingWrite: String { case insert = "INSERT", update = "UPDATE", delete = "DELETE" }

extension TestDevice {
    /// From now on every `kind` write to `table` on this phone fails and rolls its transaction
    /// back, as a full disk or an I/O error would. A TEMP trigger lives on the one writer
    /// connection, so reads are untouched and nothing outlives the test's store.
    func failWrites(_ kind: FailingWrite, on table: String) async throws {
        let store = try #require(await engine.store)
        try await store.write { db in
            try db.execute(sql: "CREATE TEMP TRIGGER fail_\(kind.rawValue)_\(table) BEFORE \(kind.rawValue) ON main.\(table) BEGIN SELECT RAISE(ABORT, 'injected write failure'); END")
        }
    }

    /// Writes work again.
    func healWrites(_ kind: FailingWrite, on table: String) async throws {
        let store = try #require(await engine.store)
        try await store.write { db in try db.execute(sql: "DROP TRIGGER temp.fail_\(kind.rawValue)_\(table)") }
    }

    /// From now on every read of `table` on this phone fails, as an I/O error would: a TEMP view
    /// of that name hides the table on the one connection of the in-memory store, and reading it
    /// overflows an integer. Writes to `table` fail too while it is hidden.
    func failReads(of table: String) async throws {
        let store = try #require(await engine.store)
        try await store.write { db in
            try db.execute(sql: "CREATE TEMP VIEW \(table) AS SELECT abs(-9223372036854775807 - 1) AS account_id")
        }
    }

    /// Reads work again.
    func healReads(of table: String) async throws {
        let store = try #require(await engine.store)
        try await store.write { db in try db.execute(sql: "DROP VIEW temp.\(table)") }
    }

    func unread(_ conversation: String) async -> Int? {
        await probe.conversations.first { $0.id == conversation }?.unreadCount
    }
}
