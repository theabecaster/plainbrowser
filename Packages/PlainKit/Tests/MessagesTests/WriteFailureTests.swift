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
    private func settle(_ milliseconds: Int = 600) async throws { try await Task.sleep(for: .milliseconds(milliseconds)) }

    /// A pair whose first retry of refused writes waits until the gate opens.
    private func heldPair() async throws -> (pair: Pair, gate: RetryGate) {
        let gate = RetryGate(), held = FixedChoices.messagesOwedWriteBackoff[0]
        return (try await Pair.friends(beforeSleep: { if $0 == held { await gate.wait() } }), gate)
    }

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

    /// A new name that could not be marked as owed to the conversations (`profile_sent = 0`):
    /// friends still hear it once writes work again, with nothing written to them meanwhile, and
    /// the tries are spaced out, never a tight loop on a disk that stays full.
    @Test func aRenameThatCannotBeMarkedReachesTheFriendLater() async throws {
        let pair = try await Pair.friends()
        let ana = await pair.ana.accountID
        try await pair.ana.failWrites(.update, on: "conversation")
        try await pair.ana.engine.setProfile(MessagesProfile(name: "Ana L."))
        let ladder = Array(FixedChoices.messagesOwedWriteBackoff.prefix(3))
        try await eventually("it waits longer each time") {
            pair.sleeps.all.filter(ladder.contains).starts(with: ladder)
        }
        #expect(await pair.ben.storedName(of: ana) != "Ana L.")

        try await pair.ana.healWrites(.update, on: "conversation")
        try await eventually("Ben has the new name") { await pair.ben.storedName(of: ana) == "Ana L." }
        await pair.stop()
    }

    /// The same when the mark was stored and the profile itself could not be queued.
    @Test func aRenameThatCannotBeQueuedReachesTheFriendLater() async throws {
        let pair = try await Pair.friends()
        let ana = await pair.ana.accountID
        try await pair.ana.failWrites(.insert, on: "outbox")
        try await pair.ana.engine.setProfile(MessagesProfile(name: "Ana L."))
        try await settle()
        #expect(await pair.ben.storedName(of: ana) != "Ana L.")

        try await pair.ana.healWrites(.insert, on: "outbox")
        try await eventually("Ben has the new name") { await pair.ben.storedName(of: ana) == "Ana L." }
        await pair.stop()
    }

    /// A new photo whose profile cannot be queued is uploaded once, however many tries its write
    /// takes: the server counts uploads, and each one leaves a copy there.
    @Test func aPhotoThatCannotBeQueuedIsUploadedOnce() async throws {
        let pair = try await Pair.friends()
        try await pair.ana.failWrites(.insert, on: "outbox")
        let before = await pair.server.attachments.count
        try await pair.ana.engine.setProfile(MessagesProfile(name: "Ana L.", photoJPEG: ProfilePhotoTests.photo(red: 0.9)))
        try await eventually("the photo goes up") { await pair.server.attachments.count > before }
        try await settle()
        try await pair.ana.healWrites(.insert, on: "outbox")
        let ana = await pair.ana.accountID
        try await eventually("Ben has the new name") { await pair.ben.storedName(of: ana) == "Ana L." }
        try await eventually("Ben hears of the photo") { await pair.ben.namesAPhoto(of: ana) }
        #expect(await pair.server.attachments.count == before + 1)
        await pair.stop()
    }

    /// Plain ends while the new name is still owed: the next run tells the friends.
    @Test func aRenameStillOwedOutlivesTheRun() async throws {
        let server = FakeServer()
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-messages-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let sleep: @Sendable (TimeInterval) async -> Void = { _ in try? await settle(5) }
        let ana = await TestDevice.make(transport: server, baseURL: Pair.base, secret: "x", directory: directory, sleep: sleep)
        let ben = await TestDevice.make(transport: server, baseURL: Pair.base, secret: "x", sleep: sleep)
        try await ana.signUp(name: "ana", handle: "ana")
        try await ben.signUp(name: "ben", handle: "ben")
        await ana.engine.setActive(true)
        await ben.engine.setActive(true)
        let anaID = await ana.accountID
        let chat = try await ana.engine.openConversation(withAccount: await ben.accountID)
        _ = await ana.send("one", in: chat)
        try await eventually("one arrives") { await ben.texts(in: chat) == ["one"] }
        try await ana.failWrites(.update, on: "conversation")
        try await ana.engine.setProfile(MessagesProfile(name: "Ana L."))
        try await ana.engine.closeForTest()
        await ana.probe.stop()

        let again = await TestDevice.make(transport: server, baseURL: Pair.base, secret: "x", secrets: ana.secrets, directory: directory, sleep: sleep)
        await again.engine.setActive(true)
        try await eventually("Ben has the new name") { await ben.storedName(of: anaID) == "Ana L." }
        for d in [again, ben] {
            await d.engine.setActive(false)
            await d.probe.stop()
        }
    }

    /// A pin whose write failed (here a code the person verified) counts at once and is stored
    /// once writes work again, never an older one that failed before it.
    @Test func aVerificationThatCannotBeStoredIsStoredLater() async throws {
        let pair = try await Pair.friends()
        let ben = try #require(ID16(uuidString: await pair.ben.accountID))
        var verified = try #require(await pair.ana.engine.pin(of: ben))
        verified.markVerified()
        try await pair.ana.failWrites(.update, on: "contact")
        var older = verified
        older.holdForReview(source: .outOfBand(nowMs: 1))
        await pair.ana.engine.saveTrust(older)
        await pair.ana.engine.saveTrust(verified)
        #expect(await pair.ana.engine.pin(of: ben)?.state == .verified)
        #expect(await pair.ana.storedKeyState(of: ben) == 0)

        try await pair.ana.healWrites(.update, on: "contact")
        try await eventually("the verified pin is stored") { await pair.ana.storedKeyState(of: ben) == 1 }
        #expect(await pair.ana.waitingKeyRows() == 0)
        await pair.stop()
    }

    /// An Accept whose write failed is stored later with all it settles: the key change's row
    /// says it was accepted, and a hold is never what the next launch finds.
    @Test func anAcceptThatCannotBeStoredSettlesItsRowLater() async throws {
        let pair = try await Pair.friends()
        let ben = try #require(ID16(uuidString: await pair.ben.accountID))
        var held = try #require(await pair.ana.engine.pin(of: ben))
        held.holdForReview(source: .outOfBand(nowMs: 1))
        await pair.ana.engine.saveTrust(held)
        #expect(await pair.ana.storedKeyState(of: ben) == 2)
        #expect(await pair.ana.waitingKeyRows() == 1)

        try await pair.ana.failWrites(.update, on: "contact")
        await pair.ana.engine.acceptCandidate(ben, verified: false)
        #expect(await pair.ana.engine.pin(of: ben)?.state == .tofu)
        #expect(await pair.ana.storedKeyState(of: ben) == 2)

        try await pair.ana.healWrites(.update, on: "contact")
        try await eventually("the accepted pin is stored") { await pair.ana.storedKeyState(of: ben) == 0 }
        #expect(await pair.ana.waitingKeyRows() == 0)
        await pair.stop()
    }

    /// A trust choice the account's record could not take goes there later, so the account's
    /// other phones follow it.
    @Test func aTrustChoiceThatCannotBeNotedReachesTheAccountLater() async throws {
        let pair = try await Pair.friends()
        let ben = try #require(ID16(uuidString: await pair.ben.accountID))
        var verified = try #require(await pair.ana.engine.pin(of: ben))
        verified.markVerified()
        await pair.ana.engine.saveTrust(verified)
        try await pair.ana.failWrites(.insert, on: "engine_value")
        await pair.ana.engine.noteTrustChoice(ben)
        #expect(await pair.ana.engine.accountTrust(ben, withOwed: false)?.verified != true)
        // What decides about a new key of Ben's knows it meanwhile.
        #expect(await pair.ana.engine.accountTrust(ben)?.verified == true)

        try await pair.ana.healWrites(.insert, on: "engine_value")
        try await eventually("the account has the choice") { await pair.ana.engine.accountTrust(ben, withOwed: false)?.verified == true }
        await pair.stop()
    }

    /// Receipts whose write failed go once writes work again, with no new message needed.
    @Test func receiptsThatCannotBeStoredGoLater() async throws {
        let pair = try await Pair.friends()
        try await pair.ben.failWrites(.insert, on: "outbox")
        _ = await pair.ana.send("three", in: pair.conversation)
        try await eventually("three arrives") { await pair.ben.texts(in: pair.conversation).last == "three" }
        try await settle()
        #expect(await pair.ana.item("three", in: pair.conversation)?.delivery ?? .sending < .delivered)

        try await pair.ben.healWrites(.insert, on: "outbox")
        try await eventually("delivered at last") { await pair.ana.item("three", in: pair.conversation)?.delivery ?? .sending >= .delivered }
        await pair.stop()
    }

    /// A draft whose write failed is stored once writes work again.
    @Test func aDraftThatCannotBeStoredIsStoredLater() async throws {
        let pair = try await Pair.friends()
        try await pair.ana.failWrites(.insert, on: "draft")
        await pair.ana.engine.setDraft("see you at", conversationID: pair.conversation)
        try await pair.ana.healWrites(.insert, on: "draft")
        try await eventually("the draft is stored") { await pair.ana.storedDraft(in: pair.conversation) == "see you at" }
        await pair.stop()
    }

    /// What happens to a chat's field while a failed draft waits for its next try decides: a
    /// newer draft, a sent message and a deleted chat end the old one; a notification reply kept
    /// as the draft joins it.
    @Test func aWaitingDraftNeverReplacesWhatCameAfterIt() async throws {
        let (pair, gate) = try await heldPair()
        let engine = pair.ana.engine, chat = pair.conversation
        let group = try await engine.createGroup(name: "Trip", memberAccountIDs: [await pair.ben.accountID])
        let gone = try await engine.createGroup(name: "Old", memberAccountIDs: [await pair.ben.accountID])
        let replied = try await engine.createGroup(name: "Replied", memberAccountIDs: [await pair.ben.accountID])
        await engine.setDraft("stored", conversationID: replied)
        await gate.close()
        try await pair.ana.failWrites(.insert, on: "draft")
        await engine.setDraft("old words", conversationID: chat)
        await engine.setDraft("sent words", conversationID: group)
        await engine.setDraft("deleted words", conversationID: gone)
        await engine.setDraft("typed words", conversationID: replied)
        try await pair.ana.healWrites(.insert, on: "draft")

        await engine.setDraft("new words", conversationID: chat)
        _ = await pair.ana.send("sent words", in: group)
        try await engine.deleteConversation(conversationID: gone)
        #expect(await engine.keepNotificationReply("on my way", conversationID: replied, pushThread: ""))
        await gate.open()
        try await eventually("the retry ran") { await engine.retriesEnded }
        #expect(await pair.ana.storedDraft(in: replied) == "typed words\non my way")
        #expect(await pair.ana.storedDraft(in: chat) == "new words")
        #expect(await pair.ana.storedDraft(in: group) == nil)
        #expect(await pair.ana.storedDraft(in: gone) == nil)
        await pair.stop()
    }

    /// The person verifies a friend and the disk refuses it all; then a change holds that friend
    /// before the retry. The account still learns of the check.
    @Test func aCheckTheDiskRefusedOutlivesALaterHold() async throws {
        let (pair, gate) = try await heldPair()
        let ben = try #require(ID16(uuidString: await pair.ben.accountID)), engine = pair.ana.engine
        await gate.close()
        try await pair.ana.failWrites(.update, on: "contact")
        try await pair.ana.failWrites(.insert, on: "engine_value")
        var pin = try #require(await engine.pin(of: ben))
        pin.markVerified()
        await engine.saveTrust(pin)
        await engine.noteTrustChoice(ben)
        pin.holdForReview(source: .outOfBand(nowMs: 1))
        await engine.saveTrust(pin)
        try await pair.ana.healWrites(.update, on: "contact")
        try await pair.ana.healWrites(.insert, on: "engine_value")

        await gate.open()
        try await eventually("the account has the check") { await engine.accountTrust(ben, withOwed: false)?.verified == true }
        try await eventually("the pin is stored") { await engine.pinsStored }
        await pair.stop()
    }

    /// The session ends while a pin, its choice and a draft are still owed: the same account
    /// signing in again writes them.
    @Test func whatIsOwedOutlivesTheSession() async throws {
        let (pair, gate) = try await heldPair()
        let ben = try #require(ID16(uuidString: await pair.ben.accountID)), engine = pair.ana.engine
        await gate.close()
        try await pair.ana.failWrites(.update, on: "contact")
        try await pair.ana.failWrites(.insert, on: "draft")
        var pin = try #require(await engine.pin(of: ben))
        pin.markVerified()
        await engine.saveTrust(pin)
        try await pair.ana.failWrites(.insert, on: "engine_value")
        await engine.noteTrustChoice(ben)
        await engine.setDraft("see you at", conversationID: pair.conversation)
        await pair.server.expireSessions(of: "ana")
        await pair.server.dropStreams()
        try await eventually("Ana is signed out") { await pair.ana.probe.account.isReady == false }
        try await pair.ana.healWrites(.update, on: "contact")
        try await pair.ana.healWrites(.insert, on: "draft")
        try await pair.ana.healWrites(.insert, on: "engine_value")

        await gate.open()
        try await engine.signInForDevelopment(name: "ana")
        try await eventually("Ana is back") { await pair.ana.probe.account.isReady }
        try await eventually("the pin is stored") { await pair.ana.storedKeyState(of: ben) == 1 }
        try await eventually("the account has the choice") { await engine.accountTrust(ben, withOwed: false)?.verified == true }
        try await eventually("the draft is stored") { await pair.ana.storedDraft(in: pair.conversation) == "see you at" }
        await pair.stop()
    }

    /// A draft the disk refused goes with the photo it was the caption of, and with the chat when
    /// another device deletes it, even once a new message brings that chat back.
    @Test func aRefusedDraftGoesWithItsPhotoAndWithAChatDeletedElsewhere() async throws {
        let (pair, gate) = try await heldPair()
        let engine = pair.ana.engine, chat = pair.conversation, picks = MediaTests.Picks()
        await gate.close()
        try await pair.ana.failWrites(.insert, on: "draft")
        await engine.setDraft("look", conversationID: chat)
        try await pair.ana.healWrites(.insert, on: "draft")
        _ = await MediaTests().send([OutgoingAttachment(kind: .photo, file: picks.photo())], text: "look", from: pair.ana, in: chat)
        #expect(await engine.draft(conversationID: chat).isEmpty)

        try await pair.ben.failWrites(.insert, on: "draft")
        await pair.ben.engine.setDraft("deleted words", conversationID: chat)
        try await pair.ben.healWrites(.insert, on: "draft")
        await pair.ben.engine.hearDeleted(chat)
        #expect(await pair.ben.engine.draft(conversationID: chat).isEmpty)
        _ = await pair.ana.send("again", in: chat)
        try await eventually("the chat is back") { await pair.ben.texts(in: chat).contains("again") }
        await gate.open()
        try await eventually("Ana's retry ran") { await engine.retriesEnded }
        try await eventually("Ben's retry ran") { await pair.ben.engine.retriesEnded }
        #expect(await pair.ana.storedDraft(in: chat) == nil)
        #expect(await pair.ben.storedDraft(in: chat) == nil)
        await pair.stop()
    }

    /// Reads the disk refused never go twice (the chat opened again meanwhile told Ana already),
    /// and never go at all once Read Receipts was turned off, even turned on again since.
    @Test(arguments: [false, true]) func refusedReadsGoOnceOrNeverAfterOff(turnedOff: Bool) async throws {
        let (pair, gate) = try await heldPair()
        let ben = pair.ben.engine, chat = pair.conversation
        await ben.setVisible(true, conversationID: chat)
        try await eventually("nothing waits") { await pair.ben.waitingReads() == 0 }
        await pair.server.holdBundles(of: "ben", true)
        await gate.close()
        try await pair.ben.failWrites(.insert, on: "outbox")
        _ = await pair.ana.send("three", in: chat)
        try await eventually("three arrives") { await pair.ben.texts(in: chat).last == "three" }
        try await eventually("its read waits in memory") { await !ben.pendingRead.isEmpty }
        try await pair.ben.healWrites(.insert, on: "outbox")
        if turnedOff {
            try await ben.setReadReceipts(false)
            try await ben.setReadReceipts(true)
        } else {
            await ben.markRead(conversationID: chat)
        }
        await gate.open()
        try await eventually("the retry ran") { await ben.retriesEnded }
        #expect(await pair.ben.waitingReads() == (turnedOff ? 0 : 1))
        try await eventually("nothing is unread") { await pair.ben.unread(chat) == 0 }
        await pair.server.holdBundles(of: "ben", false)
        await pair.stop()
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

/// Holds the waits that reach it until it opens.
private actor RetryGate {
    private var isOpen = true
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func close() { isOpen = false }

    func open() {
        isOpen = true
        for waiter in waiters { waiter.resume() }
        waiters = []
    }

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { waiters.append($0) }
    }
}

/// A SQLite statement kind a test makes fail.
enum FailingWrite: String { case insert = "INSERT", update = "UPDATE", delete = "DELETE" }

extension MessagesEngine {
    var pinsStored: Bool { current.trustOwed.isEmpty }

    /// A pass over the refused writes ended with nothing left owed.
    var retriesEnded: Bool { current.owedWritesRetry == nil && current.owedWriteTries == 0 }

    /// The account's record says another device deleted `conversation`, all of it.
    func hearDeleted(_ conversation: String) async {
        var record = await knownSettings() ?? [:]
        let last = (try? await store?.read { db in try db.int("SELECT last_seq FROM conversation WHERE server_id = ?", [conversation]) }) ?? nil
        record["cleared"] = [conversation: last ?? 0]
        await applySettings(record, pendingSeen: [])
    }
}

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

    /// The key state stored for `account` (0 tofu, 1 verified, 2 changed).
    func storedKeyState(of account: ID16) async -> Int64? {
        await stored { db in try db.int("SELECT key_state FROM contact WHERE account_id = ?", [account.uuidString]) }
    }

    /// Key change rows still waiting for an Accept.
    func waitingKeyRows() async -> Int64? {
        await stored { db in try db.int("SELECT count(*) FROM key_notice WHERE accepted_at IS NULL") }
    }

    /// The name this phone keeps for `account`.
    func storedName(of account: String) async -> String? {
        await stored { db in try String.fetchOne(db, sql: "SELECT display_name FROM contact WHERE account_id = ?", arguments: [account]) }
    }

    /// A photo of `account` is here or on its way.
    func namesAPhoto(of account: String) async -> Bool {
        await stored { db in
            try db.int("SELECT 1 FROM contact WHERE account_id = ? AND (avatar_attachment_id IS NOT NULL OR photo_pending_id IS NOT NULL)", [account])
        } != nil
    }

    /// `read` receipts waiting in the outbox.
    func waitingReads() async -> Int {
        await stored { db in
            try Row.fetchAll(db, sql: "SELECT content FROM outbox WHERE kind = ?", arguments: [StoredOutboxKind.receipt.rawValue]).filter { row in
                guard let content = try? JSONDecoder().decode(OutboxContent.self, from: row["content"] as Data) else { return false }
                return if case .receipt(.read, _, _)? = try? Body.parse(content.body) { true } else { false }
            }.count
        } ?? -1
    }

    func storedDraft(in conversation: String) async -> String? {
        await stored { db in
            try String.fetchOne(
                db, sql: "SELECT d.body FROM draft d JOIN conversation c ON c.id = d.conversation_id WHERE c.server_id = ?", arguments: [conversation]
            )
        }
    }

    private func stored<T: Sendable>(_ read: @escaping @Sendable (Database) throws -> T?) async -> T? {
        guard let store = await engine.store else { return nil }
        return (try? await store.read(read)) ?? nil
    }

    func unread(_ conversation: String) async -> Int? {
        await probe.conversations.first { $0.id == conversation }?.unreadCount
    }
}

extension Pair {
    /// A pair who wrote to each other: the DM is accepted on both sides, so profiles may go.
    static func friends(beforeSleep: (@Sendable (TimeInterval) async -> Void)? = nil) async throws -> Pair {
        let pair = try await make(beforeSleep: beforeSleep)
        _ = await pair.ana.send("one", in: pair.conversation)
        try await eventually("one arrives") { await pair.ben.texts(in: pair.conversation) == ["one"] }
        _ = await pair.ben.send("two", in: pair.conversation)
        try await eventually("two arrives") { await pair.ana.texts(in: pair.conversation) == ["one", "two"] }
        return pair
    }
}
