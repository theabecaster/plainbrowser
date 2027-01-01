import BrowserCore
import Foundation
@testable import Messages
import MessagesCore
import PlainSQLite
import Synchronization
import Testing

/// Uploads to the history log on a link too slow for a whole one.
@Suite(.serialized) struct HistoryUploadTests {
    private static let upload = "POST /v1/history/records"

    /// Ana is connected and has nothing left to upload; only the test starts an upload from here.
    private static func ready(configureAna: (@Sendable (inout MessagesEngineConfiguration) -> Void)? = nil) async throws -> Pair {
        let pair = try await Pair.make(configureAna: configureAna)
        _ = await pair.ana.send("hi", in: pair.conversation)
        try await eventually("Ben has hi") { await pair.ben.texts(in: pair.conversation) == ["hi"] }
        try await eventually("Ana's log") { await pair.server.historyCount("ana") > 0 }
        try await pair.ana.engine.closeForTest()
        try await eventually("nothing waits") {
            await pair.ana.engine.flushHistory()
            return await waiting(pair.ana) == 0
        }
        return pair
    }

    private static func waiting(_ d: TestDevice) async -> Int64 {
        let store = await d.engine.store
        return (try? await store?.read { db in try db.int("SELECT count(*) FROM history_out") ?? 0 }) ?? -1
    }

    /// `count` records wait for their upload. Their ids.
    private static func add(_ count: Int, to pair: Pair) async throws -> Set<Data> {
        let keys = try #require(await pair.ana.engine.accountDataKeys())
        let store = try #require(await pair.ana.engine.store)
        let chat = try #require(ID16(uuidString: pair.conversation))
        let author = try #require(ID16(uuidString: await pair.ana.accountID))
        let records = try (0..<count).map { n in
            let record = HistoryRecord.unsent(.init(conversation: chat, seq: UInt64(1_000 + n), at: pair.clock.now, author: author, client: .random()))
            return (id: keys.recordID(of: record), plain: try record.plaintext())
        }
        try await store.write { db in
            for (n, r) in records.enumerated() {
                try db.execute(sql: "INSERT INTO history_out (record_id, record, created_at) VALUES (?, ?, ?)", arguments: [r.id, r.plain, Int64(n + 1)])
            }
        }
        return Set(records.map(\.id))
    }

    /// The log holds each of `ids`, and no id twice.
    private static func expectOnce(_ ids: Set<Data>, in pair: Pair) async {
        let log = await pair.server.historyIDs("ana")
        #expect(ids.isSubset(of: log))
        #expect(Set(log).count == log.count)
        #expect(await waiting(pair.ana) == 0)
    }

    @Test(arguments: [25, 5]) func anUploadTheLinkCutsOffGoesSmallerByItself(carried: Int) async throws {
        let pair = try await Self.ready()
        let ids = try await Self.add(100, to: pair)
        let before = await pair.server.historyUploadSizes("ana").count
        await pair.server.carryUploads(carried, from: "ana")
        await pair.ana.engine.flushHistory()
        try await eventually("all arrive") { await Self.waiting(pair.ana) == 0 }
        await Self.expectOnce(ids, in: pair)
        let sizes = await Array(pair.server.historyUploadSizes("ana").dropFirst(before))
        #expect(sizes.starts(with: [100, 1, 7]), "\(sizes)")
        await pair.stop()
    }

    /// The smallest that is cut off waits for the next batch or connect, or a dead link would be
    /// tried for ever.
    @Test func aLinkThatCarriesNothingIsNotTriedForEver() async throws {
        let pair = try await Self.ready()
        let ids = try await Self.add(100, to: pair)
        let before = await pair.server.historyUploadSizes("ana").count
        await pair.server.carryUploads(0, from: "ana")
        await pair.ana.engine.flushHistory()
        try await eventually("the smallest was tried") { await pair.server.historyUploadSizes("ana").last == 1 }
        try await eventually("nothing more is due") { await pair.ana.engine.loopsWorkEnded }
        #expect(await pair.server.historyUploadSizes("ana").dropFirst(before) == [100, 1])
        #expect(await Self.waiting(pair.ana) == 100)
        // A better link: back to whole uploads, a step at each.
        await pair.server.carryUploads(nil, from: "ana")
        await pair.ana.engine.flushHistory()
        await Self.expectOnce(ids, in: pair)
        #expect(await pair.server.historyUploadSizes("ana").dropFirst(before + 2) == [1, 7, 25, 67])
        #expect(await pair.ana.engine.historyUploadRows == FixedChoices.messagesHistoryUpload)
        await pair.stop()
    }

    @Test func aGoodLinkSendsWholeUploads() async throws {
        let pair = try await Self.ready()
        let ids = try await Self.add(250, to: pair)
        let before = await pair.server.historyUploadSizes("ana").count
        await pair.ana.engine.flushHistory()
        #expect(await pair.server.historyUploadSizes("ana").dropFirst(before) == [100, 100, 50])
        await Self.expectOnce(ids, in: pair)
        await pair.stop()
    }

    /// No POST was timed yet: three small ones, in the same pass, then whole uploads.
    @Test func aGoodLinkIsWholeAgainAtOnce() async throws {
        let pair = try await Self.ready()
        let ids = try await Self.add(333, to: pair)
        let before = await pair.server.historyUploadSizes("ana").count
        await pair.ana.engine.linkPace.forget()
        await pair.ana.engine.flushHistory()
        #expect(await pair.server.historyUploadSizes("ana").dropFirst(before) == [1, 7, 25, 100, 100, 100])
        await Self.expectOnce(ids, in: pair)
        await pair.stop()
    }

    @Test func anUploadThatArrivedWithoutItsAnswerIsStoredOnce() async throws {
        let pair = try await Self.ready()
        let ids = try await Self.add(100, to: pair)
        await pair.server.loseAnswer(Self.upload, times: 1)
        await pair.ana.engine.flushHistory()
        #expect(ids.isSubset(of: await pair.server.historyIDs("ana")))
        #expect(await Self.waiting(pair.ana) == 100, "nothing is let go before the server says it has it")
        try await eventually("they went again") { await Self.waiting(pair.ana) == 0 }
        await Self.expectOnce(ids, in: pair)
        await pair.stop()
    }

    /// No network, or an answer that refuses: the size had no part in it, and nothing follows by
    /// itself.
    @Test func otherFailuresKeepTheSize() async throws {
        let pair = try await Self.ready()
        let ids = try await Self.add(100, to: pair)
        let before = await pair.server.historyUploadSizes("ana").count
        await pair.server.fail("/v1/history/records", times: 1, of: "ana")
        await pair.ana.engine.flushHistory()
        #expect(await !pair.ana.engine.historyFlushScheduled)
        await pair.server.refuse(Self.upload, times: 1, status: 503, code: "internal")
        await pair.ana.engine.flushHistory()
        #expect(await !pair.ana.engine.historyFlushScheduled)
        #expect(await pair.ana.engine.historyUploadRows == FixedChoices.messagesHistoryUpload)
        await pair.ana.engine.flushHistory()
        #expect(await pair.server.historyUploadSizes("ana").dropFirst(before) == [100, 100, 100])
        await Self.expectOnce(ids, in: pair)
        await pair.stop()
    }

    /// The row stays (Sign Out must see it), and the good ones behind it still go.
    @Test(arguments: [1, 100]) func rowsThatCannotBeSealedDoNotFillAnUpload(count: Int) async throws {
        let pair = try await Self.ready()
        let ids = try await Self.add(3, to: pair)
        let store = try #require(await pair.ana.engine.store)
        try await store.write { db in
            for n in 0..<count {
                try db.execute(sql: "INSERT INTO history_out (record_id, record, created_at) VALUES (?, ?, 0)", arguments: [Data(repeating: UInt8(n), count: 16), Data([1, 2, 3])])
            }
        }
        await pair.server.carryUploads(0, from: "ana")
        await pair.ana.engine.flushHistory()
        try await eventually("down to one") { await pair.ana.engine.historyUploadRows == 1 }
        try await eventually("nothing more is due") { await pair.ana.engine.loopsWorkEnded }
        await pair.server.carryUploads(1, from: "ana")
        await pair.ana.engine.flushHistory()
        try await eventually("the good ones went") { await Self.waiting(pair.ana) == Int64(count) }
        #expect(ids.isSubset(of: await pair.server.historyIDs("ana")))
        try await eventually("the pass the cut-off asked for has begun") { await !pair.ana.engine.historyFlushScheduled }
        await pair.ana.engine.flushHistory()
        #expect(await !pair.ana.engine.historyFlushScheduled, "the one that cannot go is not tried for ever")
        await pair.stop()
    }

    @Test func aPassThatReachesItsBoundIsFollowedByAnother() async throws {
        let pair = try await Self.ready { $0.historyUploadsPerPass = 2 }
        let ids = try await Self.add(450, to: pair)
        let before = await pair.server.historyUploadSizes("ana").count
        await pair.ana.engine.flushHistory()
        try await eventually("the rest follows by itself") { await Self.waiting(pair.ana) == 0 }
        #expect(await pair.server.historyUploadSizes("ana").dropFirst(before) == [100, 100, 100, 100, 50])
        await Self.expectOnce(ids, in: pair)
        await pair.stop()
    }

    @Test func leftoversFollowTheLinkToo() async throws {
        let pair = try await Self.ready()
        let ids = try await Self.add(100, to: pair)
        await pair.server.carryUploads(0, from: "ana")
        try await within("Sign Out") { try await pair.ana.engine.signOut() }
        await pair.ana.engine.leavingTask?.value
        #expect(ids.isDisjoint(with: await pair.server.historyIDs("ana")))
        await pair.server.carryUploads(25, from: "ana")
        for _ in 0..<4 { await pair.ana.engine.retryPendingSignOut() }
        let log = await pair.server.historyIDs("ana")
        #expect(ids.isSubset(of: log))
        #expect(Set(log).count == log.count)
        await pair.stop()
    }

    /// 400 is about the chunk, so the others go. Any other refusal ends it, with no more requests.
    @Test(arguments: [(400, "malformed"), (403, "forbidden")]) func aRefusedChunkOfLeftovers(status: Int, code: String) async throws {
        let (pair, ids) = try await Self.signedOut(carried: nil)
        await pair.server.carryUploads(nil, from: "ana")
        await pair.ana.engine.leftoversUpload.wasCutOff(asked: 100)
        let before = await pair.server.historyUploadSizes("ana").count
        // Ben's phone uploads too, whenever it likes.
        await pair.server.refuse("/v1/history/records", times: 1, status: status, code: code, forAccount: "ana")
        await pair.ana.engine.retryPendingSignOut()
        let went = ids.intersection(await pair.server.historyIDs("ana")).count
        let asked = await pair.server.historyUploadSizes("ana").count - before
        #expect(went == (status == 400 ? 99 : 0))
        #expect(status == 400 ? asked > 1 : asked == 1)
        #expect(try await pair.ana.engine.readPendingSignOutIDs().isEmpty)
        await pair.stop()
    }

    /// Signed out with 100 records left. `carried`: what the link took meanwhile; nil: the server failed.
    private static func signedOut(carried: Int?) async throws -> (Pair, Set<Data>) {
        let pair = try await ready()
        let ids = try await add(100, to: pair)
        await pair.server.carryUploads(carried, from: "ana")
        if carried == nil { await pair.server.fail("/v1/history/records", times: 1_000) }
        try await within("Sign Out") { try await pair.ana.engine.signOut() }
        await pair.ana.engine.leavingTask?.value
        await pair.server.fail("/v1/history/records", times: 0)
        await pair.server.carryUploads(25, from: "ana")
        #expect(ids.isDisjoint(with: await pair.server.historyIDs("ana")))
        return (pair, ids)
    }

    private static func theRestGoesLater(_ ids: Set<Data>, in pair: Pair) async throws {
        try await eventually("the rest goes later") {
            await pair.ana.engine.retryPendingSignOut()
            return ids.isSubset(of: await pair.server.historyIDs("ana"))
        }
        let log = await pair.server.historyIDs("ana")
        #expect(Set(log).count == log.count)
    }

    @Test func aSignInWaitsForOneCutOffUploadOnly() async throws {
        let (pair, ids) = try await Self.signedOut(carried: nil)
        #expect(await pair.ana.engine.leftoversUpload.rows == 100)
        try await pair.ana.engine.signInForDevelopment(name: "ana")
        try await eventually("signed in") { await pair.ana.probe.account.isReady }
        #expect(ids.isDisjoint(with: await pair.server.historyIDs("ana")))
        #expect(await pair.ana.engine.leftoversUpload.rows == 1, "the next try starts smaller")
        try await Self.theRestGoesLater(ids, in: pair)
        await pair.stop()
    }

    /// The pass under way ends after its upload, and the sign-in's own pass after one more.
    @Test func aSignInDoesNotWaitForManySmallUploads() async throws {
        let (pair, ids) = try await Self.signedOut(carried: 0)
        #expect(await pair.ana.engine.leftoversUpload.rows == 1)
        await pair.server.hold(Self.upload)
        let pass = Task { await pair.ana.engine.retryPendingSignOut() }
        try await eventually("an upload is under way") { await pair.server.waitingCount(Self.upload) == 1 }
        let signIn = Task { try await pair.ana.engine.signInForDevelopment(name: "ana") }
        try await eventually("the sign-in waits") { await pair.ana.engine.signInsWaiting == 1 }
        await pair.server.release(Self.upload)
        await pass.value
        try await signIn.value
        try await eventually("signed in") { await pair.ana.probe.account.isReady }
        let went = ids.intersection(await pair.server.historyIDs("ana")).count
        #expect((2...8).contains(went), "one record, then at most seven")
        #expect(await pair.ana.engine.signInsWaiting == 0)
        try await Self.theRestGoesLater(ids, in: pair)
        await pair.stop()
    }

    @Test func signOutKeepsWhatTheLinkCutOff() async throws {
        let pair = try await Self.ready()
        let ids = try await Self.add(100, to: pair)
        await pair.server.carryUploads(0, from: "ana")
        try await within("Sign Out") { try await pair.ana.engine.signOut() }
        await pair.ana.engine.leavingTask?.value
        #expect(ids.isDisjoint(with: await pair.server.historyIDs("ana")))
        await pair.server.carryUploads(nil, from: "ana")
        await pair.ana.engine.retryPendingSignOut()
        try await eventually("the leftovers arrive") { ids.isSubset(of: await pair.server.historyIDs("ana")) }
        let log = await pair.server.historyIDs("ana")
        #expect(Set(log).count == log.count)
        await pair.stop()
    }

    /// Ana's loops run, and `count` records wait.
    private static func active(
        _ count: Int, configureAna: (@Sendable (inout MessagesEngineConfiguration) -> Void)? = nil
    ) async throws -> (Pair, Set<Data>) {
        let pair = try await ready(configureAna: configureAna)
        await pair.ana.engine.setActive(true)
        try await eventually("connected") { await pair.ana.engine.connection == .connected }
        try await eventually("at rest") { await pair.ana.engine.loopsWorkEnded }
        return (pair, try await add(count, to: pair))
    }

    /// The text is refused, so no answer of the server asks for the upload: only the outbox can.
    @Test func aTextGoesFirstAndTheUploadFollows() async throws {
        let (pair, ids) = try await Self.active(100)
        let before = await pair.server.historyUploadSizes("ana").count
        await pair.server.hold("/v1/bundles", of: "ana")
        await pair.server.refuse("/v1/bundles", times: 1, status: 400, code: "malformed")
        _ = await pair.ana.send("first", in: pair.conversation)
        try await eventually("the text is on its way") { await pair.server.waitingCount("/v1/bundles") == 1 }
        await pair.ana.engine.flushHistory()
        #expect(await pair.server.historyUploadSizes("ana").count == before)
        await pair.server.release("/v1/bundles")
        try await eventually("the upload follows") { await Self.waiting(pair.ana) == 0 }
        #expect(await pair.server.historyUploadSizes("ana").dropFirst(before) == [100])
        await Self.expectOnce(ids, in: pair)
        await pair.stop()
    }

    @Test func aTextGoesBetweenTwoUploads() async throws {
        let (pair, ids) = try await Self.active(250)
        await pair.server.hold(Self.upload, of: "ana")
        await pair.server.hold("/v1/bundles", of: "ana")
        let flush = Task { await pair.ana.engine.flushHistory() }
        try await eventually("an upload is under way") { await pair.server.waitingCount(Self.upload) == 1 }
        _ = await pair.ana.send("between", in: pair.conversation)
        try await eventually("the text is on its way") { await pair.server.waitingCount("/v1/bundles") == 1 }
        await pair.server.release(Self.upload)
        await flush.value
        #expect(await Self.waiting(pair.ana) == 150)
        await pair.server.release("/v1/bundles")
        try await eventually("the rest follows") { await Self.waiting(pair.ana) == 0 }
        await Self.expectOnce(ids, in: pair)
        await pair.stop()
    }

    @Test func signOutsUploadWaitsForNoText() async throws {
        let (pair, ids) = try await Self.active(100)
        await pair.server.hold("/v1/bundles", of: "ana")
        _ = await pair.ana.send("slow", in: pair.conversation)
        try await eventually("the text is on its way") { await pair.server.waitingCount("/v1/bundles") == 1 }
        await pair.ana.engine.flushHistory(evenIfStopped: true, flushSessionLeftovers: false)
        #expect(ids.isSubset(of: await pair.server.historyIDs("ana")))
        #expect(await pair.server.waitingCount("/v1/bundles") == 1)
        await pair.server.release("/v1/bundles")
        await pair.stop()
    }

    /// State 0: held for a key or an accept. 6: its photo goes up. Kind 4: a receipt.
    @Test func onlyATextThatCanGoNowHoldsHistory() async throws {
        let pair = try await Self.ready()
        let engine = pair.ana.engine, store = try #require(await engine.store)
        #expect(await !engine.isTextDue(in: store))
        _ = await pair.ana.send("one", in: pair.conversation)
        try await eventually("due") { await engine.isTextDue(in: store) }
        for change in ["state = 0", "state = 6", "state = 3", "next_attempt_at = next_attempt_at + 60000", "kind = 4"] {
            let row = try await store.write { db -> (kind: Int64, state: Int64, next: Int64)? in
                let r = try Row.fetchOne(db, sql: "SELECT kind, state, next_attempt_at FROM outbox")
                try db.execute(sql: "UPDATE outbox SET \(change)")
                return r.map { ($0["kind"], $0["state"], $0["next_attempt_at"]) }
            }
            let old = try #require(row)
            #expect(await !engine.isTextDue(in: store), "\(change)")
            try await store.write { db in
                try db.execute(sql: "UPDATE outbox SET kind = ?, state = ?, next_attempt_at = ?", arguments: [old.kind, old.state, old.next])
            }
        }
        #expect(await engine.isTextDue(in: store))
        // The second waits behind the first one's next try.
        try await store.write { db in try db.execute(sql: "UPDATE outbox SET next_attempt_at = next_attempt_at + 60000") }
        _ = await pair.ana.send("two", in: pair.conversation)
        try await eventually("both wait") { (try? await store.read { db in try db.int("SELECT count(*) FROM outbox") }) == 2 }
        #expect(await !engine.isTextDue(in: store))
        await pair.stop()
    }

    /// A text that hangs: one record goes at the limit, and the rest after the text.
    @Test func aTextThatHangsLetsOneRecordGo() async throws {
        let (pair, ids) = try await Self.active(100) { $0.historyHoldLimit = 0.3 }
        let before = await pair.server.historyUploadSizes("ana").count
        await pair.server.hold("/v1/bundles", of: "ana")
        _ = await pair.ana.send("slow", in: pair.conversation)
        try await eventually("the text is on its way") { await pair.server.waitingCount("/v1/bundles") == 1 }
        await pair.ana.engine.flushHistory()
        #expect(await pair.server.historyUploadSizes("ana").count == before)
        try await eventually("one goes, then another") { await pair.server.historyUploadSizes("ana").dropFirst(before).starts(with: [1, 1]) }
        await pair.server.release("/v1/bundles")
        try await eventually("the rest follows") { await Self.waiting(pair.ana) == 0 }
        await Self.expectOnce(ids, in: pair)
        await pair.stop()
    }

    @Test func aSlowPostStartsHistoryWithSingleRecords() async throws {
        let (pair, ids) = try await Self.active(100) { $0.slowPost = .zero }
        _ = await pair.ana.engine.linkPace.takeSlow()
        let before = await pair.server.historyUploadSizes("ana").count
        await pair.server.refuse("/v1/bundles", times: 1, status: 400, code: "malformed")
        _ = await pair.ana.send("slow", in: pair.conversation)
        try await eventually("the text has its answer") { await pair.ana.item("slow", in: pair.conversation)?.delivery == .failed }
        await pair.ana.engine.flushHistory()
        try await eventually("all arrive") { await Self.waiting(pair.ana) == 0 }
        #expect(await pair.server.historyUploadSizes("ana").dropFirst(before).first == 1)
        await Self.expectOnce(ids, in: pair)
        await pair.stop()
    }

    /// What asks for an upload meanwhile (a batch, an unsend) does not end the pause.
    @Test func noUploadStartsRightAfterACutOff() async throws {
        let pair = try await Self.ready { $0.historyCutPause = 0.5 }
        let ids = try await Self.add(100, to: pair)
        let before = await pair.server.historyUploadSizes("ana").count
        await pair.server.carryUploads(25, from: "ana")
        await pair.ana.engine.flushHistory()
        await pair.server.carryUploads(nil, from: "ana")
        await pair.ana.engine.flushHistory()
        #expect(await pair.server.historyUploadSizes("ana").dropFirst(before) == [100])
        try await eventually("the rest follows by itself") { await Self.waiting(pair.ana) == 0 }
        await Self.expectOnce(ids, in: pair)
        await pair.stop()
    }

    @Test func aSlowLinkIsRememberedUntilAnUploadKnows() {
        let pace = LinkPace(slow: .seconds(1)), text = 2_071, acknowledgement = 15
        #expect(pace.takeSlow(), "not timed yet")
        #expect(!pace.takeSlow())
        pace.posted(acknowledgement, in: .seconds(3))
        pace.posted(text, in: .milliseconds(500))
        #expect(pace.takeSlow(), "a quick one does not take it back")
        #expect(!pace.takeSlow())
        pace.posted(text, in: nil)
        #expect(pace.takeSlow())
        let new = LinkPace(slow: .seconds(1))
        new.posted(acknowledgement, in: .milliseconds(500))
        #expect(new.takeSlow(), "too small to tell")
        let good = LinkPace(slow: .seconds(1))
        good.posted(text, in: .milliseconds(80))
        #expect(!good.takeSlow())
    }

    @Test func anotherNetworkStartsHistorySmall() async throws {
        let path = PathWatch()
        let (pair, _) = try await Self.active(0) { $0.networkReturns = { path.returns() } }
        _ = await pair.ana.engine.linkPace.takeSlow()
        path.change()
        try await eventually("the next upload is to be small") { await pair.ana.engine.linkPace.takeSlow() }
        pair.ana.engine.uploadPace.setSlowForTest(true)
        #expect(pair.ana.engine.uploadPace.isSlow)
        path.change()
        try await eventually("the next photo goes whole") { !pair.ana.engine.uploadPace.isSlow }
        // Nobody watched the network meanwhile.
        await pair.ana.engine.setActive(false)
        pair.ana.engine.uploadPace.setSlowForTest(true)
        await pair.ana.engine.setActive(true)
        try await eventually("nor after Plain was away") { !pair.ana.engine.uploadPace.isSlow }
        await pair.stop()
    }

    /// The path watch tells no change of the time Plain was away.
    @Test func aReturnToTheFrontStartsHistorySmall() async throws {
        let path = PathWatch()
        let (pair, ids) = try await Self.active(100) { $0.networkReturns = { path.returns() } }
        _ = await pair.ana.engine.linkPace.takeSlow()
        await pair.ana.engine.setActive(false)
        let before = await pair.server.historyUploadSizes("ana").count
        await pair.ana.engine.setActive(true)
        try await eventually("all arrive") { await Self.waiting(pair.ana) == 0 }
        #expect(await pair.server.historyUploadSizes("ana").dropFirst(before).first == 1)
        await Self.expectOnce(ids, in: pair)
        await pair.stop()
    }

    /// Two large records can be too much for the link while each alone gets through.
    @Test func aSmallBatchThatIsCutOffIsFollowedByOneRecord() async throws {
        let (pair, ids) = try await Self.active(6)
        await pair.ana.engine.neverQuickForTest()
        await pair.ana.engine.spendSinglesForTest()
        let before = await pair.server.historyUploadSizes("ana").count
        await pair.server.carryUploads(1, from: "ana")
        await pair.ana.engine.flushHistory()
        try await eventually("all arrive") { await Self.waiting(pair.ana) == 0 }
        #expect(await Array(pair.server.historyUploadSizes("ana").dropFirst(before)) == [2, 1, 2, 1, 2, 1, 2, 1, 2, 1, 1])
        await Self.expectOnce(ids, in: pair)
        await pair.stop()
    }

    private static let forget = "POST /v1/history/forget"

    private static func forgetSomething(_ d: TestDevice) async throws {
        try await #require(await d.engine.store).write { db in
            try db.execute(sql: "INSERT INTO history_forget (record_id) VALUES (?)", arguments: [Data(repeating: 7, count: 16)])
        }
    }

    private static func forgetting(_ d: TestDevice) async -> Int64 {
        (try? await d.engine.store?.read { db in try db.int("SELECT count(*) FROM history_forget") ?? 0 }) ?? -1
    }

    @Test func aForgetRefusedAsTooManyGoesAgainByItself() async throws {
        let pair = try await Self.ready()
        try await Self.forgetSomething(pair.ana)
        let before = await pair.server.count(Self.forget)
        await pair.server.refuse(Self.forget, times: 2, status: 429, code: "rate_limited", retryAfter: 0.5)
        await pair.ana.engine.flushHistory()
        await pair.ana.engine.flushHistory()
        #expect(await pair.server.count(Self.forget) == before + 2)
        try await eventually("it went again") { await Self.forgetting(pair.ana) == 0 }
        try await eventually("nothing more is due") { await pair.ana.engine.loopsWorkEnded }
        #expect(await pair.server.count(Self.forget) == before + 3, "one flush for both refusals")
        await pair.stop()
    }

    /// Only what is new asks before the server's time, never the uploads that go on meanwhile.
    @Test func uploadsDoNotAskForARefusedForget() async throws {
        let pair = try await Self.ready()
        try await Self.forgetSomething(pair.ana)
        let ids = try await Self.add(100, to: pair)
        let before = await pair.server.count(Self.forget), uploads = await pair.server.historyUploadSizes("ana").count
        await pair.server.refuse(Self.forget, times: 1, status: 429, code: "rate_limited", retryAfter: 3_600)
        await pair.server.carryUploads(25, from: "ana")
        await pair.ana.engine.flushHistory()
        try await eventually("all arrive") { await Self.waiting(pair.ana) == 0 }
        #expect(await pair.server.historyUploadSizes("ana").count > uploads + 2, "the upload was cut off and went again by itself")
        #expect(await pair.server.count(Self.forget) == before + 1)
        await pair.ana.engine.flushHistory()
        #expect(await pair.server.count(Self.forget) == before + 2)
        #expect(await Self.forgetting(pair.ana) == 0)
        await Self.expectOnce(ids, in: pair)
        await pair.stop()
    }

    /// One scheduled for an hour later (`Retry-After`) holds nothing back that is due before.
    @Test func anEarlierFlushTakesThePlaceOfALaterOne() async throws {
        let pair = try await Self.ready()
        let ids = try await Self.add(5, to: pair)
        let before = await pair.server.count(Self.upload)
        await pair.ana.engine.scheduleHistoryFlush(after: 3_600)
        await pair.ana.engine.scheduleHistoryFlush()
        await pair.ana.engine.scheduleHistoryFlush(after: 3_600)
        try await eventually("they went up") { await Self.waiting(pair.ana) == 0 }
        try await eventually("nothing more is due") { await pair.ana.engine.loopsWorkEnded }
        #expect(await pair.server.count(Self.upload) == before + 1)
        await Self.expectOnce(ids, in: pair)
        await pair.stop()
    }

    @Test func aDeletionDoesNotWaitForALaterFlush() async throws {
        let (pair, _) = try await Self.active(0)
        let hi = try #require(await pair.ana.item("hi", in: pair.conversation))
        let account = try #require(await pair.ana.engine.session?.accountID)
        let before = await pair.server.count(Self.forget)
        await pair.ana.engine.scheduleHistoryFlush(after: 3_600)
        #expect(await pair.ana.engine.deleteForMe(messageID: hi.id, conversationID: pair.conversation, account: account))
        try await eventually("its words are forgotten") { await pair.server.count(Self.forget) > before }
        await pair.stop()
    }

    /// The server's word on when, not the next batch: one try, then the rest by itself.
    @Test func anUploadRefusedAsTooManyGoesAgainByItself() async throws {
        let pair = try await Self.ready()
        let ids = try await Self.add(100, to: pair)
        let before = await pair.server.count(Self.upload)
        await pair.server.refuse(Self.upload, times: 1, status: 429, code: "rate_limited", retryAfter: 0.5)
        await pair.ana.engine.flushHistory()
        await pair.ana.engine.flushHistory()
        #expect(await pair.server.count(Self.upload) == before + 1)
        #expect(await Self.waiting(pair.ana) == 100)
        try await eventually("they went again") { await Self.waiting(pair.ana) == 0 }
        #expect(await pair.server.count(Self.upload) == before + 2)
        await Self.expectOnce(ids, in: pair)
        await pair.stop()
    }

    /// The server's 1,200 writes an hour are the account's: a slow phone leaves room for the others
    /// and for what is to be forgotten, which does not wait for its uploads.
    @Test func aSlowPhoneLeavesRoomInTheAccountsHour() async throws {
        let (pair, ids) = try await Self.active(700)
        await pair.ana.engine.neverQuickForTest()
        let hi = try #require(await pair.ana.item("hi", in: pair.conversation))
        let account = try #require(await pair.ana.engine.session?.accountID)
        let before = await pair.server.historyUploadSizes("ana").count, forgets = await pair.server.count("POST /v1/history/forget")
        let asked = await pair.server.requests.count
        await pair.server.limitHistoryWrites(600, of: "ana")
        let flush = Task { await pair.ana.engine.flushHistory() }
        try await eventually("uploads run") { await pair.server.historyUploadSizes("ana").count > before + 20 }
        #expect(await pair.ana.engine.deleteForMe(messageID: hi.id, conversationID: pair.conversation, account: account))
        try await eventually("its words are forgotten") { await pair.server.count("POST /v1/history/forget") > forgets }
        let uploads = await pair.server.requests.dropFirst(asked).prefix { $0 != "POST /v1/history/forget" }.count { $0 == "POST /v1/history/records" }
        #expect(uploads < FixedChoices.messagesHistorySingles, "the forget waited for the uploads")
        await flush.value
        try await eventually("all arrive", seconds: 60) { await Self.waiting(pair.ana) == 0 }
        let sizes = await pair.server.historyUploadSizes("ana").dropFirst(before)
        #expect(sizes.count { $0 == 1 } <= FixedChoices.messagesHistorySingles + 1 && sizes.max() == 2, "\(sizes.count) uploads")
        #expect(await pair.server.historyWritesRefused == 0)
        await Self.expectOnce(ids, in: pair)
        await pair.stop()
    }

    /// Small batches keep their distance, so the phone never comes near the server's limit. A pause
    /// holds up nothing that is to be forgotten.
    @Test func smallBatchesKeepTheirDistance() async throws {
        #expect(FixedChoices.messagesHistorySingles + Int(3_600 / FixedChoices.messagesHistoryBatchPause) <= 600)
        let (pair, _) = try await Self.active(20) { $0.historyBatchPause = 60 }
        await pair.ana.engine.neverQuickForTest()
        await pair.ana.engine.spendSinglesForTest()
        let hi = try #require(await pair.ana.item("hi", in: pair.conversation))
        let account = try #require(await pair.ana.engine.session?.accountID)
        let before = await pair.server.historyUploadSizes("ana").count, forgets = await pair.server.count("POST /v1/history/forget")
        await pair.ana.engine.flushHistory()
        await pair.ana.engine.flushHistory()
        #expect(await Array(pair.server.historyUploadSizes("ana").dropFirst(before)) == [2])
        #expect(await pair.ana.engine.deleteForMe(messageID: hi.id, conversationID: pair.conversation, account: account))
        try await eventually("its words are forgotten") { await pair.server.count("POST /v1/history/forget") > forgets }
        #expect(await pair.server.historyUploadSizes("ana").count == before + 1)
        await pair.stop()
    }

    @Test func anUploadGrowsOnlyWhenItWasQuick() {
        let size = PageSize(whole: FixedChoices.messagesHistoryUpload, quick: FixedChoices.messagesUploadQuick)
        size.arrived(rows: 100, after: .seconds(19))
        #expect(size.rows == 100, "only a cut-off makes it smaller")
        size.wasCutOff(asked: 100)
        #expect(size.rows == 1)
        size.arrived(rows: 1, after: .milliseconds(650))
        #expect(size.rows == 1)
        for larger in [7, 25, 100] {
            size.arrived(rows: size.rows, after: .milliseconds(400))
            #expect(size.rows == larger)
        }
    }
}

/// The engine watches the path anew each time it becomes active.
private final class PathWatch: Sendable {
    private let latest = Mutex<AsyncStream<Void>.Continuation?>(nil)

    func returns() -> AsyncStream<Void> {
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        latest.withLock { $0 = continuation }
        return stream
    }

    func change() { _ = latest.withLock { $0?.yield() } }
}

private extension MessagesEngine {
    /// A link on which even one record takes too long for a larger upload.
    func spendSinglesForTest() {
        for _ in 0..<FixedChoices.messagesHistorySingles { scope?.historySingles.sent(at: .now) }
    }

    func neverQuickForTest() {
        scope?.historyUpload = PageSize(whole: FixedChoices.messagesHistoryUpload, quick: .zero)
        scope?.historyUpload.wasCutOff(asked: FixedChoices.messagesHistoryUpload)
    }
}
