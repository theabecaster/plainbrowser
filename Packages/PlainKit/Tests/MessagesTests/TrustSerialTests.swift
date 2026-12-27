import BrowserCore
import Foundation
@testable import Messages
import MessagesCore
import PlainSQLite
import Synchronization
import Testing

/// Every change of a friend's pin goes one way (docs/research/messages-trust-serial.md): what
/// happens between a read and a save, and what a full disk refuses, never loses a person's choice
/// and never trusts a key more than the disk does. The rule itself is `TrustRuleTests`.
@Suite(.serialized) struct TrustSerialTests {
    private actor Flag {
        var isUp = false
        func raise() { isUp = true }
    }

    /// Lets some waits of the engines pass and holds the others until it opens.
    private actor Waits {
        private var left = Int.max
        private var held: [CheckedContinuation<Void, Never>] = []
        var isHeld: Bool { !held.isEmpty }

        func allow(_ count: Int) { left = count }

        func take() async {
            guard left <= 0 else { return left -= 1 }
            await withCheckedContinuation { held.append($0) }
        }

        func open() {
            left = Int.max
            for one in held { one.resume() }
            held = []
        }
    }

    /// The store's one connection is busy from here until `release` is signalled.
    private func occupy(_ store: SessionStore) async throws -> (release: DispatchSemaphore, busy: Task<Void, any Error>) {
        let release = DispatchSemaphore(value: 0), (entered, isIn) = AsyncStream.makeStream(of: Void.self)
        let busy = Task {
            defer { isIn.finish() }
            try await store.write { _ in isIn.yield(); release.wait() }
        }
        var signals = entered.makeAsyncIterator()
        try #require(await signals.next() != nil, "the store is not busy")
        return (release, busy)
    }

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
        await engine.setActive(false)
        await engine.matchCode(of: ben, key: f.first)
        let next = try replacement(after: try #require(await engine.pin(of: ben)).head)
        await engine.forgetPins()
        // The store's one connection is busy, so both wait for it.
        let (release, busy) = try await occupy(store)
        let read = Task { await engine.pin(of: ben) }
        let hold = Task { await engine.settleTrust([TrustItem(account: ben, event: .list(next, source: .outOfBand(nowMs: 1), evidence: .init()))]) }
        try await eventually("the hold is under way") { await engine.isDecidingTrust }
        release.signal()
        _ = try await busy.value
        _ = await (read.value, hold.value)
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

    /// The same late list of a friend nobody verified: the lists between are fetched and the newest
    /// key is taken.
    @Test func aLateListOfAnUncheckedFriendIsTaken() async throws {
        let f = try await friends(), engine = f.engine, ben = f.ben
        await engine.setActive(false)
        // Two changes, so the newest list does not follow the pin's.
        let ben2 = try await newKey(f)
        await ben2.engine.setActive(false)
        await ben2.probe.stop()
        let ben3 = try await Pair.replaceKey(of: "ben", on: f.pair.server)
        let third = try #require(await ben3.engine.pin(of: ben)).pinnedKey
        #expect(await engine.pin(of: ben)?.pinnedKey == f.first && third != f.first)
        _ = try await engine.refreshDevices(ben)
        #expect(await engine.pin(of: ben)?.pinnedKey == third)
        #expect(await engine.pin(of: ben)?.state == .tofu)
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

        try await engine.acceptKeyChange(accountID: ben.uuidString, changeID: one)
        #expect(await engine.pin(of: ben)?.state == .changed)
        try await engine.acceptKeyChange(accountID: ben.uuidString, changeID: two)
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

    /// A check the disk refused failed: nothing of it stays, in memory or on disk, and nothing lands
    /// later. The same check again, once writes work, lands whole, whichever part was refused.
    @Test(arguments: [(FailingWrite.update, "contact"), (.insert, "engine_value")])
    func aRefusedCheckChangesNothing(kind: FailingWrite, table: String) async throws {
        let f = try await friends(), engine = f.engine, ben = f.ben
        try await f.pair.ana.failWrites(kind, on: table)
        guard case .notStored = await engine.matchCode(of: ben, key: f.first) else {
            Issue.record("the check says it was stored")
            return
        }
        func isAsBefore() async -> Bool {
            let pin = await engine.pin(of: ben)?.state, stored = await f.pair.ana.storedKeyState(of: ben)
            let owes = await engine.trust.owes, pending = await engine.pendingChoices(of: ben)
            return pin == .tofu && stored == 0 && !owes && pending.isEmpty
        }
        #expect(await isAsBefore())
        try await f.pair.ana.healWrites(kind, on: table)
        await engine.settleKeptTrust()
        #expect(await isAsBefore(), "a refused check landed by itself")
        await engine.matchCode(of: ben, key: f.first)
        #expect(await f.pair.ana.storedKeyState(of: ben) == 1)
        #expect(await engine.pin(of: ben)?.state == .verified)
        #expect(await isVerified(f))
        await stop(f)
    }

    /// An Accept the disk refused says so, and its row still asks; a second tap settles it.
    @Test func aRefusedAcceptLeavesItsRow() async throws {
        let f = try await friends(), engine = f.engine, ben = f.ben, chat = f.pair.conversation
        await engine.holdForReview(ben)
        func row() async -> MessageItem.KeyChange? {
            await engine.messages(conversationID: chat, limit: 200).items.last { $0.isKeyChangeRow }?.keyChange
        }
        let shown = try #require(await row())
        let change = try #require(shown.changeID)
        try await f.pair.ana.failWrites(.update, on: "contact")
        await #expect(throws: MessagesError.self) { try await engine.acceptKeyChange(accountID: ben.uuidString, changeID: change) }
        #expect(await row() == shown)
        #expect(await engine.pin(of: ben)?.state == .changed)
        #expect(await !engine.trust.owes)

        try await f.pair.ana.healWrites(.update, on: "contact")
        try await engine.acceptKeyChange(accountID: ben.uuidString, changeID: change)
        #expect(await row()?.isPending == false)
        #expect(await f.pair.ana.storedKeyState(of: ben) == 0)
        await stop(f)
    }

    /// Sign Out right after a refused check: it goes on, and the account hears of no check.
    @Test func signOutAfterARefusedCheckSendsNone() async throws {
        let f = try await friends(), engine = f.engine
        await engine.syncSettings()
        let before = try await accountsMark(f)
        let keys = try #require(await engine.accountDataKeys())
        try await f.pair.ana.failWrites(.update, on: "contact")
        await engine.matchCode(of: f.ben, key: f.first)
        try await engine.signOut()
        await engine.leavingTask?.value
        #expect(await f.pair.ana.probe.account.isReady == false)
        if let blob = await f.pair.server.settings["ana"]?.blob, case .plaintext(let json) = keys.openSettings(blob) {
            #expect(MessagesEngine.trustEntries(in: MessagesEngine.settingsJSON(json))[f.ben] == before)
        } else { #expect(before == nil) }
        await stop(f)
    }

    /// An act that changes nothing, and so needs no disk, ends no hold: a code of the old key's
    /// friend, an Accept of a change that is not the one that waits.
    @Test func anActThatChangesNothingLeavesAHold() async throws {
        let (f, gate) = try await heldFriends()
        let engine = f.engine, ben = f.ben
        await engine.setActive(false)
        await engine.matchCode(of: ben, key: f.first)
        let ben2 = try await newKey(f)
        let next = try #require(await ben2.engine.pin(of: ben)).head
        try await f.pair.ana.failWrites(.update, on: "contact")
        let row = TrustItem(account: ben, event: .list(next, source: .queueRow(q: 1 << 40), evidence: .init()))
        _ = await engine.settleTrust([row], also: { _ in })
        #expect(await engine.pin(of: ben)?.state == .changed)
        await engine.acceptChange(ben, shown: next.listHash)
        await engine.matchCode(of: ben, key: next.list.accountKey)
        #expect(await engine.pin(of: ben)?.state == .changed, "an act that changed nothing ended the hold")
        try await f.pair.ana.healWrites(.update, on: "contact")
        await engine.acceptChange(ben, shown: f.first)
        await engine.matchCode(of: ben, key: f.first)
        #expect(await engine.pin(of: ben)?.state == .changed, "a check of the old key ended the hold")
        await gate.open()
        await stop(f, ben2)
    }

    /// The hold of a third key the disk refused: the row that brings the second one, decided and
    /// stored, does not end it. Its own row does.
    @Test func aHoldEndsOnlyWithItsOwnChange() async throws {
        let (f, gate) = try await heldFriends()
        let engine = f.engine, ben = f.ben
        await engine.setActive(false)
        await engine.matchCode(of: ben, key: f.first)
        let ben2 = try await newKey(f)
        let second = try #require(await ben2.engine.pin(of: ben)).head
        await ben2.engine.setActive(false)
        await ben2.probe.stop()
        let ben3 = try await Pair.replaceKey(of: "ben", on: f.pair.server)
        let third = try #require(await ben3.engine.pin(of: ben)).head
        func row(_ list: SignedDeviceList, _ q: UInt64) async {
            _ = await engine.settleTrust([TrustItem(account: ben, event: .list(list, source: .queueRow(q: q), evidence: .init()))], also: { _ in })
        }
        try await f.pair.ana.failWrites(.update, on: "contact")
        await row(third, 1 << 41)
        #expect(await engine.pin(of: ben)?.candidate?.head == third)
        try await f.pair.ana.healWrites(.update, on: "contact")
        await row(second, 1 << 40)
        #expect(await f.pair.ana.storedKeyState(of: ben) == 2)
        #expect(await engine.pin(of: ben)?.candidate?.head == third, "the row of another change ended the hold")
        await engine.acceptChange(ben, shown: second.listHash)
        #expect(await engine.pin(of: ben)?.candidate?.head == third, "the Accept of another change ended the hold")
        // The second key was accepted, not checked, so its own row settles the third one.
        await row(third, 1 << 41)
        #expect(await engine.pin(of: ben)?.head == third)
        #expect(await engine.pin(of: ben)?.state == .tofu)
        #expect(await f.pair.ana.storedKeyState(of: ben) == 0)
        await gate.open()
        await stop(f, ben3)
    }

    /// A decision whose store was replaced while it ran leaves the next cache alone: what was kept
    /// for the store went on with it and is still there.
    @Test func aReplacedStoresCacheIsLeftAlone() async throws {
        let (f, gate) = try await heldFriends()
        let engine = f.engine, ben = f.ben
        await engine.setActive(false)
        await engine.matchCode(of: ben, key: f.first)
        let ben2 = try await newKey(f)
        let next = try #require(await ben2.engine.pin(of: ben)).head
        let store = try #require(await engine.store)
        let (release, busy) = try await occupy(store)
        let list = Task { await engine.settleTrust([TrustItem(account: ben, event: .list(next, source: .outOfBand(nowMs: 1), evidence: .init()))]) }
        try await eventually("the decision is under way") { await engine.isDecidingTrust }
        await engine.replaceStore()
        release.signal()
        _ = try? await busy.value
        guard case .notStored = await list.value[0] else {
            Issue.record("it was stored on a store that is gone")
            return
        }
        #expect(await engine.trust.owes, "the old call took the event from the next cache")
        await engine.settleKeptTrust()
        #expect(await f.pair.ana.storedKeyState(of: ben) == 2)
        await gate.open()
        await stop(f, ben2)
    }

    /// Lists asked for by a session that ended meanwhile: nothing says the pins are there.
    @Test func pinsOfAnEndedSessionAreNotLoaded() async throws {
        let f = try await friends(), engine = f.engine
        #expect(await engine.loadPinsOfAnEndedSession(ID16.random()) == false)
        let zoe = ID16.random()
        let answer = try Wire.decode(Wire.DevicesResponse.self, from: Data(#"{"account_id":"\#(zoe.uuidString)","deleted":true,"list":null}"#.utf8))
        #expect(await engine.applyInAnEndedSession(zoe, answer) == [zoe])
        await stop(f)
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
        // Not connected: the server's own row does not come first.
        await engine.setActive(false)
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

    // MARK: While lists are fetched

    /// The pin moves on while the lists are fetched: the ones that came are used, not asked for again.
    @Test func listsAlreadyFetchedAreUsedAgain() async throws {
        let f = try await friends(), engine = f.engine, ben = f.ben, server = f.pair.server
        await engine.setActive(false)
        await f.pair.ben.engine.setActive(false)
        let signer = try #require(try f.pair.ben.secrets.accountKey(ben))
        var lists = [try #require(await engine.pin(of: ben)).head]
        for _ in 0..<3 {
            let next = try DeviceListBuilder.next(after: lists[lists.count - 1], adding: [(ID16.random(), DeviceKey().publicKey)], nowMs: 1)
            lists.append(try SignedDeviceList(signing: next, with: signer))
        }
        await server.publishLists("ben", Array(lists[1...]))
        await server.hold("devices/history", of: "ana")
        let asked = await server.count("devices/history"), second = lists[1], last = lists[3]
        let offer = Task { try await engine.offerList(last, of: ben, source: .queueRow(q: 1 << 40)) }
        try await eventually("it asked for the lists between") { await server.waitingCount("devices/history") > 0 }
        try await engine.offerList(second, of: ben, source: .outOfBand(nowMs: 1))
        #expect(await engine.pin(of: ben)?.head == second)
        await server.release("devices/history")
        _ = try await offer.value
        #expect(await engine.pin(of: ben)?.head == last)
        #expect(await server.count("devices/history") == asked + 1)
        await stop(f)
    }

    /// Another key of theirs was checked on the account, and an Add pins them while a list of theirs
    /// is compared with it: they wait all the same.
    @Test func aPinThatComesFirstStillWaitsForACheckedFriend() async throws {
        let f = try await friends(), engine = f.engine, server = f.pair.server, zoe = ID16.random(), key = AccountKey()
        await engine.setActive(false)
        let list = try SignedDeviceList(
            signing: DeviceListBuilder.first(account: zoe, accountKey: key.publicKey, device: (.random(), DeviceKey().publicKey), nowMs: 1), with: key
        )
        #expect(await engine.noteSettings([.trust(zoe.uuidString, key: f.firstKey, verified: true)]))
        await server.hold("devices/history", of: "ana")
        let offer = Task { await engine.settleTrust([TrustItem(account: zoe, event: .list(list, source: .outOfBand(nowMs: 1), evidence: .init()))]) }
        try await eventually("it asked for their lists") { await server.waitingCount("devices/history") == 1 }
        // The Add pins nobody before it asked too.
        let add = Task { await engine.settleTrust([TrustItem(account: zoe, event: .add(list, evidence: .init()))]) }
        try await eventually("the Add asked too") { await server.waitingCount("devices/history") == 2 }
        #expect(await engine.pin(of: zoe) == nil)
        await server.release("devices/history")
        _ = await (offer.value, add.value)
        #expect(await engine.pin(of: zoe)?.state == .changed)
        await stop(f)
    }

    /// A key taken by itself never takes the place of the person's own Accept of the same key.
    @Test func aKeyTakenByItselfLeavesTheAccept() {
        var record: [String: Any] = [:]
        MessagesEngine.apply(.trust("ana", key: "K", verified: false), to: &record)
        MessagesEngine.apply(.trustAuto("ana", key: "K"), to: &record)
        let entry = (record["trust"] as? [String: Any])?["ana"] as? [String: Any]
        #expect(entry?["key"] as? String == "K" && entry?["auto"] == nil)
        MessagesEngine.apply(.trustAuto("ana", key: "L"), to: &record)
        #expect(((record["trust"] as? [String: Any])?["ana"] as? [String: Any])?["key"] as? String == "L")
    }

    // MARK: What ends a hold

    private func row(_ f: Friends, _ list: SignedDeviceList, _ q: UInt64) async {
        _ = await f.engine.settleTrust([TrustItem(account: f.ben, event: .list(list, source: .queueRow(q: q), evidence: .init()))], also: { _ in })
    }

    /// Lists of Ben's that replace his key after `head`: each alone, so two of them are a fork.
    private func replacement(after head: SignedDeviceList) throws -> SignedDeviceList {
        let key = AccountKey()
        return try SignedDeviceList(
            signing: DeviceListBuilder.replacement(after: head, newAccountKey: key.publicKey, newDevice: (.random(), DeviceKey().publicKey), nowMs: 3), with: key
        )
    }

    /// The server does not explain a list whose hold the disk refused: that is no answer, the hold stays.
    @Test func aListWithoutItsLinksEndsNoHold() async throws {
        let (f, gate) = try await heldFriends()
        let engine = f.engine, ben = f.ben, server = f.pair.server
        await engine.setActive(false)
        await engine.matchCode(of: ben, key: f.first)
        let ben2 = try await newKey(f)
        await ben2.engine.setActive(false)
        await ben2.probe.stop()
        let ben3 = try await Pair.replaceKey(of: "ben", on: server)
        let third = try #require(await ben3.engine.pin(of: ben)).head
        try await f.pair.ana.failWrites(.update, on: "contact")
        await row(f, third, 1 << 40)
        #expect(await engine.pin(of: ben)?.state == .changed)
        try await f.pair.ana.healWrites(.update, on: "contact")
        await server.refuse("devices/history", times: 100, status: 404, code: "not_found")
        try await engine.offerList(third, of: ben, source: .outOfBand(nowMs: 1))
        #expect(await engine.pin(of: ben)?.state == .changed)
        await server.refuse("devices/history", times: 0, status: 404, code: "not_found")
        await row(f, third, 1 << 40)
        #expect(await f.pair.ana.storedKeyState(of: ben) == 2)
        await gate.open()
        await stop(f, ben3)
    }

    /// A fork took the place of a list whose hold the disk refused, and the person accepted the fork:
    /// the friend can be written to at once. The replaced list, offered again, does not get in.
    @Test func anAcceptedForkEndsTheHoldOfTheListItReplaced() async throws {
        let (f, gate) = try await heldFriends()
        let engine = f.engine, ben = f.ben, server = f.pair.server
        await engine.setActive(false)
        await engine.matchCode(of: ben, key: f.first)
        await f.pair.ben.engine.setActive(false)
        let head = try #require(await engine.pin(of: ben)).head
        let replaced = try replacement(after: head), fork = try replacement(after: head)
        try await f.pair.ana.failWrites(.update, on: "contact")
        await row(f, replaced, 1 << 40)
        #expect(await engine.pin(of: ben)?.candidate?.head == replaced)
        try await f.pair.ana.healWrites(.update, on: "contact")
        await server.publishLists("ben", [fork])
        try await engine.offerList(fork, of: ben, source: .outOfBand(nowMs: 1))
        #expect(await f.pair.ana.storedKeyState(of: ben) == 2)
        #expect(await engine.pin(of: ben)?.candidate?.head == replaced, "a list nobody answered ended the hold")
        await engine.acceptChange(ben, shown: fork.listHash)
        #expect(await engine.pin(of: ben)?.state == .tofu)
        #expect(await engine.pin(of: ben)?.head == fork)
        #expect(await engine.pin(of: ben)?.sendDevices?.isEmpty == false)
        await row(f, replaced, 1 << 40)
        #expect(await engine.pin(of: ben)?.head == fork)
        #expect(await engine.pin(of: ben)?.state == .tofu)
        await gate.open()
        await stop(f)
    }

    /// A deletion that is stored ends a hold also when there is no pin to say it.
    @Test func aStoredDeletionEndsAHoldWithoutAPin() async throws {
        let (f, gate) = try await heldFriends()
        let engine = f.engine, zoe = ID16.random(), key = AccountKey()
        await engine.setActive(false)
        let list = try SignedDeviceList(
            signing: DeviceListBuilder.first(account: zoe, accountKey: key.publicKey, device: (.random(), DeviceKey().publicKey), nowMs: 1), with: key
        )
        #expect(await engine.noteSettings([.trust(zoe.uuidString, key: f.firstKey, verified: true)]))
        await engine.noteHandle("zoe", of: zoe)
        try await f.pair.ana.failWrites(.update, on: "contact")
        _ = await engine.settleTrust([TrustItem(account: zoe, event: .list(list, source: .queueRow(q: 1 << 40), evidence: .init()))], also: { _ in })
        #expect(await engine.pin(of: zoe)?.state == .changed)
        try await f.pair.ana.healWrites(.update, on: "contact")
        _ = await engine.settleTrust([TrustItem(account: zoe, event: .deleted(nil))])
        #expect(await engine.isMarkedDeleted(zoe))
        #expect(await engine.pin(of: zoe) == nil, "it still waits")
        await gate.open()
        await stop(f)
    }

    /// The own list this phone just set up with ends what waited on an own list before it.
    @Test func aNewSetupEndsTheHoldOfTheOwnAccount() async throws {
        let (f, gate) = try await heldFriends()
        let engine = f.engine, ana = try #require(ID16(uuidString: await f.pair.ana.accountID))
        await engine.setActive(false)
        let head = try #require(await engine.pin(of: ana)).head
        try await f.pair.ana.failWrites(.update, on: "contact")
        _ = await engine.settleTrust([TrustItem(account: ana, event: .list(try replacement(after: head), source: .queueRow(q: 1 << 40), evidence: .init()))], also: { _ in })
        #expect(await engine.pin(of: ana)?.state == .changed)
        try await f.pair.ana.healWrites(.update, on: "contact")
        _ = await engine.settleTrust([TrustItem(account: ana, event: .enrolled(head))])
        #expect(await engine.pin(of: ana)?.state != .changed)
        await gate.open()
        await stop(f)
    }

    /// The session ends while a queue row's write is under way, and the write fails: the hold is the
    /// next session's too.
    @Test func aHoldRefusedAfterTheSessionEndedHolds() async throws {
        let (f, gate) = try await heldFriends()
        let engine = f.engine, ben = f.ben
        await engine.setActive(false)
        await engine.matchCode(of: ben, key: f.first)
        let ben2 = try await newKey(f)
        let next = try #require(await ben2.engine.pin(of: ben)).head
        let release = DispatchSemaphore(value: 0), (entered, isIn) = AsyncStream.makeStream(of: Void.self)
        let write = Task { () -> [TrustAnswer] in
            defer { isIn.finish() }
            // Decided and written, not committed: the session ends here, and the row's part fails.
            return await engine.settleTrust([TrustItem(account: ben, event: .list(next, source: .queueRow(q: 1 << 40), evidence: .init()))], also: { _ in
                isIn.yield()
                release.wait()
                throw CocoaError(.fileWriteOutOfSpace)
            })
        }
        var signals = entered.makeAsyncIterator()
        try #require(await signals.next() != nil, "the write never began")
        await engine.succeedSession()
        release.signal()
        guard case .notStored = await write.value[0] else {
            Issue.record("it was stored")
            return
        }
        #expect(await f.pair.ana.storedKeyState(of: ben) != 2)
        #expect(await engine.pin(of: ben)?.state == .changed)
        await gate.open()
        await stop(f, ben2)
    }

    /// Another store takes the place of this one while lists are fetched, and goes again: the call
    /// that began before does not go on, and what it had to do is kept once.
    @Test func aStoreThatCameBackIsNotTheSame() async throws {
        let (f, gate) = try await heldFriends()
        let engine = f.engine, ben = f.ben
        await engine.setActive(false)
        await engine.matchCode(of: ben, key: f.first)
        let ben2 = try await newKey(f)
        let next = try #require(await ben2.engine.pin(of: ben)).head
        let store = try #require(await engine.store)
        let (release, busy) = try await occupy(store)
        let first = Task { await engine.matchCode(of: ben, key: f.first) }
        try await eventually("a decision is under way") { await engine.isDecidingTrust }
        let list = Task { await engine.settleTrust([TrustItem(account: ben, event: .list(next, source: .outOfBand(nowMs: 1), evidence: .init()))]) }
        try await eventually("the list waits for its turn") { await engine.waitingTurns == 1 }
        await engine.swapCacheAndBack()
        release.signal()
        _ = try? await busy.value
        _ = await first.value
        guard case .notStored = await list.value[0] else {
            Issue.record("the call went on")
            return
        }
        #expect(await engine.trust.owes)
        await engine.settleKeptTrust()
        #expect(await f.pair.ana.storedKeyState(of: ben) == 2)
        #expect(await !engine.trust.owes)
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


    /// The stored record was read and says nothing: an Accept goes on as if nobody had chosen. Once
    /// the record can be read again, another phone's check of another key stands, and here the
    /// friend waits again.
    @Test func anAcceptWithoutARecordNeverReplacesACheck() async throws {
        let f = try await friends(), engine = f.engine, ben = f.ben, server = f.pair.server
        await engine.matchCode(of: ben, key: f.first)
        try await eventually("the account has the check") { await engine.pendingChoices(of: ben).isEmpty }
        let ben2 = try await newKey(f)
        _ = try await engine.refreshDevices(ben)
        let shown = try #require(await engine.pin(of: ben)?.candidate).head
        await server.hold("account/settings", of: "ana")
        await engine.breakRecord()
        try await engine.acceptKeyChange(accountID: ben.uuidString, changeID: Base64URL.encode(shown.listHash.raw))
        #expect(await engine.pin(of: ben)?.state == .tofu)
        #expect(await engine.pin(of: ben)?.head == shown)
        await server.release("account/settings")
        await engine.syncSettings()
        #expect(try await accountsMark(f) == TrustEntry(f.first, .checked), "the Accept replaced the check")
        try await eventually("Ben waits again") { await engine.pin(of: ben)?.state == .changed }
        #expect(await engine.pin(of: ben)?.pinnedKey == f.first)
        await stop(f, ben2)
    }

    /// Without a record that can be read an Accept with nothing to accept is still no error, and a
    /// read that fails is one.
    @Test func anActWithoutARecordFailsOnlyWhenTheReadFails() async throws {
        let f = try await friends(), engine = f.engine, ben = f.ben, server = f.pair.server
        await server.hold("account/settings", of: "ana")
        await engine.breakRecord()
        guard case .decided = await engine.acceptChange(ben, shown: f.first) else {
            Issue.record("nothing to accept, and it failed")
            return
        }
        try await f.pair.ana.failReads(of: "engine_value")
        guard case .notStored = await engine.matchCode(of: ben, key: f.first) else {
            Issue.record("a failed read counts as nobody")
            return
        }
        try await f.pair.ana.healReads(of: "engine_value")
        #expect(await engine.pin(of: ben)?.state == .tofu)
        await server.release("account/settings")
        await stop(f)
    }

    /// A kept list that wants for the record holds no person's act up, and its hold stays.
    @Test func aKeptListWithoutARecordHoldsNoActUp() async throws {
        let (f, gate) = try await heldFriends()
        let engine = f.engine, ben = f.ben, server = f.pair.server
        await engine.matchCode(of: ben, key: f.first)
        await engine.setActive(false)
        let ben2 = try await newKey(f)
        try await f.pair.ana.failWrites(.update, on: "contact")
        _ = try? await engine.refreshDevices(ben)
        #expect(await engine.trust.owes)
        await server.hold("account/settings", of: "ana")
        await engine.breakRecord()
        try await f.pair.ana.healWrites(.update, on: "contact")
        guard case .decided = await engine.matchCode(of: ben, key: f.first) else {
            Issue.record("the check waits for a record")
            return
        }
        #expect(await engine.pin(of: ben)?.state == .changed)
        #expect(await engine.trust.owes)
        await server.release("account/settings")
        await engine.syncSettings()
        await engine.settleKeptTrust()
        #expect(await f.pair.ana.storedKeyState(of: ben) == 2)
        await gate.open()
        await stop(f, ben2)
    }

    /// Another phone's choice was read here but not stored (the disk refused it, or this phone's own
    /// write failed after the read), and the server goes back to an older copy: the choice stays.
    @Test(arguments: [true, false]) func anOlderCopyTakesNoSeenChoiceAway(diskIsFull: Bool) async throws {
        let f = try await friends(), engine = f.engine, ben = f.ben, server = f.pair.server
        await engine.setActive(false)
        try await otherPhone(f, marks: nil)
        await engine.syncSettings()
        try await otherPhone(f, marks: "later")
        if diskIsFull {
            try await f.pair.ana.failWrites(.insert, on: "engine_value")
            try await f.pair.ana.failWrites(.update, on: "engine_value")
        } else {
            #expect(await engine.noteSettings([.hideMedia(f.pair.conversation, true)]))
            await server.refuse("PUT /v1/account/settings", times: 100, status: 503, code: "unavailable")
        }
        await engine.syncSettings()
        await server.rollBackSettings("ana")
        #expect(try await accountsMark(f)?.key != "later", "the older copy has it too")
        // What a Sign Out would send its changes on top of.
        #expect(try await engine.knownTrust(of: ben)?.key == "later")
        if diskIsFull {
            try await f.pair.ana.healWrites(.insert, on: "engine_value")
            try await f.pair.ana.healWrites(.update, on: "engine_value")
        } else {
            await server.refuse("PUT /v1/account/settings", times: 0, status: 503, code: "unavailable")
        }
        await engine.syncSettings()
        await engine.forgetSeen()
        #expect(await engine.accountTrust(ben)?.key == "later", "it is not on the disk")
        #expect(await engine.accountTrust(ben)?.verified == true)
        if !diskIsFull { #expect(try await accountsMark(f)?.key == "later", "this phone wrote over it") }
        await stop(f)
    }

    /// The server's copy cannot be read: a record seen before does not make that a fresh read.
    @Test func aCopyThatCannotBeReadIsNoFreshRead() async throws {
        let f = try await friends(), engine = f.engine
        await engine.setActive(false)
        await engine.syncSettings()
        try await otherPhone(f, marks: "later")
        try await f.pair.ana.failWrites(.insert, on: "engine_value")
        try await f.pair.ana.failWrites(.update, on: "engine_value")
        #expect(await engine.syncSettings() == false)
        try await f.pair.ana.healWrites(.insert, on: "engine_value")
        try await f.pair.ana.healWrites(.update, on: "engine_value")
        await f.pair.server.writeSettings("ana", Data(repeating: 1, count: 80))
        #expect(await engine.syncSettings() == false)
        await stop(f)
    }

    /// A record seen and not stored is still the newest one after signing in again on this phone.
    @Test func aSeenRecordOutlivesASignIn() async throws {
        let f = try await friends(), engine = f.engine, ben = f.ben, server = f.pair.server
        try await otherPhone(f, marks: nil)
        await engine.syncSettings()
        try await otherPhone(f, marks: "later")
        #expect(await engine.noteSettings([.hideMedia(f.pair.conversation, true)]))
        await server.refuse("PUT /v1/account/settings", times: 100, status: 503, code: "unavailable")
        await engine.syncSettings()
        await server.rollBackSettings("ana")
        await server.expireSessions(of: "ana")
        await server.dropStreams()
        try await eventually("Ana is signed out") { await f.pair.ana.probe.account.isReady == false }
        try await engine.signInForDevelopment(name: "ana")
        try await eventually("Ana is back") { await f.pair.ana.probe.account.isReady }
        await server.refuse("PUT /v1/account/settings", times: 0, status: 503, code: "unavailable")
        await engine.syncSettings()
        #expect(await engine.accountTrust(ben)?.key == "later")
        #expect(try await accountsMark(f)?.key == "later", "this phone wrote over it")
        await stop(f)
    }

    /// An Add of someone new while the stored record says nothing: it goes on, and a sync brings a
    /// record that can be read.
    @Test func anAddWithoutARecordAsksForOne() async throws {
        let f = try await friends(), engine = f.engine, zoe = ID16.random(), key = AccountKey()
        await engine.syncSettings()
        try await otherPhone(f, marks: nil)
        await engine.syncSettings()
        await engine.setActive(false)
        let list = try SignedDeviceList(
            signing: DeviceListBuilder.first(account: zoe, accountKey: key.publicKey, device: (.random(), DeviceKey().publicKey), nowMs: 1), with: key
        )
        await engine.breakRecord()
        guard case .decided = await engine.settleTrust([TrustItem(account: zoe, event: .add(list, evidence: .init()))])[0] else {
            Issue.record("the Add failed")
            return
        }
        try await eventually("a record that can be read") { await engine.hasReadableRecord() }
        await stop(f)
    }

    /// Two taps on one Add are one Add.
    @Test func aSecondTapDoesNotAddTwice() async throws {
        let f = try await friends(), engine = f.engine
        let check = try await engine.check(handle: "ben", k: SafetyNumber.codeFingerprint(accountKey: f.first), scanned: true)
        // The store is busy, so the first is past its check of the token and waits.
        let (release, busy) = try await occupy(try #require(await engine.store))
        // Neither can end while the store is busy, but for the one that is refused.
        let refused = Flag()
        let taps = (0..<2).map { _ in
            Task { () -> String? in
                let done = try? await engine.add(check, n: nil)
                if done == nil { await refused.raise() }
                return done
            }
        }
        do { try await eventually("one tap is refused", seconds: 5) { await refused.isUp } } catch {
            release.signal()
            throw error
        }
        release.signal()
        _ = try? await busy.value
        #expect(await [taps[0].value, taps[1].value].compactMap { $0 }.count == 1)
        #expect(await isVerified(f))
        await stop(f)
    }

    /// The server refuses the chat of an Add: the same check, tried again, makes it and says who asks.
    @Test func anAddWhoseChatFailedGoesOnWithTheSameCheck() async throws {
        let server = FakeServer()
        await server.setDMRequestsAtCreate(true)
        let ana = await TestDevice.make(transport: server, baseURL: Pair.base, secret: "x")
        let ben = await TestDevice.make(transport: server, baseURL: Pair.base, secret: "x")
        try await ana.signUp(name: "ana", handle: "ana")
        try await ben.signUp(name: "ben", handle: "ben")
        await ana.engine.setActive(true)
        await ben.engine.setActive(true)
        let engine = ana.engine
        let check = try await engine.check(handle: "ben", k: nil, scanned: false)
        await server.refuse("/commits", times: 1, status: 400, code: "bad_request")
        await #expect(throws: (any Error).self) { try await engine.add(check, n: nil) }
        #expect(await server.refusalsLeft("/commits") == 0)
        await server.refuse("/commits", times: 0, status: 400, code: "bad_request")
        // Now the chat is made, and its first message is refused by the disk.
        try await ana.failWrites(.insert, on: "outbox")
        await #expect(throws: (any Error).self) { try await engine.add(check, n: nil) }
        try await ana.healWrites(.insert, on: "outbox")
        let sent = await server.count("/v1/bundles")
        let conversation = try await engine.add(check, n: nil)
        try await eventually("the first message goes") { await server.count("/v1/bundles") > sent }
        try await eventually("Ben hears of it") { await ben.probe.requests.contains { $0.id == conversation } }
        await #expect(throws: (any Error).self, "the check is used up") { try await engine.add(check, n: nil) }
        for d in [ana, ben] {
            await d.engine.setActive(false)
            await d.probe.stop()
        }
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

    /// Someone whose account was deleted before this phone had anything of theirs stays deleted, and
    /// shows nowhere.
    @Test func aDeletionBeforeTheContactStays() async throws {
        let f = try await friends(), engine = f.engine, probe = f.pair.ana.probe
        let zoe = ID16.random(), key = AccountKey(), id = zoe.uuidString
        let list = try SignedDeviceList(
            signing: DeviceListBuilder.first(account: zoe, accountKey: key.publicKey, device: (.random(), DeviceKey().publicKey), nowMs: 1), with: key
        )
        let friends = await probe.friends, conversations = await probe.conversations.map(\.id), requests = await probe.requests.map(\.id)
        await f.pair.server.inject(["kind": "account_deleted", "at": f.pair.clock.now, "account_id": id], to: "ana")
        try await eventually("the row is done") { await engine.isMarkedDeleted(zoe) }
        await engine.publishAll()
        #expect(await probe.friends == friends)
        #expect(await probe.conversations.map(\.id) == conversations)
        #expect(await probe.requests.map(\.id) == requests)
        #expect(await engine.contactRow(zoe) == "deleted, no name")
        await engine.syncSettings()
        #expect(await engine.pendingSettings().isEmpty)
        let record = try await accountsRecord(f)
        #expect(!String(decoding: MessagesEngine.settingsData(record), as: UTF8.self).contains(id))
        await engine.forgetPins()
        try await engine.offerList(list, of: zoe, source: .outOfBand(nowMs: 1))
        #expect(await engine.pin(of: zoe)?.deleted == true)
        await engine.forgetPins()
        #expect(await engine.pin(of: zoe)?.deleted == true)
        await stop(f)
    }

    // MARK: A full disk

    /// Setup on a full disk says it failed; no account is ready without its own pin.
    @Test func setupNeedsItsOwnPinStored() async throws {
        let f = try await friends(), engine = f.engine
        let refusals = try await f.pair.ana.refuseContactUpdates()
        await f.pair.server.expireSessions(of: "ana")
        await f.pair.server.dropStreams()
        try await eventually("Ana is signed out") { await f.pair.ana.probe.account.isReady == false }
        let earlier = refusals.count
        try? await engine.signInForDevelopment(name: "ana")
        try await eventually("setup was refused") { refusals.count > earlier }
        #expect(await f.pair.ana.probe.account.isReady == false)
        try await f.pair.ana.healWrites(.update, on: "contact")
        try await engine.signInForDevelopment(name: "ana")
        try await eventually("Ana is back") { await f.pair.ana.probe.account.isReady }
        await stop(f)
    }

    /// Someone new writes while the disk is full: their chat is not dropped, it comes once it is not.
    @Test func aNewChatWaitsForTheDisk() async throws {
        let f = try await friends(), server = f.pair.server, clock = f.pair.clock
        let zoe = await TestDevice.make(transport: server, baseURL: Pair.base, secret: "x", sleep: f.pair.sleep, now: { clock.now })
        try await zoe.signUp(name: "zoe", handle: "zoe")
        await zoe.engine.setActive(true)
        let refusals = try await f.pair.ana.refuseContactUpdates()
        let chat = try await zoe.engine.openConversation(withAccount: await f.pair.ana.accountID)
        _ = await zoe.send("hi", in: chat)
        try await eventually("the disk refused her") { refusals.count > 0 }
        #expect(await f.pair.ana.texts(in: chat).isEmpty)
        try await f.pair.ana.healWrites(.update, on: "contact")
        _ = await zoe.send("there", in: chat)
        try await eventually("both are here") { await f.pair.ana.texts(in: chat) == ["hi", "there"] }
        await stop(f, zoe)
    }

    /// The server says a friend's devices changed and the disk refuses the new list: the send waits
    /// between its tries, and goes once the disk takes it.
    @Test func aSendWhoseListIsRefusedWaits() async throws {
        // The test clock passes each wait whole: too many of them and the send gives up.
        // So only a few pass, and the next one stands until the disk is well.
        let waits = Waits()
        let f = try await friends(beforeSleep: { _ in await waits.take() }), engine = f.engine, server = f.pair.server, sleeps = f.pair.sleeps
        let key = try #require(try f.pair.ben.secrets.accountKey(f.ben))
        let head = try #require(await engine.pin(of: f.ben)).head
        let next = try SignedDeviceList(
            signing: DeviceListBuilder.next(after: head, adding: [(ID16.random(), DeviceKey().publicKey)], nowMs: f.pair.clock.now), with: key
        )
        await server.changeDevices(of: f.ben, to: next)
        try await f.pair.ana.failWrites(.update, on: "contact")
        let sent = await server.count("POST /v1/bundles"), slept = sleeps.all.count
        await waits.allow(3)
        _ = await f.pair.ana.send("three", in: f.pair.conversation)
        try await eventually("it was refused") { await server.count("POST /v1/bundles") > sent }
        try await eventually("it waited, and waits again") { await waits.isHeld }
        let tries = await server.count("POST /v1/bundles") - sent
        #expect(tries <= sleeps.all.count - slept + 2, "\(tries) tries without a wait between")
        #expect(await f.pair.ana.item("three", in: f.pair.conversation)?.delivery == .sending)
        try await f.pair.ana.healWrites(.update, on: "contact")
        await waits.open()
        try await eventually("the list is taken") { await engine.pin(of: f.ben)?.head == next }
        await server.changeDevices(of: f.ben, to: nil)
        try await eventually("it goes") { await f.pair.ana.item("three", in: f.pair.conversation)?.delivery ?? .sending >= .sent }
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
        let refusals = diskIsFull ? try await f.pair.ana.refuseContactUpdates() : nil
        if !diskIsFull { await server.fail("devices/history", times: 3) }
        let last = lists[2]
        await server.inject([
            "kind": "device_list", "at": f.pair.clock.now, "account_id": ben.uuidString,
            "list": ["dl": Base64URL.encode(last.dl), "sig": Base64URL.encode(last.sig)],
        ], to: "ana")
        if let refusals {
            try await eventually("the row was refused") { refusals.count > 0 }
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

    /// Two decisions asked for at once: the second sees what the first left. A check first, so the
    /// friend's next key waits.
    @Test func decisionsMadeAtOnceLandInOrder() async throws {
        let f = try await friends(), engine = f.engine, ben = f.ben
        await engine.setActive(false)
        let ben2 = try await newKey(f)
        let next = try #require(await ben2.engine.pin(of: ben)).head
        let store = try #require(await engine.store)
        let (release, busy) = try await occupy(store)
        let check = Task { await engine.matchCode(of: ben, key: f.first) }
        try await eventually("the check is under way") { await engine.isDecidingTrust }
        let list = Task { try? await engine.offerList(next, of: ben, source: .outOfBand(nowMs: 1)) }
        release.signal()
        _ = try await busy.value
        _ = await (check.value, list.value)
        #expect(await f.pair.ana.storedKeyState(of: ben) == 2)
        #expect(await engine.pin(of: ben)?.pinnedKey == f.first)
        #expect(await isVerified(f))
        await stop(f, ben2)
    }
}

extension MessagesEngine {
    fileprivate func appliedGeneration() async -> UInt64 { Self.generation(await knownSettings() ?? [:]) }

    fileprivate var isDecidingTrust: Bool { scope?.isDecidingTrust ?? false }

    fileprivate func isMarkedDeleted(_ account: ID16) -> Bool { scope?.trust.isMarkedDeleted(account) ?? false }

    fileprivate func contactRow(_ account: ID16) async -> String? {
        try? await store?.read { db in
            try Row.fetchOne(db, sql: "SELECT state, handle, display_name FROM contact WHERE account_id = ?", arguments: [account.uuidString]).map {
                "\(($0["state"] as Int64) == 3 ? "deleted" : "there"), \(($0["handle"] as String?) ?? ($0["display_name"] as String?) ?? "no name")"
            }
        } ?? nil
    }

    /// As a capture or an enrollment does: another store under the same session, the old one closed.
    fileprivate func replaceStore() {
        guard let s = scope, let old = s.store else { return }
        s.store = SessionStore(base: old.base)
        s.trust = s.trust.owed()
        old.lease.revoke()
    }

    /// The next session of the same account on the same store, as when the server ends this one.
    fileprivate func succeedSession() {
        _ = replaceSession(.adoptSameAccount) { old, new in
            new.stored = old.stored
            new.token = old.token
            new.own = old.own
            new.deviceKey = old.deviceKey
            new.store = old.store.map { SessionStore(base: $0.base) }
            new.carryOwedWrites(from: old)
        }
    }

    fileprivate func knownTrust(of account: ID16) async throws -> TrustEntry? {
        Self.trustEntries(in: try await readKnownSettings() ?? [:])[account]
    }

    fileprivate var waitingTurns: Int { scope?.trustTurns.count ?? 0 }

    /// As a ledger recovery does around its own store, which is gone again here.
    fileprivate func swapCacheAndBack() {
        guard let s = scope else { return }
        let saved = s.trust.interrupted()
        s.trust = saved.owed()
        s.trust = s.trust.owed()
    }

    fileprivate func applyInAnEndedSession(_ account: ID16, _ answer: Wire.DevicesResponse) async -> Set<ID16> {
        await Self.$bound.withValue(SessionKey(engine: UUID(), generation: 0)) { await applyDevicesResponses([(account, answer)]) }
    }

    /// The session is another one by the time the lists are in.
    fileprivate func loadPinsOfAnEndedSession(_ account: ID16) async -> Bool {
        await Self.$bound.withValue(SessionKey(engine: UUID(), generation: 0)) { await loadPins([account]) }
    }

    /// What only memory has of the record.
    fileprivate func forgetSeen() {
        scope?.seenSettings = nil
        scope?.lastSettings = nil
    }

    fileprivate func forgetPins() { scope?.trust = TrustCache() }

    fileprivate func breakRecord() async {
        try? await store?.write { db in try db.setEngineValue("settings.record", Data("not json".utf8)) }
        scope?.lastSettings = nil
    }

    fileprivate func hasReadableRecord() async -> Bool { (try? await trustEntries()) != nil }
}

/// How many writes the disk refused.
private final class Refusals: Sendable {
    private let counted = Mutex(0)
    var count: Int { counted.withLock { $0 } }
    func note() { counted.withLock { $0 += 1 } }
}

extension TestDevice {
    /// `failWrites(.update, on: "contact")` that tells of each refusal, so a test waits for one.
    /// `healWrites` ends it.
    fileprivate func refuseContactUpdates() async throws -> Refusals {
        let refusals = Refusals(), store = try #require(await engine.store)
        try await store.write { db in
            db.add(function: DatabaseFunction("note_refusal", argumentCount: 0) { _ in
                refusals.note()
                return nil
            })
            try db.execute(
                sql: "CREATE TEMP TRIGGER fail_UPDATE_contact BEFORE UPDATE ON main.contact BEGIN SELECT note_refusal(); SELECT RAISE(ABORT, 'injected write failure'); END"
            )
        }
        return refusals
    }
}
