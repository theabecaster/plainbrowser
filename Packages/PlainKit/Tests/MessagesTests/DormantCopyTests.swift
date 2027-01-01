import Foundation
@testable import Messages
import MessagesCore
import PlainSQLite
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

    /// Ana's key changed, so two of Ben's messages left her out. He accepts while no device of hers
    /// can take a message.
    private func left(benAhead: UInt64 = 0, hasPrekeyLater: Bool = false) async throws -> Left {
        let server = FakeServer()
        var phones: [TestDevice] = []
        for name in ["ana", "ben", "cy"] {
            let ahead = name == "ben" ? benAhead : 0
            let d = await TestDevice.make(
                transport: server, baseURL: Pair.base, secret: "x", now: { UInt64(Date().timeIntervalSince1970 * 1000) + ahead }
            )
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
        let l = Left(server: server, ana: ana2, ben: ben, cy: cy, account: account, phone: phone, group: group)
        for text in ["one", "two"] {
            _ = await ben.send(text, in: group)
            try await eventually("Not delivered to ana") { await l.notDelivered(text) == ["ana"] }
            // Any word from Cy makes Ben's phone read whom no copy reached: none comes after the tries.
            try await receiptIsIn(for: text, from: ben, to: cy, in: group)
        }
        if hasPrekeyLater {
            let start = UInt64(Date().timeIntervalSince1970 * 1000) + MessagesRules.hourMs
            await server.setPrekeys("ana", phone, [try SignedPrekey(
                signing: Prekey(accountID: account, deviceID: phone, listVersion: 1, prekeyPub: PrekeyPrivate().publicKey, notBefore: start),
                with: try #require(try ana2.secrets.deviceKey())
            )])
            _ = try? await ben.engine.refreshDevices(account)
        } else {
            await server.setDormant(phone, true)
        }
        await ben.engine.acceptCandidate(account, verified: false)
        try await eventually("both copies were tried") {
            let made = await l.count("SELECT count(*) FROM message_exclusion WHERE copy_client_id IS NOT NULL")
            let left = await l.count("SELECT count(*) FROM outbox WHERE kind = 0")
            return made == 2 && left == 0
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
}
