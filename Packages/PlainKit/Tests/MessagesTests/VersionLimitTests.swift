import Foundation
@testable import Messages
import MessagesCore
import PlainSQLite
import Testing

/// A header names its group's membership version (messages-api.md §6 "Rows that fail"): a number
/// past the limit, or one the server has nothing for, fails its own row and no other.
@Suite(.serialized, .timeLimit(.minutes(3))) struct VersionLimitTests {
    static let limit = JSONValue.maxInt

    private struct Group {
        let pair: Pair
        let id: ID16
        var text: String { id.uuidString }
        var commits: String { "GET /v1/conversations/\(id.uuidString)/commits" }
        var ben: TestDevice { pair.ben }

        func asked() async -> Int { await pair.server.count(commits) }

        func send(_ texts: [String]) async throws {
            for text in texts {
                _ = await pair.ana.send(text, in: self.text)
                try await eventually("\(text) is sent") { await pair.ana.item(text, in: self.text)?.delivery ?? .sending >= .sent }
            }
        }

        func int(_ sql: String) async -> Int64 {
            (try? await ben.engine.store?.read { db in try db.int(sql) ?? 0 }) ?? -1
        }

        /// The results Ben's phone recorded for rows that failed.
        func failures() async -> [Int64] {
            (try? await ben.engine.store?.read { db in
                try Row.fetchAll(db, sql: "SELECT result FROM receive_failure").map { $0["result"] as Int64 }
            }) ?? []
        }

        func held() async -> Int64 { await int("SELECT count(*) FROM held_envelope") }
    }

    private struct Made: Sendable {
        let header: EnvelopeHeader
        let body: Data
        let key: DeviceKey
        let row: [String: any Sendable]
    }

    private func group() async throws -> Group {
        let pair = try await Pair.make()
        let id = try await pair.ana.engine.createGroup(name: "Trip", memberAccountIDs: [await pair.ben.accountID])
        let group = Group(pair: pair, id: try #require(ID16(uuidString: id)))
        try await eventually("Ben has the group") { await pair.ben.engine.chain(of: group.id) != nil }
        if await pair.ben.probe.requests.contains(where: { $0.id == id }) { try await pair.ben.engine.accept(requestID: id) }
        try await group.send(["before"])
        try await eventually("before") { await pair.ben.texts(in: id).contains("before") }
        return group
    }

    /// Ana's message to Ben that names `version`.
    private func made(_ g: Group, version: UInt64, hash: Bytes32? = nil, text: String = "far") async throws -> Made {
        let state = try #require(await g.ben.engine.chain(of: g.id)).receiveState
        let ana = try #require(await g.pair.ana.engine.own), ben = try #require(await g.ben.engine.own)
        // One the server holds: a key it does not know goes at the next start.
        let ids = try g.ben.secrets.prekeyIDs()
        let prekey = try #require(try ids.last.flatMap { try g.ben.secrets.prekey($0) })
        let now = g.pair.clock.now
        let client = Identifiers.makeClientID(nowMs: now)
        let body = Data(#"{"t":"text","text":"\#(text)","mentions":[]}"#.utf8)
        let header = EnvelopeHeader(
            envelopeClass: .message, notify: .normal, conversationID: g.id, membershipVersion: version, membershipHash: hash ?? state.hash,
            senderAccount: ana.account, senderDevice: ana.device, recipientAccount: ben.account, recipientDevice: ben.device,
            prekeyID: prekey.prekeyID, clientID: client, senderTs: now, reply: nil, bodyLen: UInt32(body.count), bodyHash: Crypto.sha256(body)
        )
        let key = try #require(try g.pair.ana.secrets.deviceKey())
        let sealed = try Envelope.seal(header: header, body: body, deviceKey: key, recipientPrekey: prekey.publicKey)
        return Made(header: header, body: body, key: key, row: [
            "kind": "envelope", "at": now, "conversation_id": g.text, "sender_account": ana.account.uuidString,
            "sender_device": header.senderDevice.uuidString, "client_id": client.uuidString, "class": "message", "notify": "normal",
            "retract_seq": NSNull(), "prekey_id": Base64URL.encode(prekey.prekeyID.bytes),
            "enc": Base64URL.encode(sealed.enc.raw), "ct": Base64URL.encode(sealed.ct),
        ])
    }

    /// An envelope Ben's phone already holds, as `holdEnvelope` stores it.
    private func hold(_ made: Made, _ g: Group, reason: Int64, seq: Int64 = 50) async throws {
        let header = made.header, h = header.encoded()
        let sig = try made.key.signing.sign(Envelope.signedBytes(header: h))
        let bytes = SignedBlob.encode(h, SignedBlob.encode(made.body, sig))
        let at = Int64(g.pair.clock.now)
        let store = try #require(await g.ben.engine.store)
        try await store.write { db in
            try db.execute(
                sql: """
                    INSERT INTO held_envelope (queue_number, seq, conversation_server_id, sender_account, sender_device, client_id, reason, plaintext, received_at, server_at)
                    VALUES (1, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                arguments: [
                    seq, header.conversationID.uuidString, header.senderAccount.uuidString, header.senderDevice.uuidString,
                    header.clientID.bytes, reason, bytes, at, at,
                ]
            )
        }
    }

    private func refuseCommits(_ g: Group, status: Int, code: String, times: Int = 1000) async {
        await g.pair.server.refuse(g.commits, times: times, status: status, code: code)
    }

    // MARK: Rows of the queue

    @Test(arguments: [JSONValue.maxInt + 1, 1 << 63, .max], [false, true])
    func aVersionPastTheLimitFailsItsRowAlone(_ version: UInt64, _ away: Bool) async throws {
        let g = try await group()
        let far = try await made(g, version: version)
        if away { try await g.ben.engine.closeForTest() }
        let asked = await g.asked()
        await g.pair.server.injectNext(g.id, far.row, to: "ben")
        try await g.send(["after 1", "after 2"])
        if away { #expect(await g.ben.engine.drainQueue()) }
        try await eventually("the next ones come") { await g.ben.texts(in: g.text).suffix(3) == ["before", "after 1", "after 2"] }
        #expect(await g.failures() == [1])
        #expect(await g.asked() == asked, "nothing to ask the server")
        try await eventually("acknowledged") { await g.pair.server.queuedEnvelopes("ben") == 0 }
        await g.pair.stop()
    }

    /// The limit itself is a version like any other: asked for once, and there is none.
    @Test(arguments: [2, limit]) func aVersionTheServerDoesNotHaveFailsItsRowAlone(_ version: UInt64) async throws {
        let g = try await group()
        let asked = await g.asked()
        await g.pair.server.injectNext(g.id, try await made(g, version: version).row, to: "ben")
        try await g.send(["after"])
        try await eventually("the next one comes") { await g.ben.texts(in: g.text).suffix(2) == ["before", "after"] }
        #expect(await g.failures() == [5])
        #expect(await g.asked() == asked + 1)
        await g.pair.stop()
    }

    @Test func aVersionPastTheLimitDoesNotWaitBehindACommit() async throws {
        let g = try await group()
        try await g.ben.engine.closeForTest()
        let store = try #require(await g.ben.engine.store)
        let id = g.text
        try await store.write { db in
            try db.execute(
                sql: "INSERT INTO held_commit (queue_number, seq, conversation_server_id, actor_account, change, received_at) VALUES (1, 1, ?, ?, x'00', 0)",
                arguments: [id, ID16.random().uuidString]
            )
        }
        await g.pair.server.injectNext(g.id, try await made(g, version: .max).row, to: "ben")
        #expect(await g.ben.engine.drainQueue())
        #expect(await g.failures() == [1])
        #expect(await g.held() == 0)
        await g.pair.stop()
    }

    /// The server's own refusal of the commits a row names is final for the row.
    @Test(arguments: [(400, "malformed"), (403, "forbidden"), (404, "not_found")])
    func aRefusalOfTheCommitsFailsTheRowAlone(_ status: Int, _ code: String) async throws {
        let g = try await group()
        await refuseCommits(g, status: status, code: code)
        let asked = await g.asked()
        await g.pair.server.injectNext(g.id, try await made(g, version: 2).row, to: "ben")
        try await g.send(["after"])
        try await eventually("the next one comes") { await g.ben.texts(in: g.text).suffix(2) == ["<unreadable>", "after"] }
        #expect(await g.failures() == [0])
        #expect(await g.asked() == asked + 1)
        await g.pair.stop()
    }

    /// Any other answer may pass: the row waits, and nothing behind it is lost.
    @Test(arguments: [(400, "http_400"), (403, "http_403"), (404, "http_404"), (429, "rate_limited"), (503, "unavailable")])
    func anyOtherAnswerKeepsTheRow(_ status: Int, _ code: String) async throws {
        let g = try await group()
        try await g.ben.engine.closeForTest()
        await refuseCommits(g, status: status, code: code)
        await g.pair.server.injectNext(g.id, try await made(g, version: 2).row, to: "ben")
        try await g.send(["after"])
        #expect(await g.ben.engine.drainQueue() == false)
        #expect(await g.failures().isEmpty)
        #expect(await g.ben.texts(in: g.text).last == "before")
        await refuseCommits(g, status: status, code: code, times: 0)
        #expect(await g.ben.engine.drainQueue())
        #expect(await g.failures() == [5])
        #expect(await g.ben.texts(in: g.text).suffix(2) == ["before", "after"])
        await g.pair.stop()
    }

    @Test func onlyTheServersOwnRefusalEndsTheWait() {
        func http(_ status: Int, _ code: String) -> APIError { .http(status: status, code: code, body: Data(), retryAfter: nil) }
        for error in [http(400, "malformed"), http(403, "forbidden"), http(404, "not_found")] {
            #expect(error.isFinalRefusal)
        }
        for error in [http(400, "http_400"), http(403, "http_403"), http(404, "http_404"), http(403, "account_banned"), http(502, "malformed"),
                      http(401, "session_invalid"), http(426, "upgrade_required"), http(429, "rate_limited"), http(0, "decode"), .transport,
                      .notStored, .noLocalToken] {
            #expect(!error.isFinalRefusal)
        }
    }

    /// The commit before the message cannot be stored now: the message waits, and both are stored.
    @Test func aMessageWaitsUntilTheCommitsItNeedsAreStored() async throws {
        let g = try await group()
        try await g.ben.engine.closeForTest()
        let state = try #require(await g.ben.engine.chain(of: g.id)).receiveState
        let ana = try #require(await g.pair.ana.engine.own), ben = try #require(await g.ben.engine.own).account
        let commit = try SignedCommit(
            signing: Commit(
                conversationID: g.id, kind: .group, predVersion: state.version, predHash: state.hash, op: .promote,
                actorAccount: ana.account, actorDevice: ana.device, issuedAt: g.pair.clock.now, targets: [ben],
                members: state.members.map { Member(account: $0.account, role: .admin) }
            ), with: try #require(try g.pair.ana.secrets.deviceKey())
        )
        await g.pair.server.showCommit(g.id, commit)
        await g.pair.server.injectNext(g.id, try await made(g, version: 2, hash: commit.commitHash).row, to: "ben")
        let stored = "SELECT membership_version FROM conversation WHERE server_id = '\(g.text)'"
        try await g.ben.failWrites(.insert, on: "membership_change")
        #expect(await g.ben.engine.drainQueue() == false)
        #expect(await g.ben.texts(in: g.text).last == "before")
        #expect(await g.int(stored) == 1)
        try await g.ben.healWrites(.insert, on: "membership_change")
        #expect(await g.ben.engine.drainQueue())
        #expect(await g.ben.texts(in: g.text).last == "far")
        #expect(await g.int(stored) == 2)
        await g.pair.stop()
    }

    // MARK: The list of a commit's actor

    /// Two messages of Ana's at a version her new phone made, `steps` lists after the one Ben holds.
    /// No row told him of either.
    private func fromANewPhone(_ g: Group, steps: Int = 1) async throws -> [Made] {
        let ana = try #require(await g.pair.ana.engine.own).account
        let signer = try #require(try g.pair.ana.secrets.accountKey(ana))
        var head = try #require(await g.pair.ana.engine.pin(of: ana)).head
        var lists: [SignedDeviceList] = [], phone = (id: ID16.random(), key: DeviceKey())
        for _ in 0..<steps {
            phone = (ID16.random(), DeviceKey())
            let next = try DeviceListBuilder.next(after: head, adding: [(phone.id, phone.key.publicKey)], nowMs: g.pair.clock.now)
            head = try SignedDeviceList(signing: next, with: signer)
            lists.append(head)
        }
        await g.pair.server.publishLists("ana", lists)
        let state = try #require(await g.ben.engine.chain(of: g.id)).receiveState
        let ben = try #require(await g.ben.engine.own).account
        let commit = try SignedCommit(
            signing: Commit(
                conversationID: g.id, kind: .group, predVersion: state.version, predHash: state.hash, op: .promote,
                actorAccount: ana, actorDevice: phone.id, issuedAt: g.pair.clock.now, targets: [ben],
                members: state.members.map { Member(account: $0.account, role: .admin) }
            ), with: phone.key
        )
        await g.pair.server.showCommit(g.id, commit)
        let version = commit.commit.newVersion, hash = commit.commitHash
        return [try await made(g, version: version, hash: hash), try await made(g, version: version, hash: hash, text: "after")]
    }

    private func lists(_ g: Group) async throws -> String {
        "GET /v1/accounts/\(try #require(await g.pair.ana.engine.own).account.uuidString)/devices"
    }

    /// An answer that may pass: the row waits, opens after it, and the rows behind come.
    @Test(arguments: [(503, "unavailable"), (403, "http_403"), (426, "upgrade"), (429, "rate_limited")], [1, 3])
    func aCommitWaitsForItsActorsList(_ answer: (status: Int, code: String), _ steps: Int) async throws {
        let g = try await group()
        try await g.ben.engine.closeForTest()
        let far = try await fromANewPhone(g, steps: steps)
        // Three lists on, the pages between are what cannot be read.
        let path = steps == 1 ? try await lists(g) : "/devices/history"
        await g.pair.server.refuse(path, times: 1000, status: answer.status, code: answer.code)
        for next in far { await g.pair.server.injectNext(g.id, next.row, to: "ben") }
        #expect(await g.ben.engine.drainQueue() == false)
        #expect(await g.failures().isEmpty)
        #expect(await g.held() == 0)
        #expect(await g.ben.texts(in: g.text).last == "before")
        await g.pair.server.refuse(path, times: 0, status: answer.status, code: answer.code)
        #expect(await g.ben.engine.drainQueue())
        #expect(await g.failures().isEmpty)
        #expect(await g.ben.texts(in: g.text).suffix(3) == ["before", "far", "after"])
        await g.pair.stop()
    }

    /// The server's own refusal ends the row, and the rows behind come.
    @Test func aRefusedActorsListFailsTheRowAlone() async throws {
        let g = try await group()
        try await g.ben.engine.closeForTest()
        let far = try await fromANewPhone(g)[0], next = try await made(g, version: 1, text: "after")
        await g.pair.server.refuse(try await lists(g), times: 1000, status: 404, code: "not_found")
        await g.pair.server.injectNext(g.id, far.row, to: "ben")
        await g.pair.server.injectNext(g.id, next.row, to: "ben")
        #expect(await g.ben.engine.drainQueue())
        #expect(await g.failures() == [5])
        #expect(await g.ben.texts(in: g.text).suffix(2) == ["before", "after"])
        await g.pair.stop()
    }

    /// A new group of someone Ben does not know, whose list, or its earlier lists, cannot be read
    /// now: it comes later.
    @Test(arguments: [(503, "unavailable"), (403, "http_403"), (426, "upgrade")], [false, true])
    func aNewGroupWaitsForItsCreatorsList(_ answer: (status: Int, code: String), _ replaced: Bool) async throws {
        let pair = try await Pair.make()
        try await pair.ben.engine.closeForTest()
        let clock = pair.clock
        let cat = await TestDevice.make(transport: pair.server, baseURL: Pair.base, secret: "x", sleep: pair.sleep, now: { clock.now })
        try await cat.signUp(name: "cat", handle: "cat")
        await cat.engine.setActive(true)
        #expect(await pair.ben.engine.drainQueue())
        let id = try await cat.engine.createGroup(name: "Trip", memberAccountIDs: [await pair.ben.accountID])
        let group = try #require(ID16(uuidString: id)), own = try #require(await cat.engine.own)
        #expect(await pair.ben.engine.pin(of: own.account) == nil)
        await cat.engine.setActive(false)
        if replaced {
            let head = try #require(await cat.engine.pin(of: own.account)).head
            let next = try DeviceListBuilder.next(
                after: head, adding: [(ID16.random(), DeviceKey().publicKey)], removing: [own.device], nowMs: clock.now
            )
            let signer = try #require(try cat.secrets.accountKey(own.account))
            await pair.server.publishLists("cat", [try SignedDeviceList(signing: next, with: signer)])
        }
        let path = "GET /v1/accounts/\(own.account.uuidString)/devices" + (replaced ? "/history" : "")
        await pair.server.refuse(path, times: 1000, status: answer.status, code: answer.code)
        #expect(await pair.ben.engine.drainQueue() == false)
        #expect(await pair.ben.engine.chain(of: group) == nil)
        await pair.server.refuse(path, times: 0, status: answer.status, code: answer.code)
        #expect(await pair.ben.engine.drainQueue())
        #expect(await pair.ben.engine.chain(of: group) != nil)
        await cat.probe.stop()
        await pair.stop()
    }

    @Test func aHeldEnvelopeWaitsForItsActorsListToo() async throws {
        let g = try await group()
        try await g.ben.engine.closeForTest()
        try await hold(try await fromANewPhone(g)[0], g, reason: 1)
        await g.pair.server.refuse(try await lists(g), times: 1, status: 503, code: "unavailable")
        await g.ben.engine.resumeHeld(from: nil)
        #expect(await g.held() == 1)
        await g.ben.engine.resumeHeld(from: nil)
        #expect(await g.held() == 0)
        #expect(await g.ben.texts(in: g.text).last == "far")
        await g.pair.stop()
    }

    // MARK: Envelopes that are held

    @Test func aHeldVersionPastTheLimitGoesUnasked() async throws {
        let g = try await group()
        try await hold(try await made(g, version: .max), g, reason: 1)
        let asked = await g.asked()
        await g.ben.engine.resumeHeld(from: nil)
        #expect(await g.held() == 0)
        #expect(await g.asked() == asked)
        await g.pair.stop()
    }

    /// Its commits are refused, or the server has nothing for its version: it ends as its row would
    /// have, whatever it waited for, and the rows behind it come.
    @Test(arguments: [0, 1, 2], [400, 403, 404, 200])
    func aHeldEnvelopeEndsWithoutItsCommits(_ reason: Int64, _ status: Int) async throws {
        let g = try await group()
        try await hold(try await made(g, version: 2), g, reason: reason)
        let codes = [400: "malformed", 403: "forbidden", 404: "not_found"]
        if let code = codes[status] { await refuseCommits(g, status: status, code: code) }
        let asked = await g.asked()
        for _ in 0..<2 { await g.ben.engine.resumeHeld(from: nil) }
        #expect(await g.asked() == asked + 1)
        #expect(await g.held() == 0)
        #expect(await g.failures() == [status == 200 ? 5 : 0])
        try await g.send(["after"])
        try await eventually("after") {
            let texts = await g.ben.texts(in: g.text)
            return texts.contains("before") && texts.contains("after")
        }
        await g.pair.stop()
    }

    /// Its sender's identity change arrives while its commits are fetched: it stays unopened.
    @Test func anIdentityChangeDuringTheRequestKeepsIt() async throws {
        let pair = try await Pair.make()
        let id = try await pair.ben.engine.createGroup(name: "Trip", memberAccountIDs: [await pair.ana.accountID])
        let g = Group(pair: pair, id: try #require(ID16(uuidString: id)))
        try await eventually("the group") { await pair.ben.engine.chain(of: g.id)?.receiveState.version == 1 }
        try await pair.ben.engine.closeForTest()
        let ana = try #require(await pair.ana.engine.own).account, ben = try #require(await pair.ben.engine.own)
        let state = try #require(await pair.ben.engine.chain(of: g.id)).receiveState
        // Made by Ben, so only the sender's own change is left to wait for.
        let commit = try SignedCommit(
            signing: Commit(
                conversationID: g.id, kind: .group, predVersion: state.version, predHash: state.hash, op: .promote,
                actorAccount: ben.account, actorDevice: ben.device, issuedAt: pair.clock.now, targets: [ana],
                members: state.members.map { Member(account: $0.account, role: .admin) }
            ), with: try #require(try pair.ben.secrets.deviceKey())
        )
        await pair.server.showCommit(g.id, commit)
        let old = try await made(g, version: commit.commit.newVersion, hash: commit.commitHash)
        await pair.ben.engine.matchCode(of: ana, key: try #require(await pair.ben.engine.pin(of: ana)).pinnedKey)
        await pair.ana.engine.setActive(false)
        let ana2 = try await Pair.replaceKey(of: "ana", on: pair.server)
        try await hold(old, g, reason: 1)
        #expect(await pair.ben.engine.pin(of: ana)?.state == .verified)
        let asked = await g.asked()
        await pair.server.hold(g.commits)
        let check = Task { await pair.ben.engine.resumeHeld(from: nil) }
        try await eventually("the commits are asked for") { await g.asked() > asked }
        _ = try await pair.ben.engine.refreshDevices(ana)
        #expect(await pair.ben.engine.pin(of: ana)?.state == .changed)
        await pair.server.release(g.commits)
        await check.value
        #expect(await pair.ben.engine.chain(of: g.id)?.receiveState.version == commit.commit.newVersion)
        #expect(await g.held() == 1)
        #expect(await !pair.ben.texts(in: g.text).contains("far"))
        await ana2.engine.setActive(false)
        await ana2.probe.stop()
        await pair.stop()
    }

    // MARK: A later version that only a waiting envelope names

    /// A commit of Ana's after the group's first, shown only by `GET .../commits`. Returns its `seq` too.
    private func laterCommit(_ g: Group, isForged: Bool = false) async throws -> (commit: SignedCommit, seq: Int64) {
        let state = try #require(await g.ben.engine.chain(of: g.id)).receiveState
        let ana = try #require(await g.pair.ana.engine.own), ben = try #require(await g.ben.engine.own).account
        let commit = try SignedCommit(
            signing: Commit(
                conversationID: g.id, kind: .group, predVersion: state.version, predHash: state.hash, op: .promote,
                actorAccount: ana.account, actorDevice: ana.device, issuedAt: g.pair.clock.now, targets: [ben],
                members: state.members.map { Member(account: $0.account, role: .admin) }
            ), with: isForged ? DeviceKey() : try #require(try g.pair.ana.secrets.deviceKey())
        )
        await g.pair.server.showCommit(g.id, commit)
        return (commit, Int64(try #require(await g.pair.server.seq(of: g.id))))
    }

    /// A row is judged by the version that covers its `seq`, also where only an envelope that waits
    /// names that version.
    @Test(arguments: [0, 1, 3]) func aRowIsJudgedByTheVersionAWaitingEnvelopeNames(_ reason: Int64) async throws {
        let g = try await group()
        try await g.ben.engine.closeForTest()
        let old = try await made(g, version: 1, text: "old")
        let later = try await laterCommit(g)
        try await hold(try await made(g, version: 2, hash: later.commit.commitHash, text: "waits"), g, reason: reason, seq: later.seq + 1)
        let current = try await made(g, version: 2, hash: later.commit.commitHash, text: "current")
        let asked = await g.asked()
        for next in [old, current] { await g.pair.server.injectNext(g.id, next.row, to: "ben") }
        #expect(await g.ben.engine.drainQueue())
        let texts = await g.ben.texts(in: g.text).filter { !$0.hasPrefix("<") }, failures = await g.failures(), asks = await g.asked() - asked
        #expect(texts == ["before", "current"])
        #expect(failures == [4])
        #expect(asks == 1)
        #expect(await g.ben.engine.chain(of: g.id)?.receiveState.version == 2)
        await g.pair.stop()
    }

    /// A commit that does not verify is no reason to judge by the version before it.
    @Test func aCommitThatDoesNotVerifyRefusesTheRowAlone() async throws {
        let g = try await group()
        try await g.ben.engine.closeForTest()
        let old = try await made(g, version: 1, text: "old")
        let later = try await laterCommit(g, isForged: true)
        try await hold(try await made(g, version: 2, hash: later.commit.commitHash), g, reason: 0, seq: later.seq + 1)
        await g.pair.server.injectNext(g.id, old.row, to: "ben")
        #expect(await g.ben.engine.drainQueue())
        let texts = await g.ben.texts(in: g.text), failures = await g.failures()
        #expect(texts.last == "before")
        #expect(failures == [5])
        #expect(await g.ben.engine.chain(of: g.id)?.unverifiable == false)
        await g.pair.stop()
    }

    /// The same for two that wait: the first is not judged before the version the second names is here.
    @Test func aWaitingEnvelopeIsJudgedByTheVersionAnotherNames() async throws {
        let g = try await group()
        try await g.ben.engine.closeForTest()
        let old = try await made(g, version: 1, text: "old")
        let later = try await laterCommit(g)
        try await hold(old, g, reason: 0, seq: later.seq + 1)
        try await hold(try await made(g, version: 2, hash: later.commit.commitHash, text: "current"), g, reason: 0, seq: later.seq + 2)
        let asked = await g.asked()
        await g.ben.engine.resumeHeld(from: nil)
        #expect(await g.held() == 0)
        let texts = await g.ben.texts(in: g.text).filter { !$0.hasPrefix("<") }, failures = await g.failures(), asks = await g.asked() - asked
        #expect(texts == ["before", "current"])
        #expect(failures == [4])
        #expect(asks == 1)
        await g.pair.stop()
    }

    /// One from before the commit keeps the version it was sent at.
    @Test func anEnvelopeFromBeforeTheCommitIsStillOpened() async throws {
        let g = try await group()
        try await g.ben.engine.closeForTest()
        let old = try await made(g, version: 1, text: "old")
        await g.pair.server.injectNext(g.id, old.row, to: "ben")
        let later = try await laterCommit(g)
        try await hold(try await made(g, version: 2, hash: later.commit.commitHash), g, reason: 0, seq: later.seq + 1)
        #expect(await g.ben.engine.drainQueue())
        #expect(await g.ben.texts(in: g.text).last == "old")
        #expect(await g.failures().isEmpty)
        await g.ben.engine.resumeHeld(from: nil)
        #expect(await g.held() == 0)
        #expect(await g.ben.texts(in: g.text).last == "far")
        await g.pair.stop()
    }

    /// The server refuses the commits, or has none that new: the rows are judged by the version here,
    /// and the question is asked once.
    @Test(arguments: [200, 400, 403, 404]) func aVersionNoOneHasHoldsNothing(_ status: Int) async throws {
        let g = try await group()
        try await g.ben.engine.closeForTest()
        try await hold(try await made(g, version: 9), g, reason: 0)
        let codes = [400: "malformed", 403: "forbidden", 404: "not_found"]
        if let code = codes[status] { await refuseCommits(g, status: status, code: code) }
        let asked = await g.asked()
        try await g.send(["after 1", "after 2"])
        #expect(await g.ben.engine.drainQueue())
        let texts = await g.ben.texts(in: g.text), asks = await g.asked() - asked
        #expect(texts.suffix(3) == ["before", "after 1", "after 2"])
        #expect(asks == 1)
        #expect(await g.failures().isEmpty)
        await g.pair.stop()
    }

    /// An answer that may pass: the row waits for the next one.
    @Test func aRowWaitsWhileTheNamedCommitsCannotBeRead() async throws {
        let g = try await group()
        try await g.ben.engine.closeForTest()
        try await hold(try await made(g, version: 2), g, reason: 0)
        await refuseCommits(g, status: 503, code: "unavailable")
        try await g.send(["after"])
        #expect(await g.ben.engine.drainQueue() == false)
        #expect(await g.ben.texts(in: g.text).last == "before")
        await refuseCommits(g, status: 503, code: "unavailable", times: 0)
        #expect(await g.ben.engine.drainQueue())
        #expect(await g.ben.texts(in: g.text).last == "after")
        await g.pair.stop()
    }

    /// A version past the limit is no version: nothing is asked.
    @Test func aWaitingVersionPastTheLimitIsNotAskedFor() async throws {
        let g = try await group()
        try await g.ben.engine.closeForTest()
        try await hold(try await made(g, version: .max), g, reason: 0)
        let asked = await g.asked()
        try await g.send(["after"])
        #expect(await g.ben.engine.drainQueue())
        #expect(await g.ben.texts(in: g.text).last == "after")
        #expect(await g.asked() == asked)
        await g.pair.stop()
    }
}
