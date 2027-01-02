import BrowserCore
import Foundation
@testable import Messages
import MessagesCore
import PlainSQLite
import Testing

extension MessagesEngine {
    /// Nothing of this account's devices is known to be fresh.
    func forgetOwnDevicesForTest() {
        guard let own else { return }
        scope?.offered[own.account] = nil
    }
    func forgetDevicesForTest(of account: ID16) { scope?.offered[account] = nil }
    func isOwnOfferedForTest(_ device: ID16) -> Bool {
        own.flatMap { scope?.offered[$0.account]?.devices[device] }?.dormant == false
    }
    func forgetChainForTest(_ chat: String) { ID16(uuidString: chat).map { scope?.chains[$0] = nil } }
    var isWordOwedForTest: Bool { scope?.isWordOwed == true }
    /// Nothing of the outbox runs or is about to: what is asked for now is tried now.
    var isOutboxStillForTest: Bool { scope.map { !$0.draining && (!$0.outboxWoken || $0.outboxTask == nil) && $0.ownWord == nil } ?? false }
    var isWordGoingForTest: Bool { scope?.ownWord != nil }
    /// Ends with the last word of the session there is now, also once that is signed out.
    func wordsEndForTest() -> Task<Void, Never> {
        let s = scope
        return Task { await self.wordsEnd(of: s) }
    }

    private func wordsEnd(of s: AccountSession?) async { while let word = s?.ownWord { await word.value } }
}

/// What a phone tells the account's others about itself (docs/messages-storage.md S12.9): nobody waits
/// for it, and it costs no text any time.
@Suite(.serialized, .timeLimit(.minutes(3))) struct OwnWordTests {
    enum Trouble: CaseIterable {
        case hangs, devicesChanged, failed, namedWait, limited

        var answer: FakeServer.OwnAnswer {
            switch self {
            case .hangs: .hangs
            case .devicesChanged: .refused(status: 409, code: "prekey_stale")
            case .failed: .refused(status: 500, code: "internal")
            case .namedWait: .refused(status: 503, code: "unavailable", retryAfter: 20)
            case .limited: .refused(status: 429, code: "rate_limited", retryAfter: 7_200)
            }
        }
    }

    // A word that hangs is asked for in a `Task`, here and below: an `async let` holds a failed test for good.
    @Test(arguments: Trouble.allCases) func noTextWaitsForIt(_ trouble: Trouble) async throws {
        let s = try await scene()
        try await s.isDue()
        await s.server.answerOwnBundles(of: "ana", trouble.answer)
        let before = await s.words
        let told = Task { try await s.tell() }
        try await eventually("it is on its way") { await s.words > before }
        if trouble != .hangs { try await told.value }
        let took = try await s.sendToBoth("typed")
        print("MEASURE \(trouble): \(took)")
        // It rests, whatever else goes meanwhile, and stays owed.
        #expect(await s.told == 0)
        let tries = await s.words
        // Keys or devices that changed are read again once.
        #expect(tries - before == (trouble == .devicesChanged ? 2 : 1))
        if trouble == .limited {
            let now = await Int(s.ana.engine.nowMs)
            #expect(await s.count("SELECT json_extract(value, '$.until') FROM engine_value WHERE key = 'can.rest'") > now + 7_000_000)
        }
        await s.server.answerOwnBundles(of: "ana", nil)
        if trouble == .hangs { try await told.value }
        for n in 0 ..< 10 {
            await s.ana.engine.setActive(false)
            await s.ana.engine.setActive(true)
            try await eventually("connected") { await s.ana.probe.connection == .connected }
            if n % 5 == 0 { _ = try await s.sendToBoth("more \(n)") }
            try await eventually("nothing on its way") { await s.count("SELECT count(*) FROM outbox") == 0 }
            try await s.tell()
        }
        #expect(await s.words == tries)
        try await eventually("it is still owed") { await s.ana.engine.isWordOwedForTest }
        try await s.restEnds()
        _ = await s.ana.send("last", in: s.bens)
        try await eventually("it went") { await s.told == 1 }
        #expect(await s.words == tries + 1)
        try await eventually("no more") { await s.ana.engine.isWordOwedForTest == false }
        #expect(await s.count("SELECT count(*) FROM engine_value WHERE key = 'can.rest'") == 0)
        await s.stop()
    }

    /// Its look at the own devices hangs: a send waits for none of it, and makes its own.
    @Test func noTextWaitsForItsLook() async throws {
        let s = try await scene(), devices = "GET /v1/accounts/\(await s.ana.accountID)/devices"
        try await s.isDue()
        await s.ana.engine.forgetOwnDevicesForTest()
        await s.server.hold(devices, of: "ana")
        let told = Task { try await s.tell() }
        try await eventually("it looks") { await s.server.waitingCount(devices) == 1 }
        await s.server.holdNoMore(devices)
        let looks = await s.server.count(devices), words = await s.words
        let took = try await s.sendToBoth("typed")
        print("MEASURE look hangs: \(took)")
        #expect(await s.server.count(devices) == looks + 1)
        #expect(await s.server.waitingCount(devices) == 1)
        // What it hears in the end is older than what the send read.
        let other = try #require(await s.other.engine.own?.device)
        await s.server.setDormant(other, true)
        await s.server.release(devices)
        try await told.value
        #expect(await s.ana.engine.isOwnOfferedForTest(other))
        #expect(await s.words == words)
        await s.stop()
    }

    /// Its look at the own devices is refused, or an answer comes after a send cut it off: the time the
    /// server named holds.
    @Test(arguments: [false, true]) func theServersTimeHolds(_ isLook: Bool) async throws {
        let s = try await scene(), devices = "/v1/accounts/\(await s.ana.accountID)/devices"
        try await s.isDue()
        if isLook {
            await s.ana.engine.forgetOwnDevicesForTest()
            await s.server.refuse(devices, times: 1, status: 503, code: "unavailable", retryAfter: 7_200, forAccount: "ana")
            try await s.tell()
        } else {
            await s.server.answerOwnBundles(of: "ana", .refusedLate(status: 503, code: "unavailable", retryAfter: 7_200))
            let before = await s.words
            let told = Task { try await s.tell() }
            try await eventually("it is on its way") { await s.words > before }
            _ = try await s.sendToBoth("typed")
            await s.server.endOwnHold()
            try await told.value
        }
        let now = await Int(s.ana.engine.nowMs)
        #expect(await s.count("SELECT json_extract(value, '$.until') FROM engine_value WHERE key = 'can.rest'") > now + 7_000_000)
        #expect(await s.told == 0)
        try await eventually("it is still owed") { await s.ana.engine.isWordOwedForTest }
        await s.stop()
    }

    /// A relaunch brings no new try.
    @Test func itRestsAcrossARelaunch() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "plain-own-word-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let s = try await scene(folder: folder)
        try await s.isDue()
        await s.server.answerOwnBundles(of: "ana", .refused(status: 500, code: "internal"))
        let before = await s.words
        try await s.tell()
        #expect(await s.words == before + 1)
        try await s.ana.engine.closeForTest()
        for _ in 0 ..< 3 {
            let again = await TestDevice.make(transport: s.server, baseURL: Pair.base, secret: "x", secrets: s.ana.secrets, directory: folder)
            try await eventually("back") { await again.probe.account.isReady }
            await again.engine.setActive(true)
            try await eventually("it is owed") { await again.engine.isWordOwedForTest }
            await again.engine.tellOwnDevices()
            #expect(await s.words == before + 1)
            await again.engine.setActive(false)
            try await again.engine.closeForTest()
            await again.probe.stop()
        }
        await s.stop()
    }

    /// The server took it, and a send cut it off here: it is said again, which changes nothing.
    @Test func saidTwiceItChangesNothing() async throws {
        let s = try await scene(), anas = try #require(await s.ana.engine.own?.device).uuidString
        try await s.isDue()
        await s.other.engine.setActive(true)
        try await eventually("the other phone is back") { await s.other.probe.connection == .connected }
        try await s.other.engine.store?.write { db in try db.execute(sql: "DELETE FROM device_can") }
        @Sendable func takes() async -> Bool { await s.count("SELECT later FROM device_can WHERE device_id = '\(anas)'", on: s.other) == 1 }
        @Sendable func heard() async -> Int { await s.count("SELECT count(*) FROM replay WHERE sender_device = '\(anas)'", on: s.other) }
        let heardBefore = await heard()
        let before = await s.server.bundlesPosted["ana"]?.count ?? 0, texts = await s.other.texts(in: s.bens)
        await s.server.answerOwnBundles(of: "ana", .takenInSilence)
        let told = Task { try await s.tell() }
        try await eventually("the other phone knows") { await takes() }
        _ = await s.ana.send("typed", in: s.bens)
        try await eventually("Ben has it") { await s.ben.texts(in: s.bens).last == "typed" }
        await s.server.answerOwnBundles(of: "ana", nil)
        try await told.value
        #expect(await s.told == 0)
        try await s.restEnds()
        try await s.tell()
        #expect(await s.told == 1)
        try await eventually("the other phone has all") { await heard() == heardBefore + 3 }
        #expect(await takes())
        #expect(await s.other.texts(in: s.bens) == texts + ["typed"])
        #expect(await s.count("SELECT count(*) FROM receive_failure", on: s.other) == 0)
        #expect(await s.count("SELECT count(*) FROM outbox", on: s.other) == 0)
        // The word twice and the text: no phone of hers answered.
        #expect(await s.server.bundlesPosted["ana"]?.count == before + 3)
        await s.stop()
    }

    /// An earlier build put the word into the outbox. It goes from there without a request.
    @Test(arguments: [false, true]) func aWordInTheOutboxStandsBeforeNoText(_ isSealed: Bool) async throws {
        let s = try await scene()
        await s.ana.engine.setActive(false)
        try await s.isDue()
        await s.server.holdBundles(of: "ana", true)
        _ = await s.ana.send("typed", in: s.bens)
        try await s.isStill()
        await s.server.holdBundles(of: "ana", false)
        try await s.queue(BodyEncoder.syncCan())
        // That build took it for said from here on.
        let others = [try #require(await s.other.engine.own?.device).uuidString], now = await s.ana.engine.nowMs
        let old = try JSONSerialization.data(withJSONObject: ["at": now, "can": BodyEncoder.abilities, "devices": others])
        try await s.ana.engine.store?.write { db in
            try db.setEngineValue("can.told", old)
            try db.execute(sql: "UPDATE outbox SET id = (SELECT min(id) - 1 FROM outbox) WHERE kind = 5")
            if isSealed { try db.execute(sql: "UPDATE outbox SET state = 2, attempts = 1, bundle = x'00', last_error = 'no_network' WHERE kind = 5") }
        }
        #expect(await s.count("SELECT count(*) FROM outbox") == 2)
        await s.server.answerOwnBundles(of: "ana", .hangs)
        let before = await s.server.bundlesPosted["ana"]?.count ?? 0, words = await s.words
        await s.ana.engine.setActive(true)
        try await eventually("Ben has it", seconds: 5) { await s.ben.texts(in: s.bens).last == "typed" }
        #expect(await s.server.bundlesPosted["ana"]?.dropFirst(before).first == false)
        #expect(await s.count("SELECT count(*) FROM outbox WHERE kind = 5") == 0)
        try await eventually("said anew") { await s.words > words }
        await s.server.answerOwnBundles(of: "ana", nil)
        await s.stop()
    }

    /// No other word to the own phones goes with it.
    @Test func otherWordsInTheOutboxGoAsEver() async throws {
        let s = try await scene()
        await s.ana.engine.setActive(false)
        try await s.isDue()
        try await s.ana.engine.store?.write { db in
            // The word itself rests, so each own bundle is one of these.
            try db.setEngineValue(MessagesEngine.WordRest.key, try JSONEncoder().encode(MessagesEngine.WordRest(until: UInt64(Date().timeIntervalSince1970 * 1000) + 3_600_000)))
        }
        try await s.isStill()
        let before = await s.words
        try await s.queue(BodyEncoder.syncPrefs(readReceipts: true))
        try await s.queue(BodyEncoder.syncDeleteConversation(.random(), throughSeq: 3, deleteID: .random()))
        try await s.queue(BodyEncoder.syncCan())
        await s.ana.engine.setActive(true)
        try await eventually("nothing on its way") { await s.count("SELECT count(*) FROM outbox") == 0 }
        #expect(await s.words == before + 2)
        await s.stop()
    }

    /// One that waits for its next try, or for the time the server named, still goes before it.
    @Test func itWaitsWhileASendRests() async throws {
        let s = try await scene()
        try await s.isDue()
        await s.server.refuse("/v1/bundles", times: 1, status: 429, code: "rate_limited", retryAfter: 600, forAccount: "ana")
        _ = await s.ana.send("later", in: s.bens)
        try await eventually("it rests") { await s.count("SELECT count(*) FROM outbox WHERE attempts = 1") == 1 }
        let before = await s.words
        try await s.tell()
        #expect(await s.words == before)
        try await eventually("it is still owed") { await s.ana.engine.isWordOwedForTest }
        try await s.ana.engine.store?.write { db in try db.execute(sql: "UPDATE outbox SET next_attempt_at = 0") }
        await s.ana.engine.wakeOutbox()
        try await eventually("it went") { await s.told == 1 }
        #expect(await s.ben.texts(in: s.bens).last == "later")
        #expect(await s.words == before + 1)
        await s.stop()
    }

    /// A text behind one that waits for a friend's phone can wait for months.
    @Test func aChatThatWaitsForAFriendHoldsNothing() async throws {
        let s = try await scene(), ben = try #require(await s.ben.engine.own)
        await s.ben.engine.setActive(false)
        await s.server.setDormant(ben.device, true)
        await s.ana.engine.forgetDevicesForTest(of: ben.account)
        _ = await s.ana.send("first", in: s.bens)
        try await eventually("it waits for Ben") {
            await s.count("SELECT count(*) FROM outbox o WHERE \(MessagesEngine.waitsForFriend("o"))") == 1
        }
        _ = await s.ana.send("second", in: s.bens)
        #expect(await s.count("SELECT count(*) FROM outbox WHERE state IN (1, 2)") == 2)
        try await s.isDue()
        try await s.tell()
        try await eventually("told") { await s.told == 1 }
        #expect(await s.count("SELECT count(*) FROM outbox") == 2)
        await s.stop()
    }

    /// One whose members' earlier phones are not known here would have to ask, and a send there would wait
    /// for that answer.
    @Test func aChatThatHasToAskDoesNotCarryIt() async throws {
        let s = try await scene(), anas = try #require(await s.ana.engine.own?.device), chat = s.carlas
        try await s.isDue()
        try await s.ana.engine.store?.write { db in
            let row = try #require(try db.int("SELECT id FROM conversation WHERE server_id = ?", [chat]))
            var change = try #require(try Data.fetchOne(db, sql: "SELECT change FROM membership_change WHERE conversation_id = ?", arguments: [row]))
            let place = try #require(change.range(of: anas.bytes))
            change.replaceSubrange(place, with: ID16.random().bytes)
            try db.execute(sql: "UPDATE membership_change SET change = ? WHERE conversation_id = ?", arguments: [change, row])
            try db.execute(sql: "UPDATE conversation SET last_activity_at = last_activity_at + 1000000 WHERE id = ?", arguments: [row])
        }
        await s.ana.engine.forgetChainForTest(chat)
        let before = await s.words, looks = await s.server.count("devices/history")
        try await s.tell()
        #expect(await s.words == before)
        try await s.restEnds()
        try await s.tell()
        #expect(await s.told == 1)
        #expect(await s.server.ownBundleChats.last?.uuidString == s.bens)
        #expect(await s.server.count("devices/history") == looks)
        await s.stop()
    }

    /// Only a phone it was sealed for counts as told; one that comes back is told then.
    @Test func aPhoneAwayIsToldOnceItIsBack() async throws {
        let s = try await scene(), other = try #require(await s.other.engine.own?.device)
        let third = try await phone(of: s.ana, server: s.server), thirds = try #require(await third.engine.own?.device)
        await third.engine.setActive(false)
        @Sendable func isTold(_ d: ID16) async -> Bool {
            await s.count("SELECT count(*) FROM engine_value WHERE key = 'can.told' AND value LIKE '%\(d.uuidString)%'") == 1
        }
        try await eventually("both are told") { await isTold(thirds) }
        try await s.isDue()
        func look() async throws {
            try await s.restEnds()
            await s.ana.engine.forgetOwnDevicesForTest()
            try await s.tell()
        }
        for d in [other, thirds] { await s.server.setDormant(d, true) }
        let before = await s.words
        try await look()
        #expect(await s.words == before)
        #expect(await s.told == 0)
        await s.server.setDormant(other, false)
        try await look()
        #expect(await isTold(other))
        #expect(await isTold(thirds) == false)
        try await look()
        #expect(await s.words == before + 1)
        await s.server.setDormant(thirds, false)
        try await look()
        #expect(await isTold(thirds))
        #expect(await s.words == before + 2)
        await third.probe.stop()
        await s.stop()
    }

    /// A chat that cannot carry it is not asked twice.
    @Test(arguments: [(403, "not_member"), (409, "membership_stale")]) func anotherChatCarriesIt(_ status: Int, _ code: String) async throws {
        let s = try await scene()
        try await s.isDue()
        await s.server.answerOwnBundles(of: "ana", .refused(status: status, code: code))
        try await s.tell()
        #expect(await s.told == 0)
        await s.server.answerOwnBundles(of: "ana", nil)
        try await s.restEnds()
        try await s.tell()
        #expect(await s.told == 1)
        #expect(Set(await s.server.ownBundleChats.suffix(2)).count == 2)
        await s.stop()
    }

    /// One that comes while the word is on its way is told too.
    @Test func aPhoneThatComesMeanwhileIsToldToo() async throws {
        let s = try await scene()
        try await s.isDue()
        await s.server.answerOwnBundles(of: "ana", .hangs, from: try #require(await s.ana.engine.own?.device))
        let told = Task { try await s.tell() }
        try await eventually("it is on its way") { await s.ana.engine.isWordGoingForTest }
        let third = try await phone(of: s.ana, server: s.server), id = try #require(await third.engine.own?.device).uuidString
        try await eventually("Ana's phone knows of it") { await s.ana.engine.isWordOwedForTest }
        await s.server.answerOwnBundles(of: "ana", nil)
        try await told.value
        try await eventually("told") { await s.count("SELECT count(*) FROM engine_value WHERE key = 'can.told' AND value LIKE '%\(id)%'") == 1 }
        let anas = try #require(await s.ana.engine.own?.device).uuidString
        try await eventually("it heard") { await s.count("SELECT later FROM device_can WHERE device_id = '\(anas)'", on: third) == 1 }
        await third.engine.setActive(false)
        await third.probe.stop()
        await s.stop()
    }

    /// Asked for again while one is on its way, it looks again when that ends: no connect or send has to come.
    @Test func askedForMeanwhileItLooksAgain() async throws {
        let s = try await scene()
        try await s.isDue()
        await s.server.answerOwnBundles(of: "ana", .refusedLate(status: 500, code: "internal"))
        let before = await s.words
        let told = Task { try await s.tell() }
        try await eventually("it is on its way") { await s.words > before }
        let again = Task { await s.ana.engine.tellOwnDevices() }
        try await eventually("it is asked for") { await s.ana.engine.isWordOwedForTest }
        try await s.restEnds()
        await s.server.answerOwnBundles(of: "ana", nil)
        await s.server.endOwnHold()
        try await told.value
        await again.value
        try await eventually("it went") { await s.told == 1 }
        #expect(await s.words == before + 2)
        await s.stop()
    }

    enum Stage: CaseIterable {
        case looks, goes, goesAndIsAskedAgain
    }

    /// Signed out while the word looks at the own devices, or is on its way: nothing goes out for that
    /// account any more, no second try and no next word, and nothing for the one signed in next.
    @Test(arguments: Stage.allCases, [false, true]) func signedOutItSaysNothing(_ stage: Stage, _ isSomebodyElse: Bool) async throws {
        let s = try await scene(), devices = "GET /v1/accounts/\(await s.ana.accountID)/devices"
        @Sendable func sent(_ name: String) async -> Int { await s.server.requests(forAccount: name).filter { $0 == "POST /v1/bundles" }.count }
        try await s.isDue()
        if stage == .looks {
            await s.ana.engine.forgetOwnDevicesForTest()
            await s.server.hold(devices, of: "ana")
        } else {
            await s.server.answerOwnBundles(of: "ana", .refusedLate(status: 409, code: "prekey_stale"))
        }
        let words = await s.words
        let told = Task { try await s.tell() }
        try await eventually("it is on its way") {
            if stage == .looks { return await s.server.waitingCount(devices) == 1 }
            return await s.words > words
        }
        // The sign-out looks at them too, to take this phone from the list.
        await s.server.holdNoMore(devices)
        if stage == .goesAndIsAskedAgain {
            _ = Task { await s.ana.engine.tellOwnDevices() }
            try await eventually("it is asked for") { await s.ana.engine.isWordOwedForTest }
            try await s.restEnds()
        }
        let before = await sent("ana"), ended = await s.ana.engine.wordsEndForTest()
        try await s.ana.engine.signOut()
        if isSomebodyElse {
            try await s.ana.signUp(name: "dana", handle: "dana")
            await s.ana.engine.setActive(true)
            try await eventually("she is connected") { await s.ana.probe.connection == .connected }
        }
        await s.server.release(devices)
        // The one that waits gets its refusal; a second try would be taken, and seen.
        await s.server.answerOwnBundles(of: "ana", nil)
        try await told.value
        await s.ana.engine.tellOwnDevices()
        await ended.value
        #expect(await sent("ana") == before)
        #expect(await sent("dana") == 0)
        if isSomebodyElse { #expect(await s.count("SELECT count(*) FROM engine_value WHERE key IN ('can.told', 'can.rest')") == 0) }
        await s.stop()
    }

    /// Texts that wait for a connect go first.
    @Test func aConnectSendsTheTextsFirst() async throws {
        let s = try await scene()
        await s.ana.engine.setActive(false)
        try await s.isDue()
        await s.server.answerOwnBundles(of: "ana", .hangs)
        await s.server.holdBundles(of: "ana", true)
        _ = await s.ana.send("one", in: s.bens)
        _ = await s.ana.send("two", in: s.carlas)
        try await s.isStill()
        await s.server.holdBundles(of: "ana", false)
        #expect(await s.count("SELECT count(*) FROM outbox WHERE state IN (1, 2)") == 2)
        let before = await s.server.bundlesPosted["ana"]?.count ?? 0, words = await s.words
        await s.ana.engine.setActive(true)
        try await eventually("both have theirs", seconds: 5) {
            let ben = await s.ben.texts(in: s.bens), carla = await s.carla.texts(in: s.carlas)
            return ben.last == "one" && carla.last == "two"
        }
        try await eventually("it follows") { await s.words > words }
        #expect(await s.server.bundlesPosted["ana"]?.dropFirst(before).prefix(2).contains(true) == false)
        await s.server.answerOwnBundles(of: "ana", nil)
        await s.stop()
    }

    /// An answer from a notification has a few seconds.
    @Test func aReplyInTheBackgroundGoesWithoutIt() async throws {
        let s = try await scene()
        await s.ana.engine.setActive(false)
        try await s.isDue()
        await s.server.answerOwnBundles(of: "ana", .hangs)
        let before = await s.words
        let told = Task { await s.ana.engine.tellOwnDevices() }
        try await eventually("it was asked") {
            let isOwed = await s.ana.engine.isWordOwedForTest, isGoing = await s.ana.engine.isWordGoingForTest
            return isOwed || isGoing
        }
        _ = await s.ana.send("reply", in: s.bens)
        #expect(await s.ana.engine.sendDueNow(within: 5))
        try await eventually("Ben has it", seconds: 5) { await s.ben.texts(in: s.bens).last == "reply" }
        #expect(await s.words == before)
        await s.server.answerOwnBundles(of: "ana", nil)
        await told.value
        await s.stop()
    }

    // MARK: Helpers

    /// Ana's two phones, and a chat of hers with Ben and with Carla; nothing is on its way.
    struct Scene: Sendable {
        let server: FakeServer
        let ana: TestDevice, other: TestDevice, ben: TestDevice, carla: TestDevice
        let bens: String, carlas: String

        /// The words for her own phones that left Ana's.
        var words: Int { get async { await server.bundlesPosted["ana"]?.filter(\.self).count ?? 0 } }

        func count(_ sql: String, on d: TestDevice? = nil) async -> Int {
            let store = await (d ?? ana).engine.store
            return ((try? await store?.read { db in try db.int(sql) }) ?? nil).map(Int.init) ?? -1
        }

        /// Whether the server took the word.
        var told: Int { get async { await count("SELECT count(*) FROM engine_value WHERE key = 'can.told'") } }

        /// Ana's phone owes the word again. The other phone stays still, so every word is hers.
        func isDue() async throws {
            await other.engine.setActive(false)
            try await ana.engine.store?.write { db in try db.setEngineValue("can.told", nil) }
        }

        /// No try is on its way that the server could still take.
        func isStill() async throws {
            try await eventually("the outbox is still") { await ana.engine.isOutboxStillForTest }
        }

        func tell() async throws {
            try await isStill()
            await ana.engine.tellOwnDevices()
        }

        func restEnds() async throws {
            try await ana.engine.store?.write { db in
                guard let data = try db.engineValue(MessagesEngine.WordRest.key) else { return }
                var rest = try JSONDecoder().decode(MessagesEngine.WordRest.self, from: data)
                rest.until = 0
                try db.setEngineValue(MessagesEngine.WordRest.key, try JSONEncoder().encode(rest))
            }
        }

        /// A word to the own phones, as the outbox carries it.
        func queue(_ body: Data) async throws {
            let now = await ana.engine.nowMs, chat = bens
            try await ana.engine.store?.write { db in
                let row = try #require(try db.int("SELECT id FROM conversation WHERE server_id = ?", [chat]))
                try MessagesEngine.enqueue(
                    OutboxContent(body: body, envelopeClass: EnvelopeClass.selfCopy.rawValue, audience: .own), kind: .control,
                    clientID: Identifiers.makeClientID(nowMs: now), conversationRow: row, messageID: nil, nowMs: now, in: db
                )
            }
        }

        /// A text to each, and how long until both have it.
        func sendToBoth(_ text: String) async throws -> Duration {
            let start = ContinuousClock.now
            _ = await ana.send(text, in: bens)
            _ = await ana.send(text, in: carlas)
            try await eventually("Ben has \(text)", seconds: 5) { await ben.texts(in: bens).last == text }
            try await eventually("Carla has \(text)", seconds: 5) { await carla.texts(in: carlas).last == text }
            return .now - start
        }

        func stop() async {
            for d in [ana, other, ben, carla] {
                await d.engine.setActive(false)
                await d.probe.stop()
            }
        }
    }

    /// Another phone of Ana's.
    private func phone(of ana: TestDevice, server: FakeServer) async throws -> TestDevice {
        let secrets = InMemorySecretStore(), account = try #require(ID16(uuidString: await ana.accountID))
        try secrets.store(try #require(try ana.secrets.accountKey(account)), account: account)
        let d = await TestDevice.make(transport: server, baseURL: Pair.base, secret: "x", secrets: secrets)
        try await d.engine.signInForDevelopment(name: "ana")
        try await eventually("the other phone is ready") { await d.probe.account.isReady }
        await d.engine.setActive(true)
        return d
    }

    private func scene(folder: URL? = nil) async throws -> Scene {
        let server = FakeServer()
        func phone() async -> TestDevice { await TestDevice.make(transport: server, baseURL: Pair.base, secret: "x") }
        let ana = await TestDevice.make(transport: server, baseURL: Pair.base, secret: "x", directory: folder)
        let ben = await phone(), carla = await phone()
        for (d, name) in [(ana, "ana"), (ben, "ben"), (carla, "carla")] {
            try await d.signUp(name: name, handle: name)
            await d.engine.setActive(true)
        }
        let bens = try await ana.engine.openConversation(withAccount: await ben.accountID)
        let carlas = try await ana.engine.openConversation(withAccount: await carla.accountID)
        let other = try await self.phone(of: ana, server: server)
        let s = Scene(server: server, ana: ana, other: other, ben: ben, carla: carla, bens: bens, carlas: carlas)
        for (d, chat) in [(ben, bens), (carla, carlas)] {
            _ = await ana.send("hello", in: chat)
            try await eventually("it is there") { await d.texts(in: chat) == ["hello"] }
            try await receiptIsIn(for: "hello", from: ana, to: d, in: chat)
        }
        for d in [ana, other] {
            try await eventually("told") { await s.count("SELECT count(*) FROM engine_value WHERE key = 'can.told'", on: d) == 1 }
            try await eventually("nothing on its way") { await s.count("SELECT count(*) FROM outbox", on: d) == 0 }
        }
        return s
    }
}
