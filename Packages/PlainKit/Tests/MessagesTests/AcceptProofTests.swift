import BrowserCore
import Foundation
@testable import Messages
import MessagesCore
import PlainSQLite
import Testing

extension MessagesEngine {
    /// Moves the day from which an accept needs proof (0: passed; `.max`: never).
    func setAcceptProofFrom(_ ms: UInt64) { acceptProofFrom = ms }
}

extension MessagesEngine {
    /// As when the account verified a key none of its lists holds (`ContactTrust.holdForReview`).
    func holdPinForReview(_ account: ID16) async {
        guard var t = trust[account] else { return }
        t.holdForReview(source: .outOfBand(nowMs: nowMs))
        await storePin(t)
    }
}

/// An accept is proved by the friend's phone (protocol §10A, api §8 "Accept proofs"). Ana asks Ben.
/// Her phone ends the wait and sends him her name only on his device's signed word: his accept
/// statement, or a message he wrote her. The server's bare word counts until the cut-over and never
/// after.
@Suite(.serialized) struct AcceptProofTests {
    let server = FakeServer()
    static let base = URL(string: "https://fake.invalid")!
    private let media = MediaTests()

    private func signUp(_ handle: String, name: String, cloud: InMemorySecretStore? = nil) async throws -> TestDevice {
        let d = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x", cloud: cloud)
        try await d.signUp(name: handle, handle: handle)
        if !name.isEmpty { try await d.engine.setProfile(MessagesProfile(name: name)) }
        try await connect(d)
        return d
    }

    private func connect(_ d: TestDevice) async throws {
        await d.engine.setActive(true)
        try await eventually("connected", seconds: 30) { await d.probe.connection == .connected }
    }

    private func stop(_ devices: TestDevice...) async {
        for d in devices {
            await d.engine.setActive(false)
            await d.probe.stop()
        }
    }

    private func name(_ d: TestDevice, of account: String) async -> String? {
        let store = await d.engine.store
        return (try? await store?.read { db in
            try String.fetchOne(db, sql: "SELECT display_name FROM contact WHERE account_id = ?", arguments: [account])
        }) ?? nil
    }

    /// `waits` is worked out by the engine (`waitsSQL`), not a stored column.
    private func flags(_ d: TestDevice, _ conversation: String) async -> String {
        let store = await d.engine.store, waits = await d.engine.waitsSQL()
        let text = (try? await store?.read { db -> String? in
            try Row.fetchOne(db, sql: "SELECT \(waits) AS waits, c.accept_proven, c.accept_owed FROM conversation c WHERE c.server_id = ?", arguments: [conversation])
                .map { "waits=\($0["waits"] as Int64) proven=\($0["accept_proven"] as Int64) owed=\(($0["accept_owed"] as Int64) == 0 ? 0 : 1)" }
        }) ?? nil
        return text ?? "none"
    }

    private func waits(_ d: TestDevice, _ conversation: String) async -> Bool? {
        await d.probe.conversations.first { $0.id == conversation }?.isWaitingForAccept
    }

    private typealias Asked = (ana: TestDevice, ben: TestDevice, conversation: String, anaID: String, benID: String, cloud: InMemorySecretStore)

    private func asked(proofsFrom: UInt64 = 0) async throws -> Asked {
        await server.setDMRequestsAtCreate(true)
        let cloud = InMemorySecretStore()
        let ana = try await signUp("ana", name: "Ana Lopez", cloud: cloud)
        let ben = try await signUp("ben", name: "Ben Ortiz")
        await ana.engine.setAcceptProofFrom(proofsFrom)
        await ben.engine.setAcceptProofFrom(proofsFrom)
        let check = try await ana.engine.check(handle: "ben", k: nil, scanned: false)
        let conversation = try await ana.engine.add(check, n: nil)
        try await eventually("Ben's request") { await ben.probe.requests.contains { $0.id == conversation && $0.direction == .incoming } }
        try await eventually("Ana waits") { await waits(ana, conversation) == true }
        return (ana, ben, conversation, await ana.accountID, await ben.accountID, cloud)
    }

    /// `name`: false where Ana wrote Ben something meanwhile, which carries her name by design.
    private func expectStillAsked(_ t: Asked, name checksName: Bool = true) async throws {
        try await Task.sleep(for: .milliseconds(400))
        #expect(await flags(t.ana, t.conversation) == "waits=1 proven=0 owed=0")
        #expect(await waits(t.ana, t.conversation) == true)
        if checksName { #expect(await name(t.ben, of: t.anaID) == nil) }
    }

    // MARK: A real accept

    @Test func anAcceptWithItsStatementEndsTheWait() async throws {
        let t = try await asked()
        try await t.ben.acceptRequest(t.conversation)
        try await eventually("Ana no longer waits") { await waits(t.ana, t.conversation) == false }
        #expect(await flags(t.ana, t.conversation) == "waits=0 proven=1 owed=0")
        #expect(await flags(t.ben, t.conversation).hasSuffix("owed=0"))
        let id = try #require(ID16(uuidString: t.conversation)), benID = try #require(ID16(uuidString: t.benID))
        #expect(await server.proof(of: benID, in: id) != nil)
        try await eventually("Ben knows Ana's name", seconds: 30) { await name(t.ben, of: t.anaID) == "Ana Lopez" }
        try await eventually("Ana knows Ben's name", seconds: 30) { await name(t.ana, of: t.benID) == "Ben Ortiz" }
        await stop(t.ana, t.ben)
    }

    /// The row never came: the connect reads the statement with the conversation.
    @Test func aLostNoticeIsHealedByTheStatementAtTheConnect() async throws {
        let t = try await asked()
        await server.loseRequestAccepted(true)
        try await t.ben.acceptRequest(t.conversation)
        try await Task.sleep(for: .milliseconds(300))
        #expect(await waits(t.ana, t.conversation) == true)
        await server.dropStreams()
        try await eventually("Ana no longer waits", seconds: 30) { await waits(t.ana, t.conversation) == false }
        #expect(await flags(t.ana, t.conversation) == "waits=0 proven=1 owed=0")
        try await eventually("Ben knows Ana's name", seconds: 30) { await name(t.ben, of: t.anaID) == "Ana Lopez" }
        await stop(t.ana, t.ben)
    }

    // MARK: Forgery

    /// By a row and by the state the server reports, with no statement, past the cut-over. A held
    /// photo stays held.
    @Test func aForgedAcceptIsRefused() async throws {
        let t = try await asked()
        // The row alone, first: nothing of Ana's goes to Ben.
        await server.forgeAccepted(t.conversation, by: t.benID, to: "ana")
        try await expectStillAsked(t)
        let picks = MediaTests.Picks()
        _ = await media.send([OutgoingAttachment(kind: .photo, file: picks.photo())], from: t.ana, in: t.conversation)
        let store = try #require(await t.ana.engine.store)
        let held: @Sendable () async -> Bool = {
            ((try? await store.read { db in try db.int("SELECT count(*) FROM outbox WHERE state = 6 AND last_error = ?", [MessagesEngine.uploadHeld]) }) ?? nil) == 1
        }
        try await eventually("the photo is held") { await held() }
        let reserves = await server.count("POST /v1/attachments")

        await server.forgeAccepted(t.conversation, by: t.benID, to: "ana")
        try await expectStillAsked(t, name: false)
        let id = try #require(ID16(uuidString: t.conversation)), benID = try #require(ID16(uuidString: t.benID)), anaID = try #require(ID16(uuidString: t.anaID))
        await server.pretendAccepted(id, member: benID)
        await server.forgeAccepted(t.conversation, by: t.benID, to: "ana")
        await server.dropStreams()
        try await eventually("connected again") { await t.ana.probe.connection == .connected }
        try await expectStillAsked(t, name: false)
        #expect(await t.ana.engine.peerAccepted(accountID: t.benID) == false)
        #expect(await held())
        #expect(await server.count("POST /v1/attachments") == reserves)
        await server.pretendRequest(id, member: benID, from: anaID)
        try await t.ben.acceptRequest(t.conversation)
        try await eventually("Ana no longer waits", seconds: 30) { await waits(t.ana, t.conversation) == false }
        try await eventually("the photo goes", seconds: 30) { await t.ben.texts(in: t.conversation).contains("media:1:") }
        await stop(t.ana, t.ben)
    }

    /// Before the cut-over too: garbage, one signed by Ana's own device, and Ben's real statement
    /// for another conversation.
    @Test(arguments: ["garbage", "own", "elsewhere"]) func aStatementThatDoesNotHoldIsRefused(_ kind: String) async throws {
        let t = try await asked(proofsFrom: .max)
        let id = try #require(ID16(uuidString: t.conversation)), benID = try #require(ID16(uuidString: t.benID)), anaID = try #require(ID16(uuidString: t.anaID))
        var proof = FakeServer.Proof(ap: "eA", sig: "eA")
        var cat: TestDevice?
        switch kind {
        case "own":
            let create = try #require(await t.ana.engine.chain(of: id)?.receive.first?.commit)
            let own = try #require(await t.ana.engine.own), key = try #require(await t.ana.engine.deviceKey)
            let signed = try SignedAccept(
                signing: AcceptStatement(
                    conversationID: id, requestHash: create.commitHash, requesterAccount: anaID, acceptorAccount: benID,
                    acceptorDevice: own.device, issuedAt: await t.ana.engine.nowMs
                ),
                with: key
            )
            proof = FakeServer.Proof(ap: Base64URL.encode(signed.ap), sig: Base64URL.encode(signed.sig))
        case "elsewhere":
            // A real statement of Ben's, for Cat's DM.
            let c = try await signUp("cat", name: "Cat")
            cat = c
            let other = try await c.engine.add(try await c.engine.check(handle: "ben", k: nil, scanned: false), n: nil)
            try await t.ben.acceptRequest(other)
            let otherID = try #require(ID16(uuidString: other))
            try await eventually("the server holds it") { await server.proof(of: benID, in: otherID) != nil }
            proof = try #require(await server.proof(of: benID, in: otherID))
        default: break
        }
        await server.forgeAccepted(t.conversation, by: t.benID, proof: proof, to: "ana")
        try await expectStillAsked(t)
        // A held photo stays held on such an answer, though a bare accept still counts today.
        let picks = MediaTests.Picks()
        _ = await media.send([OutgoingAttachment(kind: .photo, file: picks.photo())], from: t.ana, in: t.conversation)
        let store = try #require(await t.ana.engine.store)
        try await eventually("the photo is held") {
            ((try? await store.read { db in try db.int("SELECT count(*) FROM outbox WHERE state = 6 AND last_error = ?", [MessagesEngine.uploadHeld]) }) ?? nil) == 1
        }
        let reserves = await server.count("POST /v1/attachments")
        await server.pretendAccepted(id, member: benID, proof: proof)
        await server.dropStreams()
        try await eventually("connected again") { await t.ana.probe.connection == .connected }
        try await expectStillAsked(t, name: false)
        #expect(await server.count("POST /v1/attachments") == reserves)
        #expect(await t.ana.engine.peerAccepted(accountID: t.benID) == false)
        let new = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x", cloud: t.cloud)
        await new.engine.setAcceptProofFrom(.max)
        try await new.engine.signInForDevelopment(name: "ana")
        try await eventually("the new phone is ready", seconds: 30) { await new.probe.account.isReady }
        try await connect(new)
        try await eventually("the DM is there", seconds: 30) { await waits(new, t.conversation) != nil }
        #expect(await flags(new, t.conversation) == "waits=1 proven=0 owed=0")
        await stop(new)
        if let cat { await stop(cat) }
        await stop(t.ana, t.ben)
    }

    // MARK: Builds and servers from before proofs

    /// As a friend's older build sends it.
    @Test func aBareAcceptCountsBeforeTheCutOver() async throws {
        let t = try await asked(proofsFrom: .max)
        await server.setStripsProofs(true)
        try await t.ben.acceptRequest(t.conversation)
        try await eventually("Ana no longer waits") { await waits(t.ana, t.conversation) == false }
        #expect(await flags(t.ana, t.conversation) == "waits=0 proven=0 owed=0")
        try await eventually("Ben knows Ana's name", seconds: 30) { await name(t.ben, of: t.anaID) == "Ana Lopez" }
        await stop(t.ana, t.ben)
    }

    /// By the row or at a connect. When Ben writes, his message is his device's signed word.
    @Test func pastTheCutOverABareAcceptWaitsForTheFriendsOwnWord() async throws {
        let t = try await asked()
        await server.setStripsProofs(true)
        try await t.ben.acceptRequest(t.conversation)
        try await expectStillAsked(t)
        await server.dropStreams()
        try await eventually("connected again") { await t.ana.probe.connection == .connected }
        try await expectStillAsked(t)
        _ = await t.ben.send("hello", in: t.conversation)
        try await eventually("Ana no longer waits", seconds: 30) { await waits(t.ana, t.conversation) == false }
        #expect(await flags(t.ana, t.conversation) == "waits=0 proven=1 owed=0")
        try await eventually("Ben knows Ana's name", seconds: 30) { await name(t.ben, of: t.anaID) == "Ana Lopez" }
        await stop(t.ana, t.ben)
    }

    /// An accept taken on the server's word before the cut-over waits again after it, also when the
    /// phone's clock goes back.
    @Test func theCutOverAsksAgainForAcceptsNeverProved() async throws {
        let t = try await asked(proofsFrom: .max)
        let id = try #require(ID16(uuidString: t.conversation)), benID = try #require(ID16(uuidString: t.benID)), anaID = try #require(ID16(uuidString: t.anaID))
        // Forged while a bare accept still counted.
        await server.pretendAccepted(id, member: benID)
        await server.forgeAccepted(t.conversation, by: t.benID, to: "ana")
        try await eventually("taken on the server's word") { await waits(t.ana, t.conversation) == false }
        await t.ana.engine.setAcceptProofFrom(0)
        await server.dropStreams()
        try await eventually("waits again") { await waits(t.ana, t.conversation) == true }
        await t.ana.engine.setAcceptProofFrom(.max)
        #expect(await t.ana.engine.acceptNeedsProof())
        await server.dropStreams()
        try await eventually("connected again") { await t.ana.probe.connection == .connected }
        try await Task.sleep(for: .milliseconds(300))
        #expect(await waits(t.ana, t.conversation) == true)
        await server.pretendRequest(id, member: benID, from: anaID)
        try await t.ben.acceptRequest(t.conversation)
        try await eventually("Ana no longer waits", seconds: 30) { await waits(t.ana, t.conversation) == false }
        #expect(await flags(t.ana, t.conversation) == "waits=0 proven=1 owed=0")
        await stop(t.ana, t.ben)
    }

    /// A server from before proofs answers 204: the statement stays owed and goes at a later
    /// connect.
    @Test func aStatementAnOlderServerDroppedGoesAgain() async throws {
        let t = try await asked(proofsFrom: .max)
        await server.setKeepsProofs(false)
        try await t.ben.acceptRequest(t.conversation)
        try await eventually("Ana no longer waits") { await waits(t.ana, t.conversation) == false }
        #expect(await flags(t.ana, t.conversation) == "waits=0 proven=0 owed=0")
        #expect(await flags(t.ben, t.conversation).hasSuffix("owed=1"))
        await server.setKeepsProofs(true)
        await server.dropStreams()
        try await eventually("no longer owed", seconds: 30) { await flags(t.ben, t.conversation).hasSuffix("owed=0") }
        try await eventually("proved on Ana's phone", seconds: 30) { await flags(t.ana, t.conversation) == "waits=0 proven=1 owed=0" }
        await stop(t.ana, t.ben)
    }

    @Test func aNewPhoneTakesNoBareAcceptPastTheCutOver() async throws {
        let t = try await asked()
        let id = try #require(ID16(uuidString: t.conversation)), benID = try #require(ID16(uuidString: t.benID))
        await server.pretendAccepted(id, member: benID)
        let new = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x", cloud: t.cloud)
        await new.engine.setAcceptProofFrom(0)
        try await new.engine.signInForDevelopment(name: "ana")
        try await eventually("the new phone is ready", seconds: 30) { await new.probe.account.isReady }
        try await connect(new)
        try await eventually("the DM is there", seconds: 30) { await waits(new, t.conversation) != nil }
        try await Task.sleep(for: .milliseconds(300))
        #expect(await flags(new, t.conversation) == "waits=1 proven=0 owed=0")
        #expect(await name(t.ben, of: t.anaID) == nil)
        await stop(t.ana, t.ben, new)
    }

    /// The cut-over is the phone's, not the account's: Sign Out leaves the mark, so a clock set
    /// back before the next sign-in changes nothing.
    @Test func signOutKeepsTheCutOver() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-accept-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x", directory: directory)
        await first.engine.setAcceptProofFrom(.max)
        try await first.signUp(name: "ana", handle: "ana")
        #expect(await first.engine.acceptNeedsProof() == false)
        await first.engine.setAcceptProofFrom(0)
        #expect(await first.engine.acceptNeedsProof())
        try await first.engine.signOut()
        await first.engine.leavingTask?.value
        await first.engine.setActive(false)
        await first.probe.stop()
        let again = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x", directory: directory)
        await again.engine.setAcceptProofFrom(.max)
        try await again.signUp(name: "cat", handle: "cat")
        #expect(await again.engine.acceptNeedsProof())
        let other = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x")
        try await other.signUp(name: "dan", handle: "dan")
        await other.engine.setAcceptProofFrom(.max)
        #expect(await other.engine.acceptNeedsProof() == false)
        await stop(again, other)
    }

    @Test func anOwedStatementIsDroppedByABlock() async throws {
        let t = try await asked(proofsFrom: .max)
        await server.setKeepsProofs(false)
        try await t.ben.acceptRequest(t.conversation)
        #expect(await flags(t.ben, t.conversation).hasSuffix("owed=1"))
        try await t.ben.engine.setBlocked(true, accountID: t.anaID)
        #expect(await flags(t.ben, t.conversation).hasSuffix("owed=0"))
        await server.setKeepsProofs(true)
        let posts = await server.count("/accept")
        await server.dropStreams()
        try await eventually("connected again") { await t.ben.probe.connection == .connected }
        try await Task.sleep(for: .milliseconds(400))
        #expect(await server.count("/accept") == posts)
        let id = try #require(ID16(uuidString: t.conversation)), benID = try #require(ID16(uuidString: t.benID))
        #expect(await server.proof(of: benID, in: id) == nil)
        await stop(t.ana, t.ben)
    }

    /// Ana's name was queued on a forged bare accept before the cut-over. Whatever state its outbox
    /// item is in, it is not posted after: ready (1), sealed (2), held (0), failed and revived at
    /// the connect (3), or not queued and owed (-1). It is never deleted: it goes on Ben's proof.
    @Test(arguments: [Int64(1), 2, 0, 3, -1]) func aQueuedNameCrossesTheCutOverInNoOutboxState(_ state: Int64) async throws {
        let t = try await asked(proofsFrom: .max)
        let id = try #require(ID16(uuidString: t.conversation)), benID = try #require(ID16(uuidString: t.benID))
        await t.ana.engine.setActive(false)
        let store = try #require(await t.ana.engine.store)
        let now = await t.ana.engine.nowMs
        let client = Identifiers.makeClientID(nowMs: now)
        try await store.write { db in
            let row = try #require(try db.conversationRowID(id))
            try MessagesEngine.applyAccept(conversationRow: row, by: benID, nowMs: now, in: db)
            guard state >= 0 else { return }
            let content = OutboxContent(body: BodyEncoder.profile(name: "Ana Lopez", photo: .none), envelopeClass: EnvelopeClass.control.rawValue, audience: .members)
            try MessagesEngine.enqueue(content, kind: .control, clientID: client, conversationRow: row, messageID: nil, nowMs: now, in: db)
            let error: String? = state == 0 ? "request_pending" : state == 3 ? "no_answer" : nil
            try db.execute(sql: "UPDATE outbox SET state = ?, last_error = ? WHERE client_id = ?", arguments: [state, error, client.bytes])
            try db.execute(sql: "UPDATE conversation SET profile_sent = 1 WHERE id = ?", arguments: [row])
        }
        #expect(await flags(t.ana, t.conversation) == "waits=0 proven=0 owed=0")
        await t.ana.engine.setAcceptProofFrom(0)
        #expect(await flags(t.ana, t.conversation) == "waits=1 proven=0 owed=0")
        let queued: @Sendable () async -> Int64? = {
            (try? await store.read { db in try db.int("SELECT state FROM outbox WHERE client_id = ?", [client.bytes]) }) ?? nil
        }
        // Two connects: each lets held and failed items go again.
        for _ in 0..<2 {
            try await connect(t.ana)
            if state < 0 { await t.ana.engine.resendProfile(to: id) }
            try await Task.sleep(for: .milliseconds(400))
            #expect(await name(t.ben, of: t.anaID) == nil)
            #expect(await queued() == (state < 0 ? nil : 0))
            #expect(await flags(t.ana, t.conversation) == "waits=1 proven=0 owed=0")
            await t.ana.engine.setActive(false)
            try await eventually("offline") { await t.ana.probe.connection != .connected }
        }
        try await connect(t.ana)
        try await t.ben.acceptRequest(t.conversation)
        try await eventually("Ben knows Ana's name", seconds: 30) { await name(t.ben, of: t.anaID) == "Ana Lopez" }
        try await eventually("nothing of it is left in the queue") { await queued() == nil }
        await stop(t.ana, t.ben)
    }

    /// Past the cut-over too: a request shows who wrote.
    @Test func aNameWithAMessageStillGoesWithTheRequest() async throws {
        let t = try await asked()
        _ = await t.ana.send("hello", in: t.conversation)
        try await eventually("Ben knows who asks", seconds: 30) { await name(t.ben, of: t.anaID) == "Ana Lopez" }
        #expect(await waits(t.ana, t.conversation) == true)
        await stop(t.ana, t.ben)
    }

    /// Ana's phone holds Ben's whole pin for review: nothing from that pin proves anything.
    @Test func aPinHeldForReviewProvesNothing() async throws {
        let t = try await asked()
        let id = try #require(ID16(uuidString: t.conversation)), benID = try #require(ID16(uuidString: t.benID))
        await server.loseRequestAccepted(true)
        try await t.ben.acceptRequest(t.conversation)
        let proof = try #require(await server.proof(of: benID, in: id))
        await t.ana.engine.holdPinForReview(benID)
        await server.forgeAccepted(t.conversation, by: t.benID, proof: proof, to: "ana")
        try await expectStillAsked(t)
        await server.dropStreams()
        try await eventually("connected again") { await t.ana.probe.connection == .connected }
        try await expectStillAsked(t)
        await stop(t.ana, t.ben)
    }

    /// Ana's new phone knows only Ben's newest list: it fetches his earlier lists and finds the
    /// phone that signed.
    @Test func aStatementSignedOnAReplacedPhoneIsCheckedAgainstEarlierLists() async throws {
        await server.setDMRequestsAtCreate(true)
        let anaCloud = InMemorySecretStore(), benCloud = InMemorySecretStore()
        let ana = try await signUp("ana", name: "Ana Lopez", cloud: anaCloud)
        let ben = try await signUp("ben", name: "", cloud: benCloud)
        for d in [ana, ben] { await d.engine.setAcceptProofFrom(0) }
        let conversation = try await ana.engine.add(try await ana.engine.check(handle: "ben", k: nil, scanned: false), n: nil)
        try await ben.acceptRequest(conversation)
        try await eventually("Ana no longer waits") { await waits(ana, conversation) == false }
        try await ben.engine.signOut()
        await ben.engine.leavingTask?.value
        await stop(ben)
        let ben2 = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x", cloud: benCloud)
        try await ben2.engine.signInForDevelopment(name: "ben")
        try await eventually("Ben's new phone is ready", seconds: 30) { await ben2.probe.account.isReady }
        try await connect(ben2)
        try await ana.engine.signOut()
        await ana.engine.leavingTask?.value
        await stop(ana)
        let ana2 = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x", cloud: anaCloud)
        await ana2.engine.setAcceptProofFrom(0)
        try await ana2.engine.signInForDevelopment(name: "ana")
        try await eventually("Ana's new phone is ready", seconds: 30) { await ana2.probe.account.isReady }
        try await connect(ana2)
        try await eventually("the DM is there", seconds: 30) { await waits(ana2, conversation) != nil }
        try await eventually("proved from the earlier list", seconds: 30) { await flags(ana2, conversation).hasPrefix("waits=0 proven=1") }
        #expect(await server.count("/devices/history") > 0)
        await stop(ana2, ben2)
    }

    /// Nothing is owed, and no connect finishes the Accept for him, whatever the server says. The
    /// request still shows.
    @Test func anAcceptWhoseAnswerWasLostIsTappedAgain() async throws {
        let t = try await asked()
        try await eventually("Ben's request") { await t.ben.probe.requests.contains { $0.id == t.conversation } }
        await server.loseAnswer("/accept", times: 1)
        await #expect(throws: (any Error).self) { try await t.ben.engine.accept(requestID: t.conversation) }
        #expect(await flags(t.ben, t.conversation).hasSuffix("owed=0"))
        let posts = await server.count("/accept")
        await server.dropStreams()
        try await eventually("connected again") { await t.ben.probe.connection == .connected }
        try await Task.sleep(for: .milliseconds(400))
        #expect(await server.count("/accept") == posts)
        #expect(await t.ben.probe.requests.contains { $0.id == t.conversation })
        try await t.ben.engine.accept(requestID: t.conversation)
        try await eventually("Ana no longer waits", seconds: 30) { await flags(t.ana, t.conversation) == "waits=0 proven=1 owed=0" }
        #expect(await flags(t.ben, t.conversation).hasSuffix("owed=0"))
        await stop(t.ana, t.ben)
    }

    /// A quit while the Accept was on its way leaves its mark, and the server then calls the
    /// request accepted.
    @Test func anAcceptThatNeverFinishedIsNotSignedAtAConnect() async throws {
        let t = try await asked()
        try await eventually("Ben's request") { await t.ben.probe.requests.contains { $0.id == t.conversation } }
        let store = try #require(await t.ben.engine.store)
        try await store.write { db in try db.execute(sql: "UPDATE conversation SET accept_owed = 7 WHERE server_id = ?", arguments: [t.conversation]) }
        await server.inject([
            "kind": "conversation_state", "at": UInt64(Date().timeIntervalSince1970 * 1000), "conversation_id": t.conversation, "state": "accepted",
            "generation": 1, "muted_until": NSNull(),
        ], to: "ben")
        try await eventually("Ben's phone took the state", seconds: 30) { await !t.ben.probe.requests.contains { $0.id == t.conversation } }
        await server.dropStreams()
        try await eventually("connected again") { await t.ben.probe.connection == .connected }
        try await Task.sleep(for: .milliseconds(400))
        #expect(await server.count("/accept") == 0)
        try await expectStillAsked(t)
        await stop(t.ana, t.ben)
    }

    @Test func anAcceptDeletedWhileItsAnswerIsOnTheWayIsNotFinished() async throws {
        let t = try await asked()
        try await eventually("Ben's request") { await t.ben.probe.requests.contains { $0.id == t.conversation } }
        await server.hold("/accept", of: "ben")
        let ben = t.ben, conversation = t.conversation
        let tap = Task { try? await ben.engine.accept(requestID: conversation) }
        try await eventually("the Accept is on its way", seconds: 30) { await server.waitingCount("/accept") == 1 }
        #expect(await flags(t.ben, t.conversation).hasSuffix("owed=1"))
        try await t.ben.engine.delete(requestID: t.conversation)
        #expect(await flags(t.ben, t.conversation).hasSuffix("owed=0"))
        await server.release("/accept")
        await tap.value
        let store = try #require(await t.ben.engine.store)
        let state = try await store.read { db in try db.int("SELECT state FROM conversation WHERE server_id = ?", [t.conversation]) }
        #expect(state == StoredConversationState.deleted.rawValue)
        #expect(await flags(t.ben, t.conversation).hasSuffix("owed=0"))
        #expect(await !t.ben.probe.conversations.contains { $0.id == t.conversation })
        await server.dropStreams()
        try await eventually("connected again") { await t.ben.probe.connection == .connected }
        try await Task.sleep(for: .milliseconds(300))
        #expect(await server.count("/accept") == 1)
        await stop(t.ana, t.ben)
    }

    /// The delete is stored before it is sent, so the Accept's late answer finishes nothing.
    @Test func anAcceptIsNotFinishedWhileItsDeleteIsStillOnTheWay() async throws {
        let t = try await asked()
        try await eventually("Ben's request") { await t.ben.probe.requests.contains { $0.id == t.conversation } }
        await server.hold("/accept", of: "ben")
        await server.hold("/request", of: "ben")
        let ben = t.ben, conversation = t.conversation
        let tap = Task { try? await ben.engine.accept(requestID: conversation) }
        try await eventually("the Accept is on its way", seconds: 30) { await server.waitingCount("/accept") == 1 }
        let delete = Task { try? await ben.engine.delete(requestID: conversation) }
        try await eventually("the delete is on its way", seconds: 30) { await server.waitingCount("/request") == 1 }
        await server.release("/accept")
        await tap.value
        let store = try #require(await t.ben.engine.store)
        let state = try await store.read { db in try db.int("SELECT state FROM conversation WHERE server_id = ?", [t.conversation]) }
        #expect(state == StoredConversationState.request.rawValue)
        #expect(await flags(t.ben, t.conversation).hasSuffix("owed=0"))
        await server.release("/request")
        await delete.value
        await stop(t.ana, t.ben)
    }

    /// The block is read in the write that marks the Accept, just before it goes, so it holds for a
    /// reply's late upload too.
    @Test func noAcceptIsSignedForABlockedAccount() async throws {
        let t = try await asked()
        try await eventually("Ben's request") { await t.ben.probe.requests.contains { $0.id == t.conversation } }
        try await t.ben.engine.setBlocked(true, accountID: t.anaID)
        await #expect(throws: (any Error).self) { try await t.ben.engine.accept(requestID: t.conversation) }
        #expect(await server.count("/conversations/\(t.conversation)/accept") == 0)
        #expect(await flags(t.ben, t.conversation).hasSuffix("owed=0"))
        await stop(t.ana, t.ben)
    }

    /// It is held again, and never asks.
    @Test func aPhotoLetGoOnABareAcceptDoesNotCrossTheCutOver() async throws {
        let t = try await asked(proofsFrom: .max)
        let picks = MediaTests.Picks()
        _ = await media.send([OutgoingAttachment(kind: .photo, file: picks.photo())], from: t.ana, in: t.conversation)
        let store = try #require(await t.ana.engine.store)
        let mark: @Sendable () async -> String? = {
            (try? await store.read { db in try String.fetchOne(db, sql: "SELECT last_error FROM outbox WHERE state = 6") }) ?? nil
        }
        try await eventually("the photo is held") { await mark() == MessagesEngine.uploadHeld }
        await t.ana.engine.setActive(false)
        try await eventually("offline") { await t.ana.probe.connection != .connected }
        let reserves = await server.count("POST /v1/attachments")
        let id = try #require(ID16(uuidString: t.conversation)), benID = try #require(ID16(uuidString: t.benID))
        let now = await t.ana.engine.nowMs
        try await store.write { db in
            try MessagesEngine.applyAccept(conversationRow: try #require(try db.conversationRowID(id)), by: benID, nowMs: now, in: db)
        }
        #expect(await mark() != MessagesEngine.uploadHeld)
        await t.ana.engine.setAcceptProofFrom(0)
        try await connect(t.ana)
        try await eventually("the photo is held again") { await mark() == MessagesEngine.uploadHeld }
        try await Task.sleep(for: .milliseconds(400))
        #expect(await server.count("POST /v1/attachments") == reserves)
        try await t.ben.acceptRequest(t.conversation)
        try await eventually("the photo went", seconds: 30) { await mark() == nil }
        #expect(await server.count("POST /v1/attachments") > reserves)
        await stop(t.ana, t.ben)
    }

    /// The gate holds the message, whose bundle carries the photo's key, until Ben's proof.
    @Test func aPhotoUploadedOnABareAcceptIsNotPostedPastTheCutOver() async throws {
        let t = try await asked(proofsFrom: .max)
        let id = try #require(ID16(uuidString: t.conversation)), benID = try #require(ID16(uuidString: t.benID))
        let store = try #require(await t.ana.engine.store)
        let now = await t.ana.engine.nowMs
        await server.holdBundles(of: "ana", true)
        await server.pretendAccepted(id, member: benID)
        try await store.write { db in
            try MessagesEngine.applyAccept(conversationRow: try #require(try db.conversationRowID(id)), by: benID, nowMs: now, in: db)
        }
        let picks = MediaTests.Picks()
        _ = await media.send([OutgoingAttachment(kind: .photo, file: picks.photo())], from: t.ana, in: t.conversation)
        let item: @Sendable () async -> String = {
            ((try? await store.read { db in
                try Row.fetchOne(db, sql: "SELECT state, last_error FROM outbox WHERE kind = 0 AND message_id IS NOT NULL")
                    .map { "\($0["state"] as Int64) \(($0["last_error"] as String?) ?? "-")" }
            }) ?? nil) ?? "gone"
        }
        try await eventually("the photo is up, its message ready", seconds: 30) { let now = await item(); return !now.hasPrefix("6") && now != "gone" }
        await t.ana.engine.setActive(false)
        try await eventually("offline") { await t.ana.probe.connection != .connected }
        await t.ana.engine.setAcceptProofFrom(0)
        await server.holdBundles(of: "ana", false)
        try await connect(t.ana)
        try await eventually("the message is held for the accept") { await item() == "0 request_pending" }
        try await Task.sleep(for: .milliseconds(400))
        #expect(await item() == "0 request_pending")
        #expect(await t.ben.texts(in: t.conversation).isEmpty)
        _ = await t.ben.send("hi", in: t.conversation)
        try await eventually("the photo's message went", seconds: 30) { await item() == "gone" }
        await stop(t.ana, t.ben)
    }

    /// Ben has the photo, its answer was lost, and Ana unsent it before the cut-over: held here, it
    /// is not dropped, or Ben would keep it.
    @Test func anUnsentPhotoWithNoAnswerIsStillUnsentPastTheCutOver() async throws {
        let t = try await asked(proofsFrom: .max)
        let id = try #require(ID16(uuidString: t.conversation)), benID = try #require(ID16(uuidString: t.benID))
        let store = try #require(await t.ana.engine.store)
        let now = await t.ana.engine.nowMs
        await server.pretendAccepted(id, member: benID)
        try await store.write { db in
            try MessagesEngine.applyAccept(conversationRow: try #require(try db.conversationRowID(id)), by: benID, nowMs: now, in: db)
        }
        await server.setHoldSelfCopies(of: "ana", true)
        await server.loseAnswer("POST /v1/bundles", times: .max)
        let picks = MediaTests.Picks()
        let photo = await media.send([OutgoingAttachment(kind: .photo, file: picks.photo())], from: t.ana, in: t.conversation)
        try await eventually("Ben has the photo", seconds: 30) {
            await t.ben.engine.messages(conversationID: t.conversation, limit: 10).items.contains { $0.id == photo }
        }
        try await t.ana.engine.unsend(messageID: photo, conversationID: t.conversation)
        await t.ana.engine.setActive(false)
        try await eventually("offline") { await t.ana.probe.connection != .connected }
        await t.ana.engine.setAcceptProofFrom(0)
        await server.loseAnswer("POST /v1/bundles", times: 0)
        let attempts: @Sendable () async -> Int64? = {
            (try? await store.read { db in try db.int("SELECT attempts FROM outbox WHERE kind = 0 AND state = 2") }) ?? nil
        }
        let before = try #require(await attempts())
        try await connect(t.ana)
        try await eventually("held") { (await attempts() ?? 0) > before }
        _ = await t.ben.send("hi", in: t.conversation)
        try await eventually("unsent on Ben's", seconds: 30) { await t.ben.texts(in: t.conversation).contains("<unsent>") }
        await stop(t.ana, t.ben)
    }

    // MARK: Accepted before, in a group

    /// Ana opens a DM later, and the server shows Ben no request for it.
    @Test func aFriendAcceptedInAGroupSignsForTheDMByItself() async throws {
        await server.setDMRequestsAtCreate(true)
        let ana = try await signUp("ana", name: "Ana Lopez")
        let ben = try await signUp("ben", name: "Ben Ortiz")
        for d in [ana, ben] { await d.engine.setAcceptProofFrom(0) }
        let benID = await ben.accountID
        let group = try await ana.engine.createGroup(name: "Trip", memberAccountIDs: [benID])
        try await ben.acceptRequest(group)
        let conversation = try await ana.engine.add(try await ana.engine.check(handle: "ben", k: nil, scanned: false), n: nil)
        try await eventually("Ben's phone signed, Ana's took it", seconds: 30) { await flags(ana, conversation) == "waits=0 proven=1 owed=0" }
        #expect(await !ben.probe.requests.contains { $0.id == conversation })
        let id = try #require(ID16(uuidString: conversation)), ben16 = try #require(ID16(uuidString: benID))
        #expect(await server.proof(of: ben16, in: id) != nil)
        try await eventually("nothing owed", seconds: 30) { await flags(ben, conversation).hasSuffix("owed=0") }
        await stop(ana, ben)
    }

    /// Nothing is signed for the DM by itself: Ben taps Accept on it.
    @Test func aPendingDMStaysARequestWhenItsSendersGroupIsAccepted() async throws {
        let t = try await asked()
        let group = try await t.ana.engine.createGroup(name: "Trip", memberAccountIDs: [t.benID])
        try await t.ben.acceptRequest(group)
        try await Task.sleep(for: .milliseconds(400))
        #expect(await server.count("/conversations/\(t.conversation)/accept") == 0)
        #expect(await t.ben.probe.requests.contains { $0.id == t.conversation })
        try await t.ben.acceptRequest(t.conversation)
        try await eventually("Ana no longer waits", seconds: 30) { await flags(t.ana, t.conversation) == "waits=0 proven=1 owed=0" }
        await stop(t.ana, t.ben)
    }

    /// The server names a group that Ben's phone does not hold. Ana's phone waits.
    @Test func aGroupOnlyTheServerKnowsSignsNothing() async throws {
        await server.setDMRequestsAtCreate(true)
        let ana = try await signUp("ana", name: "Ana Lopez")
        let ben = try await signUp("ben", name: "Ben Ortiz")
        for d in [ana, ben] { await d.engine.setAcceptProofFrom(0) }
        let anaID = try #require(ID16(uuidString: await ana.accountID)), benID = try #require(ID16(uuidString: await ben.accountID))
        await server.pretendHasAccepted(benID, anaID)
        let conversation = try await ana.engine.add(try await ana.engine.check(handle: "ben", k: nil, scanned: false), n: nil)
        try await eventually("the DM is on Ben's phone", seconds: 30) { await flags(ben, conversation) != "none" }
        await ben.engine.autoAccept(try #require(ID16(uuidString: conversation)))
        await server.dropStreams()
        try await eventually("connected again") { await ben.probe.connection == .connected }
        try await Task.sleep(for: .milliseconds(400))
        #expect(await server.count("/accept") == 0)
        #expect(await server.proof(of: benID, in: try #require(ID16(uuidString: conversation))) == nil)
        #expect(await flags(ana, conversation) == "waits=1 proven=0 owed=0")
        await stop(ana, ben)
    }

    /// Ben deleted Ana's DM request, then accepted her group.
    @Test func aDeletedOrBlockedDMIsNeverSignedByItself() async throws {
        let t = try await asked()
        try await eventually("Ben's request") { await t.ben.probe.requests.contains { $0.id == t.conversation } }
        try await t.ben.engine.delete(requestID: t.conversation)
        let group = try await t.ana.engine.createGroup(name: "Trip", memberAccountIDs: [t.benID])
        try await t.ben.acceptRequest(group)
        let id = try #require(ID16(uuidString: t.conversation))
        #expect(await groupRecord(t.ben, group) == "here=1 refused=0")
        await server.inject([
            "kind": "conversation_state", "at": UInt64(Date().timeIntervalSince1970 * 1000), "conversation_id": t.conversation, "state": "accepted",
            "generation": 1, "muted_until": NSNull(),
        ], to: "ben")
        try await Task.sleep(for: .milliseconds(300))
        await t.ben.engine.autoAccept(id)
        #expect(await server.count("/conversations/\(t.conversation)/accept") == 0)
        // Cat's DM is fine by the group rule, but Ben blocked her.
        let cat = try await signUp("cat", name: "Cat")
        await cat.engine.setAcceptProofFrom(0)
        let catID = await cat.accountID
        let other = try await cat.engine.createGroup(name: "Two", memberAccountIDs: [t.benID])
        try await t.ben.acceptRequest(other)
        try await t.ben.engine.setBlocked(true, accountID: catID)
        let dm = try await cat.engine.add(try await cat.engine.check(handle: "ben", k: nil, scanned: false), n: nil)
        try await Task.sleep(for: .milliseconds(500))
        if let dmID = ID16(uuidString: dm) { await t.ben.engine.autoAccept(dmID) }
        #expect(await server.count("/conversations/\(dm)/accept") == 0)
        await stop(t.ana, t.ben, cat)
    }

    /// Ana adds Ben again to the group he declined, and the server calls both the group and her DM
    /// accepted.
    @Test func aDeclinedGroupSignsNothing() async throws {
        await server.setDMRequestsAtCreate(true)
        let ana = try await signUp("ana", name: "Ana Lopez")
        let ben = try await signUp("ben", name: "Ben Ortiz")
        for d in [ana, ben] { await d.engine.setAcceptProofFrom(0) }
        let anaID = try #require(ID16(uuidString: await ana.accountID)), benID = await ben.accountID
        let group = try await ana.engine.createGroup(name: "Trip", memberAccountIDs: [benID])
        try await eventually("the group request") { await ben.probe.requests.contains { $0.id == group } }
        try await ben.engine.delete(requestID: group)
        let groupID = try #require(ID16(uuidString: group))
        try await eventually("Ana sees him gone", seconds: 30) { await ana.engine.chain(of: groupID)?.receiveState.members.count == 1 }
        await server.pretendHasAccepted(try #require(ID16(uuidString: benID)), anaID)
        try await ana.engine.changeGroup(conversationID: group, change: .add([benID]))
        try? await eventually("Ben's phone has the add", seconds: 5) { await ben.engine.chain(of: groupID)?.receiveState.members.count == 2 }
        #expect(await groupRecord(ben, group) == "here=0 refused=1")
        // Declined once on this phone: accepting it now is still no evidence.
        if await ben.probe.requests.contains(where: { $0.id == group }) { try await ben.engine.accept(requestID: group) }
        #expect(await groupRecord(ben, group).hasSuffix("refused=1"))
        let conversation = try await ana.engine.add(try await ana.engine.check(handle: "ben", k: nil, scanned: false), n: nil)
        try await eventually("the DM is on Ben's phone", seconds: 30) { await flags(ben, conversation) != "none" }
        try await Task.sleep(for: .milliseconds(400))
        #expect(await server.count("/conversations/\(conversation)/accept") == 0)
        #expect(await flags(ana, conversation) == "waits=1 proven=0 owed=0")
        await stop(ana, ben)
    }

    private func groupRecord(_ d: TestDevice, _ group: String) async -> String {
        let store = await d.engine.store
        return ((try? await store?.read { db in
            try Row.fetchOne(db, sql: "SELECT accepted_contact_id != 0 AS here, accept_refused FROM conversation WHERE server_id = ?", arguments: [group])
                .map { "here=\($0["here"] as Int64) refused=\($0["accept_refused"] as Int64)" }
        }) ?? nil) ?? "none"
    }

    /// The server never takes or echoes the leave, and Plain starts again. The leave was stored the
    /// moment he left, so the group is no evidence.
    @Test func aGroupLeftBeforeARestartSignsNothing() async throws {
        await server.setDMRequestsAtCreate(true)
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-accept-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let ana = try await signUp("ana", name: "Ana Lopez")
        let secrets = InMemorySecretStore()
        let ben = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x", secrets: secrets, directory: directory)
        try await ben.signUp(name: "ben", handle: "ben")
        try await connect(ben)
        for d in [ana, ben] { await d.engine.setAcceptProofFrom(0) }
        let benID = await ben.accountID
        let group = try await ana.engine.createGroup(name: "Trip", memberAccountIDs: [benID])
        try await ben.acceptRequest(group)
        #expect(await groupRecord(ben, group) == "here=1 refused=0")
        await server.fail("/conversations/\(group)/commits", times: 100, of: "ben")
        await #expect(throws: (any Error).self) { try await ben.engine.changeGroup(conversationID: group, change: .leave) }
        #expect(await groupRecord(ben, group) == "here=0 refused=1")
        await stop(ben)
        let back = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x", secrets: secrets, directory: directory)
        await back.engine.setAcceptProofFrom(0)
        try await eventually("Ben is back", seconds: 30) { await back.probe.account.isReady }
        try await connect(back)
        #expect(await groupRecord(back, group) == "here=0 refused=1")
        let conversation = try await ana.engine.add(try await ana.engine.check(handle: "ben", k: nil, scanned: false), n: nil)
        try await eventually("the DM is on Ben's phone", seconds: 30) { await flags(back, conversation) != "none" }
        await back.engine.autoAccept(try #require(ID16(uuidString: conversation)))
        await server.dropStreams()
        try await eventually("connected again") { await back.probe.connection == .connected }
        try await Task.sleep(for: .milliseconds(400))
        #expect(await server.count("/conversations/\(conversation)/accept") == 0)
        #expect(await flags(ana, conversation) == "waits=1 proven=0 owed=0")
        await stop(ana, back)
    }

    /// No set of groups is read ahead for several DMs: each statement reads the group record again
    /// just before it goes. Ben leaves both groups while Ana's DM waits for its answer, so Cat's DM
    /// gets nothing; nor does a retry for Ana's.
    @Test func aGroupLeftWhileAnotherDMIsSignedSignsNoMore() async throws {
        await server.setDMRequestsAtCreate(true)
        let ana = try await signUp("ana", name: "Ana Lopez")
        let ben = try await signUp("ben", name: "Ben Ortiz")
        let cat = try await signUp("cat", name: "Cat")
        for d in [ana, ben, cat] { await d.engine.setAcceptProofFrom(0) }
        let benID = await ben.accountID
        let trip = try await ana.engine.createGroup(name: "Trip", memberAccountIDs: [benID])
        try await ben.acceptRequest(trip)
        let two = try await cat.engine.createGroup(name: "Two", memberAccountIDs: [benID])
        try await ben.acceptRequest(two)
        await server.loseAnswer("/accept", times: 1)
        let first = try await ana.engine.add(try await ana.engine.check(handle: "ben", k: nil, scanned: false), n: nil)
        try await eventually("the first statement went", seconds: 30) { await server.count("/conversations/\(first)/accept") == 1 }
        try await eventually("it stays owed", seconds: 30) { await flags(ben, first).hasSuffix("owed=1") }
        try await ben.engine.changeGroup(conversationID: trip, change: .leave)
        try await ben.engine.changeGroup(conversationID: two, change: .leave)
        let second = try await cat.engine.add(try await cat.engine.check(handle: "ben", k: nil, scanned: false), n: nil)
        try await eventually("Cat's DM is on Ben's phone", seconds: 30) { await flags(ben, second) != "none" }
        await server.dropStreams()
        try await eventually("connected again") { await ben.probe.connection == .connected }
        try await Task.sleep(for: .milliseconds(400))
        #expect(await server.count("/conversations/\(second)/accept") == 0)
        #expect(await server.count("/conversations/\(first)/accept") == 1)
        await stop(ana, ben, cat)
    }

    /// Such a group is no record of an Accept.
    @Test func aGroupBenMadeOrWroteInSignsNothing() async throws {
        await server.setDMRequestsAtCreate(true)
        let ana = try await signUp("ana", name: "Ana Lopez")
        let ben = try await signUp("ben", name: "Ben Ortiz")
        for d in [ana, ben] { await d.engine.setAcceptProofFrom(0) }
        let anaID = await ana.accountID
        let group = try await ben.engine.createGroup(name: "Mine", memberAccountIDs: [anaID])
        try await ana.acceptRequest(group)
        _ = await ben.send("hello all", in: group)
        let conversation = try await ana.engine.add(try await ana.engine.check(handle: "ben", k: nil, scanned: false), n: nil)
        try await eventually("the DM is on Ben's phone", seconds: 30) { await flags(ben, conversation) != "none" }
        try await Task.sleep(for: .milliseconds(400))
        #expect(await server.count("/conversations/\(conversation)/accept") == 0)
        #expect(await flags(ana, conversation) == "waits=1 proven=0 owed=0")
        await stop(ana, ben)
    }

    // MARK: Several phones

    /// A third phone, set up after, reads the statement with the conversation and does not wait.
    @Test func everyPhoneOfTheOneWhoAskedChecksTheStatement() async throws {
        await server.setDMRequestsAtCreate(true)
        let cloud = InMemorySecretStore()
        let ana = try await signUp("ana", name: "Ana Lopez", cloud: cloud)
        let ben = try await signUp("ben", name: "Ben Ortiz")
        let second = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x", cloud: cloud)
        try await second.engine.signInForDevelopment(name: "ana")
        try await eventually("the second phone is ready", seconds: 30) { await second.probe.account.isReady }
        for d in [ana, ben, second] { await d.engine.setAcceptProofFrom(0) }
        try await connect(second)
        let conversation = try await ana.engine.add(try await ana.engine.check(handle: "ben", k: nil, scanned: false), n: nil)
        try await eventually("both of Ana's phones wait", seconds: 30) {
            let a = await waits(ana, conversation), b = await waits(second, conversation)
            return a == true && b == true
        }
        try await ben.acceptRequest(conversation)
        for d in [ana, second] {
            try await eventually("no longer waits", seconds: 30) { await waits(d, conversation) == false }
            #expect(await flags(d, conversation) == "waits=0 proven=1 owed=0")
        }
        let third = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x", cloud: cloud)
        await third.engine.setAcceptProofFrom(0)
        try await third.engine.signInForDevelopment(name: "ana")
        try await eventually("the third phone is ready", seconds: 30) { await third.probe.account.isReady }
        try await connect(third)
        try await eventually("the conversation is there", seconds: 30) { await waits(third, conversation) != nil }
        #expect(await flags(third, conversation) == "waits=0 proven=1 owed=0")
        await stop(ana, ben, second, third)
    }

    /// The new phone has no statement to read (stripped): it waits until the history log brings a
    /// message Ben wrote.
    @Test func aNewPhoneTakesTheFriendsMessageFromHistoryAsProof() async throws {
        await server.setDMRequestsAtCreate(true)
        let cloud = InMemorySecretStore()
        let ana = try await signUp("ana", name: "Ana Lopez", cloud: cloud)
        let ben = try await signUp("ben", name: "Ben Ortiz")
        let conversation = try await ana.engine.add(try await ana.engine.check(handle: "ben", k: nil, scanned: false), n: nil)
        await server.setStripsProofs(true)
        try await ben.acceptRequest(conversation)
        try await eventually("Ana no longer waits") { await waits(ana, conversation) == false }
        _ = await ben.send("hello", in: conversation)
        try await eventually("Ana has it") { await ana.texts(in: conversation) == ["hello"] }
        // Give the history log its upload.
        try await Task.sleep(for: .milliseconds(400))
        let new = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x", cloud: cloud)
        await new.engine.setAcceptProofFrom(0)
        try await new.engine.signInForDevelopment(name: "ana")
        try await eventually("the new phone is ready", seconds: 30) { await new.probe.account.isReady }
        try await connect(new)
        try await eventually("Ben's message is back", seconds: 30) { await new.texts(in: conversation) == ["hello"] }
        try await eventually("the new phone does not wait", seconds: 30) { await waits(new, conversation) == false }
        #expect(await flags(new, conversation).hasPrefix("waits=0 proven=1"))
        await stop(ana, ben, new)
    }

    // MARK: Only where the person acted, and never after a block

    @Test func aPhoneThatOnlyHeardOfTheAcceptSignsNothing() async throws {
        await server.setDMRequestsAtCreate(true)
        let cloud = InMemorySecretStore()
        let ana = try await signUp("ana", name: "Ana Lopez")
        let ben = try await signUp("ben", name: "Ben Ortiz", cloud: cloud)
        let second = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x", cloud: cloud)
        try await second.engine.signInForDevelopment(name: "ben")
        try await eventually("the second phone is ready", seconds: 30) { await second.probe.account.isReady }
        try await connect(second)
        let conversation = try await ana.engine.add(try await ana.engine.check(handle: "ben", k: nil, scanned: false), n: nil)
        try await eventually("the request is on Ben's second phone", seconds: 30) { await second.probe.requests.contains { $0.id == conversation } }
        // The server says so though nobody accepted.
        await server.inject([
            "kind": "conversation_state", "at": UInt64(Date().timeIntervalSince1970 * 1000), "conversation_id": conversation, "state": "accepted",
            "generation": 1, "muted_until": NSNull(),
        ], to: "ben")
        try await eventually("the second phone took the state", seconds: 30) { await !second.probe.requests.contains { $0.id == conversation } }
        await server.dropStreams()
        try await eventually("connected again") { await second.probe.connection == .connected }
        try await Task.sleep(for: .milliseconds(400))
        #expect(await server.count("/accept") == 0)
        let id = try #require(ID16(uuidString: conversation)), benID = try #require(ID16(uuidString: await ben.accountID))
        #expect(await server.proof(of: benID, in: id) == nil)
        await stop(ana, ben, second)
    }

    @Test func anAcceptAfterABlockSendsNothing() async throws {
        let t = try await asked()
        try await t.ana.engine.setBlocked(true, accountID: t.benID)
        try await t.ben.acceptRequest(t.conversation)
        let id = try #require(ID16(uuidString: t.conversation)), benID = try #require(ID16(uuidString: t.benID))
        try await eventually("the server holds the statement") { await server.proof(of: benID, in: id) != nil }
        try await eventually("Ana's phone took it") { await flags(t.ana, t.conversation).contains("proven=1") }
        try await Task.sleep(for: .milliseconds(400))
        let store = try #require(await t.ana.engine.store)
        let sent = try await store.read { db in try db.int("SELECT profile_sent FROM conversation WHERE server_id = ?", [t.conversation]) }
        #expect(sent == 0)
        #expect(await name(t.ben, of: t.anaID) == nil)
        await stop(t.ana, t.ben)
    }
}
