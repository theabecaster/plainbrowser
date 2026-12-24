import Foundation
import PlainSQLite
@testable import Messages
import MessagesCore
import Testing

/// Trust and delivery correctness (docs/research/messages-review-2026-12-05.md package 3): an
/// accepted key change stays accepted, what waited on it follows, commits wait for a trusted key,
/// a new chat survives a network blip, and an unsigned server row never erases history.
@Suite(.serialized) struct TrustDeliveryTests {
    static let base = Pair.base

    private func count(_ d: TestDevice, _ sql: String) async -> Int64 {
        (try? await d.engine.store?.read { db in try db.int(sql) ?? 0 }) ?? -1
    }

    /// Review B4, M1, M3 and the restore loop: Ana's new phone replaces her key; Ben's held
    /// message shows after Accept, his own message waits and then reaches her, a relaunch keeps
    /// the change accepted, and a server restored to her old list leaves her out once, saying so.
    /// Runs on the live replace path (Pair.replaceKey, review B3).
    @Test func anAcceptedKeyChangeHoldsAcrossARelaunch() async throws {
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
        let anaID = await ana.accountID
        let anaAccount = try #require(ID16(uuidString: anaID))
        // Ben starts the chat: its create commit is signed by a key that stays.
        let conversation = try await ben.engine.openConversation(withAccount: anaID)
        _ = await ben.send("hello", in: conversation)
        try await eventually("Ana has it") { await ana.texts(in: conversation) == ["hello"] }
        await server.rememberList(of: "ana")
        // Ben scans Ana's code while her first key is current: verified, so her next key waits
        // for him ("hold only verified friends").
        let firstKey = try #require(try ana.secrets.accountKey(anaAccount))
        let scan = try await ben.engine.check(handle: "ana", k: SafetyNumber.codeFingerprint(accountKey: firstKey.publicKey), scanned: true)
        #expect(scan.state == .contact && scan.verified)
        _ = try await ben.engine.add(scan, n: nil)
        #expect(await ben.engine.pin(of: anaAccount)?.state == .verified)

        // Ana's new phone has no account key: she picks Set Up Again and the server takes the
        // new key (protocol §6 "Asking first", review B3).
        await ana.engine.setActive(false)
        await ana.probe.stop()
        let ana2 = try await Pair.replaceKey(of: "ana", on: server)
        #expect(try await ana2.engine.openConversation(withAccount: await ben.accountID) == conversation)
        _ = await ana2.send("new phone", in: conversation)
        try await eventually("held at Ben until he accepts") { await count(ben, "SELECT count(*) FROM held_envelope") == 1 }
        #expect(await ben.texts(in: conversation) == ["hello"])
        #expect(await ben.engine.pin(of: anaAccount)?.state == .changed)

        // Ben writes meanwhile: it waits, and says who it has not reached (M3).
        _ = await ben.send("while changed", in: conversation)
        try await eventually("Not delivered to ana") { await ben.item("while changed", in: conversation)?.notDeliveredTo == ["ana"] }

        // Accept: the held message shows (M1) and the waiting one reaches her (M3).
        await ben.engine.acceptCandidate(anaAccount, verified: false)
        try await eventually("the held message shows") { await ben.texts(in: conversation).contains("new phone") }
        #expect(await count(ben, "SELECT count(*) FROM held_envelope") == 0)
        try await eventually("the waiting message reaches Ana") { await ana2.texts(in: conversation).contains("while changed") }
        try await eventually("delivered to everyone") { await ben.item("while changed", in: conversation)?.notDeliveredTo == [] }

        // Accepted without a code: no longer verified, and a code of her first key no longer matches.
        #expect(await ben.engine.pin(of: anaAccount)?.state == .tofu)
        let stale = try await ben.engine.check(handle: "ana", k: SafetyNumber.codeFingerprint(accountKey: firstKey.publicKey), scanned: true)
        #expect(stale.state == .mismatch)

        // Relaunch Ben: the change stays accepted (B4), both ways.
        await ben.engine.setActive(false)
        await ben.probe.stop()
        let again = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x", secrets: benSecrets, directory: directory)
        try await eventually("Ben is back") { await again.probe.account.isReady }
        #expect(await again.engine.pin(of: anaAccount)?.state == .tofu)
        await again.engine.setActive(true)
        _ = await again.send("after relaunch", in: conversation)
        try await eventually("Ana gets it") { await ana2.texts(in: conversation).contains("after relaunch") }
        #expect(await again.item("after relaunch", in: conversation)?.notDeliveredTo == [])
        _ = await ana2.send("and back", in: conversation)
        try await eventually("Ben gets the answer") { await again.texts(in: conversation).contains("and back") }

        // A server restored to before the change shows Ana's first list (operations 7.7): the
        // send leaves her out and says so, instead of resealing to her until it fails.
        await server.restoreList(of: "ana")
        let posts = await server.count("POST /v1/bundles")
        _ = await again.send("during restore", in: conversation)
        try await eventually("left out once, said so") { await again.item("during restore", in: conversation)?.notDeliveredTo == ["ana"] }
        #expect(await again.item("during restore", in: conversation)?.delivery == .sent)
        #expect(await server.count("POST /v1/bundles") - posts <= 3)
        await again.engine.setActive(false)
        await ana2.engine.setActive(false)
        await again.probe.stop()
        await ana2.probe.stop()
    }

    /// Review M2: a commit row whose actor device is not trusted at its place in the queue is
    /// neither applied nor dropped. It waits, the rest of the queue goes on, and it applies when
    /// the device's list arrives.
    @Test func aCommitFromAnUnknownDeviceWaitsForItsList() async throws {
        let pair = try await Pair.make()
        let anaAccount = try #require(ID16(uuidString: await pair.ana.accountID))
        let conversation = try #require(ID16(uuidString: pair.conversation))
        _ = await pair.ana.send("first", in: pair.conversation)
        try await eventually("Ben has it") { await pair.ben.texts(in: pair.conversation) == ["first"] }
        let members = try #require(await pair.ben.engine.chain(of: conversation)).receiveState.members

        // A DM made again (protocol §10 rule 9), signed by a device that is in no list of Ana's.
        let device = ID16.random(), deviceKey = DeviceKey()
        let commit = try SignedCommit(
            signing: try Commit(
                conversationID: conversation, kind: .dm, predVersion: 0, predHash: .zero, op: .create, actorAccount: anaAccount,
                actorDevice: device, issuedAt: pair.clock.now, targets: [], members: members
            ),
            with: deviceKey
        )
        await pair.server.injectCommit(conversation, commit: commit, to: "ben")
        try await eventually("the commit waits") { await count(pair.ben, "SELECT count(*) FROM held_commit") == 1 }
        #expect(await pair.ben.engine.chain(of: conversation)?.receive.count == 1)
        // The queue goes on; what follows in this conversation waits behind the commit, at its
        // own place, never checked against the chain as it stood before it.
        _ = await pair.ana.send("still here", in: pair.conversation)
        try await eventually("the next row waits behind it") { await count(pair.ben, "SELECT count(*) FROM held_envelope WHERE reason = 2") == 1 }
        #expect(await pair.ben.texts(in: pair.conversation) == ["first"])

        // Ana's list now holds the device: the commit applies at its place.
        let accountKey = try #require(try pair.ana.secrets.accountKey(anaAccount))
        let head = try #require(await pair.ben.engine.pin(of: anaAccount)).head
        let next = try SignedDeviceList(
            signing: try DeviceListBuilder.next(after: head, adding: [(device, deviceKey.publicKey)], nowMs: pair.clock.now), with: accountKey
        )
        await pair.server.inject([
            "kind": "device_list", "at": pair.clock.now, "account_id": anaAccount.uuidString,
            "list": ["dl": Base64URL.encode(next.dl), "sig": Base64URL.encode(next.sig)],
        ], to: "ben")
        try await eventually("applied") { await count(pair.ben, "SELECT count(*) FROM held_commit") == 0 }
        #expect(await pair.ben.engine.chain(of: conversation)?.receive.count == 2)
        // The envelope behind it was checked at its place: Ana's phone still names the first
        // create commit, which no longer covers that place (a DM made again, rule 9).
        try await eventually("checked") { await count(pair.ben, "SELECT count(*) FROM held_envelope") == 0 }
        await pair.stop()
    }

    /// Review M2: a commit signed by a device its account removed before the row's place in the
    /// queue never moves the chain, whatever list it was once in: the conversation says it can't
    /// be verified.
    @Test func aCommitFromARemovedDeviceIsRefused() async throws {
        let pair = try await Pair.make()
        let anaAccount = try #require(ID16(uuidString: await pair.ana.accountID))
        let conversation = try #require(ID16(uuidString: pair.conversation))
        _ = await pair.ana.send("first", in: pair.conversation)
        try await eventually("Ben has it") { await pair.ben.texts(in: pair.conversation) == ["first"] }
        let members = try #require(await pair.ben.engine.chain(of: conversation)).receiveState.members
        let accountKey = try #require(try pair.ana.secrets.accountKey(anaAccount))
        let oldKey = try #require(try pair.ana.secrets.deviceKey())
        let oldDevice = try #require(await pair.ana.engine.own?.device)

        // Ana adds a device, then removes her first one; both lists reach Ben as queue rows.
        var head = try #require(await pair.ben.engine.pin(of: anaAccount)).head
        for change in [true, false] {
            let list = change
                ? try DeviceListBuilder.next(after: head, adding: [(ID16.random(), DeviceKey().publicKey)], nowMs: pair.clock.now)
                : try DeviceListBuilder.next(after: head, removing: [oldDevice], everRemoved: [oldDevice], nowMs: pair.clock.now)
            head = try SignedDeviceList(signing: list, with: accountKey)
            await pair.server.inject([
                "kind": "device_list", "at": pair.clock.now, "account_id": anaAccount.uuidString,
                "list": ["dl": Base64URL.encode(head.dl), "sig": Base64URL.encode(head.sig)],
            ], to: "ben")
        }
        try await eventually("removed at Ben") { await pair.ben.engine.pin(of: anaAccount)?.head.list.version == 3 }

        // Then a commit signed by the removed device's key.
        let commit = try SignedCommit(
            signing: try Commit(
                conversationID: conversation, kind: .dm, predVersion: 0, predHash: .zero, op: .create, actorAccount: anaAccount,
                actorDevice: oldDevice, issuedAt: pair.clock.now, targets: [], members: members
            ),
            with: oldKey
        )
        await pair.server.injectCommit(conversation, commit: commit, to: "ben")
        try await eventually("refused") {
            await count(pair.ben, "SELECT state FROM conversation WHERE server_id = '\(pair.conversation)'") == StoredConversationState.unverifiable.rawValue
        }
        #expect(await count(pair.ben, "SELECT count(*) FROM held_commit") == 0)
        await pair.stop()
    }

    /// Review M6: a new chat whose first row needs a fetch that fails for want of the network
    /// waits and comes again; it is never dropped.
    @Test func aNewChatSurvivesANetworkBlip() async throws {
        let server = FakeServer()
        let sleep: @Sendable (TimeInterval) async -> Void = { _ in try? await Task.sleep(for: .milliseconds(5)) }
        let ana = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x", sleep: sleep)
        let ben = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x", sleep: sleep)
        try await ana.signUp(name: "ana", handle: "ana")
        try await ben.signUp(name: "ben", handle: "ben")
        await ana.engine.setActive(true)
        // Ben is closed while Ana starts the chat; his first fetch of her keys then fails.
        await ben.engine.setActive(false)
        let conversation = try await ana.engine.openConversation(withAccount: await ben.accountID)
        _ = await ana.send("hi ben", in: conversation)
        try await eventually("sent") { await ana.item("hi ben", in: conversation)?.delivery ?? .sending >= .sent }
        await server.fail("/v1/accounts/\(await ana.accountID)/devices", times: 1)
        await ben.engine.setActive(true)
        try await eventually("the chat arrives") { await ben.texts(in: conversation) == ["hi ben"] }
        await ana.engine.setActive(false)
        await ben.engine.setActive(false)
        await ana.probe.stop()
        await ben.probe.stop()
    }

    /// Minor: the server's unsigned `conversation_state` row clears a request, never an accepted
    /// conversation's history.
    @Test func anUnsignedServerRowNeverErasesHistory() async throws {
        let pair = try await Pair.make()
        _ = await pair.ana.send("keep me", in: pair.conversation)
        try await eventually("Ben has it") { await pair.ben.texts(in: pair.conversation) == ["keep me"] }
        _ = await pair.ben.send("me too", in: pair.conversation)
        try await eventually("Ana has it") { await pair.ana.texts(in: pair.conversation).contains("me too") }
        // Even as a request first, then deleted (Codex round 1).
        for state in ["request", "deleted"] {
            await pair.server.inject([
                "kind": "conversation_state", "at": pair.clock.now, "conversation_id": pair.conversation, "state": state,
                "generation": NSNull(), "muted_until": NSNull(),
            ], to: "ben")
        }
        _ = await pair.ana.send("after", in: pair.conversation)
        try await eventually("the row was processed") { await pair.ben.texts(in: pair.conversation).contains("after") }
        #expect(await pair.ben.texts(in: pair.conversation) == ["keep me", "me too", "after"])
        await pair.stop()
    }

    /// Add Friends (add-friends-redesign §3.2), the order that hid requests: Ana's Add makes the DM
    /// and nothing else yet, and Ben's phone, online, reads the DM before any message. It is a
    /// request there (never a friend) until Ben accepts; Ana sees it as Requested until then.
    @Test func aDMReadBeforeItsFirstMessageIsARequest() async throws {
        let server = FakeServer()
        await server.setDMRequestsAtCreate(true)
        let ana = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x")
        let ben = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x")
        try await ana.signUp(name: "ana", handle: "ana")
        try await ben.signUp(name: "ben", handle: "ben")
        await ana.engine.setActive(true)
        await ben.engine.setActive(true)
        let anaID = await ana.accountID, benID = await ben.accountID
        // The request's message waits: Ben reads the bare DM first.
        await server.holdBundles(of: "ana", true)
        let check = try await ana.engine.check(handle: "ben", k: nil, scanned: false)
        let conversation = try await ana.engine.add(check, n: nil)
        try await eventually("Ben has a request") {
            await ben.probe.requests.contains { $0.id == conversation && $0.direction == .incoming && $0.from.id == anaID }
        }
        #expect(await !ben.probe.friends.contains { $0.id == anaID })
        #expect(await !ben.probe.conversations.contains { $0.id == conversation })
        #expect(await ana.probe.requests.contains { $0.id == conversation && $0.direction == .outgoing && $0.from.id == benID })
        // The request's message arrives: still a request.
        await server.holdBundles(of: "ana", false)
        try await Task.sleep(for: .milliseconds(300))
        #expect(await ben.probe.requests.contains { $0.id == conversation })
        // Ben accepts: friends both ways.
        try await ben.engine.accept(requestID: conversation)
        try await eventually("Ben's friend") { await ben.probe.friends.contains { $0.id == anaID } }
        try await eventually("Ana is told") { await !ana.probe.requests.contains { $0.id == conversation } }
        await ana.engine.setActive(false)
        await ben.engine.setActive(false)
        await ana.probe.stop()
        await ben.probe.stop()
    }

    /// Minor: a device-list change rewrites the extensions' trust snapshot at once.
    @Test func aDeviceListRowRefreshesTheSnapshot() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "plain-trust-snapshot-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let shared = MessagesSharedFiles(container: folder)
        let pair = try await Pair.make(shared: shared)
        _ = await pair.ben.send("hi", in: pair.conversation)
        try await eventually("Ana has it") { await pair.ana.texts(in: pair.conversation) == ["hi"] }
        let benAccount = try #require(ID16(uuidString: await pair.ben.accountID))
        let anaAccount = try #require(ID16(uuidString: await pair.ana.accountID))
        let anaDevice = try #require(await pair.ana.engine.own?.device)
        let key = try #require(try pair.ana.secrets.read(.snapshotKey))
        @Sendable func benVersion() -> UInt64? {
            guard let file = try? Data(contentsOf: shared.trustSnapshot) else { return nil }
            return TrustSnapshot.read(file: file, key: key, account: anaAccount, device: anaDevice)?.contact(benAccount)?.list.list.version
        }
        try await eventually("the snapshot holds Ben") { benVersion() == 1 }

        let accountKey = try #require(try pair.ben.secrets.accountKey(benAccount))
        let head = try #require(await pair.ana.engine.pin(of: benAccount)).head
        let next = try SignedDeviceList(
            signing: try DeviceListBuilder.next(after: head, adding: [(ID16.random(), DeviceKey().publicKey)], nowMs: pair.clock.now),
            with: accountKey
        )
        await pair.server.inject([
            "kind": "device_list", "at": pair.clock.now, "account_id": benAccount.uuidString,
            "list": ["dl": Base64URL.encode(next.dl), "sig": Base64URL.encode(next.sig)],
        ], to: "ana")
        try await eventually("the snapshot follows the new list") { benVersion() == 2 }
        await pair.stop()
    }

    /// Minor: a group name queued before a membership change names the state it is sealed at.
    @Test func aGroupNameNamesTheStateItIsSealedAt() throws {
        let before = Bytes32(Data(repeating: 1, count: 32))!, after = Bytes32(Data(repeating: 2, count: 32))!
        let content = OutboxContent(body: BodyEncoder.groupMeta(commit: before, name: "Trip"), envelopeClass: EnvelopeClass.control.rawValue, audience: .members)
        let sealed = MessagesEngine.sealedContent(content, kind: .control, at: after)
        guard case .groupMeta(let commit, .name(let name, of: _)) = try Body.parse(sealed.body) else { Issue.record("not a name"); return }
        #expect(commit == after)
        #expect(name == "Trip")
        // A photo too, with its ref and hash as they were queued.
        let hash = Crypto.sha256(Data("photo".utf8))
        let uploaded = MessagesEngine.Uploaded(id: .random(), key: Data(count: 32), sha256: hash, sealedSize: 1040, expiresAt: 9_999_999_999_999)
        let photo = OutboxContent(
            body: BodyEncoder.groupPhoto(commit: before, ref: uploaded.ref(w: 320, h: 320), hash: hash), envelopeClass: EnvelopeClass.control.rawValue,
            audience: .members
        )
        guard case .groupMeta(let moved, .photo(let ref, let named, of: nil)) = try Body.parse(MessagesEngine.sealedContent(photo, kind: .control, at: after).body) else {
            Issue.record("not a photo"); return
        }
        #expect(moved == after)
        #expect(ref.id == uploaded.id && ref.size == 1040 && named == hash)
        let none = OutboxContent(body: BodyEncoder.groupPhoto(commit: before, ref: nil, hash: nil), envelopeClass: EnvelopeClass.control.rawValue, audience: .members)
        guard case .groupMeta(after, .noPhoto(of: nil)) = try Body.parse(MessagesEngine.sealedContent(none, kind: .control, at: after).body) else {
            Issue.record("not a removal"); return
        }
        // Anything else is sealed as it was queued.
        let text = OutboxContent(body: BodyEncoder.text("hi"), envelopeClass: EnvelopeClass.message.rawValue, audience: .everyone)
        #expect(MessagesEngine.sealedContent(text, kind: .message, at: after) == text)
        #expect(MessagesEngine.sealedContent(content, kind: .control, at: before) == content)
    }
}
