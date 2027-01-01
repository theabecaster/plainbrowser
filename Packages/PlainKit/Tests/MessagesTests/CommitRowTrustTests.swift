import BrowserCore
import Foundation
@testable import Messages
import MessagesCore
import PlainSQLite
import Testing

extension MessagesEngine {
    /// As after a relaunch: every pin is read from the store again.
    fileprivate func forgetPinsForTest() { scope?.trust = TrustCache() }
    fileprivate func forgetChainForTest(_ conversation: ID16) { chains[conversation] = nil }
}

/// Whose key signs a commit row (messages-protocol.md §10 rules 1, 2 and 4): the actor's list is
/// asked for when it is missing, the pin of the moment counts, and what cannot be read now waits.
@Suite(.serialized, .timeLimit(.minutes(3))) struct CommitRowTrustTests {
    /// A group of Ben and Ana. Ben is closed, his queue empty.
    private struct Group {
        let pair: Pair
        let id: ID16
        let ana: Own
        let ben: Own
        var engine: MessagesEngine { pair.ben.engine }
        var commits: String { "GET /v1/conversations/\(id.uuidString)/commits" }
        var lists: String { "GET /v1/accounts/\(ana.account.uuidString)/devices" }

        func version() async -> UInt64? { await engine.chain(of: id)?.receiveState.version }
        func held() async -> Int64 {
            (try? await engine.store?.read { db in try db.int("SELECT count(*) FROM held_commit") ?? 0 }) ?? -1
        }
    }

    private struct Own {
        let account: ID16
        let device: ID16
        let key: DeviceKey
    }

    private func own(_ d: TestDevice) async throws -> Own {
        let own = try #require(await d.engine.own)
        return Own(account: own.account, device: own.device, key: try #require(try d.secrets.deviceKey()))
    }

    private func group(madeByAna: Bool = false) async throws -> Group {
        let pair = try await Pair.make()
        let (maker, other) = madeByAna ? (pair.ana, pair.ben) : (pair.ben, pair.ana)
        let id = try await maker.engine.createGroup(name: "Trip", memberAccountIDs: [await other.accountID])
        let group = try #require(ID16(uuidString: id))
        try await eventually("the group") { await pair.ben.engine.chain(of: group)?.receiveState.version == 1 }
        try await pair.ben.engine.closeForTest()
        #expect(await pair.ben.engine.drainQueue())
        return Group(pair: pair, id: group, ana: try await own(pair.ana), ben: try await own(pair.ben))
    }

    /// The maker's commit that makes the other an admin comes only by `GET .../commits`; the next
    /// one, signed by the other's `signer`, is a row of Ben's queue.
    private func addGap(_ g: Group, by maker: Own, signer: Own) async throws {
        let state = try #require(await g.engine.chain(of: g.id)).receiveState
        func commit(_ op: CommitOp, by actor: Own, on target: Own, after version: UInt64, _ hash: Bytes32, maker role: MemberRole) throws -> SignedCommit {
            try SignedCommit(
                signing: Commit(
                    conversationID: g.id, kind: .group, predVersion: version, predHash: hash, op: op, actorAccount: actor.account,
                    actorDevice: actor.device, issuedAt: g.pair.clock.now, targets: [target.account],
                    members: state.members.map { Member(account: $0.account, role: $0.account == maker.account ? role : .admin) }
                ), with: actor.key
            )
        }
        let missing = try commit(.promote, by: maker, on: signer, after: state.version, state.hash, maker: .admin)
        let row = try commit(.demote, by: signer, on: maker, after: missing.commit.newVersion, missing.commitHash, maker: .member)
        await g.pair.server.injectGap(g.id, missing: [missing], row: row, to: "ben")
    }

    /// A phone the account added, in a list no row told Ben of.
    private func newPhone(_ g: Group, of owner: Own, _ device: TestDevice) async throws -> (phone: Own, list: SignedDeviceList) {
        let phone = Own(account: owner.account, device: ID16.random(), key: DeviceKey())
        let head = try #require(await g.engine.pin(of: owner.account)).head
        let next = try DeviceListBuilder.next(after: head, adding: [(phone.device, phone.key.publicKey)], nowMs: g.pair.clock.now)
        return (phone, try SignedDeviceList(signing: next, with: try #require(try device.secrets.accountKey(owner.account))))
    }

    // MARK: A gap before the row

    @Test func aRowAfterAGapAsksForItsActorsList() async throws {
        let g = try await group()
        let (phone, list) = try await newPhone(g, of: g.ana, g.pair.ana)
        await g.pair.server.publishLists("ana", [list])
        try await addGap(g, by: g.ben, signer: phone)
        let asked = await g.pair.server.count(g.lists)
        #expect(await g.engine.drainQueue())
        #expect(await g.version() == 3)
        #expect(await g.held() == 0)
        #expect(await g.pair.server.count(g.lists) == asked + 1)
        await g.pair.stop()
    }

    /// The server's list does not show the device yet: each try asks once, and the row goes on with
    /// the first list that does.
    @Test func aHeldRowAfterAGapAsksOnceATry() async throws {
        let g = try await group()
        let (phone, list) = try await newPhone(g, of: g.ana, g.pair.ana)
        try await addGap(g, by: g.ben, signer: phone)
        let asked = await g.pair.server.count(g.lists)
        #expect(await g.engine.drainQueue())
        #expect(await g.held() == 1)
        #expect(await g.pair.server.count(g.lists) == asked + 1)
        await g.engine.resumeHeld(from: nil)
        #expect(await g.held() == 1)
        #expect(await g.pair.server.count(g.lists) == asked + 2)
        await g.pair.server.publishLists("ana", [list])
        await g.engine.resumeHeld(from: nil)
        #expect(await g.held() == 0)
        #expect(await g.version() == 3)
        await g.pair.stop()
    }

    @Test(arguments: [(503, "unavailable"), (403, "http_403"), (426, "upgrade"), (429, "rate_limited")])
    func aRowAfterAGapWaitsWhileItsActorsListCannotBeRead(_ status: Int, _ code: String) async throws {
        let g = try await group()
        let (phone, list) = try await newPhone(g, of: g.ana, g.pair.ana)
        await g.pair.server.publishLists("ana", [list])
        try await addGap(g, by: g.ben, signer: phone)
        await g.pair.server.refuse(g.lists, times: 1000, status: status, code: code)
        #expect(await g.engine.drainQueue() == false)
        #expect(await g.version() == 1)
        #expect(await g.held() == 0)
        await g.pair.server.refuse(g.lists, times: 0, status: status, code: code)
        #expect(await g.engine.drainQueue())
        #expect(await g.version() == 3)
        await g.pair.stop()
    }

    /// The actor's identity change arrives while the commits before the row are fetched: the row
    /// waits for the Accept, then applies at its place.
    @Test func anIdentityChangeDuringTheGapHoldsTheRow() async throws {
        let g = try await group()
        try await addGap(g, by: g.ben, signer: g.ana)
        // Checked, so her next key waits for Ben.
        await g.engine.matchCode(of: g.ana.account, key: try #require(await g.engine.pin(of: g.ana.account)).pinnedKey)
        await g.pair.ana.engine.setActive(false)
        let ana2 = try await Pair.replaceKey(of: "ana", on: g.pair.server)
        #expect(await g.engine.pin(of: g.ana.account)?.state == .verified)
        let asked = await g.pair.server.count(g.commits)
        await g.pair.server.hold(g.commits)
        let drain = Task { await g.engine.drainQueue() }
        try await eventually("the commits are asked for") { await g.pair.server.count(g.commits) > asked }
        _ = try await g.engine.refreshDevices(g.ana.account)
        #expect(await g.engine.pin(of: g.ana.account)?.state == .changed)
        await g.pair.server.release(g.commits)
        #expect(await drain.value)
        #expect(await g.version() == 1)
        #expect(await g.held() == 1)
        await g.engine.acceptCandidate(g.ana.account, verified: false)
        #expect(await g.held() == 0)
        #expect(await g.version() == 3)
        await ana2.engine.setActive(false)
        await ana2.probe.stop()
        await g.pair.stop()
    }

    /// The same for the actor of a commit of the gap, while the row's own actor is looked up.
    @Test func anIdentityChangeInTheGapHoldsTheRow() async throws {
        let g = try await group(madeByAna: true)
        let (phone, list) = try await newPhone(g, of: g.ben, g.pair.ben)
        await g.pair.server.publishLists("ben", [list])
        try await addGap(g, by: g.ana, signer: phone)
        await g.engine.matchCode(of: g.ana.account, key: try #require(await g.engine.pin(of: g.ana.account)).pinnedKey)
        await g.pair.ana.engine.setActive(false)
        let ana2 = try await Pair.replaceKey(of: "ana", on: g.pair.server)
        let lists = "GET /v1/accounts/\(g.ben.account.uuidString)/devices"
        let asked = await g.pair.server.count(lists)
        await g.pair.server.hold(lists)
        let drain = Task { await g.engine.drainQueue() }
        try await eventually("the list is asked for") { await g.pair.server.count(lists) > asked }
        _ = try await g.engine.refreshDevices(g.ana.account)
        #expect(await g.engine.pin(of: g.ana.account)?.state == .changed)
        await g.pair.server.release(lists)
        #expect(await drain.value)
        #expect(await g.version() == 1)
        #expect(await g.held() == 1)
        await ana2.engine.setActive(false)
        await ana2.probe.stop()
        await g.pair.stop()
    }

    // MARK: A store that cannot be read

    /// Ana's pin is stored and cannot be read now, and the server refuses her list: Ben's new group
    /// comes once the store reads again.
    @Test func aNewGroupWaitsForAPinTheStoreCannotRead() async throws {
        let pair = try await Pair.make()
        try await pair.ben.engine.closeForTest()
        #expect(await pair.ben.engine.drainQueue())
        let id = try await pair.ana.engine.createGroup(name: "Trip", memberAccountIDs: [await pair.ben.accountID])
        let group = try #require(ID16(uuidString: id)), ana = try await own(pair.ana).account
        await pair.server.refuse("GET /v1/accounts/\(ana.uuidString)/devices", times: 1000, status: 404, code: "not_found")
        let store = try #require(await pair.ben.engine.store)
        try await store.write { db in try db.execute(sql: "ALTER TABLE contact_list RENAME TO away") }
        await pair.ben.engine.forgetPinsForTest()
        #expect(await pair.ben.engine.drainQueue() == false)
        try await store.write { db in try db.execute(sql: "ALTER TABLE away RENAME TO contact_list") }
        #expect(await pair.ben.engine.drainQueue())
        #expect(await pair.ben.engine.chain(of: group)?.receiveState.version == 1)
        await pair.stop()
    }

    /// The group's chain cannot be built again while its maker's pin cannot be read: another
    /// member's message waits.
    @Test func aMessageWaitsForAPinTheStoreCannotRead() async throws {
        let pair = try await Pair.make()
        let clock = pair.clock
        let cat = await TestDevice.make(transport: pair.server, baseURL: Pair.base, secret: "x", sleep: pair.sleep, now: { clock.now })
        try await cat.signUp(name: "cat", handle: "cat")
        await cat.engine.setActive(true)
        let id = try await pair.ana.engine.createGroup(name: "Trip", memberAccountIDs: [await pair.ben.accountID, await cat.accountID])
        let group = try #require(ID16(uuidString: id)), catID = try await own(cat).account
        for d in [pair.ben, cat] {
            try await eventually("the group") { await d.engine.chain(of: group) != nil }
            if await d.probe.requests.contains(where: { $0.id == id }) { try await d.engine.accept(requestID: id) }
        }
        try await pair.ben.engine.closeForTest()
        #expect(await pair.ben.engine.drainQueue())
        _ = await cat.send("hello", in: id)
        try await eventually("sent") { await cat.item("hello", in: id)?.delivery ?? .sending >= .sent }
        await pair.ben.engine.forgetPinsForTest()
        await pair.ben.engine.forgetChainForTest(group)
        #expect(await pair.ben.engine.pin(of: catID) != nil)
        let store = try #require(await pair.ben.engine.store)
        try await store.write { db in try db.execute(sql: "ALTER TABLE contact_list RENAME TO away") }
        #expect(await pair.ben.engine.drainQueue() == false)
        try await store.write { db in try db.execute(sql: "ALTER TABLE away RENAME TO contact_list") }
        #expect(await pair.ben.engine.drainQueue())
        #expect(await pair.ben.said(in: id) == ["hello"])
        await cat.engine.setActive(false)
        await cat.probe.stop()
        await pair.stop()
    }

    // MARK: The age of what waits

    /// Cat, whose new key waits for Ben, is in the group only by a commit he has not read. Cat's commit
    /// waits, and Ana's behind it, past the limit: both count from the Accept.
    @Test func aCommitBehindAnAcceptedOneCountsFromTheAccept() async throws {
        let g = try await group(madeByAna: true)
        let clock = g.pair.clock, server = g.pair.server
        let old = await TestDevice.make(transport: server, baseURL: Pair.base, secret: "x", sleep: g.pair.sleep, now: { clock.now })
        try await old.signUp(name: "cat", handle: "cat")
        let account = try #require(ID16(uuidString: await old.accountID))
        await g.engine.loadPins([account])
        _ = await g.engine.matchCode(of: account, key: try #require(await g.engine.pin(of: account)).pinnedKey)
        let new = try await g.pair.replaceKey(of: "cat"), cat = try await own(new)
        try await g.engine.refreshDevices(account)
        #expect(await g.engine.pin(of: account)?.state == .changed)

        let state = try #require(await g.engine.chain(of: g.id)).receiveState
        func commit(_ op: CommitOp, by actor: Own, on target: ID16, after version: UInt64, _ hash: Bytes32, _ members: [Member]) throws -> SignedCommit {
            try SignedCommit(
                signing: Commit(
                    conversationID: g.id, kind: .group, predVersion: version, predHash: hash, op: op, actorAccount: actor.account,
                    actorDevice: actor.device, issuedAt: clock.now, targets: [target], members: members
                ), with: actor.key
            )
        }
        let three = (state.members + [Member(account: account, role: .member)]).sorted { $0.account < $1.account }
        let added = try commit(.add, by: g.ana, on: account, after: state.version, state.hash, three)
        let left = try commit(.leave, by: cat, on: account, after: added.commit.newVersion, added.commitHash, state.members)
        let last = try commit(
            .promote, by: g.ana, on: g.ben.account, after: left.commit.newVersion, left.commitHash,
            state.members.map { Member(account: $0.account, role: .admin) }
        )
        await server.injectGap(g.id, missing: [added], row: left, to: "ben")
        await server.injectCommit(g.id, commit: last, to: "ben")
        #expect(await g.engine.drainQueue())
        #expect(await g.held() == 2)

        clock.advance(FixedChoices.messagesHeldCommitMaxAge + 86_400)
        await g.engine.resumeHeld(from: nil)
        #expect(await g.held() == 2)
        await g.engine.acceptKeyChange(accountID: account.uuidString, devicesOnly: false)
        #expect(await g.version() == 4)
        #expect(await g.held() == 0)
        await stop(old, new)
        await g.pair.stop()
    }

    // MARK: Lists this phone does not have

    /// Cat, whom Ben has a pin of and shares no chat with.
    private func known(cloud: InMemorySecretStore? = nil, clock: TestClock = TestClock()) async throws -> (server: FakeServer, ben: TestDevice, cat: TestDevice, account: ID16) {
        let server = FakeServer()
        let ben = await TestDevice.make(transport: server, baseURL: Pair.base, secret: "x", now: { clock.now })
        let cat = await TestDevice.make(transport: server, baseURL: Pair.base, secret: "x", cloud: cloud)
        try await ben.signUp(name: "ben", handle: "ben")
        try await cat.signUp(name: "cat", handle: "cat")
        let account = try #require(ID16(uuidString: await cat.accountID))
        await ben.engine.loadPins([account])
        try await ben.engine.closeForTest()
        return (server, ben, cat, account)
    }

    private func stop(_ devices: TestDevice...) async {
        for d in devices {
            await d.engine.setActive(false)
            await d.probe.stop()
        }
    }

    @Test func aNewGroupFromAKnownPersonsNewPhoneComes() async throws {
        let cloud = InMemorySecretStore()
        let (server, ben, cat, account) = try await known(cloud: cloud)
        let cat2 = await TestDevice.make(transport: server, baseURL: Pair.base, secret: "x", cloud: cloud)
        try await cat2.engine.signInForDevelopment(name: "cat")
        try await eventually("the new phone is ready") { await cat2.probe.account.isReady }
        let id = try await cat2.engine.createGroup(name: "Trip", memberAccountIDs: [await ben.accountID])
        #expect(await ben.engine.pin(of: account)?.head.list.version == 1)
        await server.refuse("/devices/history", times: 1, status: 503, code: "unavailable")
        #expect(await ben.engine.drainQueue() == false)
        #expect(await ben.engine.drainQueue())
        #expect(await ben.engine.pin(of: account)?.head.list.version == 2)
        #expect(await ben.engine.chain(of: try #require(ID16(uuidString: id))) != nil)
        await stop(ben, cat, cat2)
    }

    /// The newer list has another key, and Ben checked the first: the change waits for him, and the
    /// new key builds no chat meanwhile.
    @Test func aNewGroupNeverTakesANewKeyByItself() async throws {
        let (server, ben, cat, account) = try await known()
        await ben.engine.matchCode(of: account, key: try #require(await ben.engine.pin(of: account)).pinnedKey)
        let cat2 = try await Pair.replaceKey(of: "cat", on: server)
        let id = try await cat2.engine.createGroup(name: "Trip", memberAccountIDs: [await ben.accountID])
        #expect(await ben.engine.drainQueue())
        #expect(await ben.engine.pin(of: account)?.state == .changed)
        #expect(await ben.engine.chain(of: try #require(ID16(uuidString: id))) == nil)
        await stop(ben, cat, cat2)
    }

    /// `person`'s pin on Ben's phone starts at a list without the phone that signed so far.
    private func startPinLater(_ person: TestDevice, name: String, at ben: TestDevice, on server: FakeServer) async throws {
        let old = try await own(person), key = try #require(try person.secrets.accountKey(old.account))
        let next = try DeviceListBuilder.next(
            after: try #require(await ben.engine.pin(of: old.account)).head, adding: [(ID16.random(), DeviceKey().publicKey)],
            removing: [old.device], nowMs: UInt64(Date().timeIntervalSince1970 * 1000)
        )
        let list = try SignedDeviceList(signing: next, with: key)
        await server.publishLists(name, [list])
        await ben.engine.storePin(try ContactTrust(firstContact: list))
    }

    /// The group's maker signed with a phone since replaced, whose lists cannot be read now: another
    /// member's message waits. Refused for good, the queue goes on.
    @Test(arguments: [(503, "unavailable"), (404, "not_found")])
    func aMessageWaitsForItsChatsEarlierLists(_ status: Int, _ code: String) async throws {
        let pair = try await Pair.make()
        let clock = pair.clock
        let cat = await TestDevice.make(transport: pair.server, baseURL: Pair.base, secret: "x", sleep: pair.sleep, now: { clock.now })
        try await cat.signUp(name: "cat", handle: "cat")
        await cat.engine.setActive(true)
        let id = try await pair.ana.engine.createGroup(name: "Trip", memberAccountIDs: [await pair.ben.accountID, await cat.accountID])
        let group = try #require(ID16(uuidString: id))
        for d in [pair.ben, cat] {
            try await eventually("the group") { await d.engine.chain(of: group) != nil }
            if await d.probe.requests.contains(where: { $0.id == id }) { try await d.engine.accept(requestID: id) }
        }
        try await pair.ben.engine.closeForTest()
        #expect(await pair.ben.engine.drainQueue())
        _ = await cat.send("hello", in: id)
        try await eventually("sent") { await cat.item("hello", in: id)?.delivery ?? .sending >= .sent }
        try await startPinLater(pair.ana, name: "ana", at: pair.ben, on: pair.server)
        await pair.ben.engine.forgetChainForTest(group)
        await pair.server.refuse("/devices/history", times: 1000, status: status, code: code)
        #expect(await pair.ben.engine.drainQueue() == (status == 404))
        #expect(await pair.ben.engine.chain(of: group) == nil)
        if status != 404 {
            await pair.server.refuse("/devices/history", times: 0, status: status, code: code)
            #expect(await pair.ben.engine.drainQueue())
            #expect(await pair.ben.said(in: id) == ["hello"])
        }
        await stop(cat)
        await pair.stop()
    }

    /// Offline, what only shows or sends has the part of a DM's chain that can be checked; it is
    /// never kept for the queue.
    @Test func aChainBuiltInPartIsNotKept() async throws {
        let (server, ben, cat, account) = try await known()
        let id = try await ben.engine.openConversation(withAccount: account.uuidString)
        let dm = try #require(ID16(uuidString: id))
        #expect(await ben.engine.drainQueue())
        let first = try #require(await ben.engine.chain(of: dm)), signer = try await own(cat)
        let again = try SignedCommit(
            signing: Commit(
                conversationID: dm, kind: .dm, predVersion: 0, predHash: .zero, op: .create, actorAccount: account,
                actorDevice: signer.device, issuedAt: UInt64(Date().timeIntervalSince1970 * 1000), targets: [], members: first.receiveState.members
            ), with: signer.key
        )
        await server.injectCommit(dm, commit: again, to: "ben")
        #expect(await ben.engine.drainQueue())
        #expect(await ben.engine.chain(of: dm)?.receive.count == 2)
        try await startPinLater(cat, name: "cat", at: ben, on: server)
        await ben.engine.forgetChainForTest(dm)
        await server.refuse("/devices/history", times: 1000, status: 503, code: "unavailable")
        #expect(await ben.engine.chain(of: dm)?.receive.count == 1)
        await #expect(throws: (any Error).self) { try await ben.engine.storedChain(of: dm) }
        await server.refuse("/devices/history", times: 0, status: 503, code: "unavailable")
        #expect(try await ben.engine.storedChain(of: dm)?.receive.count == 2)
        await stop(ben, cat)
    }

    /// A DM whose second create commit is signed by a phone Cat has since removed, and Ben's phone
    /// has neither its chain nor the list with that phone, nor can it read one now.
    private func dmInPart(openedByCat: Bool, clock: TestClock = TestClock()) async throws -> (server: FakeServer, ben: TestDevice, cat: TestDevice, id: String, dm: ID16, second: SignedCommit) {
        let (server, ben, cat, account) = try await known(clock: clock)
        let id = openedByCat
            ? try await cat.engine.openConversation(withAccount: await ben.accountID)
            : try await ben.engine.openConversation(withAccount: account.uuidString)
        let dm = try #require(ID16(uuidString: id)), old = DeviceKey(), oldID = ID16.random()
        #expect(await ben.engine.drainQueue())
        let key = try #require(try cat.secrets.accountKey(account)), now = UInt64(Date().timeIntervalSince1970 * 1000)
        let pinned = try #require(await ben.engine.pin(of: account)).head
        let with = try SignedDeviceList(signing: try DeviceListBuilder.next(after: pinned, adding: [(oldID, old.publicKey)], nowMs: now), with: key)
        let without = try SignedDeviceList(signing: try DeviceListBuilder.next(after: with, removing: [oldID], nowMs: now), with: key)
        await ben.engine.storePin(try ContactTrust(firstContact: with))
        let second = try SignedCommit(
            signing: Commit(
                conversationID: dm, kind: .dm, predVersion: 0, predHash: .zero, op: .create, actorAccount: account, actorDevice: oldID,
                issuedAt: now, targets: [], members: try #require(await ben.engine.chain(of: dm)).receiveState.members
            ), with: old
        )
        await server.injectCommit(dm, commit: second, to: "ben")
        #expect(await ben.engine.drainQueue())
        #expect(await ben.engine.chain(of: dm)?.receive.count == 2)
        if openedByCat {
            await cat.engine.setActive(true)
            _ = await cat.send("one", in: id)
            try await eventually("sent") { await cat.item("one", in: id)?.delivery ?? .sending >= .sent }
        }
        await server.publishLists("cat", [with, without])
        await ben.engine.storePin(try ContactTrust(firstContact: without))
        await ben.engine.forgetChainForTest(dm)
        await server.refuse("/devices/history", times: 1000, status: 503, code: "unavailable")
        return (server, ben, cat, id, dm, second)
    }

    /// It names the first create, which the second replaced: never judged by the first alone.
    @Test func aMessageIsNotJudgedByAChainBuiltInPart() async throws {
        let (server, ben, cat, id, _, _) = try await dmInPart(openedByCat: true)
        // Two rows: they are taken as a batch.
        await server.inject(["kind": "later"], to: "ben")
        #expect(await ben.engine.drainQueue() == false)
        #expect(await ben.said(in: id) == [])
        await server.refuse("/devices/history", times: 0, status: 503, code: "unavailable")
        #expect(await ben.engine.drainQueue())
        await stop(ben, cat)
    }

    @Test func aStaleSendKeepsNoChainBuiltInPart() async throws {
        let (server, ben, cat, id, dm, second) = try await dmInPart(openedByCat: false)
        await server.answerStale(dm, version: 1, commits: [(3, second)], times: 1)
        await ben.engine.setActive(true)
        _ = await ben.send("hi", in: id)
        try await eventually("sent") { await ben.item("hi", in: id)?.delivery ?? .sending >= .sent }
        #expect(await ben.engine.chains[dm] == nil)
        await stop(ben, cat)
    }

    /// Messages Ben's phone holds behind a commit that waits.
    private func holdMessages(_ count: Int, from cat: TestDevice, to ben: TestDevice, in dm: ID16) async throws {
        let from = try await own(cat), to = try await own(ben), store = try #require(await ben.engine.store)
        for n in 1...count {
            let body = Data("{}".utf8), client = Identifiers.makeClientID(nowMs: UInt64(n))
            let header = EnvelopeHeader(
                envelopeClass: .message, notify: .normal, conversationID: dm, membershipVersion: 1, membershipHash: .zero,
                senderAccount: from.account, senderDevice: from.device, recipientAccount: to.account, recipientDevice: to.device,
                prekeyID: ID16.random(), clientID: client, senderTs: UInt64(n), reply: nil, bodyLen: UInt32(body.count), bodyHash: Crypto.sha256(body)
            ).encoded()
            let bytes = SignedBlob.encode(header, SignedBlob.encode(body, try from.key.signing.sign(Envelope.signedBytes(header: header))))
            try await store.write { db in
                try db.execute(
                    sql: """
                        INSERT INTO held_envelope (queue_number, seq, conversation_server_id, sender_account, sender_device, client_id, reason, plaintext, received_at, server_at)
                        VALUES (?, ?, ?, ?, ?, ?, 2, ?, 1, 1)
                        """,
                    arguments: [Int64(n), Int64(100 + n), dm.uuidString, from.account.uuidString, from.device.uuidString, client.bytes, bytes]
                )
            }
        }
    }

    /// Two messages of one chat are held: its lists are asked for once a pass.
    @Test func heldMessagesAskForTheirChatsListsOnce() async throws {
        let (server, ben, cat, id, dm, _) = try await dmInPart(openedByCat: false)
        try await holdMessages(2, from: cat, to: ben, in: dm)
        let before = await server.count("/devices/history")
        await ben.engine.recheckHeld(.conversation(dm))
        #expect(await server.count("/devices/history") - before == 1)
        await stop(ben, cat)
    }

    /// What waits in a chat that was deleted, or cannot be verified, while its lists cannot be read:
    /// only the second is known to apply nothing more.
    @Test(arguments: [(StoredConversationState.deleted, Int64(1)), (.unverifiable, 0)])
    func aHeldCommitStaysWhileItsChatCannotBeRead(_ state: StoredConversationState, _ left: Int64) async throws {
        let (server, ben, cat, id, dm, second) = try await dmInPart(openedByCat: false)
        let from = try await own(cat), store = try #require(await ben.engine.store)
        let third = try SignedCommit(
            signing: Commit(
                conversationID: dm, kind: .dm, predVersion: 0, predHash: .zero, op: .create, actorAccount: from.account,
                actorDevice: from.device, issuedAt: second.commit.issuedAt + 1, targets: [], members: second.commit.members
            ), with: from.key
        )
        try await store.write { db in
            try db.execute(sql: "UPDATE conversation SET state = ? WHERE server_id = ?", arguments: [state.rawValue, id])
            try db.execute(
                sql: "INSERT INTO held_commit (queue_number, seq, conversation_server_id, actor_account, change, received_at) VALUES (100, 100, ?, ?, ?, ?)",
                arguments: [id, from.account.uuidString, SignedBlob.encode(third.c, third.sig), Int64(second.commit.issuedAt)]
            )
        }
        try await holdMessages(1, from: cat, to: ben, in: dm)
        func count(_ table: String) async throws -> Int64? { try await store.read { db in try db.int("SELECT count(*) FROM \(table)") } }
        await ben.engine.resumeHeld(from: nil)
        #expect(try await count("held_commit") == left)
        #expect(try await count("held_envelope") == left)
        await server.refuse("/devices/history", times: 0, status: 503, code: "unavailable")
        await ben.engine.resumeHeld(from: nil)
        #expect(try await count("held_commit") == 0)
        if state == .deleted { #expect(await ben.engine.chain(of: dm)?.receive.count == 3) }
        await stop(ben, cat)
    }

    /// Sending and showing use what is known, and do not repeat a request that just failed. A queue
    /// row always asks.
    @Test func aFailedListHistoryIsNotAskedForAtEachSend() async throws {
        let clock = TestClock()
        let (server, ben, cat, _, dm, _) = try await dmInPart(openedByCat: false, clock: clock)
        let before = await server.count("/devices/history")
        func asked() async -> Int { await server.count("/devices/history") - before }
        for _ in 0..<3 { #expect(await ben.engine.chain(of: dm)?.receive.count == 1) }
        #expect(await asked() == 1)
        await #expect(throws: (any Error).self) { try await ben.engine.storedChain(of: dm) }
        #expect(await asked() == 2)
        clock.advance(FixedChoices.messagesListHistoryRetryDelay)
        for _ in 0..<2 { _ = await ben.engine.chain(of: dm) }
        #expect(await asked() == 3)
        await server.refuse("/devices/history", times: 0, status: 503, code: "unavailable")
        #expect(try await ben.engine.storedChain(of: dm)?.receive.count == 2)
        await stop(ben, cat)
    }

    // MARK: A long gap

    /// More commits than 50 pages hold: all of them are read, and the row applies.
    @Test func aRowAfterALongGapApplies() async throws {
        let g = try await group()
        let state = try #require(await g.engine.chain(of: g.id)).receiveState
        var version = state.version, hash = state.hash, commits = [SignedCommit]()
        for step in 0..<5002 {
            let role: MemberRole = step % 2 == 0 ? .admin : .member
            let next = try SignedCommit(
                signing: Commit(
                    conversationID: g.id, kind: .group, predVersion: version, predHash: hash, op: role == .admin ? .promote : .demote,
                    actorAccount: g.ben.account, actorDevice: g.ben.device, issuedAt: g.pair.clock.now, targets: [g.ana.account],
                    members: state.members.map { Member(account: $0.account, role: $0.account == g.ana.account ? role : .admin) }
                ), with: g.ben.key
            )
            commits.append(next)
            version = next.commit.newVersion
            hash = next.commitHash
        }
        await g.pair.server.injectGap(g.id, missing: Array(commits.dropLast()), row: try #require(commits.last), to: "ben")
        #expect(await g.engine.drainQueue())
        #expect(await g.version() == version)
        await g.pair.stop()
    }
}
