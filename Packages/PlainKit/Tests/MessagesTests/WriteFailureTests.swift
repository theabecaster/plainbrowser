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

    /// A contact's key pin is set in memory only once it is stored: a failed write leaves the
    /// engine trusting nothing new, so a restart cannot see a pin the phone never kept.
    @Test func aPinThatCannotBeStoredIsNotKeptInMemory() async throws {
        let pair = try await Pair.make()
        let ben = try #require(ID16(uuidString: await pair.ben.accountID))
        let pinned = try #require(await pair.ana.engine.trust[ben])
        await pair.ana.engine.forgetTrustForTest(ben)

        try await pair.ana.failWrites(.update, on: "contact")
        try await pair.ana.failWrites(.insert, on: "contact")
        #expect(await !pair.ana.engine.saveTrust(pinned))
        #expect(await pair.ana.engine.trust[ben] == nil)

        try await pair.ana.healWrites(.update, on: "contact")
        try await pair.ana.healWrites(.insert, on: "contact")
        #expect(await pair.ana.engine.saveTrust(pinned))
        #expect(await pair.ana.engine.trust[ben] != nil)
    }

    /// A person's own trust choice (here a verified code) and the account's record of it commit
    /// together: neither is kept without the other, so the account's other phones always hear a
    /// choice this phone keeps, even across a restart.
    @Test func aVerificationIsKeptForTheAccountWithItsPin() async throws {
        let pair = try await Pair.make()
        let ben = try #require(ID16(uuidString: await pair.ben.accountID))
        var verified = try #require(await pair.ana.engine.pin(of: ben))
        verified.markVerified()

        try await pair.ana.failWrites(.insert, on: "engine_value")
        #expect(await !pair.ana.engine.saveTrust(verified, choice: true))
        #expect(await pair.ana.engine.pin(of: ben)?.state == .tofu)
        #expect(await pair.ana.engine.accountTrust(ben)?.verified != true)

        try await pair.ana.healWrites(.insert, on: "engine_value")
        #expect(await pair.ana.engine.saveTrust(verified, choice: true))
        #expect(await pair.ana.engine.pin(of: ben)?.state == .verified)
        #expect(await pair.ana.engine.accountTrust(ben)?.verified == true)
    }

    /// A pin that holds a key back (the account wants it verified first) still holds it while its
    /// write fails, through later failed writes too: nothing is sealed to that key meanwhile. The
    /// write goes again until it lands.
    @Test func aHoldThatCannotBeStoredStillHolds() async throws {
        let pair = try await Pair.make()
        let ben = try #require(ID16(uuidString: await pair.ben.accountID))
        let pinned = try #require(await pair.ana.engine.pin(of: ben))
        var held = pinned
        held.holdForReview(source: .outOfBand(nowMs: 1))

        try await pair.ana.failWrites(.update, on: "contact")
        #expect(await !pair.ana.engine.saveHold(held))
        #expect(await pair.ana.engine.trust[ben] == held)
        #expect(await pair.ana.storedKeyState(of: ben) == 0)
        // A later write that fails (here the trusted pin again) falls back to the hold, never to
        // the store's trusted pin.
        #expect(await !pair.ana.engine.saveTrust(pinned))
        #expect(await pair.ana.engine.pin(of: ben) == held)

        try await pair.ana.healWrites(.update, on: "contact")
        try await eventually("the hold is stored") { await pair.ana.storedKeyState(of: ben) == 2 }
        #expect(await pair.ana.engine.trust[ben] == held)
    }

    /// A new name whose profile could not be queued is owed until it is: friends get it once
    /// writes work again, with no new message needed.
    @Test func aRenameThatCannotBeQueuedReachesTheFriendLater() async throws {
        let pair = try await Pair.make()
        let ana = await pair.ana.accountID
        _ = await pair.ana.send("one", in: pair.conversation)
        try await eventually("one arrives") { await pair.ben.texts(in: pair.conversation) == ["one"] }
        // Ben writes back: the DM counts as accepted on both sides, so profiles may go.
        _ = await pair.ben.send("two", in: pair.conversation)
        try await eventually("two arrives") { await pair.ana.texts(in: pair.conversation) == ["one", "two"] }

        try await pair.ana.failWrites(.insert, on: "outbox")
        try await pair.ana.engine.setProfile(MessagesProfile(name: "Ana L."))
        try await settle()
        #expect(await pair.ana.engine.session?.profileAnnounceOwed?.marked == true)

        try await pair.ana.healWrites(.insert, on: "outbox")
        try await eventually("Ben has the new name") { await pair.ben.storedName(of: ana) == "Ana L." }
        try await eventually("nothing is owed") { await pair.ana.engine.session?.profileAnnounceOwed == nil }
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

    /// The key state stored for `account` (0 tofu, 1 verified, 2 changed), read from the store.
    func storedKeyState(of account: ID16) async -> Int64? {
        let store = await engine.store
        return (try? await store?.read { db in try db.int("SELECT key_state FROM contact WHERE account_id = ?", [account.uuidString]) }) ?? nil
    }

    /// The name this phone keeps for `account`.
    func storedName(of account: String) async -> String? {
        let store = await engine.store
        return (try? await store?.read { db in
            try String.fetchOne(db, sql: "SELECT display_name FROM contact WHERE account_id = ?", arguments: [account])
        }) ?? nil
    }

    func unread(_ conversation: String) async -> Int? {
        await probe.conversations.first { $0.id == conversation }?.unreadCount
    }
}

extension MessagesEngine {
    /// The in-memory pin only, so a test can watch it being set again.
    func forgetTrustForTest(_ account: ID16) { trust[account] = nil }
}
