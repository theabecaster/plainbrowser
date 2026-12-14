import Foundation
import PlainSQLite
@testable import Messages
import MessagesCore
import Testing

/// "Hold only verified friends" (owner, 2026-12-06; docs/decisions.md "Messages: key changes")
/// and round 2's group trust under a hostile server (docs/research/messages-review-2026-12-06.md
/// N12, N13, N14): an unverified friend's new key goes on with a quiet notice, a verified
/// friend's waits for Accept or Check Code on every device of the account, and commits shown
/// outside the queue never let a revoked key add a reader.
@Suite(.serialized) struct TrustPolicyTests {
    static let base = Pair.base

    private func count(_ d: TestDevice, _ sql: String) async -> Int64 {
        (try? await d.engine.store?.read { db in try db.int(sql) ?? 0 }) ?? -1
    }

    private func rows(_ d: TestDevice, _ conversation: String) async -> [MessageItem] {
        await d.engine.messages(conversationID: conversation, limit: 200).items.filter(\.isKeyChangeRow)
    }

    private func account(_ d: TestDevice) async throws -> ID16 { try #require(ID16(uuidString: await d.accountID)) }

    /// The friend's current account key, as their phone holds it.
    private func key(_ d: TestDevice) async throws -> Bytes32 {
        try #require(try d.secrets.accountKey(try await account(d))).publicKey
    }

    /// `d` scans `friend`'s code and adds them: verified, on the account (protocol §9B).
    private func verify(_ d: TestDevice, _ friend: TestDevice, handle: String) async throws {
        let scan = try await d.engine.check(handle: handle, k: SafetyNumber.codeFingerprint(accountKey: try await key(friend)), scanned: true)
        #expect(scan.verified)
        _ = try await d.engine.add(scan, n: nil)
        let friendAccount = try await account(friend)
        try await eventually("verified on the account") { await d.engine.accountTrust(friendAccount)?.verified == true }
    }

    /// Another phone of `first`'s account (the account key came through iCloud Keychain), online.
    private func phone(of first: TestDevice, name: String, server: FakeServer) async throws -> TestDevice {
        let secrets = InMemorySecretStore()
        let account = try await account(first)
        try secrets.store(try #require(try first.secrets.accountKey(account)), account: account)
        let d = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x", secrets: secrets)
        try await d.engine.signInForDevelopment(name: name)
        try await eventually("\(name)'s other phone is ready") { await d.probe.account.isReady }
        await d.engine.setActive(true)
        return d
    }

    /// Waits until `sender` has learned `phone`, a new device of `owner`'s account. The real
    /// server refuses a message that leaves out a current device (api §5 rule 7, 409
    /// `devices_changed`) and the sender reseals; the scripted server does not check, so a send
    /// before the new list arrived would never reach that phone.
    private func knows(_ sender: TestDevice, _ phone: TestDevice, of owner: TestDevice) async throws {
        let ownerAccount = try await account(owner)
        let device = try #require(await phone.engine.own?.device)
        try await eventually("the new phone is known") { await sender.engine.pin(of: ownerAccount)?.knownDevices[device] != nil }
    }

    private struct Chat {
        let server: FakeServer
        let ana: TestDevice
        let ben: TestDevice
        let conversation: String
    }

    /// Ana and Ben, a DM Ben started, one message through.
    private func chat() async throws -> Chat {
        let server = FakeServer()
        let ana = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x")
        let ben = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x")
        try await ana.signUp(name: "ana", handle: "ana")
        try await ben.signUp(name: "ben", handle: "ben")
        await ana.engine.setActive(true)
        await ben.engine.setActive(true)
        let conversation = try await ben.engine.openConversation(withAccount: await ana.accountID)
        _ = await ben.send("hello", in: conversation)
        try await eventually("Ana has it") { await ana.texts(in: conversation) == ["hello"] }
        return Chat(server: server, ana: ana, ben: ben, conversation: conversation)
    }

    /// Ana's next phone without the account key: Set Up Again, a new key, the chat open.
    private func newKey(_ old: TestDevice, server: FakeServer, ben: TestDevice) async throws -> TestDevice {
        await old.engine.setActive(false)
        await old.probe.stop()
        let next = try await Pair.replaceKey(of: "ana", on: server)
        _ = try await next.engine.openConversation(withAccount: await ben.accountID)
        return next
    }

    private func stop(_ devices: TestDevice...) async {
        for d in devices {
            await d.engine.setActive(false)
            await d.probe.stop()
        }
    }

    // MARK: The policy

    /// An unverified friend's new key is taken by itself: their message shows, nothing waits,
    /// the chat says so with the quiet notice (Check Code, no Accept), the list has no mark, and
    /// the account records the key as taken by itself.
    @Test func anUnverifiedFriendsNewKeyGoesOnQuietly() async throws {
        let c = try await chat()
        let anaAccount = try await account(c.ana)
        let ana2 = try await newKey(c.ana, server: c.server, ben: c.ben)
        _ = await ana2.send("new phone", in: c.conversation)
        try await eventually("it shows at once") { await c.ben.texts(in: c.conversation).contains("new phone") }
        #expect(await count(c.ben, "SELECT count(*) FROM held_envelope") == 0)
        #expect(await c.ben.engine.pin(of: anaAccount)?.state == .tofu)
        try await eventually("the quiet notice") { await rows(c.ben, c.conversation).count == 1 }
        let notice = try #require(await rows(c.ben, c.conversation).first?.keyChange)
        #expect(notice == MessageItem.KeyChange(isPending: false, isDevicesOnly: false, isQuiet: true))
        #expect(await c.ben.probe.conversations.first { $0.id == c.conversation }?.keyChanged.isEmpty == true)

        // Ben's answer goes straight to the new phone.
        _ = await c.ben.send("welcome back", in: c.conversation)
        try await eventually("Ana's new phone has it") { await ana2.texts(in: c.conversation).contains("welcome back") }
        #expect(await c.ben.item("welcome back", in: c.conversation)?.notDeliveredTo == [])
        let newKey = Base64URL.encode(try await key(ana2).raw)
        try await eventually("taken by itself, on the account") {
            guard let entry = await c.ben.engine.accountTrust(anaAccount) else { return false }
            return entry.key == newKey && !entry.verified && entry.auto
        }
        await stop(c.ben, ana2)
    }

    /// A verified friend's new key waits (the card, held messages, "Not delivered to …"); a code
    /// that shows the new key settles it as verified.
    @Test func aVerifiedFriendsNewKeyHoldsUntilTheCodeMatches() async throws {
        let c = try await chat()
        let anaAccount = try await account(c.ana)
        try await verify(c.ben, c.ana, handle: "ana")
        let ana2 = try await newKey(c.ana, server: c.server, ben: c.ben)
        _ = await ana2.send("new phone", in: c.conversation)
        try await eventually("held") { await count(c.ben, "SELECT count(*) FROM held_envelope") == 1 }
        #expect(await c.ben.engine.pin(of: anaAccount)?.state == .changed)
        try await eventually("the card waits") { await rows(c.ben, c.conversation).first?.keyChange?.isPending == true }
        #expect(await rows(c.ben, c.conversation).first?.keyChange?.isQuiet == false)
        _ = await c.ben.send("while changed", in: c.conversation)
        try await eventually("Not delivered to ana") { await c.ben.item("while changed", in: c.conversation)?.notDeliveredTo == ["ana"] }

        // Check Code with the new key: accepted, verified, and what waited goes.
        let scan = try await c.ben.engine.check(handle: "ana", k: SafetyNumber.codeFingerprint(accountKey: try await key(ana2)), scanned: true)
        #expect(scan.state == .identityChanged && scan.verified)
        _ = try await c.ben.engine.add(scan, n: nil)
        #expect(await c.ben.engine.pin(of: anaAccount)?.state == .verified)
        try await eventually("the held message shows") { await c.ben.texts(in: c.conversation).contains("new phone") }
        try await eventually("the waiting one reaches her") { await ana2.texts(in: c.conversation).contains("while changed") }
        await stop(c.ben, ana2)
    }

    /// Verifying later counts: after a quiet change, Ben checks the new code; the next change
    /// waits for him.
    @Test func verifyingLaterMakesTheNextChangeHold() async throws {
        let c = try await chat()
        let anaAccount = try await account(c.ana)
        let ana2 = try await newKey(c.ana, server: c.server, ben: c.ben)
        _ = await ana2.send("new phone", in: c.conversation)
        try await eventually("quietly taken") { await c.ben.texts(in: c.conversation).contains("new phone") }
        try await verify(c.ben, ana2, handle: "ana")
        #expect(await c.ben.engine.pin(of: anaAccount)?.state == .verified)

        let ana3 = try await newKey(ana2, server: c.server, ben: c.ben)
        _ = await ana3.send("another phone", in: c.conversation)
        try await eventually("held now") { await count(c.ben, "SELECT count(*) FROM held_envelope") == 1 }
        #expect(await c.ben.engine.pin(of: anaAccount)?.state == .changed)
        #expect(!(await c.ben.texts(in: c.conversation).contains("another phone")))
        try await eventually("the card waits") { await rows(c.ben, c.conversation).last?.keyChange?.isPending == true }
        await stop(c.ben, ana3)
    }

    // MARK: A new phone (N13)

    /// Ben verified Ana on his phone; her key changed while it was closed. Ben's new phone meets
    /// her new key first: it holds, exactly as his first phone does.
    @Test func aNewPhoneHoldsAVerifiedFriendsChangedKey() async throws {
        let c = try await chat()
        let anaAccount = try await account(c.ana)
        try await verify(c.ben, c.ana, handle: "ana")
        try await eventually("the mark reached the server") { await c.server.settings["ben"] != nil }
        await c.ben.engine.setActive(false)
        let ana2 = try await newKey(c.ana, server: c.server, ben: c.ben)

        let ben2 = try await phone(of: c.ben, name: "ben", server: c.server)
        try await knows(ana2, ben2, of: c.ben)
        _ = await ana2.send("new phone", in: c.conversation)
        try await eventually("held on the new phone", seconds: 20) { await ben2.engine.pin(of: anaAccount)?.state == .changed }
        try await eventually("the message waits") { await count(ben2, "SELECT count(*) FROM held_envelope") == 1 }
        #expect(!(await ben2.texts(in: c.conversation).contains("new phone")))
        try await eventually("the card waits there too") { await rows(ben2, c.conversation).first?.keyChange?.isPending == true }
        await stop(ben2, ana2)
        await c.ben.probe.stop()
    }

    /// The same, with a server that will not show Ana's earlier lists: the new phone still never
    /// trusts the key Ben did not verify (fail closed).
    @Test func aNewPhoneHoldsWhenTheServerHidesTheChain() async throws {
        let c = try await chat()
        let anaAccount = try await account(c.ana)
        try await verify(c.ben, c.ana, handle: "ana")
        try await eventually("the mark reached the server") { await c.server.settings["ben"] != nil }
        await c.ben.engine.setActive(false)
        let ana2 = try await newKey(c.ana, server: c.server, ben: c.ben)
        await c.server.refuse("/devices/history", times: 1000, status: 404, code: "not_found")

        let ben2 = try await phone(of: c.ben, name: "ben", server: c.server)
        try await knows(ana2, ben2, of: c.ben)
        _ = await ana2.send("new phone", in: c.conversation)
        try await eventually("held on the new phone", seconds: 20) { await ben2.engine.pin(of: anaAccount)?.state == .changed }
        try await eventually("the message waits") { await count(ben2, "SELECT count(*) FROM held_envelope") == 1 }
        #expect(!(await ben2.texts(in: c.conversation).contains("new phone")))
        await stop(ben2, ana2)
        await c.ben.probe.stop()
    }

    /// A server that shows the lists out of order (or not linked) gives no chain to read: the new
    /// phone still holds (Codex round 1).
    @Test func aNewPhoneHoldsWhenTheServerShowsABrokenChain() async throws {
        let c = try await chat()
        let anaAccount = try await account(c.ana)
        try await verify(c.ben, c.ana, handle: "ana")
        try await eventually("the mark reached the server") { await c.server.settings["ben"] != nil }
        await c.ben.engine.setActive(false)
        let ana2 = try await newKey(c.ana, server: c.server, ben: c.ben)
        await c.server.reverseListHistory("ana")

        let ben2 = try await phone(of: c.ben, name: "ben", server: c.server)
        try await knows(ana2, ben2, of: c.ben)
        _ = await ana2.send("new phone", in: c.conversation)
        try await eventually("held on the new phone", seconds: 20) { await ben2.engine.pin(of: anaAccount)?.state == .changed }
        try await eventually("the message waits") { await count(ben2, "SELECT count(*) FROM held_envelope") == 1 }
        await stop(ben2, ana2)
        await c.ben.probe.stop()
    }

    /// A held change of a friend verified on this phone stays held across a relaunch, even when
    /// the account's record says nothing (lost, or not written yet): the pin remembers why it
    /// waits (Codex round 1).
    @Test func aHeldChangeStaysHeldWithoutTheRecord() async throws {
        let server = FakeServer()
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-messages-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let benSecrets = InMemorySecretStore()
        let ana = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x")
        let ben = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x", secrets: benSecrets, directory: directory)
        try await ana.signUp(name: "ana", handle: "ana")
        try await ben.signUp(name: "ben", handle: "ben")
        await ana.engine.setActive(true)
        await ben.engine.setActive(true)
        let anaAccount = try await account(ana)
        let conversation = try await ben.engine.openConversation(withAccount: anaAccount.uuidString)
        _ = await ben.send("hello", in: conversation)
        try await eventually("Ana has it") { await ana.texts(in: conversation) == ["hello"] }
        try await verify(ben, ana, handle: "ana")
        let ana2 = try await newKey(ana, server: server, ben: ben)
        _ = await ana2.send("new phone", in: conversation)
        try await eventually("held") { await count(ben, "SELECT count(*) FROM held_envelope") == 1 }

        // The record is gone from this phone and the server will not give it.
        await ben.engine.setActive(false)
        await ben.probe.stop()
        _ = try await ben.engine.store?.write { db in try db.execute(sql: "DELETE FROM engine_value WHERE key LIKE 'settings.%'") }
        await server.refuse("/v1/account/settings", times: 1000, status: 503, code: "unavailable")
        let again = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x", secrets: benSecrets, directory: directory)
        try await eventually("Ben is back") { await again.probe.account.isReady }
        await again.engine.setActive(true)
        await again.engine.applyKeyPolicyToHeld()
        #expect(await again.engine.pin(of: anaAccount)?.state == .changed)
        #expect(await again.engine.accountTrust(anaAccount) == nil)
        #expect(!(await again.texts(in: conversation).contains("new phone")))
        await stop(again, ana2)
    }

    /// The account took Ana's earlier key without verifying it; her key changed since. Ben's new
    /// phone goes on with the new key, says so quietly, and the account records it.
    @Test func aNewPhoneGoesOnForAnUnverifiedFriend() async throws {
        let c = try await chat()
        let anaAccount = try await account(c.ana)
        let firstKey = Base64URL.encode(try await key(c.ana).raw)
        await c.ben.engine.noteSettings([.trust(anaAccount.uuidString, key: firstKey, verified: false)])
        try await eventually("on the account") { await c.server.settings["ben"] != nil }
        await c.ben.engine.setActive(false)
        let ana2 = try await newKey(c.ana, server: c.server, ben: c.ben)

        let ben2 = try await phone(of: c.ben, name: "ben", server: c.server)
        try await knows(ana2, ben2, of: c.ben)
        _ = await ana2.send("new phone", in: c.conversation)
        try await eventually("it shows", seconds: 20) { await ben2.texts(in: c.conversation).contains("new phone") }
        #expect(await ben2.engine.pin(of: anaAccount)?.state == .tofu)
        let newKey = Base64URL.encode(try await key(ana2).raw)
        try await eventually("the account follows") { await ben2.engine.accountTrust(anaAccount)?.key == newKey }
        try await eventually("the quiet notice") { await rows(ben2, c.conversation).first?.keyChange?.isQuiet == true }
        await stop(ben2, ana2)
        await c.ben.probe.stop()
    }

    /// The verified mark had not reached this phone when the new key came: it took the key, then
    /// the account's record holds it again. And the record keeps the mark: a key taken by itself
    /// never overwrites it.
    @Test func aPhoneThatMissedTheMarkHoldsOnceItArrives() async throws {
        let c = try await chat()
        let anaAccount = try await account(c.ana)
        let ana2 = try await newKey(c.ana, server: c.server, ben: c.ben)
        _ = await ana2.send("new phone", in: c.conversation)
        try await eventually("quietly taken") { await c.ben.texts(in: c.conversation).contains("new phone") }
        // Meanwhile, another of Ben's phones verified Ana's first key (written straight to the
        // record here, as that phone would).
        let firstKey = Base64URL.encode(try await key(c.ana).raw)
        let verifiedFirst = MessagesEngine.SettingsOp.trust(anaAccount.uuidString, key: firstKey, verified: true)
        var record = [String: Any]()
        MessagesEngine.apply(verifiedFirst, to: &record)
        MessagesEngine.apply(.trustAuto(anaAccount.uuidString, key: "later"), to: &record)
        #expect(((record["trust"] as? [String: Any])?[anaAccount.uuidString] as? [String: Any])?["key"] as? String == firstKey)
        // The same key seen unverified first changes nothing; the mark that follows still holds.
        await c.ben.engine.reconcileTrust(anaAccount, key: firstKey, verified: false, auto: false)
        #expect(await c.ben.engine.pin(of: anaAccount)?.state == .tofu)
        await c.ben.engine.reconcileTrust(anaAccount, key: firstKey, verified: true, auto: false)
        #expect(await c.ben.engine.pin(of: anaAccount)?.state == .changed)
        try await eventually("the card waits") { await rows(c.ben, c.conversation).last?.keyChange?.isPending == true }
        await stop(c.ben, ana2)
    }

    // MARK: A hostile server (N14, N12)

    private struct Group {
        let pair: Pair
        let group: ID16
        let anaAccount: ID16
        let oldDevice: ID16
        let oldKey: DeviceKey
        let newDevice: ID16
        let newKey: DeviceKey
    }

    /// Ana's group with Ben; then, as Ben sees it, Ana added a device and revoked her first one
    /// (its key now in a hostile server's hands).
    private func revokedGroup() async throws -> Group {
        let pair = try await Pair.make()
        let anaAccount = try #require(ID16(uuidString: await pair.ana.accountID))
        let groupID = try await pair.ana.engine.createGroup(name: "Trip", memberAccountIDs: [await pair.ben.accountID])
        let group = try #require(ID16(uuidString: groupID))
        try await eventually("Ben has the group") { await pair.ben.engine.chain(of: group) != nil }
        let accountKey = try #require(try pair.ana.secrets.accountKey(anaAccount))
        let oldKey = try #require(try pair.ana.secrets.deviceKey())
        let oldDevice = try #require(await pair.ana.engine.own?.device)
        let newDevice = ID16.random(), newKey = DeviceKey()
        var head = try #require(await pair.ben.engine.pin(of: anaAccount)).head
        for add in [true, false] {
            let list = add
                ? try DeviceListBuilder.next(after: head, adding: [(newDevice, newKey.publicKey)], nowMs: pair.clock.now)
                : try DeviceListBuilder.next(after: head, removing: [oldDevice], everRemoved: [oldDevice], nowMs: pair.clock.now)
            head = try SignedDeviceList(signing: list, with: accountKey)
            await pair.server.inject([
                "kind": "device_list", "at": pair.clock.now, "account_id": anaAccount.uuidString,
                "list": ["dl": Base64URL.encode(head.dl), "sig": Base64URL.encode(head.sig)],
            ], to: "ben")
        }
        try await eventually("revoked at Ben") { await pair.ben.engine.pin(of: anaAccount)?.head.list.version == 3 }
        return Group(pair: pair, group: group, anaAccount: anaAccount, oldDevice: oldDevice, oldKey: oldKey, newDevice: newDevice, newKey: newKey)
    }

    /// A commit after version `version` (hash `hash`): `op` by Ana's `device`, to `members`.
    private func commit(
        _ g: Group, version: UInt64, hash: Bytes32, op: CommitOp, targets: [ID16], members: [Member], device: ID16, key: DeviceKey
    ) throws -> SignedCommit {
        try SignedCommit(
            signing: try Commit(
                conversationID: g.group, kind: .group, predVersion: version, predHash: hash, op: op, actorAccount: g.anaAccount,
                actorDevice: device, issuedAt: g.pair.clock.now, targets: targets, members: members.sorted { $0.account < $1.account }
            ),
            with: key
        )
    }

    /// N14, the 409 path: a server answers Ben's send with a commit signed by Ana's revoked
    /// device that adds a reader. Ben never seals for it; the send goes once the server stops.
    @Test func aRevokedKeyNeverAddsAReaderThroughA409() async throws {
        let g = try await revokedGroup()
        let ben = g.pair.ben
        let state = try #require(await ben.engine.chain(of: g.group)).receiveState
        let eve = ID16.random()
        let add = try commit(
            g, version: state.version, hash: state.hash, op: .add, targets: [eve], members: state.members + [Member(account: eve, role: .member)],
            device: g.oldDevice, key: g.oldKey
        )
        let posts = await g.pair.server.count("POST /v1/bundles")
        await g.pair.server.answerStale(g.group, version: 2, commits: [(seq: 50, commit: add)], times: 2)
        _ = await ben.send("to the group", in: g.group.uuidString)
        try await eventually("answered stale twice") { await g.pair.server.count("POST /v1/bundles") - posts >= 2 }
        try await eventually("sent once the server stops", seconds: 20) {
            await ben.item("to the group", in: g.group.uuidString)?.delivery ?? .sending >= .sent
        }
        let chain = try #require(await ben.engine.chain(of: g.group))
        #expect(!chain.sendState.members.contains { $0.account == eve })
        #expect(chain.receiveState.version == 1)
        await g.pair.stop()
    }

    /// N14, the gap path: the server shows the revoked device's commit only when Ben fetches the
    /// commits a later row skipped. The group can't be verified; the reader is never added.
    @Test func aRevokedKeyNeverAddsAReaderThroughAGap() async throws {
        let g = try await revokedGroup()
        let ben = g.pair.ben
        let state = try #require(await ben.engine.chain(of: g.group)).receiveState
        let eve = ID16.random()
        let add = try commit(
            g, version: state.version, hash: state.hash, op: .add, targets: [eve], members: state.members + [Member(account: eve, role: .member)],
            device: g.oldDevice, key: g.oldKey
        )
        let benAccount = try #require(ID16(uuidString: await ben.accountID))
        let promote = try commit(
            g, version: 2, hash: add.commitHash, op: .promote, targets: [benAccount],
            members: add.commit.members.map { $0.account == benAccount ? Member(account: benAccount, role: .admin) : $0 },
            device: g.newDevice, key: g.newKey
        )
        await g.pair.server.injectGap(g.group, missing: [add], row: promote, to: "ben")
        try await eventually("can't be verified") {
            await count(ben, "SELECT state FROM conversation WHERE server_id = '\(g.group.uuidString)'") == StoredConversationState.unverifiable.rawValue
        }
        #expect(await count(ben, "SELECT membership_version FROM conversation WHERE server_id = '\(g.group.uuidString)'") == 1)
        await g.pair.stop()
    }

    /// Group photo, final review 4. Ben is removed by a commit that had to wait for its actor's
    /// key. When it is applied (not from the queue's own path), his phone keeps nothing of the
    /// group's photo or name: no row with the key, no file, no title, no line that says them.
    @Test func final4_leftViaAHeldCommitDropsPhotoKeyFileAndTitle() async throws {
        let pair = try await Pair.make()
        let anaAccount = try #require(ID16(uuidString: await pair.ana.accountID))
        let benAccount = try #require(ID16(uuidString: await pair.ben.accountID))
        try await verify(pair.ben, pair.ana, handle: "ana")
        let groupID = try await pair.ana.engine.createGroup(name: "Trip", memberAccountIDs: [benAccount.uuidString])
        let group = try #require(ID16(uuidString: groupID))
        try await eventually("Ben has the group") { await pair.ben.engine.chain(of: group) != nil }
        if await pair.ben.probe.requests.contains(where: { $0.id == groupID }) { try await pair.ben.engine.accept(requestID: groupID) }
        try await pair.ana.engine.setGroupPhoto(conversationID: groupID, jpeg: ProfilePhotoTests.photo(red: 0.5))
        try await eventually("Ben holds the photo and the name") {
            let photo = await count(pair.ben, "SELECT count(*) FROM attachment WHERE kind = 3 AND state = 2")
            let named = await count(pair.ben, "SELECT count(*) FROM conversation WHERE server_id = '\(groupID)' AND title = 'Trip' AND title_seq > 0")
            return photo == 1 && named == 1
        }
        let state = try #require(await pair.ben.engine.chain(of: group)).receiveState

        await pair.ana.engine.setActive(false)
        let ana2 = try await pair.replaceKey(of: "ana")
        let device = try #require(await ana2.engine.own?.device)
        let key = try #require(try ana2.secrets.deviceKey())
        try await eventually("Ben sees the change") {
            _ = try? await pair.ben.engine.refreshDevices(anaAccount)
            return await pair.ben.engine.pin(of: anaAccount)?.state == .changed
        }
        // Ana's new phone removes Ben: signed by her new key, which Ben has not accepted.
        let remove = try SignedCommit(
            signing: try Commit(
                conversationID: group, kind: .group, predVersion: state.version, predHash: state.hash, op: .remove, actorAccount: anaAccount,
                actorDevice: device, issuedAt: pair.clock.now, targets: [benAccount], members: state.members.filter { $0.account != benAccount }
            ),
            with: key
        )
        await pair.server.injectCommit(group, commit: remove, to: "ben")
        try await eventually("the removal waits") { await count(pair.ben, "SELECT count(*) FROM held_commit") == 1 }
        #expect(await count(pair.ben, "SELECT count(*) FROM attachment WHERE kind = 3") == 1)

        await pair.ben.engine.acceptKeyChange(accountID: anaAccount.uuidString, devicesOnly: false)
        try await eventually("applied after the Accept") { await count(pair.ben, "SELECT count(*) FROM held_commit") == 0 }
        try await eventually("Ben is out") { await count(pair.ben, "SELECT state FROM conversation WHERE server_id = '\(groupID)'") == StoredConversationState.left.rawValue }
        #expect(await count(pair.ben, "SELECT count(*) FROM attachment WHERE kind = 3") == 0)
        #expect(await count(pair.ben, "SELECT count(*) FROM conversation WHERE server_id = '\(groupID)' AND (title IS NOT NULL OR title_seq != 0 OR photo_seq != 0 OR photo_hash IS NOT NULL OR avatar_attachment_id IS NOT NULL)") == 0)
        #expect(await count(pair.ben, "SELECT count(*) FROM message WHERE kind = 3 AND (instr(CAST(card_data AS TEXT), '\"renamed\"') > 0 OR instr(CAST(card_data AS TEXT), '\"photo\"') > 0)") == 0)
        let folder = try #require(await pair.ben.engine.attachmentsDirectory())
        try await eventually("the photo's file is gone") {
            ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0.hasPrefix("avatar-") }.isEmpty
        }
        await ana2.engine.setActive(false)
        await ana2.probe.stop()
        await pair.stop()
    }

    /// N12: a group change that waits on a verified friend's new key waits past 30 days without
    /// killing the group, and applies once Ben accepts.
    @Test func aChangeHeldForAnAcceptNeverAgesOut() async throws {
        let pair = try await Pair.make()
        let anaAccount = try #require(ID16(uuidString: await pair.ana.accountID))
        let benAccount = try #require(ID16(uuidString: await pair.ben.accountID))
        try await verify(pair.ben, pair.ana, handle: "ana")
        let groupID = try await pair.ana.engine.createGroup(name: "Trip", memberAccountIDs: [benAccount.uuidString])
        let group = try #require(ID16(uuidString: groupID))
        try await eventually("Ben has the group") { await pair.ben.engine.chain(of: group) != nil }
        let state = try #require(await pair.ben.engine.chain(of: group)).receiveState

        await pair.ana.engine.setActive(false)
        let ana2 = try await pair.replaceKey(of: "ana")
        // Ana's new phone promotes Ben: signed by her new key, which Ben has not accepted.
        let device = try #require(await ana2.engine.own?.device)
        let key = try #require(try ana2.secrets.deviceKey())
        try await eventually("Ben sees the change") {
            _ = try? await pair.ben.engine.refreshDevices(anaAccount)
            return await pair.ben.engine.pin(of: anaAccount)?.state == .changed
        }
        let promote = try SignedCommit(
            signing: try Commit(
                conversationID: group, kind: .group, predVersion: state.version, predHash: state.hash, op: .promote, actorAccount: anaAccount,
                actorDevice: device, issuedAt: pair.clock.now, targets: [benAccount],
                members: state.members.map { $0.account == benAccount ? Member(account: benAccount, role: .admin) : $0 }
            ),
            with: key
        )
        await pair.server.injectCommit(group, commit: promote, to: "ben")
        try await eventually("the change waits") { await count(pair.ben, "SELECT count(*) FROM held_commit") == 1 }

        pair.clock.advance(31 * 86_400)
        await pair.ben.engine.resumeHeld(from: nil)
        #expect(await count(pair.ben, "SELECT state FROM conversation WHERE server_id = '\(groupID)'") != StoredConversationState.unverifiable.rawValue)
        #expect(await count(pair.ben, "SELECT count(*) FROM held_commit") == 1)

        await pair.ben.engine.acceptKeyChange(accountID: anaAccount.uuidString, devicesOnly: false)
        try await eventually("applied after the Accept") { await pair.ben.engine.chain(of: group)?.receiveState.version == 2 }
        #expect(await count(pair.ben, "SELECT count(*) FROM held_commit") == 0)
        await ana2.engine.setActive(false)
        await ana2.probe.stop()
        await pair.stop()
    }

    /// A pin that lands between the check and Add (the friend's message request arrived while the
    /// found card was up) keeps the Add when it holds the scanned key: the pin becomes verified.
    /// A pin of another key still ends the attempt, and nothing is verified.
    @Test func aPinThatLandsDuringTheScanKeepsTheAdd() async throws {
        let server = FakeServer()
        let ana = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x")
        let ben = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x")
        let cat = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x")
        try await ana.signUp(name: "ana", handle: "ana")
        try await ben.signUp(name: "ben", handle: "ben")
        try await cat.signUp(name: "cat", handle: "cat")
        await ben.engine.setActive(true)
        let anaAccount = try await account(ana)
        let scan = try await ben.engine.check(handle: "ana", k: SafetyNumber.codeFingerprint(accountKey: try await key(ana)), scanned: true)
        #expect(scan.state == .new && scan.verified)
        // Ana's request lands before Ben taps Add: her pin is taken by itself.
        try await ben.engine.refreshDevices(anaAccount)
        #expect(await ben.engine.pin(of: anaAccount)?.state == .tofu)
        _ = try await ben.engine.add(scan, n: nil)
        #expect(await ben.engine.pin(of: anaAccount)?.state == .verified)
        try await eventually("verified on the account") { await ben.engine.accountTrust(anaAccount)?.verified == true }

        // Cat sets up again between the check and Add: the key that lands is not the scanned one.
        let catAccount = try await account(cat)
        let stale = try await ben.engine.check(handle: "cat", k: SafetyNumber.codeFingerprint(accountKey: try await key(cat)), scanned: true)
        #expect(stale.state == .new)
        await stop(cat)
        let cat2 = try await Pair.replaceKey(of: "cat", on: server)
        try await ben.engine.refreshDevices(catAccount)
        await #expect(throws: MessagesError.notAllowed) { _ = try await ben.engine.add(stale, n: nil) }
        let newKey = try await key(cat2)
        #expect(await ben.engine.pin(of: catAccount)?.pinnedKey == newKey)
        #expect(await ben.engine.pin(of: catAccount)?.state == .tofu)
        await stop(ana, ben, cat2)
    }

    // MARK: Minors

    /// A card picture is read no further than its stated size (round 2 security minor).
    @Test func aDownloadStopsAtItsLimit() async throws {
        let transport = URLSessionTransport(protocolClasses: [BigBody.self])
        let url = try #require(URL(string: "https://fake.invalid/object"))
        await #expect(throws: URLError.self) { _ = try await transport.data(for: URLRequest(url: url), limit: 1000) }
        let (small, _) = try await transport.data(for: URLRequest(url: url), limit: BigBody.size)
        #expect(small.count == BigBody.size)
        var unsized = URLRequest(url: url)
        unsized.setValue("1", forHTTPHeaderField: "X-No-Length")
        await #expect(throws: URLError.self) { _ = try await transport.data(for: unsized, limit: 1000) }
    }

    /// Chunked download reuses the shared transfer session, enforces exact byte limits, and
    /// throttles progress callbacks while always reporting initial and final completion.
    @Test func downloadReusesSessionThrottlesProgressAndEnforcesLimit() async throws {
        let transport = URLSessionTransport(protocolClasses: [BigBody.self])
        let url = try #require(URL(string: "https://fake.invalid/object"))
        let dir = FileManager.default.temporaryDirectory.appending(path: "plain-dl-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            var values: [Double] = []
            func append(_ v: Double) { lock.withLock { values.append(v) } }
            var snapshot: [Double] { lock.withLock { values } }
        }
        // Two concurrent downloads on the same transport verify task-keyed routing and throttling.
        let dest1 = dir.appending(path: "a.bin")
        let dest2 = dir.appending(path: "b.bin")
        let p1 = Counter()
        let p2 = Counter()
        async let r1 = transport.download(URLRequest(url: url), limit: BigBody.size, to: dest1) { p1.append($0) }
        async let r2 = transport.download(URLRequest(url: url), limit: BigBody.size, to: dest2) { p2.append($0) }
        let (h1, h2) = try await (r1, r2)
        #expect(h1.statusCode == 200 && h2.statusCode == 200)
        #expect(try Data(contentsOf: dest1).count == BigBody.size)
        #expect(try Data(contentsOf: dest2).count == BigBody.size)
        // 16 chunks arrive in immediate succession: throttled to well below 16 callbacks, always ending at 1.0.
        #expect(!p1.snapshot.isEmpty && p1.snapshot.count < 16 && p1.snapshot.last == 1.0)
        #expect(!p2.snapshot.isEmpty && p2.snapshot.count < 16 && p2.snapshot.last == 1.0)

        // Over-limit download (without Content-Length) fails and removes partial file.
        let destOver = dir.appending(path: "over.bin")
        var unsized = URLRequest(url: url)
        unsized.setValue("1", forHTTPHeaderField: "X-No-Length")
        await #expect(throws: URLError.self) {
            _ = try await transport.download(unsized, limit: 1000, to: destOver) { _ in }
        }
        #expect(!FileManager.default.fileExists(atPath: destOver.path))
    }

    /// Chunked SSE stream splits lines across arbitrary chunk boundaries and flushes trailing bytes.
    @Test func streamFramesLinesAcrossChunks() async throws {
        let transport = URLSessionTransport(protocolClasses: [ChunkedSSE.self])
        let url = try #require(URL(string: "https://fake.invalid/events"))
        let (http, stream) = try await transport.stream(for: URLRequest(url: url))
        #expect(http.statusCode == 200)
        var lines: [String] = []
        for try await chunk in stream {
            lines.append(String(decoding: chunk, as: UTF8.self))
        }
        #expect(lines == ["event: meta\n", "data: {\"head\":1}\n", "\n", "event: heartbeat\n", "data: {}"])
    }
}

private final class ChunkedSSE: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "text/event-stream"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("event: me".utf8))
        client?.urlProtocol(self, didLoad: Data("ta\ndata: {\"head\":1}\n\nevent: heart".utf8))
        client?.urlProtocol(self, didLoad: Data("beat\ndata: {}".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

/// Serves `size` bytes, with a length header unless the request asks for none.
private final class BigBody: URLProtocol, @unchecked Sendable {
    static let size = 64 * 1024

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        var headers = ["Content-Type": "application/octet-stream"]
        if request.value(forHTTPHeaderField: "X-No-Length") == nil { headers["Content-Length"] = String(Self.size) }
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        for _ in 0..<(Self.size / 4096) { client?.urlProtocol(self, didLoad: Data(repeating: 7, count: 4096)) }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
