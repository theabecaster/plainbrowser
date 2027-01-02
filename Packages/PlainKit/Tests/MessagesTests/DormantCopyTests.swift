import Foundation
@testable import Messages
import MessagesCore
import PlainSQLite
import Synchronization
import Testing

/// The copy of a group message for someone it left out (protocol §6 rule 2), while none of their
/// devices can take one: it is not delivered, it holds nothing, and it goes when they are back.
@Suite(.serialized, .timeLimit(.minutes(3))) struct DormantCopyTests {
    private struct Left {
        let server: FakeServer
        let ana: TestDevice
        let ben: TestDevice
        let cy: TestDevice
        let account: ID16
        let phone: ID16
        let group: String
        let clock: Clock
        var devices: String { "GET /v1/accounts/\(account.uuidString)/devices" }

        func count(_ sql: String) async -> Int64 {
            (try? await ben.engine.store?.read { db in try db.int(sql) ?? 0 }) ?? -1
        }

        func notDelivered(_ text: String) async -> [String]? { await ben.item(text, in: group)?.notDeliveredTo }

        /// The bundles Ben's account posted.
        func posted() async -> Int { await server.requests(forAccount: "ben").filter { $0 == "POST /v1/bundles" }.count }

        /// Nothing of Ben's is on its way: names and photos follow an Accept too.
        func sent() async throws {
            try await eventually("nothing on its way") { await count("SELECT count(*) FROM outbox") == 0 }
        }

        /// The texts whose copies the server took, in its order.
        func taken() async -> [String] {
            (try? await ben.engine.store?.read { db in
                try String.fetchAll(db, sql: "SELECT m.body FROM message_exclusion x JOIN message m ON m.id = x.message_id WHERE x.copy_seq IS NOT NULL ORDER BY x.copy_seq")
            }) ?? []
        }

        /// The copies' ids, by their message's place in the chat.
        func copies() async -> [String] {
            (try? await ben.engine.store?.read { db in
                try Data.fetchAll(db, sql: "SELECT x.copy_client_id FROM message_exclusion x JOIN message m ON m.id = x.message_id WHERE x.copy_client_id IS NOT NULL ORDER BY m.sort_key")
                    .compactMap { ID16($0)?.uuidString }
            }) ?? []
        }

        /// The copies of Ben's that reached her phone, in the order of her queue.
        func reached() async -> [String] {
            let copies = await copies()
            return await server.envelopeClients(to: phone, from: "ben").filter(copies.contains)
        }

        /// Her phone's only prekey is one whose window holds `time`, or begins then.
        func offer(from time: UInt64, listVersion: UInt64 = 1) async throws {
            await server.setPrekeys("ana", phone, [try SignedPrekey(
                signing: Prekey(accountID: account, deviceID: phone, listVersion: listVersion, prekeyPub: PrekeyPrivate().publicKey, notBefore: time),
                with: try #require(try ana.secrets.deviceKey())
            )])
        }

        /// Ben's clock goes off by so many days, and his messages are as if sent under it.
        func moveClock(_ days: Int64) async throws {
            let ms = days * Int64(MessagesRules.dayMs)
            try await ben.engine.store?.write { db in try db.execute(sql: "UPDATE message SET sent_at = sent_at + ?", arguments: [ms]) }
            clock.move(ms)
        }

        /// The first copy found nobody, the later ones wait, and the second stands still while it is sealed.
        func standStill() async throws {
            let store = try #require(await ben.engine.store), first = "message_id = (SELECT min(message_id) FROM message_exclusion)"
            try await rest()
            try await store.write { db in try db.execute(sql: "UPDATE message_exclusion SET delivered = 1 WHERE \(first)") }
            await server.hold(devices, of: "ben")
            await ben.engine.resendExcluded(to: account)
            try await eventually("the second asks") { await server.waitingCount(devices) == 1 }
            try await store.write { db in try db.execute(sql: "UPDATE message_exclusion SET delivered = 0 WHERE \(first)") }
        }

        /// Ben's card for the group waits for her too, and asks for her devices by itself: it goes.
        func rest() async throws {
            try await ben.engine.store?.write { db in try db.execute(sql: "DELETE FROM outbox WHERE kind <> 0") }
            try await eventually("nothing is sent") { await ben.engine.isSendingForTest == false }
        }

        /// No event says that a look made no try: one would show in this pause.
        func nothingFollows() async throws { try await Task.sleep(for: .milliseconds(700)) }

        /// Ben's next connect, with everything it does.
        func connectAgain() async throws {
            await server.dropStreams()
            try await eventually("away") { await ben.probe.connection != .connected }
            try await eventually("connected again") { await ben.probe.connection == .connected }
            try await eventually("its work is done") { await ben.engine.connectWorks == 0 }
        }

        func stop() async {
            for d in [ana, ben, cy] {
                await d.engine.setActive(false)
                await d.probe.stop()
            }
        }
    }

    /// Ben's phone's clock: the real one, moved by the test.
    private final class Clock: Sendable {
        private let offset = Mutex<Int64>(0)
        var now: UInt64 { UInt64(Int64(Date().timeIntervalSince1970 * 1000) + offset.withLock { $0 }) }
        func move(_ ms: Int64) { offset.withLock { $0 += ms } }
    }

    /// Ana's key changed, so two of Ben's messages left her out. He accepts while no device of hers
    /// can take a message.
    private func left(
        benAhead: UInt64 = 0, hasServerTime: Bool = true, hasPrekeyLater: Bool = false, texts: [String] = ["one", "two"],
        folder: URL? = nil, secrets: InMemorySecretStore = InMemorySecretStore(), sleep: (@Sendable (TimeInterval) async -> Void)? = nil
    ) async throws -> Left {
        let server = FakeServer(), clock = Clock()
        clock.move(Int64(benAhead))
        await server.setSendsDateHeader(hasServerTime)
        var phones: [TestDevice] = []
        for name in ["ana", "ben", "cy"] {
            let d = name == "ben"
                ? await TestDevice.make(transport: server, baseURL: Pair.base, secret: "x", secrets: secrets, directory: folder, sleep: sleep, now: { clock.now })
                : await TestDevice.make(transport: server, baseURL: Pair.base, secret: "x")
            try await d.signUp(name: name, handle: name)
            await d.engine.setActive(true)
            phones.append(d)
        }
        let (ana, ben, cy) = (phones[0], phones[1], phones[2])
        let anaID = await ana.accountID
        let account = try #require(ID16(uuidString: anaID))
        let group = try await ben.engine.createGroup(name: "Trip", memberAccountIDs: [anaID, await cy.accountID])
        for d in [ana, cy] { try await d.acceptRequest(group) }
        let key = try #require(try ana.secrets.accountKey(account))
        let scan = try await ben.engine.check(handle: "ana", k: SafetyNumber.codeFingerprint(accountKey: key.publicKey), scanned: true)
        _ = try await ben.engine.add(scan, n: nil)
        await ana.engine.setActive(false)
        await ana.probe.stop()
        let ana2 = try await Pair.replaceKey(of: "ana", on: server)
        try await eventually("Ben sees the change") { await ben.engine.pin(of: account)?.state == .changed }
        let phone = try #require(await ana2.engine.own).device
        let l = Left(server: server, ana: ana2, ben: ben, cy: cy, account: account, phone: phone, group: group, clock: clock)
        for text in texts {
            _ = await ben.send(text, in: group)
            try await eventually("Not delivered to ana") { await l.notDelivered(text) == ["ana"] }
            // Any word from Cy makes Ben's phone read whom no copy reached: none comes after the tries.
            try await receiptIsIn(for: text, from: ben, to: cy, in: group)
        }
        if hasPrekeyLater {
            try await l.offer(from: UInt64(Date().timeIntervalSince1970 * 1000) + MessagesRules.hourMs)
            _ = try? await ben.engine.refreshDevices(account)
        } else {
            await server.setDormant(phone, true)
        }
        await ben.engine.acceptCandidate(account, verified: false)
        try await eventually("all copies were tried") {
            let made = await l.count("SELECT count(*) FROM message_exclusion WHERE copy_client_id IS NOT NULL")
            let left = await l.count("SELECT count(*) FROM outbox WHERE kind = 0")
            return made == texts.count && left == 0
        }
        return l
    }

    /// Not delivered, not on its way, and nothing waits behind it.
    @Test func aCopyThatReachesNobodyHoldsNothing() async throws {
        let l = try await left()
        #expect(await l.notDelivered("one") == ["ana"])
        #expect(await l.notDelivered("two") == ["ana"])
        #expect(await l.ben.item("one", in: l.group)?.delivery ?? .sending >= .sent)
        #expect(await l.count("SELECT count(*) FROM message_exclusion WHERE delivered = 0 AND copy_seq IS NULL AND content IS NOT NULL") == 2)
        try await eventually("nothing waits to be sent") { await l.ben.probe.unsent == 0 }
        #expect(await l.ben.engine.sendsGoing() == false)
        _ = await l.ben.send("three", in: l.group)
        try await eventually("Cy has the next one") { await l.cy.texts(in: l.group).contains("three") }
        await l.stop()
    }

    /// Not dormant, but with no prekey for now: the copies do not wait in the queue either.
    @Test func aCopyWithNoPrekeyHoldsNothing() async throws {
        let l = try await left(hasPrekeyLater: true)
        #expect(await l.notDelivered("one") == ["ana"])
        #expect(await l.count("SELECT count(*) FROM message_exclusion WHERE delivered = 0 AND copy_seq IS NULL AND content IS NOT NULL") == 2)
        await l.stop()
    }

    /// Ben's clock is 5 minutes ahead of the server's: her message is still later than his try.
    @Test func theCopiesGoWhateverHisClockSays() async throws {
        let l = try await left(benAhead: 5 * 60_000)
        await l.server.setDormant(l.phone, false)
        _ = await l.ana.send("back", in: l.group)
        try await eventually("Ana has both") { await l.ana.texts(in: l.group).filter { ["one", "two"].contains($0) } == ["one", "two"] }
        await l.stop()
    }

    /// A connect asks nothing for her while she is away.
    @Test func aConnectAsksNothingWhileSheIsAway() async throws {
        let l = try await left()
        try await l.sent()
        let asked = await l.server.count(l.devices), posted = await l.posted()
        for _ in 0..<2 { try await l.connectAgain() }
        #expect(await l.server.count(l.devices) == asked)
        #expect(await l.posted() == posted)
        #expect(await l.notDelivered("one") == ["ana"])
        await l.stop()
    }

    /// Back with the same phone, seen by her next message or by the next look at her devices: both
    /// copies go, in the chat's order, once.
    @Test(arguments: [true, false]) func theCopiesGoWhenSheIsBack(_ byHerMessage: Bool) async throws {
        let l = try await left()
        await l.server.setDormant(l.phone, false)
        if byHerMessage {
            _ = await l.ana.send("back", in: l.group)
        } else {
            _ = try await l.ben.engine.refreshDevices(l.account)
        }
        try await eventually("Ana has both") { await l.ana.texts(in: l.group).contains("two") }
        try await eventually("delivered") {
            let one = await l.notDelivered("one"), two = await l.notDelivered("two")
            return one == [] && two == []
        }
        try await l.connectAgain()
        _ = try await l.ben.engine.refreshDevices(l.account)
        _ = await l.ben.send("last", in: l.group)
        try await eventually("Ana has the last") { await l.ana.texts(in: l.group).contains("last") }
        #expect(await l.ana.texts(in: l.group).filter { ["one", "two", "last"].contains($0) } == ["one", "two", "last"])
        await l.stop()
    }

    /// Her messages come in one page while the app was away.
    @Test func theCopiesGoAfterAPageOfHerMessages() async throws {
        let l = try await left()
        try await l.ben.engine.closeForTest()
        await l.server.setDormant(l.phone, false)
        for text in ["back", "again"] {
            _ = await l.ana.send(text, in: l.group)
            try await eventually("sent") { await l.ana.item(text, in: l.group)?.delivery ?? .sending >= .sent }
        }
        #expect(await !l.ben.engine.hasReadUnreached, "known from the store alone, as after a launch")
        await l.ben.engine.setActive(true)
        try await eventually("Ana has both") { await l.ana.texts(in: l.group).filter { ["one", "two"].contains($0) } == ["one", "two"] }
        await l.stop()
    }

    /// Back with a new phone while the old one stays away: its list row is the sign.
    @Test func theCopiesGoToHerNewPhone() async throws {
        let l = try await left()
        let now = UInt64(Date().timeIntervalSince1970 * 1000)
        let phone = ID16.random(), key = DeviceKey()
        let head = try #require(await l.ana.engine.pin(of: l.account)).head
        let next = try SignedDeviceList(
            signing: try DeviceListBuilder.next(after: head, adding: [(phone, key.publicKey)], nowMs: now),
            with: try #require(try l.ana.secrets.accountKey(l.account))
        )
        await l.server.publishLists("ana", [next])
        await l.server.setPrekeys("ana", phone, [try SignedPrekey(
            signing: Prekey(
                accountID: l.account, deviceID: phone, listVersion: next.list.version, prekeyPub: PrekeyPrivate().publicKey, notBefore: now - 60_000
            ), with: key
        )])
        await l.server.inject([
            "kind": "device_list", "at": now, "account_id": l.account.uuidString,
            "list": ["dl": Base64URL.encode(next.dl), "sig": Base64URL.encode(next.sig)],
        ], to: "ben")
        try await eventually("delivered") {
            let one = await l.notDelivered("one"), two = await l.notDelivered("two")
            return one == [] && two == []
        }
        let copies = (try? await l.ben.engine.store?.read { db in
            try Data.fetchAll(db, sql: "SELECT x.copy_client_id FROM message_exclusion x JOIN message m ON m.id = x.message_id ORDER BY m.sort_key")
                .compactMap { ID16($0)?.uuidString }
        }) ?? []
        let reached = await l.server.envelopeClients(to: phone, from: "ben").filter(copies.contains)
        #expect(copies.count == 2)
        #expect(reached == copies)
        await l.stop()
    }

    // MARK: The chat's order

    /// The later copies, never sealed, go behind an earlier one that is made again, each once. The drain
    /// is sealing the second one at that moment, and its work is dropped.
    @Test func aCopyMadeAgainTakesTheLaterOnesWithIt() async throws {
        let l = try await left(hasPrekeyLater: true, texts: ["one", "two", "three"])
        try await l.standStill()
        let before = await l.copies()
        try await l.offer(from: Self.hourAgo)
        await l.ben.engine.resendExcluded(to: l.account)
        let after = await l.copies()
        #expect(Set(before).isDisjoint(with: after) && after.count == 3)
        await l.server.release(l.devices)
        try await eventually("the server took all") { await l.taken().count == 3 }
        try await l.sent()
        #expect(await l.taken() == ["one", "two", "three"])
        #expect(await l.reached() == after)
        #expect(await l.server.postedBundleClientIDs.map(\.uuidString).filter(before.contains).isEmpty)
        let ids = before.map { "x'" + $0.replacingOccurrences(of: "-", with: "") + "'" }.joined(separator: ",")
        #expect(await l.count("SELECT count(*) FROM sent_record WHERE client_id IN (\(ids))") == 0)
        await l.stop()
    }

    /// She is back right after the first copy found nobody: none of the later ones goes before it.
    @Test func aCopyThatFindsNobodyTakesTheLaterOnesWithIt() async throws {
        let l = try await left(hasPrekeyLater: true, texts: ["one", "two", "three"])
        try await l.rest()
        await l.server.hold(l.devices, of: "ben")
        let asked = await l.server.count(l.devices)
        await l.ben.engine.resendExcluded(to: l.account)
        try await eventually("the first asks") { await l.server.waitingCount(l.devices) == 1 }
        await l.server.releaseOne(l.devices)
        try await eventually("it found nobody") { await l.count("SELECT count(*) FROM outbox WHERE kind = 0") < 3 }
        try await l.offer(from: Self.hourAgo)
        await l.server.release(l.devices)
        try await eventually("the later ones went too") { await l.count("SELECT count(*) FROM outbox WHERE kind = 0") == 0 }
        #expect(await l.server.count(l.devices) == asked + 1)
        #expect(await l.taken().isEmpty)
        _ = try await l.ben.engine.refreshDevices(l.account)
        try await eventually("the server took all") { await l.taken().count == 3 }
        try await l.sent()
        #expect(await l.taken() == ["one", "two", "three"])
        #expect(await l.reached() == l.copies())
        await l.stop()
    }

    /// The server may have a copy that was sealed: it keeps its id and its place, whatever became of its
    /// try. The one after it was not sealed, and goes behind the first.
    @Test(arguments: [true, false]) func aSealedCopyStaysAsItIs(_ isRefused: Bool) async throws {
        let l = try await left(hasPrekeyLater: true, texts: ["one", "two", "three"])
        try await l.standStill()
        await l.server.hold("POST /v1/bundles", of: "ben")
        try await l.offer(from: Self.hourAgo)
        // The answer to its own ask would take it back before it is sealed.
        await l.ben.engine.takesNoSignForTest()
        await l.server.releaseOne(l.devices)
        try await eventually("two is on its way") { await l.server.waitingCount("POST /v1/bundles") == 1 }
        if isRefused {
            // Ready again without its bundle or its record, as under a new device.
            try await l.ben.engine.store?.write { db in
                try db.execute(sql: "UPDATE outbox SET state = 1, bundle = NULL WHERE state = 2")
                try db.execute(sql: "DELETE FROM sent_record")
            }
        }
        let before = await l.copies()
        await l.ben.engine.resendExcluded(to: l.account)
        let after = await l.copies()
        #expect(after[0] != before[0] && after[1] == before[1] && after[2] != before[2])
        await l.server.release("POST /v1/bundles")
        await l.server.release(l.devices)
        try await eventually("the server took all") { await l.taken().count == 3 }
        try await l.sent()
        #expect(await l.taken() == ["two", "one", "three"])
        #expect(await l.reached() == [after[1], after[0], after[2]])
        await l.stop()
    }

    /// Nothing is made again, so nothing loses its place.
    @Test func copiesThatWaitKeepTheirPlace() async throws {
        let l = try await left(hasPrekeyLater: true)
        try await l.rest()
        await l.server.hold(l.devices, of: "ben")
        await l.ben.engine.resendExcluded(to: l.account)
        let before = await l.copies()
        await l.ben.engine.resendExcluded(to: l.account)
        #expect(await l.copies() == before)
        #expect(await l.count("SELECT count(*) FROM outbox WHERE kind = 0") == 2)
        await l.server.release(l.devices)
        await l.stop()
    }

    /// The same where a connect makes a copy that is still owed.
    @Test func aCopyOwedAtAConnectTakesTheLaterOneWithIt() async throws {
        let l = try await left(hasPrekeyLater: true)
        try await l.standStill()
        let store = try #require(await l.ben.engine.store)
        try await store.write { db in
            try db.execute(sql: "UPDATE message_exclusion SET copy_client_id = NULL WHERE message_id = (SELECT message_id FROM message_exclusion ORDER BY message_id LIMIT 1)")
        }
        try await l.offer(from: Self.hourAgo)
        await l.ben.engine.resendOwedExclusions()
        await l.server.release(l.devices)
        try await eventually("the server took both") { await l.taken().count == 2 }
        #expect(await l.taken() == ["one", "two"])
        #expect(await l.reached() == l.copies())
        await l.stop()
    }

    // MARK: One look a rest

    /// Her phone shows a prekey, but none that can be used now. Each copy's own look at her devices is
    /// no sign that she is back.
    @Test(arguments: [2, 4]) func whatCannotBeUsedIsNoSign(_ count: Int) async throws {
        let texts = (1...count).map { "text \($0)" }
        let l = try await left(hasPrekeyLater: true, texts: texts)
        let before = await l.copies(), tries = await l.ben.engine.triesForTest
        for _ in 0..<5 {
            _ = try await l.ben.engine.refreshDevices(l.account)
            l.clock.move(60_000)
        }
        try await l.nothingFollows()
        #expect(await l.copies() == before)
        #expect(await l.ben.engine.triesForTest == tries)
        #expect(await l.notDelivered(texts[0]) == ["ana"])
        // Back for real: each goes once, in order.
        try await l.offer(from: Self.hourAgo)
        _ = try await l.ben.engine.refreshDevices(l.account)
        try await eventually("the server took all") { await l.taken().count == count }
        try await l.sent()
        #expect(await l.taken() == texts)
        #expect(await l.reached() == l.copies())
        await l.stop()
    }

    /// Two people left out of the same messages: a look at one is no sign of the other.
    @Test func aLookAtOneIsNoSignOfAnother() async throws {
        let l = try await left(hasPrekeyLater: true)
        let cyID = await l.cy.accountID
        let cy = try #require(ID16(uuidString: cyID)), phone = try #require(await l.cy.engine.own).device
        await l.cy.engine.setActive(false)
        await l.server.setPrekeys("cy", phone, [try SignedPrekey(
            signing: Prekey(
                accountID: cy, deviceID: phone, listVersion: 1, prekeyPub: PrekeyPrivate().publicKey,
                notBefore: UInt64(Date().timeIntervalSince1970 * 1000) + MessagesRules.hourMs
            ), with: try #require(try l.cy.secrets.deviceKey())
        )])
        let store = try #require(await l.ben.engine.store)
        try await store.write { db in
            try db.execute(
                sql: "INSERT INTO message_exclusion (message_id, contact_id, content) SELECT message_id, (SELECT id FROM contact WHERE account_id = ?), content FROM message_exclusion",
                arguments: [cyID]
            )
        }
        await l.ben.engine.resendOwedExclusions()
        try await eventually("all four were tried") {
            let made = await l.copies().count, left = await l.count("SELECT count(*) FROM outbox WHERE kind = 0")
            return made == 4 && left == 0
        }
        let before = await l.copies(), tries = await l.ben.engine.triesForTest
        _ = try await l.ben.engine.refreshDevices(l.account)
        _ = try await l.ben.engine.refreshDevices(cy)
        try await l.nothingFollows()
        #expect(await l.copies() == before)
        #expect(await l.ben.engine.triesForTest == tries)
        await l.stop()
    }

    /// Her devices can be used as far as this phone knows, and still no copy reaches her: each look makes
    /// at most one try a rest, and the rests get longer. What a rest held back is tried at its end, or at a
    /// connect.
    @Test func afterATryALookWaitsForItsRest() async throws {
        let time = HandTime()
        let l = try await left(texts: ["one"], sleep: { await time.wait($0) })
        try await l.sent()
        time.hold()
        // Ben's store names her a member, the group's newest state does not.
        try await l.ben.engine.changeGroup(conversationID: l.group, change: .remove([l.account.uuidString]))
        let store = try #require(await l.ben.engine.store)
        try await eventually("she left") { await l.count("SELECT count(*) FROM member WHERE left_version IS NOT NULL") == 1 }
        try await store.write { db in try db.execute(sql: "UPDATE member SET left_version = NULL") }
        await l.server.setDormant(l.phone, false)
        var ids = Set(await l.copies())
        let start = ids.count, asked = await l.server.count(l.devices)
        for _ in 0..<60 {
            _ = try await l.ben.engine.refreshDevices(l.account)
            try await l.sent()
            ids.formUnion(await l.copies())
            l.clock.move(10_000)
        }
        // A clock set back is no way around a rest.
        l.clock.move(-3_600_000)
        let set = await l.copies()
        _ = try await l.ben.engine.refreshDevices(l.account)
        try await l.nothingFollows()
        #expect(await l.copies() == set)
        // Ten minutes: at once, then after 0.5, 1, 2, 5, 15, 30, 60 and 300 seconds at the earliest.
        #expect(ids.count - start >= 5 && ids.count - start <= 9, "\(ids.count - start) tries")
        let more = await l.server.count(l.devices) - asked - 61
        #expect(more <= 2 * (ids.count - start), "\(more) requests beside the looks")
        let last = await l.copies()
        _ = try await l.ben.engine.refreshDevices(l.account)
        try await l.nothingFollows()
        #expect(await l.copies() == last, "a look in the rest made a try")
        await l.ben.engine.resendOwedExclusions()
        try await eventually("a connect tries at once") { await l.copies() != last }
        await l.stop()
    }

    /// The list that signs her prekey is not known here: nothing is tried, so nothing is refused. The look
    /// that brings the list makes the copies.
    @Test func anUnknownListWaitsForTheLookThatBringsIt() async throws {
        let l = try await left()
        let now = UInt64(Date().timeIntervalSince1970 * 1000), before = await l.copies()
        let head = try #require(await l.ana.engine.pin(of: l.account)).head
        try await l.offer(from: Self.hourAgo, listVersion: head.list.version + 1)
        await l.server.setDormant(l.phone, false)
        _ = try await l.ben.engine.refreshDevices(l.account)
        try await l.nothingFollows()
        #expect(await l.copies() == before)
        #expect(await l.count("SELECT count(*) FROM outbox WHERE kind = 0") == 0, "a copy was refused for good")
        let next = try SignedDeviceList(
            signing: try DeviceListBuilder.next(after: head, adding: [(ID16.random(), DeviceKey().publicKey)], nowMs: now),
            with: try #require(try l.ana.secrets.accountKey(l.account))
        )
        await l.server.publishLists("ana", [next])
        _ = try await l.ben.engine.refreshDevices(l.account)
        try await eventually("the server took both") { await l.taken() == ["one", "two"] }
        #expect(await l.reached() == l.copies())
        await l.stop()
    }

    /// A clock off by more than a prekey's week, either way: the server's time says which prekey holds.
    @Test(arguments: [-8, 8]) func theCopiesGoWithAClockDaysOff(_ days: Int64) async throws {
        let l = try await left()
        try await l.moveClock(days)
        try await l.offer(from: Self.hourAgo)
        await l.server.setDormant(l.phone, false)
        _ = try await l.ben.engine.refreshDevices(l.account)
        try await eventually("the server took both") { await l.taken() == ["one", "two"] }
        #expect(await l.reached() == l.copies())
        await l.stop()
    }

    /// Two looks at her devices at once. The older one saw her away, and its answer comes last, while the
    /// first copy is on its way: the second still goes.
    @Test func anOlderAnswerThatComesLastStopsNoCopy() async throws {
        let l = try await left(), look = "/v1/accounts/\(l.account.uuidString)/devices"
        try await l.rest()
        // Her receipt for the first would be a new sign.
        await l.ana.engine.setActive(false)
        await l.server.holdAnswers(look, of: "ben", true)
        let older = Task { try await l.ben.engine.refreshDevices(l.account) }
        try await eventually("the older one is answered") { await l.server.answersWaiting(look) == 1 }
        await l.server.stopHoldingAnswers(look)
        await l.server.setDormant(l.phone, false)
        await l.server.hold("POST /v1/bundles", of: "ben")
        _ = try await l.ben.engine.refreshDevices(l.account)
        try await eventually("the first copy is on its way") { await l.server.waitingCount("POST /v1/bundles") == 1 }
        await l.server.releaseAnswers(look)
        _ = try await older.value
        await l.server.release("POST /v1/bundles")
        try await l.sent()
        #expect(await l.taken() == ["one", "two"])
        #expect(await l.reached() == l.copies())
        await l.stop()
    }

    /// With no time from the server the phone cannot tell, and tries nothing. Its first time makes the
    /// next look count.
    @Test(arguments: [-8, 8]) func aClockDaysOffAndNoServerTimeTriesNothing(_ days: Int64) async throws {
        let l = try await left(hasServerTime: false)
        try await l.moveClock(days)
        try await l.offer(from: Self.hourAgo)
        await l.server.setDormant(l.phone, false)
        let before = await l.copies()
        for _ in 0..<5 { _ = try await l.ben.engine.refreshDevices(l.account) }
        try await l.nothingFollows()
        #expect(await l.copies() == before)
        await l.server.setSendsDateHeader(true)
        _ = try await l.ben.engine.refreshDevices(l.account)
        try await eventually("the server took both") { await l.taken() == ["one", "two"] }
        #expect(await l.reached() == l.copies())
        await l.stop()
    }

    /// The app ends while she is away: after the launch her next word sends each copy once, in order.
    @Test func theCopiesGoAfterALaunch() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "copies-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let secrets = InMemorySecretStore(), texts = ["one", "two", "three"]
        let l = try await left(hasPrekeyLater: true, texts: texts, folder: folder, secrets: secrets)
        try await l.rest()
        await l.server.hold(l.devices, of: "ben")
        await l.ben.engine.resendExcluded(to: l.account)
        try await eventually("the first asks") { await l.server.waitingCount(l.devices) == 1 }
        await l.server.dropCancelledRequests()
        async let closed: Void = l.ben.engine.closeForTest()
        try await eventually("the app ends") { await l.ben.engine.isActiveForTest == false }
        await l.server.release(l.devices)
        try await closed
        await l.ben.probe.stop()
        #expect(await l.count("SELECT count(*) FROM outbox WHERE kind = 0") == 3)
        try await l.offer(from: Self.hourAgo)
        let ben = await TestDevice.make(transport: l.server, baseURL: Pair.base, secret: "x", secrets: secrets, directory: folder)
        try await eventually("Ben is back") { await ben.probe.account.isReady }
        await ben.engine.setActive(true)
        _ = await l.ana.send("back", in: l.group)
        let back = Left(server: l.server, ana: l.ana, ben: ben, cy: l.cy, account: l.account, phone: l.phone, group: l.group, clock: l.clock)
        try await eventually("the server took all") { await back.taken().count == 3 }
        try await back.sent()
        #expect(await back.taken() == texts)
        #expect(await back.reached() == back.copies())
        await back.stop()
    }

    private static var hourAgo: UInt64 { UInt64(Date().timeIntervalSince1970 * 1000) - MessagesRules.hourMs }

    /// After the resend window nothing goes, and nothing says it was delivered.
    @Test func afterTheWindowItStaysNotDelivered() async throws {
        let l = try await left()
        let store = try #require(await l.ben.engine.store)
        try await store.write { db in
            try db.execute(sql: "UPDATE message SET sent_at = sent_at - ? WHERE kind = 0", arguments: [Int64(MessagesRules.resendRequestWindowMs) + 1000])
        }
        await l.server.setDormant(l.phone, false)
        try await l.sent()
        let posted = await l.posted()
        _ = try await l.ben.engine.refreshDevices(l.account)
        try await eventually("the words kept for her are gone") { await l.count("SELECT count(*) FROM message_exclusion WHERE content IS NOT NULL") == 0 }
        #expect(await l.notDelivered("one") == ["ana"])
        #expect(await l.count("SELECT count(*) FROM outbox") == 0)
        #expect(await l.posted() == posted)
        await l.stop()
    }

    enum End: CaseIterable { case unsend, delete, leave, rejoin }

    /// Unsent, deleted with its chat, or for someone no longer in the group: no copy goes when she is
    /// back.
    @Test(arguments: End.allCases) func theseEndTheCopy(_ end: End) async throws {
        let l = try await left()
        switch end {
        case .unsend:
            for text in ["one", "two"] {
                let id = try #require(await l.ben.item(text, in: l.group)?.id)
                try await l.ben.engine.unsend(messageID: id, conversationID: l.group)
            }
        case .delete: try await l.ben.engine.deleteConversation(conversationID: l.group)
        case .leave: try await l.ben.engine.changeGroup(conversationID: l.group, change: .remove([l.account.uuidString]))
        case .rejoin:
            try await l.ben.engine.changeGroup(conversationID: l.group, change: .remove([l.account.uuidString]))
            try await eventually("she left") { await l.count("SELECT count(*) FROM member WHERE left_version IS NOT NULL") == 1 }
            try await l.ben.engine.changeGroup(conversationID: l.group, change: .add([l.account.uuidString]))
            try await eventually("she is back") { await l.count("SELECT count(*) FROM member g JOIN conversation v ON v.id = g.conversation_id WHERE v.kind = 1 AND g.left_version IS NULL") == 3 }
        }
        try await eventually("nothing on its way") { await l.count("SELECT count(*) FROM outbox") == 0 }
        await l.server.setDormant(l.phone, false)
        _ = try await l.ben.engine.refreshDevices(l.account)
        await l.ben.engine.resendExcluded(to: l.account)
        try await eventually("nothing on its way") { await l.count("SELECT count(*) FROM outbox") == 0 }
        #expect(await !l.ana.texts(in: l.group).contains { ["one", "two"].contains($0) })
        #expect(await l.count("SELECT count(*) FROM message_exclusion WHERE copy_seq IS NOT NULL") == 0)
        await l.stop()
    }
}

private extension MessagesEngine {
    var hasReadUnreached: Bool { scope?.unreached != nil }
    /// How often a copy found nobody.
    var triesForTest: Int { scope?.unreachedTries ?? -1 }
    var isActiveForTest: Bool { active }
    var isSendingForTest: Bool? { scope?.draining }
    /// As when every copy reached its person: a look at their devices says nothing.
    func takesNoSignForTest() { scope?.unreached = [:] }
}
