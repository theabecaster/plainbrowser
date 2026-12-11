import BrowserCore
import Foundation
@testable import Messages
import MessagesCore
import PlainSQLite
import Testing

extension MessagesEngine {
    /// Moves the day from which an accept needs proof (0: passed; `.max`: never).
    func setAcceptProofFrom(_ ms: UInt64) { acceptProofFrom = ms }

    /// Connected, and nothing a connect or a row started is still under way, read in one step.
    /// The step that marks the stream connected also registers that connect's `didConnect` as a
    /// task (`spawn`), and every new try marks it `connecting` first.
    var idleOnline: Bool { connection == .connected && workEnded }
}

extension MessagesEngine {
    /// The pin of `account` held for review, as when the account verified a key none of its
    /// lists holds (`ContactTrust.holdForReview`).
    func holdPinForReview(_ account: ID16) async {
        guard var t = trust[account] else { return }
        t.holdForReview(source: .outOfBand(nowMs: nowMs))
        trust[account] = t
        await saveTrust(t)
    }
}

/// An accept is proved by the friend's phone (protocol §10A, api §8 "Accept proofs"; owner
/// 2026-12-08). Ana asks Ben. Her phone ends the wait, counts him a friend and sends him her name
/// only on his device's signed word: his accept statement, or a message he wrote her. The
/// server's bare word counts until the cut-over and never after.
// A wait that never ends fails the test instead of holding the run.
@Suite(.serialized, .timeLimit(.minutes(3))) struct AcceptProofTests {
    let server = FakeServer()
    static let base = URL(string: "https://fake.invalid")!
    private let media = MediaTests()

    private func signUp(_ handle: String, name: String, cloud: InMemorySecretStore? = nil) async throws -> TestDevice {
        let d = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x", cloud: cloud)
        try await d.signUp(name: handle, handle: handle)
        if !name.isEmpty { try await d.engine.setProfile(MessagesProfile(name: name)) }
        try await connect(d)
        // Nothing the sign-up and connect started (a request recheck, owed statements) still
        // runs when the test acts.
        try await settled(d)
        return d
    }

    /// Plain open (again, after `closed`) and connected.
    private func connect(_ d: TestDevice) async throws {
        await d.open()
        await d.engine.setActive(true)
        try await eventually("connected", seconds: 30) { await d.probe.connection == .connected }
    }

    /// Plain closed on `d`, and nothing it started still runs (`TestDevice.close`: every task
    /// the engine started cancelled and ended, none started until `connect`): what the test puts
    /// in place next is not picked up meanwhile.
    private func closed(_ d: TestDevice) async throws {
        try #require(await d.close())
    }

    /// Each phone shut down: every task its engine started ended, its store closed.
    private func stop(_ devices: TestDevice...) async {
        for d in devices { #expect(await d.shutDown()) }
    }

    private func name(_ d: TestDevice, of account: String) async -> String? {
        let store = await d.engine.store
        return (try? await store?.read { db in
            try String.fetchOne(db, sql: "SELECT display_name FROM contact WHERE account_id = ?", arguments: [account])
        }) ?? nil
    }

    /// `waits`: as the engine works it out now (`waitsSQL`), not a stored column.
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

    /// Ana ("Ana Lopez") has added Ben ("Ben Ortiz"): a request he has not answered. Both phones
    /// are settled: nothing their sign-up and connect started (a request recheck that would read
    /// an accept Ben makes next) is still under way when the test acts.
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
        try await settled(ana)
        try await settled(ben)
        return (ana, ben, conversation, await ana.accountID, await ben.accountID, cloud)
    }

    private func deviceID(_ d: TestDevice) async throws -> ID16 { try #require(await d.engine.own?.device) }

    /// `d` did all it would with what it holds now, so a check that something did not happen
    /// means it (never a wait on the clock): it handled every row the server queued for it (a
    /// mark queued after them came through), its stream is up, and the work its connect and the
    /// rows started off their path ended (`workEnded`: the side work, such as a request recheck,
    /// owed statements, a DM's own accept, the name after an accept, a history read, and every
    /// upload and download). Connected is
    /// read after the mark: whether the mark came through the stream or the catch-up before it,
    /// that connect's `didConnect` is counted by then.
    private func settled(_ d: TestDevice) async throws {
        let device = try await deviceID(d), mark = await server.mark(device), engine = d.engine
        try await eventually("the phone handled every row queued for it") { await engine.committedQueue() >= mark }
        try await eventually("the phone online with no work under way") { await engine.idleOnline }
    }

    /// The server drops every stream: each of `devices` opens a new one and settles.
    private func reconnect(_ devices: TestDevice...) async throws {
        var opened: [Int] = []
        for d in devices {
            let id = try await deviceID(d)
            opened.append(await server.streamOpens(id))
        }
        await server.dropStreams()
        for (d, before) in zip(devices, opened) {
            let id = try await deviceID(d)
            try await eventually("connected again") { await server.streamOpens(id) > before }
            try await settled(d)
        }
    }

    /// Nothing of `d`'s waits to be posted in `conversation` (no item ready or sealed): what it
    /// would post has gone, or the gate held it back.
    private func nothingDue(_ d: TestDevice, _ conversation: String) async throws {
        let store = try #require(await d.engine.store)
        try await eventually("nothing left to post") {
            ((try? await store.read { db in
                try db.int(
                    "SELECT count(*) FROM outbox o JOIN conversation c ON c.id = o.conversation_id WHERE c.server_id = ? AND o.state IN (1, 2)",
                    [conversation]
                )
            }) ?? nil) == 0
        }
    }

    /// Both ways: Ben's phone is done and has posted all it would there (his Accept's own name
    /// among it); Ana's phone handled that, is done and has posted all it would; Ben's phone
    /// handled that. A word of Ben's that could end her wait, and her name that could follow,
    /// both had their chance.
    private func settledBoth(_ t: Asked) async throws {
        try await settled(t.ben)
        try await nothingDue(t.ben, t.conversation)
        try await settled(t.ana)
        try await nothingDue(t.ana, t.conversation)
        try await settled(t.ben)
    }

    /// Nothing of an accept happened on Ana's phone: she waits, Ben has no name of hers.
    /// `name`: false where Ana wrote Ben something meanwhile, which carries her name by design.
    private func expectStillAsked(_ t: Asked, name checksName: Bool = true) async throws {
        try await settledBoth(t)
        #expect(await flags(t.ana, t.conversation) == "waits=1 proven=0 owed=0")
        #expect(await waits(t.ana, t.conversation) == true)
        if checksName { #expect(await name(t.ben, of: t.anaID) == nil) }
    }

    // MARK: A real accept

    /// Ben taps Accept: his phone signs, the server keeps and hands on the statement, and Ana's
    /// phone ends the wait on it and sends her name. Past the cut-over.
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

    /// The row never came: the connect reads the statement with the conversation and ends the
    /// wait on it.
    @Test func aLostNoticeIsHealedByTheStatementAtTheConnect() async throws {
        let t = try await asked()
        await server.loseRequestAccepted(true)
        try await t.ben.acceptRequest(t.conversation)
        // Ben's phone posted all it would (his Accept's own name among it) and Ana's handled it.
        try await settledBoth(t)
        #expect(await waits(t.ana, t.conversation) == true)
        await server.dropStreams()
        try await eventually("Ana no longer waits", seconds: 30) { await waits(t.ana, t.conversation) == false }
        #expect(await flags(t.ana, t.conversation) == "waits=0 proven=1 owed=0")
        try await eventually("Ben knows Ana's name", seconds: 30) { await name(t.ben, of: t.anaID) == "Ana Lopez" }
        await stop(t.ana, t.ben)
    }

    // MARK: Forgery

    /// A server that says Ben accepted, by a row and by the state it reports, with no statement:
    /// past the cut-over nothing happens. A held photo stays held, though the server would take it.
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
        try await reconnect(t.ana)
        try await expectStillAsked(t, name: false)
        #expect(await t.ana.engine.peerAccepted(accountID: t.benID) == false)
        #expect(await held())
        #expect(await server.count("POST /v1/attachments") == reserves)
        // Ben still holds a request, and accepting it for real works.
        await server.pretendRequest(id, member: benID, from: anaID)
        try await t.ben.acceptRequest(t.conversation)
        try await eventually("Ana no longer waits", seconds: 30) { await waits(t.ana, t.conversation) == false }
        try await eventually("the photo goes", seconds: 30) { await t.ben.texts(in: t.conversation).contains("media:1:") }
        await stop(t.ana, t.ben)
    }

    /// A statement that is there and wrong is never an accept, before the cut-over too: garbage,
    /// one signed by Ana's own device, and Ben's real statement for another conversation.
    @Test(arguments: ["garbage", "own", "elsewhere"]) func aStatementThatDoesNotHoldIsRefused(_ kind: String) async throws {
        let t = try await asked(proofsFrom: .max)
        let id = try #require(ID16(uuidString: t.conversation)), benID = try #require(ID16(uuidString: t.benID)), anaID = try #require(ID16(uuidString: t.anaID))
        var proof = FakeServer.Proof(ap: "eA", sig: "eA")
        var cat: TestDevice?
        switch kind {
        case "own":
            // Ana's device key, the right DM and request, Ben named as the one who accepts.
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
            // Cat asks Ben too, and Ben accepts her: a real statement of Ben's, for her DM.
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
        try await reconnect(t.ana)
        try await expectStillAsked(t, name: false)
        #expect(await server.count("POST /v1/attachments") == reserves)
        #expect(await t.ana.engine.peerAccepted(accountID: t.benID) == false)
        // A new phone of Ana's reads the same answer when it first learns of the DM: it waits.
        let new = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x", cloud: t.cloud)
        await new.engine.setAcceptProofFrom(.max)
        try await new.engine.signInForDevelopment(name: "ana")
        try await eventually("the new phone is ready", seconds: 30) { await new.probe.account.isReady }
        try await connect(new)
        try await eventually("the DM is there", seconds: 30) { await waits(new, t.conversation) != nil }
        try await settled(new)
        #expect(await flags(new, t.conversation) == "waits=1 proven=0 owed=0")
        await stop(new)
        if let cat { await stop(cat) }
        await stop(t.ana, t.ben)
    }

    // MARK: Builds and servers from before proofs

    /// Before the cut-over a bare accept counts, as a friend's older build sends it.
    @Test func aBareAcceptCountsBeforeTheCutOver() async throws {
        let t = try await asked(proofsFrom: .max)
        await server.setStripsProofs(true)
        try await t.ben.acceptRequest(t.conversation)
        try await eventually("Ana no longer waits") { await waits(t.ana, t.conversation) == false }
        #expect(await flags(t.ana, t.conversation) == "waits=0 proven=0 owed=0")
        try await eventually("Ben knows Ana's name", seconds: 30) { await name(t.ben, of: t.anaID) == "Ana Lopez" }
        await stop(t.ana, t.ben)
    }

    /// Past it a bare accept counts for nothing (a stripped statement, an older build's accept),
    /// by the row or at a connect. When Ben writes, his message is his device's signed word.
    @Test func pastTheCutOverABareAcceptWaitsForTheFriendsOwnWord() async throws {
        let t = try await asked()
        await server.setStripsProofs(true)
        try await t.ben.acceptRequest(t.conversation)
        try await expectStillAsked(t)
        try await reconnect(t.ana)
        try await expectStillAsked(t)
        _ = await t.ben.send("hello", in: t.conversation)
        try await eventually("Ana no longer waits", seconds: 30) { await waits(t.ana, t.conversation) == false }
        #expect(await flags(t.ana, t.conversation) == "waits=0 proven=1 owed=0")
        try await eventually("Ben knows Ana's name", seconds: 30) { await name(t.ben, of: t.anaID) == "Ana Lopez" }
        await stop(t.ana, t.ben)
    }

    /// The cut-over itself: an accept taken on the server's word before it waits again after it
    /// (nothing is rewritten: the wait is worked out), and stays so when the phone's clock goes back. The statement, once the server hands it
    /// over, ends the wait.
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
        try await reconnect(t.ana)
        #expect(await waits(t.ana, t.conversation) == true)
        // Ben accepts for real.
        await server.pretendRequest(id, member: benID, from: anaID)
        try await t.ben.acceptRequest(t.conversation)
        try await eventually("Ana no longer waits", seconds: 30) { await waits(t.ana, t.conversation) == false }
        #expect(await flags(t.ana, t.conversation) == "waits=0 proven=1 owed=0")
        await stop(t.ana, t.ben)
    }

    /// A server from before proofs answers 204: the statement stays owed and goes at a later
    /// connect, and Ana's phone, which took the bare accept, then holds the proof.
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

    /// Past the cut-over, a new phone of Ana's that first learns of the DM does not take the
    /// server's "Ben accepted" as an accept: it waits.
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
        try await settled(new)
        try await nothingDue(new, t.conversation)
        try await settled(t.ben)
        #expect(await flags(new, t.conversation) == "waits=1 proven=0 owed=0")
        #expect(await name(t.ben, of: t.anaID) == nil)
        await stop(t.ana, t.ben, new)
    }

    /// The cut-over is the phone's, not the account's: Sign Out removes the account's data and
    /// leaves the mark, so a clock set back before the next sign-in changes nothing.
    @Test func signOutKeepsTheCutOver() async throws {
        let folder = StoreFolder("plain-accept")
        try FileManager.default.createDirectory(at: folder.url, withIntermediateDirectories: true)
        // Every phone in the folder is shut before it goes, passed or failed.
        try await folder.run {
            let first = folder.add(await TestDevice.make(transport: server, baseURL: Self.base, secret: "x", directory: folder.url))
            await first.engine.setAcceptProofFrom(.max)
            try await first.signUp(name: "ana", handle: "ana")
            #expect(await first.engine.acceptNeedsProof() == false)
            await first.engine.setAcceptProofFrom(0)
            #expect(await first.engine.acceptNeedsProof())
            await first.engine.signOut()
            await first.engine.leavingTask?.value
            // The next run opens the same folder: only once this one let go of it.
            try #require(await first.shutDown())
            // Plain starts again with its clock set back, and someone signs up.
            let again = folder.add(await TestDevice.make(transport: server, baseURL: Self.base, secret: "x", directory: folder.url))
            await again.engine.setAcceptProofFrom(.max)
            try await again.signUp(name: "cat", handle: "cat")
            #expect(await again.engine.acceptNeedsProof())
            // Another phone, never past the date: not yet.
            let other = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x")
            try await other.signUp(name: "dan", handle: "dan")
            await other.engine.setAcceptProofFrom(.max)
            #expect(await other.engine.acceptNeedsProof() == false)
            await stop(other)
        }
    }

    /// A statement still owed is not sent once Ben blocked Ana: the Accept is taken back.
    @Test func anOwedStatementIsDroppedByABlock() async throws {
        let t = try await asked(proofsFrom: .max)
        await server.setKeepsProofs(false)
        try await t.ben.acceptRequest(t.conversation)
        #expect(await flags(t.ben, t.conversation).hasSuffix("owed=1"))
        try await t.ben.engine.setBlocked(true, accountID: t.anaID)
        #expect(await flags(t.ben, t.conversation).hasSuffix("owed=0"))
        await server.setKeepsProofs(true)
        let posts = await server.count("/accept")
        try await reconnect(t.ben)
        #expect(await server.count("/accept") == posts)
        let id = try #require(ID16(uuidString: t.conversation)), benID = try #require(ID16(uuidString: t.benID))
        #expect(await server.proof(of: benID, in: id) == nil)
        await stop(t.ana, t.ben)
    }

    /// The one gate (`mayPost`). Ana's name was queued on a forged bare accept before the
    /// cut-over and has not gone when the date comes. Whatever state its outbox item is in, it is
    /// not posted after: ready (1), sealed (2), held for the accept and let go again at each
    /// connect (0), failed for want of an answer and revived at the connect (3; review round 7),
    /// or not queued at all and owed (-1). It is never deleted: it waits, and goes on Ben's proof.
    @Test(arguments: [Int64(1), 2, 0, 3, -1]) func aQueuedNameCrossesTheCutOverInNoOutboxState(_ state: Int64) async throws {
        let t = try await asked(proofsFrom: .max)
        let id = try #require(ID16(uuidString: t.conversation)), benID = try #require(ID16(uuidString: t.benID))
        // Offline, with the forged accept taken and the profile in the queue. Closed, not only
        // offline: an outbox still running could post the item while it is put in place.
        try await closed(t.ana)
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
            // The connect let the item go again (`requeueUnanswered`, part of `didConnect`), and
            // the outbox took it to the gate, which held it back (state 0): it was not posted.
            try await settled(t.ana)
            if state >= 0 { try await eventually("the name is held at the gate") { await queued() == 0 } }
            try await nothingDue(t.ana, t.conversation)
            try await settled(t.ben)
            #expect(await name(t.ben, of: t.anaID) == nil)
            #expect(await queued() == (state < 0 ? nil : 0))
            #expect(await flags(t.ana, t.conversation) == "waits=1 proven=0 owed=0")
            try await closed(t.ana)
        }
        // Ben accepts for real: the name that waited goes.
        try await connect(t.ana)
        try await t.ben.acceptRequest(t.conversation)
        try await eventually("Ben knows Ana's name", seconds: 30) { await name(t.ben, of: t.anaID) == "Ana Lopez" }
        try await eventually("nothing of it is left in the queue") { await queued() == nil }
        await stop(t.ana, t.ben)
    }

    /// A name that goes with a message Ana writes is the request's own (a request shows who
    /// wrote): the gate lets it through while the DM waits, past the cut-over too.
    @Test func aNameWithAMessageStillGoesWithTheRequest() async throws {
        let t = try await asked()
        _ = await t.ana.send("hello", in: t.conversation)
        try await eventually("Ben knows who asks", seconds: 30) { await name(t.ben, of: t.anaID) == "Ana Lopez" }
        #expect(await waits(t.ana, t.conversation) == true)
        await stop(t.ana, t.ben)
    }

    /// Ben's real statement, while Ana's phone holds his whole pin for review (a verified key
    /// none of his lists holds): nothing from that pin proves anything.
    @Test func aPinHeldForReviewProvesNothing() async throws {
        let t = try await asked()
        let id = try #require(ID16(uuidString: t.conversation)), benID = try #require(ID16(uuidString: t.benID))
        await server.loseRequestAccepted(true)
        try await t.ben.acceptRequest(t.conversation)
        let proof = try #require(await server.proof(of: benID, in: id))
        await t.ana.engine.holdPinForReview(benID)
        await server.forgeAccepted(t.conversation, by: t.benID, proof: proof, to: "ana")
        try await expectStillAsked(t)
        try await reconnect(t.ana)
        try await expectStillAsked(t)
        await stop(t.ana, t.ben)
    }

    /// Ben accepted on a phone he has since replaced. Ana's new phone knows only his newest
    /// list: it fetches his earlier lists, finds the phone that signed, and does not wait. Past
    /// the cut-over, with no message of Ben's to prove it otherwise.
    @Test func aStatementSignedOnAReplacedPhoneIsCheckedAgainstEarlierLists() async throws {
        await server.setDMRequestsAtCreate(true)
        let anaCloud = InMemorySecretStore(), benCloud = InMemorySecretStore()
        let ana = try await signUp("ana", name: "Ana Lopez", cloud: anaCloud)
        let ben = try await signUp("ben", name: "", cloud: benCloud)
        for d in [ana, ben] { await d.engine.setAcceptProofFrom(0) }
        let conversation = try await ana.engine.add(try await ana.engine.check(handle: "ben", k: nil, scanned: false), n: nil)
        try await ben.acceptRequest(conversation)
        try await eventually("Ana no longer waits") { await waits(ana, conversation) == false }
        // Ben's phone is replaced: the old one signs out and leaves his list.
        await ben.engine.signOut()
        await ben.engine.leavingTask?.value
        await stop(ben)
        let ben2 = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x", cloud: benCloud)
        try await ben2.engine.signInForDevelopment(name: "ben")
        try await eventually("Ben's new phone is ready", seconds: 30) { await ben2.probe.account.isReady }
        try await connect(ben2)
        // Ana's phone is replaced too.
        await ana.engine.signOut()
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

    /// Ben taps Accept and the answer is lost: the Accept fails for him, nothing is owed, and
    /// no connect finishes it for him, whatever the server says the conversation is. The request
    /// still shows, and he taps again.
    @Test func anAcceptWhoseAnswerWasLostIsTappedAgain() async throws {
        let t = try await asked()
        try await eventually("Ben's request") { await t.ben.probe.requests.contains { $0.id == t.conversation } }
        await server.loseAnswer("/accept", times: 1)
        await #expect(throws: (any Error).self) { try await t.ben.engine.accept(requestID: t.conversation) }
        #expect(await flags(t.ben, t.conversation).hasSuffix("owed=0"))
        let posts = await server.count("/accept")
        try await reconnect(t.ben)
        #expect(await server.count("/accept") == posts)
        #expect(await t.ben.probe.requests.contains { $0.id == t.conversation })
        try await t.ben.engine.accept(requestID: t.conversation)
        try await eventually("Ana no longer waits", seconds: 30) { await flags(t.ana, t.conversation) == "waits=0 proven=1 owed=0" }
        #expect(await flags(t.ben, t.conversation).hasSuffix("owed=0"))
        await stop(t.ana, t.ben)
    }

    /// A quit while the Accept was on its way leaves its mark, and the server then calls the
    /// request accepted: the connect signs nothing for an Accept that never finished here.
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
        try await reconnect(t.ben)
        #expect(await server.count("/accept") == 0)
        try await expectStillAsked(t)
        await stop(t.ana, t.ben)
    }

    /// Ben deletes the request while his Accept's answer is on its way: the late answer
    /// finishes nothing, and nothing is owed.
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
        try await reconnect(t.ben)
        #expect(await server.count("/accept") == 1)
        await stop(t.ana, t.ben)
    }

    /// Review round 8. Ben deletes the request while his Accept's answer is on its way, and the
    /// delete itself is still unanswered when that answer comes: the delete was stored before
    /// it was sent, so the Accept finishes nothing.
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

    /// Review round 8. No statement is signed for a blocked account, whatever asks for the
    /// Accept (a reply's upload that the server answered late, too): the block is read in the
    /// write that marks the Accept, just before it goes.
    @Test func noAcceptIsSignedForABlockedAccount() async throws {
        let t = try await asked()
        try await eventually("Ben's request") { await t.ben.probe.requests.contains { $0.id == t.conversation } }
        try await t.ben.engine.setBlocked(true, accountID: t.anaID)
        await #expect(throws: (any Error).self) { try await t.ben.engine.accept(requestID: t.conversation) }
        #expect(await server.count("/conversations/\(t.conversation)/accept") == 0)
        #expect(await flags(t.ben, t.conversation).hasSuffix("owed=0"))
        await stop(t.ana, t.ben)
    }

    /// Review round 8. A photo held for the accept and let go on a forged bare accept before
    /// the cut-over has not gone up when the date comes: it is held again, and never asks.
    @Test func aPhotoLetGoOnABareAcceptDoesNotCrossTheCutOver() async throws {
        let t = try await asked(proofsFrom: .max)
        let picks = MediaTests.Picks()
        _ = await media.send([OutgoingAttachment(kind: .photo, file: picks.photo())], from: t.ana, in: t.conversation)
        let store = try #require(await t.ana.engine.store)
        let mark: @Sendable () async -> String? = {
            (try? await store.read { db in try String.fetchOne(db, sql: "SELECT last_error FROM outbox WHERE state = 6") }) ?? nil
        }
        try await eventually("the photo is held") { await mark() == MessagesEngine.uploadHeld }
        // Closed, not only offline: a transfer pass still running could reserve the photo the
        // forged accept lets go.
        try await closed(t.ana)
        let reserves = await server.count("POST /v1/attachments")
        let id = try #require(ID16(uuidString: t.conversation)), benID = try #require(ID16(uuidString: t.benID))
        let now = await t.ana.engine.nowMs
        // The forged accept, taken before the date: the photo is let go, and does not get out.
        try await store.write { db in
            try MessagesEngine.applyAccept(conversationRow: try #require(try db.conversationRowID(id)), by: benID, nowMs: now, in: db)
        }
        #expect(await mark() != MessagesEngine.uploadHeld)
        await t.ana.engine.setAcceptProofFrom(0)
        try await connect(t.ana)
        try await eventually("the photo is held again") { await mark() == MessagesEngine.uploadHeld }
        // The connect's work ended, and no upload runs: every pick of an upload since holds the
        // unproven first (`startDueTransfers`).
        try await settled(t.ana)
        try await eventually("no upload runs") { await t.ana.engine.uploadTasks.isEmpty }
        #expect(await mark() == MessagesEngine.uploadHeld)
        #expect(await server.count("POST /v1/attachments") == reserves)
        // Ben accepts for real: it goes.
        try await t.ben.acceptRequest(t.conversation)
        try await eventually("the photo went", seconds: 30) { await mark() == nil }
        #expect(await server.count("POST /v1/attachments") > reserves)
        await stop(t.ana, t.ben)
    }

    /// Review round 9. A photo whose upload finished on a bare accept before the cut-over, its
    /// message ready in the queue, is not posted after the date: the gate holds the message
    /// (its bundle carries the photo's key) until Ben's proof.
    @Test func aPhotoUploadedOnABareAcceptIsNotPostedPastTheCutOver() async throws {
        let t = try await asked(proofsFrom: .max)
        let id = try #require(ID16(uuidString: t.conversation)), benID = try #require(ID16(uuidString: t.benID))
        let store = try #require(await t.ana.engine.store)
        let now = await t.ana.engine.nowMs
        // The forged accept, taken before the date; Ana's bundles do not leave her phone yet.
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
        // Closed while her bundles are still refused: no post that passed the gate before the
        // cut-over reaches the server after.
        try await closed(t.ana)
        await t.ana.engine.setAcceptProofFrom(0)
        await server.holdBundles(of: "ana", false)
        try await connect(t.ana)
        // The connect lets held items go again (`requeueUnanswered`), so the hold is read after
        // it: the outbox took the message to the gate since, and the gate held it.
        try await settled(t.ana)
        try await eventually("the message is held for the accept") { await item() == "0 request_pending" }
        try await nothingDue(t.ana, t.conversation)
        try await settled(t.ben)
        #expect(await item() == "0 request_pending")
        #expect(await t.ben.texts(in: t.conversation).isEmpty)
        // Ben writes: his message is the proof, and the photo's message goes.
        _ = await t.ben.send("hi", in: t.conversation)
        try await eventually("the photo's message went", seconds: 30) { await item() == "gone" }
        await stop(t.ana, t.ben)
    }

    // MARK: Accepted before, in a group

    /// Ben accepted Ana's group, on his phone. When Ana later opens a DM with him, the server
    /// lists it as accepted and shows Ben no request: his phone signs for the DM by itself, and
    /// Ana's, past the cut-over, does not wait.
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

    /// Ana's DM request is still pending on Ben's phone when he accepts her group: the DM stays
    /// a request there (the server changes nothing about it), nothing is signed for it by
    /// itself, and Ben taps Accept on it.
    @Test func aPendingDMStaysARequestWhenItsSendersGroupIsAccepted() async throws {
        let t = try await asked()
        let group = try await t.ana.engine.createGroup(name: "Trip", memberAccountIDs: [t.benID])
        try await t.ben.acceptRequest(group)
        try await settled(t.ben)
        #expect(await server.count("/conversations/\(t.conversation)/accept") == 0)
        #expect(await t.ben.probe.requests.contains { $0.id == t.conversation })
        try await t.ben.acceptRequest(t.conversation)
        try await eventually("Ana no longer waits", seconds: 30) { await flags(t.ana, t.conversation) == "waits=0 proven=1 owed=0" }
        await stop(t.ana, t.ben)
    }

    /// The server says Ben accepted Ana before (a group that Ben's phone does not hold): the DM
    /// reaches Ben as accepted, and his phone signs nothing. Ana's phone waits.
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
        try await reconnect(ben)
        try await settled(ana)
        #expect(await server.count("/accept") == 0)
        #expect(await server.proof(of: benID, in: try #require(ID16(uuidString: conversation))) == nil)
        #expect(await flags(ana, conversation) == "waits=1 proven=0 owed=0")
        await stop(ana, ben)
    }

    /// Ben deleted Ana's DM request, then accepted her group. Whatever the server later says of
    /// the DM, his phone signs nothing for it; nor for a DM with someone he blocked.
    @Test func aDeletedOrBlockedDMIsNeverSignedByItself() async throws {
        let t = try await asked()
        try await eventually("Ben's request") { await t.ben.probe.requests.contains { $0.id == t.conversation } }
        try await t.ben.engine.delete(requestID: t.conversation)
        let group = try await t.ana.engine.createGroup(name: "Trip", memberAccountIDs: [t.benID])
        try await t.ben.acceptRequest(group)
        let id = try #require(ID16(uuidString: t.conversation))
        #expect(await groupRecord(t.ben, group) == "here=1 refused=0")
        // The server calls the deleted DM accepted.
        await server.inject([
            "kind": "conversation_state", "at": UInt64(Date().timeIntervalSince1970 * 1000), "conversation_id": t.conversation, "state": "accepted",
            "generation": 1, "muted_until": NSNull(),
        ], to: "ben")
        try await settled(t.ben)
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
        // Ben's phone handled the DM's rows, and the accept they start by themselves ended.
        try await settled(t.ben)
        if let dmID = ID16(uuidString: dm) { await t.ben.engine.autoAccept(dmID) }
        #expect(await server.count("/conversations/\(dm)/accept") == 0)
        await stop(t.ana, t.ben, cat)
    }

    /// Ben declined Ana's group (his own leave). Ana adds him again and the server calls both the
    /// group and her DM accepted: his phone still signs nothing.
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
        // However his phone shows the group after that (a conversation again, or still left).
        try? await eventually("Ben's phone has the add", seconds: 5) { await ben.engine.chain(of: groupID)?.receiveState.members.count == 2 }
        #expect(await groupRecord(ben, group) == "here=0 refused=1")
        // He accepts the group this time. It was declined once on this phone: still no evidence.
        if await ben.probe.requests.contains(where: { $0.id == group }) { try await ben.engine.accept(requestID: group) }
        #expect(await groupRecord(ben, group).hasSuffix("refused=1"))
        let conversation = try await ana.engine.add(try await ana.engine.check(handle: "ben", k: nil, scanned: false), n: nil)
        try await eventually("the DM is on Ben's phone", seconds: 30) { await flags(ben, conversation) != "none" }
        try await settled(ben)
        try await settled(ana)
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

    /// Review round 7, first finding. Ben accepted Ana's group, then leaves it; the server never
    /// takes or echoes the leave, and Plain starts again. The leave was stored on his phone the
    /// moment he left, so the group is no evidence: Ana's DM, which the server calls accepted,
    /// gets no statement.
    @Test func aGroupLeftBeforeARestartSignsNothing() async throws {
        await server.setDMRequestsAtCreate(true)
        let folder = StoreFolder("plain-accept")
        // Every phone in the folder is shut before it goes, passed or failed.
        try await folder.run {
            let ana = try await signUp("ana", name: "Ana Lopez")
            let secrets = InMemorySecretStore()
            let ben = folder.add(await TestDevice.make(transport: server, baseURL: Self.base, secret: "x", secrets: secrets, directory: folder.url))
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
            // Plain is killed and starts again: its store is shut before the next run opens it.
            try #require(await ben.shutDown())
            let back = folder.add(await TestDevice.make(transport: server, baseURL: Self.base, secret: "x", secrets: secrets, directory: folder.url))
            await back.engine.setAcceptProofFrom(0)
            try await eventually("Ben is back", seconds: 30) { await back.probe.account.isReady }
            try await connect(back)
            #expect(await groupRecord(back, group) == "here=0 refused=1")
            let conversation = try await ana.engine.add(try await ana.engine.check(handle: "ben", k: nil, scanned: false), n: nil)
            try await eventually("the DM is on Ben's phone", seconds: 30) { await flags(back, conversation) != "none" }
            await back.engine.autoAccept(try #require(ID16(uuidString: conversation)))
            try await reconnect(back)
            try await settled(ana)
            #expect(await server.count("/conversations/\(conversation)/accept") == 0)
            #expect(await flags(ana, conversation) == "waits=1 proven=0 owed=0")
            await stop(ana)
        }
    }

    /// Review round 7, second finding. No set of groups is read ahead for several DMs: each
    /// statement reads the group record again just before it goes. Ana's and Cat's groups are
    /// both accepted; Ana's DM is signed and its answer never comes, then Ben leaves both groups.
    /// Cat's DM, which comes after, gets nothing; nor does a retry for Ana's.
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
        // Nothing Ben's phone started so far (owed statements at a connect) can take the lost
        // answer's place.
        try await settled(ben)
        // Ana's DM: the statement goes, and its answer never comes.
        await server.loseAnswer("/accept", times: 1)
        let first = try await ana.engine.add(try await ana.engine.check(handle: "ben", k: nil, scanned: false), n: nil)
        try await eventually("the first statement went", seconds: 30) { await server.count("/conversations/\(first)/accept") == 1 }
        try await eventually("it stays owed", seconds: 30) { await flags(ben, first).hasSuffix("owed=1") }
        try await ben.engine.changeGroup(conversationID: trip, change: .leave)
        try await ben.engine.changeGroup(conversationID: two, change: .leave)
        let second = try await cat.engine.add(try await cat.engine.check(handle: "ben", k: nil, scanned: false), n: nil)
        try await eventually("Cat's DM is on Ben's phone", seconds: 30) { await flags(ben, second) != "none" }
        try await reconnect(ben)
        #expect(await server.count("/conversations/\(second)/accept") == 0)
        #expect(await server.count("/conversations/\(first)/accept") == 1)
        await stop(ana, ben, cat)
    }

    /// A group Ben made himself, or wrote in, is no record of an Accept: nothing is signed on it.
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
        try await settled(ben)
        try await settled(ana)
        #expect(await server.count("/conversations/\(conversation)/accept") == 0)
        #expect(await flags(ana, conversation) == "waits=1 proven=0 owed=0")
        await stop(ana, ben)
    }

    // MARK: Several phones

    /// Ana has two phones: both hear the accept and check it. A third, set up after, reads the
    /// statement with the conversation and does not wait.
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

    /// A new phone of Ana's with no statement to read (stripped) waits, past the cut-over, until
    /// the history log brings a message Ben wrote her: his device's signed word.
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
        // The history log has its upload: Ana's phone sent every record it held (Ben's message's
        // was written with the message) and the server holds them.
        let anaStore = try #require(await ana.engine.store)
        try await eventually("the history log has Ben's message", seconds: 30) {
            let left = (try? await anaStore.read { db in
                try db.int("SELECT (SELECT count(*) FROM history_out) + (SELECT count(*) FROM history_seed)")
            }) ?? nil
            return left == 0
        }
        #expect(await server.historyCount("ana") > 0)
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

    /// Ben's second phone hears that the account accepted (a row, the server's word): it signs
    /// nothing.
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
        try await reconnect(second, ben)
        #expect(await server.count("/accept") == 0)
        let id = try #require(ID16(uuidString: conversation)), benID = try #require(ID16(uuidString: await ben.accountID))
        #expect(await server.proof(of: benID, in: id) == nil)
        await stop(ana, ben, second)
    }

    /// Ana blocked Ben after she asked. His accept, however well proved, gets none of her name.
    @Test func anAcceptAfterABlockSendsNothing() async throws {
        let t = try await asked()
        try await t.ana.engine.setBlocked(true, accountID: t.benID)
        try await t.ben.acceptRequest(t.conversation)
        let id = try #require(ID16(uuidString: t.conversation)), benID = try #require(ID16(uuidString: t.benID))
        try await eventually("the server holds the statement") { await server.proof(of: benID, in: id) != nil }
        try await eventually("Ana's phone took it") { await flags(t.ana, t.conversation).contains("proven=1") }
        // What the accept starts (her name goes back, `didAccept`) ended, and Ben's phone
        // handled whatever she posted.
        try await settledBoth(t)
        let store = try #require(await t.ana.engine.store)
        let sent = try await store.read { db in try db.int("SELECT profile_sent FROM conversation WHERE server_id = ?", [t.conversation]) }
        #expect(sent == 0)
        #expect(await name(t.ben, of: t.anaID) == nil)
        await stop(t.ana, t.ben)
    }
}
