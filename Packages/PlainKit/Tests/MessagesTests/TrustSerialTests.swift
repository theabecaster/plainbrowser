import BrowserCore
import Foundation
@testable import Messages
import MessagesCore
import PlainSQLite
import Testing

/// Every change of a friend's pin goes one way (docs/research/messages-trust-serial.md): what
/// happens between a read and a save, and what a full disk refuses, never loses a person's choice
/// and never trusts a key more than the disk does. The rule itself is `TrustRuleTests`.
@Suite(.serialized) struct TrustSerialTests {
    private struct Friends {
        let pair: Pair
        let ben: ID16
        let first: Bytes32
        var engine: MessagesEngine { pair.ana.engine }
        var firstKey: String { Base64URL.encode(first.raw) }
    }

    private func friends(beforeSleep: (@Sendable (TimeInterval) async -> Void)? = nil) async throws -> Friends {
        let pair = try await Pair.friends(beforeSleep: beforeSleep)
        let ben = try #require(ID16(uuidString: await pair.ben.accountID))
        let first = try #require(await pair.ana.engine.pin(of: ben)).pinnedKey
        return Friends(pair: pair, ben: ben, first: first)
    }

    /// Friends whose first retry of refused writes waits until the gate opens.
    private func heldFriends() async throws -> (Friends, WriteRetryGate) {
        let gate = WriteRetryGate(), held = FixedChoices.messagesOwedWriteBackoff[0]
        let f = try await friends(beforeSleep: { if $0 == held { await gate.wait() } })
        await gate.close()
        return (f, gate)
    }

    /// Ben's next phone with another key; Ana hears of it only when she asks.
    private func newKey(_ f: Friends) async throws -> TestDevice {
        await f.pair.ben.engine.setActive(false)
        await f.pair.ben.probe.stop()
        return try await Pair.replaceKey(of: "ben", on: f.pair.server)
    }

    private func stop(_ f: Friends, _ others: TestDevice...) async {
        for d in others {
            await d.engine.setActive(false)
            await d.probe.stop()
        }
        await f.pair.stop()
    }

    private func isVerified(_ f: Friends) async -> Bool { await f.engine.accountTrust(f.ben).map { $0.verified && $0.key == f.firstKey } ?? false }

    /// The account's record as the server has it.
    private func accountsRecord(_ f: Friends) async throws -> [String: Any] {
        guard let blob = await f.pair.server.settings["ana"]?.blob else { return [:] }
        guard case .plaintext(let json) = try #require(await f.engine.accountDataKeys()).openSettings(blob) else {
            Issue.record("the record does not open")
            return [:]
        }
        return MessagesEngine.settingsJSON(json)
    }

    private func accountsMark(_ f: Friends) async throws -> TrustEntry? {
        MessagesEngine.trustEntries(in: try await accountsRecord(f))[f.ben]
    }

    /// Another phone of Ana's writes the account's record, with a check of `key` for Ben, or with
    /// some other change only.
    private func otherPhone(_ f: Friends, marks key: String?) async throws {
        var record = try await accountsRecord(f)
        record["gen"] = max(MessagesEngine.generation(record), await f.engine.appliedGeneration()) + 1
        if let key {
            var trust = (record["trust"] as? [String: Any]) ?? [:]
            trust[f.ben.uuidString] = ["key": key, "verified": true]
            record["trust"] = trust
        } else {
            record["hide_media"] = [ID16.random().uuidString]
        }
        let keys = try #require(await f.engine.accountDataKeys())
        await f.pair.server.writeSettings("ana", try keys.sealSettings(MessagesEngine.settingsData(record)))
    }

    // MARK: Between the read and the save

    /// A hold that lands while the pin is read from disk stays: what the disk had is older.
    @Test func aHoldThatLandsDuringTheDiskReadStays() async throws {
        let f = try await friends(), engine = f.engine, ben = f.ben
        let store = try #require(await engine.store)
        await engine.forgetPins()
        let release = DispatchSemaphore(value: 0)
        // The store's one connection is busy, so both wait for it.
        let busy = Task { try await store.write { _ in release.wait() } }
        let read = Task { await engine.pin(of: ben) }
        let hold = Task { await engine.holdForReview(ben) }
        try await Task.sleep(for: .milliseconds(50))
        release.signal()
        _ = try await busy.value
        _ = await read.value
        await hold.value
        #expect(await engine.pin(of: ben)?.state == .changed)
        #expect(await f.pair.ana.storedKeyState(of: ben) == 2)
        await stop(f)
    }

    /// A hold that lands while the account's record is compared with the server's chain stays.
    @Test func aHoldThatLandsDuringAComparisonStays() async throws {
        let f = try await friends(), engine = f.engine, ben = f.ben
        let ben2 = try await newKey(f)
        _ = try await engine.refreshDevices(ben)
        // As on a new phone: only the newest list is known here.
        let head = try #require(await engine.pin(of: ben)).head
        #expect(head.list.accountKey != f.first)
        await engine.storePin(try ContactTrust(firstContact: head))

        await f.pair.server.hold("devices/history", of: "ana")
        let comparison = Task { await engine.reconcileTrust(ben, key: f.firstKey, verified: false, auto: false) }
        try await eventually("it asked the server") { await f.pair.server.waitingCount("devices/history") > 0 }
        let hold = Task { await engine.holdForReview(ben) }
        try await eventually("held") { await engine.pin(of: ben)?.state == .changed }
        await f.pair.server.release("devices/history")
        await comparison.value
        await hold.value
        #expect(await engine.pin(of: ben)?.state == .changed)
        await stop(f, ben2)
    }

    /// A friend verified while the lists that lead to their new key are fetched: the new key
    /// waits, as for any verified friend.
    @Test func aCheckMadeWhileListsAreFetchedHoldsTheNewKey() async throws {
        let f = try await friends(), engine = f.engine, ben = f.ben
        await engine.setActive(false)
        // Two changes, so the newest list does not follow the pin's.
        let ben2 = try await newKey(f)
        await ben2.engine.setActive(false)
        await ben2.probe.stop()
        let ben3 = try await Pair.replaceKey(of: "ben", on: f.pair.server)
        #expect(await engine.pin(of: ben)?.pinnedKey == f.first)

        await f.pair.server.hold("devices/history", of: "ana")
        let refresh = Task { _ = try? await engine.refreshDevices(ben) }
        try await eventually("it asked for the lists between") { await f.pair.server.waitingCount("devices/history") > 0 }
        await engine.matchCode(of: ben, key: f.first)
        #expect(await engine.pin(of: ben)?.state == .verified)
        await f.pair.server.release("devices/history")
        await refresh.value
        #expect(await engine.pin(of: ben)?.state == .changed)
        #expect(await engine.pin(of: ben)?.pinnedKey == f.first)
        await stop(f, ben3)
    }

    /// A key accepted on another phone is taken here without writing it back: by then the record
    /// may have a newer choice.
    @Test func aKeyTakenFromTheRecordIsNotWrittenBack() async throws {
        let f = try await friends(), engine = f.engine, ben = f.ben
        await engine.holdForReview(ben)
        #expect(await engine.pin(of: ben)?.state == .changed)
        await engine.reconcileTrust(ben, key: f.firstKey, verified: false, auto: false)
        #expect(await engine.pin(of: ben)?.state == .tofu)
        #expect(await engine.pendingChoices(of: ben).isEmpty)
        await stop(f)
    }

    /// Accept takes the change the row showed. One that came after it waits for its own answer,
    /// and the row names it from then on.
    @Test func acceptTakesOnlyTheChangeShown() async throws {
        let f = try await friends(), engine = f.engine, ben = f.ben, chat = f.pair.conversation
        await engine.matchCode(of: ben, key: f.first)
        func shown() async -> String? {
            await engine.messages(conversationID: chat, limit: 200).items.last { $0.isKeyChangeRow }?.keyChange?.changeID
        }
        let ben2 = try await newKey(f)
        _ = try await engine.refreshDevices(ben)
        let one = try #require(await shown())
        await ben2.engine.setActive(false)
        await ben2.probe.stop()
        let ben3 = try await Pair.replaceKey(of: "ben", on: f.pair.server)
        _ = try await engine.refreshDevices(ben)
        let two = try #require(await shown())
        #expect(one != two)

        await engine.acceptKeyChange(accountID: ben.uuidString, changeID: one)
        #expect(await engine.pin(of: ben)?.state == .changed)
        await engine.acceptKeyChange(accountID: ben.uuidString, changeID: two)
        #expect(await engine.pin(of: ben)?.state == .tofu)
        #expect(await engine.pin(of: ben)?.pinnedKey != f.first)
        #expect(await shown() == nil)
        await stop(f, ben3)
    }

    /// A mark another phone made after this phone's choice stands when the choice goes last, and
    /// a choice an older Plain left waiting still counts as it did.
    @Test func aChoiceNeverReplacesALaterMark() throws {
        let id = ID16.random()
        var record: [String: Any] = ["trust": [id.uuidString: ["key": "J", "verified": true]]]
        func entry() -> TrustEntry? { MessagesEngine.trustEntries(in: record)[id] }
        for mark in TrustMark.allCases {
            MessagesEngine.apply(MessagesEngine.trustOp(TrustChoice(key: "K", mark: mark, basis: nil), of: id), to: &record)
            #expect(entry() == TrustEntry(key: "J", mark: .checked))
        }
        // The choice comes back from the disk as it was, its "there was no entry" included.
        let op = MessagesEngine.trustOp(TrustChoice(key: "K", mark: .accepted, basis: nil), of: id)
        let read = try JSONDecoder().decode(MessagesEngine.SettingsOp.self, from: JSONEncoder().encode(op))
        MessagesEngine.apply(read, to: &record)
        #expect(entry() == TrustEntry(key: "J", mark: .checked))
        // Written by 1.0: no basis.
        let old = Data(#"{"trust":{"_0":"\#(id.uuidString)","key":"K","verified":false}}"#.utf8)
        MessagesEngine.apply(try JSONDecoder().decode(MessagesEngine.SettingsOp.self, from: old), to: &record)
        #expect(entry() == TrustEntry(key: "K", mark: .accepted))
    }

    // MARK: What the disk refuses

    /// A check whose write failed is not shown as done, and lands whole once writes work again:
    /// whichever of its two parts was refused, neither lands alone.
    @Test(arguments: [(FailingWrite.update, "contact"), (.insert, "engine_value")])
    func aCheckThatCannotBeStoredLandsWholeLater(kind: FailingWrite, table: String) async throws {
        let (f, gate) = try await heldFriends()
        let engine = f.engine, ben = f.ben
        try await f.pair.ana.failWrites(kind, on: table)
        guard case .notStored = await engine.matchCode(of: ben, key: f.first) else {
            Issue.record("the check says it was stored")
            return
        }
        #expect(await engine.pin(of: ben)?.state == .tofu)
        #expect(await f.pair.ana.storedKeyState(of: ben) == 0)
        #expect(await !isVerified(f))
        #expect(await engine.trust.owes)

        try await f.pair.ana.healWrites(kind, on: table)
        await gate.open()
        try await eventually("the check is stored") { await f.pair.ana.storedKeyState(of: ben) == 1 }
        #expect(await isVerified(f))
        #expect(await engine.pin(of: ben)?.state == .verified)
        #expect(await !engine.trust.owes)
        await stop(f)
    }

    /// An Accept whose write failed: the card waits, then settles once.
    @Test func anAcceptThatCannotBeStoredSettlesItsRowLater() async throws {
        let (f, gate) = try await heldFriends()
        let engine = f.engine, ben = f.ben
        await engine.holdForReview(ben)
        #expect(await f.pair.ana.waitingKeyRows() == 1)

        try await f.pair.ana.failWrites(.update, on: "contact")
        await engine.acceptCandidate(ben, verified: false)
        #expect(await engine.pin(of: ben)?.state == .changed)
        #expect(await f.pair.ana.waitingKeyRows() == 1)

        try await f.pair.ana.healWrites(.update, on: "contact")
        await gate.open()
        try await eventually("the accepted pin is stored") { await f.pair.ana.storedKeyState(of: ben) == 0 }
        #expect(await f.pair.ana.waitingKeyRows() == 0)
        await stop(f)
    }

    /// A check the disk refused still counts when the friend's next key comes before the retry:
    /// the next key waits, and the account learns of the check.
    @Test func aRefusedCheckComesBeforeTheNextKey() async throws {
        let (f, gate) = try await heldFriends()
        let engine = f.engine, ben = f.ben
        try await f.pair.ana.failWrites(.update, on: "contact")
        await engine.matchCode(of: ben, key: f.first)
        let ben2 = try await newKey(f)
        try await f.pair.ana.healWrites(.update, on: "contact")
        _ = try? await engine.refreshDevices(ben)
        #expect(await engine.pin(of: ben)?.state == .changed)
        #expect(await engine.pin(of: ben)?.pinnedKey == f.first)
        #expect(await isVerified(f))
        await gate.open()
        await stop(f, ben2)
    }

    /// A hold the disk refused holds all the same: nothing goes to the new key, also after the
    /// session is replaced, and the disk has it later.
    @Test func aRefusedHoldHoldsAndOutlivesTheSession() async throws {
        let (f, gate) = try await heldFriends()
        let engine = f.engine, ben = f.ben
        await engine.matchCode(of: ben, key: f.first)
        try await f.pair.ana.failWrites(.update, on: "contact")
        let ben2 = try await newKey(f)
        _ = try? await engine.refreshDevices(ben)
        #expect(await engine.pin(of: ben)?.state == .changed)
        #expect(await f.pair.ana.storedKeyState(of: ben) == 1)

        await f.pair.server.expireSessions(of: "ana")
        await f.pair.server.dropStreams()
        try await eventually("Ana is signed out") { await f.pair.ana.probe.account.isReady == false }
        try await f.pair.ana.healWrites(.update, on: "contact")
        try await engine.signInForDevelopment(name: "ana")
        try await eventually("Ana is back") { await f.pair.ana.probe.account.isReady }
        #expect(await engine.pin(of: ben)?.state == .changed)
        await gate.open()
        try await eventually("the hold is stored") { await f.pair.ana.storedKeyState(of: ben) == 2 }
        #expect(await engine.pin(of: ben)?.pinnedKey == f.first)
        await stop(f, ben2)
    }

    /// The hold of a queue row the disk refused stays until the row comes again: a look that changes
    /// nothing, and so needs no disk, does not end it.
    @Test func aRefusedRowHoldsUntilItComesAgain() async throws {
        let (f, gate) = try await heldFriends()
        let engine = f.engine, ben = f.ben
        await engine.matchCode(of: ben, key: f.first)
        let before = try #require(await engine.pin(of: ben)).head
        let ben2 = try await newKey(f)
        let next = try #require(await ben2.engine.pin(of: ben)).head
        try await f.pair.ana.failWrites(.update, on: "contact")
        let row = TrustItem(account: ben, event: .list(next, source: .queueRow(q: 1 << 40), evidence: .init()))
        guard case .notStored = await engine.settleTrust([row], also: { _ in })[0] else {
            Issue.record("the row says it was stored")
            return
        }
        #expect(await engine.pin(of: ben)?.state == .changed)
        try await engine.offerList(before, of: ben, source: .outOfBand(nowMs: 1))
        #expect(await engine.pin(of: ben)?.state == .changed, "a look ended the hold")
        try await f.pair.ana.healWrites(.update, on: "contact")
        _ = await engine.settleTrust([row], also: { _ in })
        #expect(await f.pair.ana.storedKeyState(of: ben) == 2)
        await gate.open()
        await stop(f, ben2)
    }

    /// Several friends in one turn: the write that fails for the first does not hide the hold of
    /// the second.
    @Test func aFailedTurnStillHoldsEveryFriend() async throws {
        let (f, gate) = try await heldFriends()
        let engine = f.engine, ben = f.ben, zoe = ID16.random(), key = AccountKey()
        await engine.matchCode(of: ben, key: f.first)
        await engine.noteHandle("zoe", of: zoe)
        let list = try SignedDeviceList(
            signing: DeviceListBuilder.first(account: zoe, accountKey: key.publicKey, device: (.random(), DeviceKey().publicKey), nowMs: 1), with: key
        )
        let ben2 = try await newKey(f)
        let next = try #require(await ben2.engine.pin(of: ben)).head
        try await f.pair.ana.failWrites(.update, on: "contact")
        _ = await engine.settleTrust([(zoe, list), (ben, next)].map {
            TrustItem(account: $0.0, event: .list($0.1, source: .outOfBand(nowMs: 1), evidence: .init()))
        })
        #expect(await engine.pin(of: ben)?.state == .changed)
        try await f.pair.ana.healWrites(.update, on: "contact")
        await gate.open()
        try await eventually("the hold is stored") { await f.pair.ana.storedKeyState(of: ben) == 2 }
        await stop(f, ben2)
    }

    /// A check still owed when the session ends lands in the next one.
    @Test func aRefusedCheckOutlivesTheSession() async throws {
        let (f, gate) = try await heldFriends()
        let engine = f.engine, ben = f.ben
        try await f.pair.ana.failWrites(.insert, on: "engine_value")
        await engine.matchCode(of: ben, key: f.first)
        await f.pair.server.expireSessions(of: "ana")
        await f.pair.server.dropStreams()
        try await eventually("Ana is signed out") { await f.pair.ana.probe.account.isReady == false }
        try await f.pair.ana.healWrites(.insert, on: "engine_value")
        await gate.open()
        try await engine.signInForDevelopment(name: "ana")
        try await eventually("the check is stored") { await f.pair.ana.storedKeyState(of: ben) == 1 }
        try await eventually("the account has it") { await isVerified(f) }
        await stop(f)
    }

    /// An Accept the disk refused, tried again after another phone's check of another key came:
    /// the Accept was not made against that check, so the check stays.
    @Test func aRetriedAcceptNeverReplacesALaterCheck() async throws {
        let (f, gate) = try await heldFriends()
        let engine = f.engine, ben = f.ben
        try await otherPhone(f, marks: "none")
        await engine.syncSettings()
        #expect(await engine.pin(of: ben)?.state == .changed)
        try await f.pair.ana.failWrites(.update, on: "contact")
        await engine.acceptCandidate(ben, verified: false)
        #expect(await engine.trust.owedChoices().count == 1, "a Sign Out now would lose the Accept")
        try await otherPhone(f, marks: "later")
        await engine.syncSettings()
        try await f.pair.ana.healWrites(.update, on: "contact")
        await gate.open()
        try await eventually("nothing is owed") { await !engine.trust.owes }
        await engine.syncSettings()
        #expect(try await accountsMark(f)?.key == "later")
        #expect(await engine.accountTrust(ben)?.key == "later")
        #expect(await engine.accountTrust(ben)?.verified == true)
        await stop(f)
    }

    /// A check made here and not sent yet outlives every copy of the record without it: one another
    /// phone wrote while this one was sending, and an older one the server shows again later.
    @Test func anUnsentCheckOutlivesOtherCopiesOfTheRecord() async throws {
        let f = try await friends(), engine = f.engine, ben = f.ben, server = f.pair.server
        await engine.syncSettings()
        await server.hold("PUT /v1/account/settings", of: "ana")
        await engine.matchCode(of: ben, key: f.first)
        try await eventually("the check is on its way") { await server.waitingCount("PUT /v1/account/settings") == 1 }
        try await otherPhone(f, marks: nil)
        await server.release("PUT /v1/account/settings")
        await engine.syncSettings()
        #expect(await isVerified(f))
        #expect(try await accountsMark(f) == TrustEntry(f.first, .checked), "the account lost the check")
        #expect(await engine.pendingChoices(of: ben).isEmpty)
        await server.rollBackSettings("ana")
        #expect(try await accountsMark(f) == nil, "the older copy is not one without the check")
        await engine.syncSettings()
        #expect(await isVerified(f))
        #expect(await engine.pin(of: ben)?.state == .verified)
        await stop(f)
    }

    /// Opening the link of a friend verified before is no new check: nothing goes to the account.
    @Test func aLinkWithoutAScanWritesNoCheck() async throws {
        let f = try await friends(), engine = f.engine, ben = f.ben
        await engine.matchCode(of: ben, key: f.first)
        try await eventually("the account has the check") { await engine.pendingChoices(of: ben).isEmpty }
        let store = try #require(await engine.store)
        try await store.write { db in try db.execute(sql: "UPDATE contact SET verified_at = 7 WHERE account_id = ?", arguments: [ben.uuidString]) }
        let check = try await engine.check(handle: "ben", k: SafetyNumber.codeFingerprint(accountKey: f.first), scanned: false)
        #expect(check.verified)
        _ = try await engine.add(check, n: nil)
        #expect(try await store.read { db in try db.int("SELECT verified_at FROM contact WHERE account_id = ?", [ben.uuidString]) } == 7)
        #expect(await engine.pendingChoices(of: ben).isEmpty)
        await stop(f)
    }

    /// Someone whose account was deleted before this phone had their list stays deleted.
    @Test func aDeletionBeforeTheFirstListStays() async throws {
        let f = try await friends(), engine = f.engine
        let zoe = ID16.random(), key = AccountKey()
        let list = try SignedDeviceList(
            signing: DeviceListBuilder.first(account: zoe, accountKey: key.publicKey, device: (.random(), DeviceKey().publicKey), nowMs: 1), with: key
        )
        await engine.noteHandle("zoe", of: zoe)
        _ = await engine.settleTrust([TrustItem(account: zoe, event: .deleted(nil))]) { db in
            try db.execute(sql: "UPDATE contact SET state = 3 WHERE account_id = ?", arguments: [zoe.uuidString])
        }
        try await engine.offerList(list, of: zoe, source: .outOfBand(nowMs: 1))
        #expect(await engine.pin(of: zoe)?.deleted == true)
        await engine.forgetPins()
        #expect(await engine.pin(of: zoe)?.deleted == true)
        await stop(f)
    }

    // MARK: Queue rows

    /// A `device_list` row is done only when what it says is stored, and one that needs lists the
    /// server does not answer for waits for them.
    @Test(arguments: [true, false]) func aDeviceListRowIsDoneOnlyWhenDecided(diskIsFull: Bool) async throws {
        let f = try await friends(), engine = f.engine, ben = f.ben, server = f.pair.server
        let key = try #require(try f.pair.ben.secrets.accountKey(ben))
        let head = try #require(await engine.pin(of: ben)).head
        var lists = [head]
        for _ in 0..<2 {
            let next = try DeviceListBuilder.next(after: lists[lists.count - 1], adding: [(ID16.random(), DeviceKey().publicKey)], nowMs: f.pair.clock.now)
            lists.append(try SignedDeviceList(signing: next, with: key))
        }
        await server.publishLists("ben", Array(lists[1...]))
        if diskIsFull { try await f.pair.ana.failWrites(.update, on: "contact") } else { await server.fail("devices/history", times: 3) }
        let last = lists[2]
        await server.inject([
            "kind": "device_list", "at": f.pair.clock.now, "account_id": ben.uuidString,
            "list": ["dl": Base64URL.encode(last.dl), "sig": Base64URL.encode(last.sig)],
        ], to: "ana")
        if diskIsFull {
            try await Task.sleep(for: .milliseconds(600))
            #expect(await engine.pin(of: ben)?.head.list.version == head.list.version)
            try await f.pair.ana.healWrites(.update, on: "contact")
            // The next row wakes the queue.
            await server.inject([
                "kind": "device_list", "at": f.pair.clock.now, "account_id": ben.uuidString,
                "list": ["dl": Base64URL.encode(last.dl), "sig": Base64URL.encode(last.sig)],
            ], to: "ana")
        }
        try await eventually("the lists are taken") { await engine.pin(of: ben)?.head.list.version == last.list.version }
        #expect(await engine.pin(of: ben)?.state == .tofu)
        await stop(f)
    }

    // MARK: The record

    /// A record that cannot be read never means "nobody checked": the new key is not taken until a
    /// sync brought a record that can.
    @Test func anUnreadableRecordTakesNoKey() async throws {
        let f = try await friends(), engine = f.engine, ben = f.ben, server = f.pair.server
        await engine.setActive(false)
        let ben2 = try await newKey(f)
        await server.hold("account/settings", of: "ana")
        await engine.breakRecord()
        await #expect(throws: APIError.self) { try await engine.refreshDevices(ben) }
        #expect(await engine.pin(of: ben)?.pinnedKey == f.first)
        #expect(await engine.pin(of: ben)?.state == .tofu)
        await server.release("account/settings")
        _ = await engine.syncSettings()
        #expect(await engine.hasReadableRecord(), "no sync replaced it")
        _ = try await engine.refreshDevices(ben)
        #expect(await engine.pin(of: ben)?.pinnedKey != f.first)
        await stop(f, ben2)
    }

    /// Two decisions asked for at once, the first refused by the disk: the second sees what the
    /// first left, and both have landed in order at the end.
    @Test func decisionsMadeAtOnceLandInOrder() async throws {
        let (f, gate) = try await heldFriends()
        let engine = f.engine, ben = f.ben
        try await f.pair.ana.failWrites(.update, on: "contact")
        let ben2 = try await newKey(f)
        async let check = engine.matchCode(of: ben, key: f.first)
        async let list = try? engine.refreshDevices(ben)
        _ = await (check, list)
        try await f.pair.ana.healWrites(.update, on: "contact")
        await gate.open()
        try await eventually("both are stored") { await f.pair.ana.storedKeyState(of: ben) == 2 }
        #expect(await engine.pin(of: ben)?.pinnedKey == f.first)
        #expect(await isVerified(f))
        await stop(f, ben2)
    }
}

extension MessagesEngine {
    fileprivate func appliedGeneration() async -> UInt64 { Self.generation(await knownSettings() ?? [:]) }

    fileprivate func forgetPins() { scope?.trust = TrustCache() }

    fileprivate func breakRecord() async {
        try? await store?.write { db in try db.setEngineValue("settings.record", Data("not json".utf8)) }
        scope?.lastSettings = nil
    }

    fileprivate func hasReadableRecord() async -> Bool { (try? await trustEntries()) != nil }
}
