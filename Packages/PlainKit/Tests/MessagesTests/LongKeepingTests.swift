import BrowserCore
import Foundation
@testable import Messages
import MessagesCore
import PlainSQLite
import Synchronization
import Testing

extension MessagesEngine {
    var keepsLong: Bool { scope?.kept == .long }

    /// A session to look at after the engine left it. Touched only on the engine.
    struct Left: @unchecked Sendable { let s: AccountSession }
    func sessionNow() -> Left? { scope.map(Left.init) }
    func seesToFarKeys(_ left: Left? = nil) -> Bool { (left?.s ?? scope)?.keepsPrekeysLong == true }

    /// As a new start of the app.
    func forgetKeepingForTest() {
        scope?.longKeeping = nil
        scope?.keepingLoaded = false
    }

    /// The question alone, with the last key the server holds.
    func askForLongKeepingNow() async throws {
        guard let s = scope, let store = s.store, let own = s.own, let token = s.token else { throw MessagesError.notSignedIn }
        let known = try await store.read { db in
            try Row.fetchOne(db, sql: "SELECT signed_pk, signed_sig FROM own_prekey WHERE state = 0 ORDER BY not_before DESC LIMIT 1")
                .map { try SignedPrekey(pk: $0["signed_pk"] as Data, sig: $0["signed_sig"] as Data) }
        }
        try await uploadPrekeys([try #require(known)], s, device: own.device, token: token)
    }
}

/// Long keeping (protocol §7 rule 1): the phone asks, holds keys for as long as rows may wait, and
/// opens what comes after months.
@Suite(.serialized) struct LongKeepingTests {
    static let upload = "/v1/devices/me/prekeys"
    private static let week: UInt64 = 604_800_000, day: UInt64 = 86_400_000

    struct Phones: Sendable {
        let server: FakeServer, ana: TestDevice, ben: TestDevice, chat: String
        let clock: TestClock
        let device: ID16
        let secrets: InMemorySecretStore, folder: URL
        let benAhead: Ahead

        func int(_ sql: String, _ arguments: StatementArguments = []) async throws -> Int64? {
            let store = try #require(await ben.engine.store)
            return try await store.read { db in try db.int(sql, arguments) }
        }

        func days(_ n: Double) { clock.advance(n * 86_400) }
        func held() async -> [SignedPrekey] { await server.liveWindows("ben", device) }
        func uploads() async -> [FakeServer.PrekeyUpload] { await server.prekeyUploads(of: "ben") }
        func hasPrivateKey(_ p: SignedPrekey) -> Bool { (try? secrets.read(.prekey(p.prekey.prekeyID))) ?? nil != nil }

        func stop() async {
            for d in [ana, ben] {
                await d.engine.setActive(false)
                await d.probe.stop()
            }
            try? FileManager.default.removeItem(at: folder)
        }
    }

    /// How far a phone's own clock runs ahead of everyone's.
    final class Ahead: Sendable {
        private let ms = Mutex<UInt64>(0)
        var value: UInt64 { ms.withLock { $0 } }
        func set(hours: Double) { ms.withLock { $0 = UInt64(hours * 3_600_000) } }
    }

    /// The phone's server time runs with the test's clock.
    static func serverTime(_ clock: TestClock) -> ServerTime { ServerTime(continuousNs: { clock.now * 1_000_000 }) }

    /// Ana and Ben are connected and Ben has Ana's "hi". `beforeBen` runs before he signs up.
    static func phones(long: Bool = true, beforeBen: @Sendable (FakeServer) async -> Void = { _ in }) async throws -> Phones {
        let server = FakeServer(), clock = TestClock()
        await server.useClock(clock)
        await server.setKeepsLong(long)
        let folder = FileManager.default.temporaryDirectory.appending(path: "plain-long-\(UUID().uuidString)")
        let secrets = InMemorySecretStore(), benAhead = Ahead()
        let ana = await TestDevice.make(
            transport: server, baseURL: Pair.base, secret: "x", directory: folder.appending(path: "ana"), now: { clock.now }, serverTime: serverTime(clock)
        )
        let ben = await TestDevice.make(
            transport: server, baseURL: Pair.base, secret: "x", secrets: secrets, directory: folder.appending(path: "ben"), now: { clock.now + benAhead.value },
            serverTime: serverTime(clock)
        )
        try await ana.signUp(name: "ana", handle: "ana")
        try await open(ana)
        await beforeBen(server)
        try await ben.signUp(name: "ben", handle: "ben")
        try await open(ben)
        let chat = try await ana.engine.openConversation(withAccount: await ben.accountID)
        _ = await ana.send("hi", in: chat)
        try await eventually("Ben's receipt is in") { await ana.item("hi", in: chat)?.delivery == .delivered }
        let device = try #require(await ben.engine.own?.device)
        return Phones(server: server, ana: ana, ben: ben, chat: chat, clock: clock, device: device, secrets: secrets, folder: folder, benAhead: benAhead)
    }

    static func open(_ d: TestDevice) async throws {
        await d.engine.setActive(true)
        try await eventually("connected") { await d.probe.connection == .connected }
    }

    static func close(_ d: TestDevice) async throws {
        try await d.engine.closeForTest()
        try await eventually("offline") { await d.probe.connection == .offline }
    }

    static func reopen(_ d: TestDevice) async throws {
        try await close(d)
        try await open(d)
        try await eventually("the connect's work is done") { await d.engine.connectWorks == 0 }
    }

    /// Ana writes while Ben is away; her own keys are kept fresh as an open phone's.
    static func say(_ text: String, _ t: Phones) async throws {
        try await reopen(t.ana)
        let before = await t.server.queuedRows(of: t.device)
        _ = await t.ana.send(text, in: t.chat)
        try await eventually("\(text) waits for Ben") { await t.server.queuedRows(of: t.device) > before }
    }

    private func isFull(_ t: Phones) async -> Bool { await t.held().count == 27 }

    private func expectConsecutive(_ keys: [SignedPrekey], sourceLocation: SourceLocation = #_sourceLocation) {
        for (a, b) in zip(keys, keys.dropFirst()) { #expect(a.prekey.notAfter == b.prekey.notBefore, sourceLocation: sourceLocation) }
    }

    // MARK: Asking, and 27 windows

    @Test func aYesBringsTwentySevenWindows() async throws {
        let t = try await Self.phones()
        try await eventually("26 weeks ahead") { await isFull(t) }
        let held = await t.held(), uploads = await t.uploads()
        expectConsecutive(held)
        #expect(held.allSatisfy { t.hasPrivateKey($0) })
        #expect(uploads.allSatisfy { $0.keepLong && $0.taken && $0.keys.count <= 10 })
        // The enrollment's own five were not sent here.
        #expect(Set(uploads.flatMap { $0.keys.map(\.prekey.prekeyID) }).count <= 23)
        try await eventually("stored as taken") { (try? await t.int("SELECT count(*) FROM own_prekey WHERE state = 0")) == 27 }
        let sent = uploads.count
        try await Self.reopen(t.ben)
        #expect(await t.uploads().count == sent, "nothing more to send")
        await t.stop()
    }

    @Test func withoutAYesFiveWindowsStay() async throws {
        let t = try await Self.phones(long: false)
        try await eventually("asked") { await !t.uploads().isEmpty }
        for _ in 0..<2 { try await Self.reopen(t.ben) }
        #expect(await t.held().count == 5)
        #expect(await t.uploads().map(\.keepLong) == [true], "asked once")
        t.days(8)
        try await Self.reopen(t.ben)
        try await Self.reopen(t.ben)
        #expect(await t.held().count == 5)
        #expect(await t.uploads().count == 2, "the new week's window asks")
        await t.stop()
    }

    /// The server learns it while the phone is in use.
    @Test func aYesMayComeLater() async throws {
        let t = try await Self.phones(long: false)
        try await eventually("asked") { await !t.uploads().isEmpty }
        await t.server.setKeepsLong(true)
        t.days(8)
        try await Self.reopen(t.ben)
        try await eventually("26 weeks ahead") { await isFull(t) }
        await t.stop()
    }

    /// Cut off in the middle: the same keys go again, and the rest follow.
    @Test func anUploadWithoutAnAnswerGoesOnWithTheSameKeys() async throws {
        let t = try await Self.phones(beforeBen: { await $0.loseAnswer(Self.upload, times: 2) })
        try await eventually("the first ask reached the server") { await !t.uploads().isEmpty }
        for _ in 0..<4 { try await Self.reopen(t.ben) }
        try await eventually("26 weeks ahead") { await isFull(t) }
        let uploads = await t.uploads()
        #expect(uploads.allSatisfy { $0.taken })
        #expect(Set(uploads.flatMap { $0.keys.map(\.prekey.prekeyID) }).count <= 27, "no second key for a window")
        #expect(await t.held().allSatisfy { t.hasPrivateKey($0) })
        await t.stop()
    }

    /// Each week brings one new window and nothing else for the near ones.
    @Test func aWeekLaterOneWindowFollows() async throws {
        let t = try await Self.phones()
        try await eventually("26 weeks ahead") { await isFull(t) }
        t.days(7.5)
        try await Self.reopen(t.ben)
        try await eventually("full again") { await isFull(t) }
        expectConsecutive(await t.held())
        await t.stop()
    }

    // MARK: Replacing keys far ahead

    @Test func farKeysAreReplacedEachWeek() async throws {
        let t = try await Self.phones()
        try await eventually("26 weeks ahead") { await isFull(t) }
        let before = await t.held()
        t.days(3)
        try await Self.reopen(t.ben)
        #expect(await t.held().map(\.pk) == before.map(\.pk), "three days are no week")
        t.days(5)
        let now = t.clock.now
        try await Self.reopen(t.ben)
        try await eventually("full again") { await isFull(t) }
        let after = await t.held()
        let old = Dictionary(uniqueKeysWithValues: before.map { ($0.prekey.notBefore, $0) })
        for p in after {
            guard let was = old[p.prekey.notBefore] else { continue }
            let isFar = p.prekey.notBefore > now + 15 * Self.day
            #expect((was.pk != p.pk) == isFar, "window at day \((Int64(p.prekey.notBefore) - Int64(now)) / Int64(Self.day))")
            #expect(t.hasPrivateKey(was) == !isFar)
        }
        #expect(after.allSatisfy { t.hasPrivateKey($0) })
        #expect(try await t.int("SELECT count(*) FROM own_prekey WHERE state IN (3, 4)") == 0)
        await t.stop()
    }

    /// The old private key goes only once the server answered.
    @Test func aReplacedKeyStaysUntilTheAnswer() async throws {
        let t = try await Self.phones()
        try await eventually("26 weeks ahead") { await isFull(t) }
        t.days(8)
        // Those whose week is not over.
        let before = await t.held()
        try await Self.close(t.ben)
        await t.server.loseAnswer(Self.upload, times: 9)
        for _ in 0..<2 {
            try await Self.reopen(t.ben)
            #expect(before.allSatisfy { t.hasPrivateKey($0) })
        }
        let tried = await t.uploads()
        await t.server.loseAnswer(Self.upload, times: 0)
        try await Self.reopen(t.ben)
        try await eventually("full again") { await isFull(t) }
        let after = await t.held()
        #expect(after.allSatisfy { t.hasPrivateKey($0) })
        #expect(before.filter { !t.hasPrivateKey($0) }.count >= 20, "the replaced ones are gone")
        let last = try #require(tried.last)
        #expect(last.keys.allSatisfy { p in after.contains { $0.pk == p.pk } }, "the same bytes went again")
        await t.stop()
    }

    /// Refused: the key the server has stays, and the phone does not ask again and again.
    @Test func aRefusedReplacementKeepsTheOldKey() async throws {
        let t = try await Self.phones()
        try await eventually("26 weeks ahead") { await isFull(t) }
        let before = await t.held()
        t.days(8)
        // The new window goes through, and then each replacement is refused.
        try await Self.reopen(t.ben)
        try await eventually("full again") { await isFull(t) }
        t.days(8)
        try await Self.close(t.ben)
        await t.server.refuseReplacements(true)
        let held = await t.held(), sent = await t.uploads().count
        for _ in 0..<4 { try await Self.reopen(t.ben) }
        #expect(held.allSatisfy { t.hasPrivateKey($0) })
        #expect(await isFull(t))
        #expect(await t.held().allSatisfy { t.hasPrivateKey($0) })
        #expect(await t.uploads().count - sent <= 4, "each of the three batches is tried once")
        #expect(try await t.int("SELECT count(*) FROM own_prekey WHERE state IN (3, 4)") == 0)
        #expect(before.count == 27)
        await t.stop()
    }

    // MARK: A yes taken back

    @Test func aYesTakenBackLosesNothing() async throws {
        let t = try await Self.phones()
        try await eventually("26 weeks ahead") { await isFull(t) }
        try await Self.close(t.ben)
        t.days(2)
        try await Self.say("old one", t)
        t.days(45)
        await t.server.setKeepsLong(false)
        try await Self.open(t.ben)
        try await eventually("the old one is here") { await t.ben.texts(in: t.chat) == ["hi", "old one"] }
        try await eventually("the connect's work is done") { await t.ben.engine.connectWorks == 0 }
        // The phone has heard the no, with its last upload.
        let held = await t.held()
        t.days(8)
        for _ in 0..<2 { try await Self.reopen(t.ben) }
        let now = await t.held()
        #expect(now.allSatisfy { p in held.contains { $0.pk == p.pk } }, "no new windows")
        #expect(now.allSatisfy { t.hasPrivateKey($0) })
        // They are used like any other.
        try await Self.reopen(t.ana)
        _ = await t.ana.send("new one", in: t.chat)
        try await eventually("the new one is here") { await t.ben.texts(in: t.chat).last == "new one" }
        await t.stop()
    }

    // MARK: Months away

    @Test func textsOfSixMonthsAreAllThere() async throws {
        let t = try await Self.phones()
        try await eventually("26 weeks ahead") { await isFull(t) }
        try await Self.close(t.ben)
        for (days, text) in [(1.0, "day 1"), (19, "day 20"), (40, "day 60"), (60, "day 120"), (55, "day 175")] {
            t.days(days)
            try await Self.say(text, t)
        }
        let said = ["hi", "day 1", "day 20", "day 60", "day 120", "day 175"]
        t.days(7)
        try await Self.open(t.ben)
        try await eventually("all of them") { await t.ben.texts(in: t.chat) == said }
        #expect(await t.ben.probe.conversations.first { $0.id == t.chat }?.unreadCount == 6)
        // Nothing comes twice, also after the keys have gone.
        await t.server.replayLastEnvelope(to: "ben")
        try await Self.reopen(t.ben)
        try await Self.reopen(t.ben)
        #expect(await t.ben.texts(in: t.chat) == said)
        let now = Int64(t.clock.now)
        #expect(try await t.int("SELECT count(*) FROM own_prekey WHERE state IN (0, 1) AND not_after < ?", [now - 3_600_000]) == 0)
        await t.stop()
    }

    /// Keys of windows that ended stay while their rows may wait, whatever the app does meanwhile.
    @Test func endedKeysStayWhileRowsMayWait() async throws {
        let t = try await Self.phones()
        try await eventually("26 weeks ahead") { await isFull(t) }
        let first = try #require(await t.held().first)
        try await Self.close(t.ben)
        t.days(1)
        try await Self.say("early", t)
        t.days(100)
        // Plain opens without a connection, again and again.
        await t.server.fail("/v1/queue", times: 1_000)
        for _ in 0..<2 {
            let asked = await t.server.exact("GET /v1/queue")
            await t.ben.engine.setActive(true)
            // The upkeep that deletes keys comes before the queue.
            try await eventually("it asked for the queue") { await t.server.exact("GET /v1/queue") > asked }
            try await t.ben.engine.closeForTest()
        }
        #expect(t.hasPrivateKey(first))
        await t.server.fail("/v1/queue", times: 0)
        try await Self.open(t.ben)
        try await eventually("it opens") { await t.ben.texts(in: t.chat) == ["hi", "early"] }
        try await Self.reopen(t.ben)
        #expect(!t.hasPrivateKey(first))
        await t.stop()
    }

    /// The server never names a retired key: it goes once the queue was read past its window.
    @Test func aKeyWhosePlaceNeverComesGoesToo() async throws {
        let t = try await Self.phones()
        try await eventually("26 weeks ahead") { await isFull(t) }
        await t.server.setNamesNoRetired(true)
        let first = try #require(await t.held().first)
        t.days(8)
        try await Self.reopen(t.ben)
        try await Self.reopen(t.ben)
        #expect(!t.hasPrivateKey(first))
        let held = await t.held()
        #expect(held.allSatisfy { t.hasPrivateKey($0) })
        await t.stop()
    }

    /// The yes was given and its answer lost: the phone keeps its keys as if it had heard it.
    @Test func aLostYesLosesNoMessage() async throws {
        let t = try await Self.phones(beforeBen: { await $0.loseAnswer(Self.upload, times: 1) })
        try await eventually("the ask reached the server") { await !t.uploads().isEmpty }
        try await Self.close(t.ben)
        t.days(1)
        try await Self.say("early", t)
        t.days(45)
        try await Self.open(t.ben)
        try await eventually("it opens") { await t.ben.texts(in: t.chat) == ["hi", "early"] }
        await t.stop()
    }

    /// The same, and the next answer is a no: what came in between still opens.
    @Test func aNoAfterALostYesLosesNoMessage() async throws {
        let t = try await Self.phones(beforeBen: { await $0.loseAnswer(Self.upload, times: 1) })
        try await eventually("the ask reached the server") { await !t.uploads().isEmpty }
        try await Self.close(t.ben)
        t.days(1)
        try await Self.say("early", t)
        t.days(70)
        await t.server.setKeepsLong(false)
        // New windows go up before the queue is read, and bring the no.
        try await Self.open(t.ben)
        try await eventually("it opens") { await t.ben.texts(in: t.chat) == ["hi", "early"] }
        await t.stop()
    }

    /// A first ask that was refused promised nothing: a no after it leaves every rule of 30 days.
    @Test func aNoAfterARefusedAskPromisesNothing() async throws {
        let t = try await Self.phones(long: false, beforeBen: {
            await $0.refuse(Self.upload, times: 1, status: 404, code: "not_found", forAccount: "ben")
        })
        try await eventually("the connect's work is done") { await t.ben.engine.connectWorks == 0 }
        #expect(await t.server.refusalsLeft(Self.upload) == 0)
        #expect(await !t.ben.engine.keepsLong)
        t.days(8)
        try await Self.reopen(t.ben)
        try await eventually("asked") { await !t.uploads().isEmpty }
        #expect(await !t.ben.engine.keepsLong)
        await t.stop()
    }

    /// Only `bad_window` says that the server never took a replacement: after any other refusal of
    /// one sent again, both private keys stay.
    @Test func aReplacementRefusedForAnotherReasonKeepsBothKeys() async throws {
        let t = try await Self.phones()
        try await eventually("26 weeks ahead") { await isFull(t) }
        try await eventually("the connect's work is done") { await t.ben.engine.connectWorks == 0 }
        // Weeks later only replacements are due: the keys of day 8 are a week old on day 15, and the
        // window that ended on day 14 has its new one.
        for days in [8, 6.5] {
            t.days(days)
            await t.ben.engine.keepPrekeysLong()
        }
        t.days(0.6)
        let before = await t.held()
        #expect(before.count == 27)
        await t.server.loseAnswer(Self.upload, times: 1)
        await t.ben.engine.keepPrekeysLong()
        #expect(await t.held().map(\.pk) != before.map(\.pk), "the server took it")
        #expect(try await t.int("SELECT count(*) FROM own_prekey WHERE state = 4") == 10)
        await t.server.refuse(Self.upload, times: 9, status: 404, code: "not_found", forAccount: "ben")
        await t.ben.engine.keepPrekeysLong()
        #expect(before.allSatisfy { t.hasPrivateKey($0) })
        let sent = await t.server.count(Self.upload)
        await t.ben.engine.keepPrekeysLong()
        #expect(await t.server.count(Self.upload) == sent, "it rests for a day")
        #expect(await t.held().allSatisfy { t.hasPrivateKey($0) }, "the server may hand out the new ones")
        await t.server.refuse(Self.upload, times: 0, status: 404, code: "not_found", forAccount: "ben")
        t.days(2)
        try await Self.reopen(t.ben)
        try await eventually("full again") { await isFull(t) }
        #expect(await t.held().allSatisfy { t.hasPrivateKey($0) })
        await t.stop()
    }

    /// An answer that does not read ends the round: the same question does not go again at once.
    @Test func anAnswerThatDoesNotReadIsNotAskedAgainAtOnce() async throws {
        let t = try await Self.phones(long: false, beforeBen: { await $0.garble(Self.upload, times: 100) })
        try await eventually("asked") { await !t.uploads().isEmpty }
        try await Self.reopen(t.ben)
        try await Self.reopen(t.ben)
        #expect(await t.uploads().count <= 2)
        await t.stop()
    }

    /// A record that does not read is taken for a promise: a row is never judged too old for it.
    @Test func anUnreadableRecordLosesNoMessage() async throws {
        let t = try await Self.phones()
        try await eventually("26 weeks ahead") { await isFull(t) }
        let store = try #require(await t.ben.engine.store)
        try await Self.close(t.ben)
        t.days(1)
        try await Self.say("early", t)
        t.days(90)
        try await store.base.write { db in try db.setEngineValue(MessagesEngine.longKeepingKey, Data("?".utf8)) }
        await t.ben.engine.forgetKeepingForTest()
        try await Self.open(t.ben)
        try await eventually("it opens") { await t.ben.texts(in: t.chat) == ["hi", "early"] }
        await t.stop()
    }

    /// The last hours of a row's life, on a phone whose clock is ahead: its key is still there.
    @Test func aFastClockDropsNoKeyEarly() async throws {
        let t = try await Self.phones()
        try await eventually("26 weeks ahead") { await isFull(t) }
        try await Self.close(t.ben)
        t.days(6.9)
        try await Self.say("early", t)
        t.days(181.6)
        t.benAhead.set(hours: 14)
        try await Self.open(t.ben)
        try await eventually("it opens") { await t.ben.texts(in: t.chat) == ["hi", "early"] }
        await t.stop()
    }

    /// Without a yes an ended key goes 30 days and an hour after its window, as it always did.
    @Test func withoutAYesKeysGoAfterThirtyDays() async throws {
        let t = try await Self.phones(long: false)
        try await eventually("asked") { await !t.uploads().isEmpty }
        try await Self.reopen(t.ben)
        let first = try #require(await t.held().first)
        t.days(36)
        try await Self.reopen(t.ben)
        #expect(t.hasPrivateKey(first))
        t.days(2)
        try await Self.reopen(t.ben)
        #expect(!t.hasPrivateKey(first))
        await t.stop()
    }

    // MARK: What goes first

    /// A background wake reads the queue, then sees to the far keys.
    @Test func aWakeSeesToTheFarKeysLast() async throws {
        let t = try await Self.phones()
        try await eventually("26 weeks ahead") { await isFull(t) }
        try await Self.close(t.ben)
        t.days(8)
        try await Self.say("while away", t)
        let before = await t.server.requests(forAccount: "ben").count
        await t.ben.engine.backgroundRefresh()
        #expect(await t.ben.texts(in: t.chat) == ["hi", "while away"])
        #expect(await isFull(t))
        let asked = await Array(t.server.requests(forAccount: "ben").dropFirst(before))
        let queue = try #require(asked.firstIndex { $0 == "GET /v1/queue" }), keys = try #require(asked.firstIndex { $0.contains(Self.upload) })
        #expect(queue < keys)
        await t.stop()
    }

    /// A text that waits goes before the far keys.
    @Test func aTextGoesBeforeTheFarKeys() async throws {
        let t = try await Self.phones()
        try await eventually("26 weeks ahead") { await isFull(t) }
        try await Self.close(t.ben)
        t.days(8)
        let sent = await t.uploads().count
        await t.server.hold("/v1/bundles", of: "ben")
        _ = await t.ben.send("first", in: t.chat)
        try await Self.open(t.ben)
        try await eventually("the text is on its way, and the far keys' turn has come") {
            let waits = await t.server.waitingCount("/v1/bundles"), isTurn = await t.ben.engine.seesToFarKeys()
            return waits > 0 && isTurn
        }
        #expect(await t.uploads().count == sent, "the text is still on its way")
        await t.server.release("/v1/bundles")
        try await eventually("sent") { await t.ben.item("first", in: t.chat)?.delivery ?? .sending >= .sent }
        try await eventually("then the keys") { await isFull(t) }
        await t.stop()
    }

    // MARK: Leaving

    /// A sign-out in the middle leaves no key behind.
    @Test func aSignOutInTheMiddleLeavesNoKey() async throws {
        let t = try await Self.phones(beforeBen: { await $0.hold(Self.upload) })
        try await eventually("an upload is on its way") { await t.server.waitingCount(Self.upload) >= 1 }
        let session = await t.ben.engine.sessionNow()
        try await t.ben.engine.signOut()
        await t.server.release(Self.upload)
        try await eventually("the round ended") { await !t.ben.engine.seesToFarKeys(session) }
        #expect(try t.secrets.prekeyIDs().isEmpty)
        await t.stop()
    }

    /// Senders are handed the current week's key and the next one, whatever the phone holds.
    @Test func aSenderSeesTwoKeys() async throws {
        let t = try await Self.phones()
        try await eventually("26 weeks ahead") { await isFull(t) }
        let ben = try #require(await t.ben.engine.own)
        let answer = try await t.ana.engine.refreshDevices(ben.account)
        let offered = try #require(answer.devices?.first { $0.deviceID == ben.device })
        #expect(offered.prekeys.count == 2)
        await t.stop()
    }
}
