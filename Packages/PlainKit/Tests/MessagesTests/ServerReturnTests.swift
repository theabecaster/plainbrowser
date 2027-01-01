import BrowserCore
import Foundation
@testable import Messages
import MessagesCore
import PlainSQLite
import Synchronization
import Testing

/// A send that waits only for want of an answer goes soon once the server is back
/// (docs/messages-storage.md S6.15).
@Suite(.serialized) struct ServerReturnTests {
    enum Sign: String, CaseIterable, Sendable { case answer, stream, front, path }

    @Test(arguments: Sign.allCases) func aWaitingTextGoesWithinASecond(sign: Sign) async throws {
        let phone = try await Phone.make()
        if sign == .stream {
            await phone.server.hold("GET /v1/events", of: "ana")
            await phone.server.dropStreams()
            try await phone.passing("the stream asks again") { await phone.server.waitingCount("GET /v1/events") == 1 }
        }
        await phone.lose()
        _ = await phone.ana.send("lost", in: phone.conversation)
        let before = try await phone.failedTries(6)
        #expect(before.next - phone.now == 30_000)
        let posted = await phone.posts
        switch sign {
        // The outage goes on for the last three, so nothing but the sign itself is seen.
        case .answer:
            await phone.find()
            try await phone.small()
        case .stream: await phone.server.release("GET /v1/events")
        case .front: await phone.ana.engine.setActive(true)
        case .path: phone.path.withLock { _ = $0?.yield() }
        }
        let next = try await phone.nextTry(movedFrom: before.next)
        print("MEASURE \(sign.rawValue): \(next - phone.now) ms from the sign to the try, \(before.next - phone.now) ms left of the wait")
        #expect(next - phone.now == 500)
        #expect(await phone.posts == posted)
        try await phone.pass(0.5)
        try await eventually("the try") { await phone.posts == posted + 1 }
        await phone.stop()
    }

    /// The network came back while a try was still lost on the old connection.
    @Test func aTryUnderWayIsFollowedSoon() async throws {
        let phone = try await Phone.make()
        await phone.lose()
        _ = await phone.ana.send("lost", in: phone.conversation)
        let row = try await phone.failedTries(5)
        await phone.server.hold("POST /v1/bundles", of: "ana")
        try await phone.pass(to: row.next)
        try await eventually("under way") { await phone.server.waitingCount("POST /v1/bundles") == 1 }
        try await phone.pass(10)
        await phone.returned()
        #expect(await phone.server.waitingCount("POST /v1/bundles") == 1)
        try await phone.pass(10)
        await phone.server.release("POST /v1/bundles")
        let after = try await phone.failedTries(6)
        #expect(after.next - phone.now == 500)
        await phone.stop()
    }

    /// Plain ended between two tries: why the text waits is stored with it.
    @Test func aTextStillWaitingAtTheNextLaunchGoesSoon() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-server-return-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let phone = try await Phone.make(directory: directory)
        await phone.lose()
        let id = await phone.ana.send("lost", in: phone.conversation)
        let row = try await phone.failedTries(6)
        let again = try await phone.relaunched(directory)
        #expect(await again.waiting().map(\.next) == [row.next])
        await again.ana.engine.setActive(true)
        #expect(try await again.nextTry(movedFrom: row.next) - again.now == 500)
        await again.find()
        let posted = await again.posts
        try await again.pass(0.5)
        try await eventually("sent") { await again.waiting().isEmpty }
        #expect(await again.posts == posted + 1)
        #expect(await again.server.postedBundleClientIDs.last?.uuidString == id)
        await again.stop()
    }

    @Test(arguments: [0, 0.25, 0.999]) func theTryIsAtARandomMoment(random: Double) async throws {
        let phone = try await Phone.make()
        await phone.lose()
        _ = await phone.ana.send("lost", in: phone.conversation)
        _ = try await phone.failedTries(6)
        phone.random.withLock { $0 = random }
        await phone.returned()
        #expect(await phone.waiting().first.map { $0.next - phone.now } == Int64(random * 1000))
        await phone.stop()
    }

    struct Asked: Sendable { let status: Int, code: String, retryAfter: Double?, wait: Int64 }
    /// Each after tries with no answer, whose mark must not outlive them.
    @Test(arguments: [
        Asked(status: 429, code: "rate_limited", retryAfter: 40, wait: 40_000),
        Asked(status: 503, code: "unavailable", retryAfter: nil, wait: 30_000),
        Asked(status: 400, code: "clock_ahead", retryAfter: nil, wait: 60_000),
    ]) func aWaitTheServerCausedStays(asked: Asked) async throws {
        let phone = try await Phone.make()
        await phone.lose()
        _ = await phone.ana.send("wait", in: phone.conversation)
        let row = try await phone.failedTries(5)
        #expect(row.error == "no_network")
        await phone.find()
        await phone.server.refuse("POST /v1/bundles", times: 1, status: asked.status, code: asked.code, retryAfter: asked.retryAfter)
        try await phone.pass(to: row.next)
        let refused = try await phone.failedTries(6)
        #expect(refused.next - phone.now == asked.wait)
        #expect(refused.error == nil)
        await phone.returned()
        #expect(await phone.waiting().map(\.next) == [refused.next])
        await phone.stop()
    }

    /// Held for an accept, waiting for a prekey, or a countdown answer: each has its own rule.
    @Test(arguments: ["state = 0", "last_error = 'prekey_wait'", "last_error = 'request_pending'", "countdown_action_lc = 1"])
    func otherWaitsStay(kind: String) async throws {
        let phone = try await Phone.make()
        await phone.lose()
        _ = await phone.ana.send("wait", in: phone.conversation)
        let row = try await phone.failedTries(6)
        let store = try #require(await phone.ana.engine.store)
        try await store.write { db in try db.execute(sql: "UPDATE outbox SET \(kind)") }
        await phone.returned()
        #expect(await phone.waiting().map(\.next) == [row.next])
        await phone.stop()
    }

    @Test func theOrderHoldsWithOneTryAtATime() async throws {
        let phone = try await Phone.make()
        await phone.lose()
        let ids = [
            await phone.ana.send("one", in: phone.conversation), await phone.ana.send("two", in: phone.conversation),
            await phone.ana.send("three", in: phone.conversation),
        ]
        _ = try await phone.failedTries(6)
        await phone.find()
        let posted = await phone.posts
        await phone.server.hold("POST /v1/bundles", of: "ana")
        await phone.returned()
        try await phone.pass(1)
        for n in 1...3 {
            try await eventually("try \(n)") { await phone.posts == posted + n }
            await phone.returned()
            #expect(await phone.server.waitingCount("POST /v1/bundles") == 1)
            await phone.server.releaseOne("POST /v1/bundles")
        }
        try await eventually("all sent") { await phone.waiting().isEmpty }
        #expect(await phone.server.postedBundleClientIDs.suffix(3).map(\.uuidString) == ids)
        await phone.stop()
    }

    /// Five minutes of a path that comes and goes every 5 s. `lost`: how long each try takes to
    /// fail; 0: at once, 20: the request's own limit.
    @Test(arguments: [0.0, 20]) func aLinkThatComesAndGoesAddsOneTryInThirtySeconds(lost: Double) async throws {
        let quiet = try await Self.tries(in: 300, lost: lost, every: nil) { _ in }
        let flapping = try await Self.tries(in: 300, lost: lost, every: 5) { await $0.returned() }
        print("MEASURE flapping, a try lost after \(Int(lost)) s: \(quiet) tries in 300 s without a sign, \(flapping) with one each 5 s")
        #expect(flapping >= quiet)
        #expect(flapping <= quiet + Int(300 / FixedChoices.messagesOutboxReturnGap))
    }

    /// A body too large for the link, as at 5 kbit/s: small requests are answered during each lost
    /// try and after it.
    @Test func smallAnswersNeverHurryALargeSend() async throws {
        let quiet = try await Self.tries(in: 300, lost: 20, every: nil) { _ in }
        let answered = try await Self.tries(in: 300, lost: 20, every: 5) { try await $0.smallAndSettled() }
        print("MEASURE small requests answered, bundles lost: \(quiet) tries in 300 s without them, \(answered) with one each 5 s")
        #expect(answered == quiet)
    }

    /// Each answer is a return here: the one after a try that heard nothing.
    @Test func answersBetweenLostTriesAreBoundedToo() async throws {
        let quiet = try await Self.tries(in: 300, lost: 20, every: nil) { _ in }
        let answered = try await Self.tries(in: 300, lost: 20, every: 25) { try await $0.smallAndSettled() }
        print("MEASURE one answer each 25 s, bundles lost: \(quiet) tries in 300 s without them, \(answered) with")
        #expect(answered <= quiet + Int(300 / FixedChoices.messagesOutboxReturnGap))
    }

    @Test func aGoodLinkMakesNoRequestMore() async throws {
        let phone = try await Phone.make()
        let start = await phone.server.requests.count
        for text in ["one", "two", "three"] {
            _ = await phone.ana.send(text, in: phone.conversation)
            try await eventually("sent") { await phone.waiting().isEmpty }
            await phone.returned()
        }
        let asked = await phone.server.requests.dropFirst(start)
        let bundles = asked.filter { $0 == "POST /v1/bundles" }.count
        let kinds = Dictionary(grouping: asked, by: \.self).mapValues(\.count).sorted { $0.key < $1.key }
        print("MEASURE good link, 3 texts: \(kinds.map { "\($0.value) x \($0.key)" }.joined(separator: ", "))")
        #expect(bundles == 3)
        await phone.stop()
    }

    /// The bundle requests in `seconds` while every one of them is lost and `sign` comes each
    /// `every` seconds.
    private static func tries(
        in seconds: Double, lost: Double, every: Double?, afterEachTry: Bool = false, sign: @Sendable (Phone) async throws -> Void
    ) async throws -> Int {
        let phone = try await Phone.make()
        await phone.server.fail("/v1/bundles", times: 1_000_000, of: "ana")
        if lost > 0 { await phone.server.hold("POST /v1/bundles", of: "ana") }
        let posted = await phone.posts
        _ = await phone.ana.send("lost", in: phone.conversation)
        let end = phone.now + Int64(seconds * 1000)
        var nextSign = every.map { phone.now + Int64($0 * 1000) } ?? .max
        var failed: Int64 = 0
        var fails: Int64?
        while phone.now < end {
            if lost > 0, fails == nil, await phone.waiting().first.map({ $0.next <= phone.now }) == true {
                try await eventually("a try under way") { await phone.server.waitingCount("POST /v1/bundles") == 1 }
                fails = phone.now + Int64(lost * 1000)
            } else if lost == 0 {
                try await eventually("the due try failed") { await phone.waiting().first.map { $0.next > phone.now } == true }
            }
            let next = await phone.waiting().first?.next ?? .max
            try await phone.pass(to: min(fails ?? next, nextSign, end))
            if let at = fails, at <= phone.now {
                failed = await phone.waiting().first?.attempts ?? 0
                await phone.server.releaseOne("POST /v1/bundles")
                try await eventually("the try failed") { [failed] in await phone.waiting().first.map { $0.attempts > failed } == true }
                fails = nil
                if afterEachTry { try await sign(phone) }
            }
            if nextSign <= phone.now {
                try await sign(phone)
                nextSign += Int64((every ?? 0) * 1000)
            }
        }
        let count = await phone.posts - posted
        await phone.stop()
        return count
    }

    /// The worst a link with small answers allows: one comes right after each lost try, and none
    /// during it.
    @Test func anAnswerAfterEachLostTryIsBounded() async throws {
        let quiet = try await Self.tries(in: 590, lost: 20, every: nil) { _ in }
        let answered = try await Self.tries(in: 590, lost: 20, every: nil, afterEachTry: true) { try await $0.smallAndSettled() }
        print("MEASURE one answer right after each lost try: \(quiet) tries in 590 s without them, \(answered) with")
        #expect(answered <= quiet + Int(590 / FixedChoices.messagesOutboxReturnGap))
    }

    /// Sealing asks for the members' devices first: that answer says nothing about the bundle, which
    /// is lost after it.
    @Test func anAnswerWhileSealingDoesNotHideALostBundle() async throws {
        let phone = try await Phone.make()
        phone.random.withLock { $0 = 0.1 }
        await phone.server.fail("/v1/bundles", times: 1_000_000, of: "ana")
        await phone.ana.engine.forgetDevicesForTest()
        let asked = await phone.server.count("/devices")
        _ = await phone.ana.send("lost", in: phone.conversation)
        let row = try await phone.failedTries(1)
        #expect(await phone.server.count("/devices") > asked)
        #expect(row.next - phone.now == 500)
        try await phone.small()
        #expect(try await phone.nextTry(movedFrom: row.next) - phone.now == 100)
        await phone.stop()
    }

    /// The answer lands between the lost try and the write of its wait. On disk, as on a phone:
    /// there a read does not wait for the write.
    @Test func aReturnWhileTheWaitIsStoredCounts() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-server-return-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let phone = try await Phone.make(directory: directory)
        phone.random.withLock { $0 = 0.1 }
        await phone.server.fail("/v1/bundles", times: 1_000_000, of: "ana")
        await phone.server.hold("POST /v1/bundles", of: "ana")
        _ = await phone.ana.send("lost", in: phone.conversation)
        try await eventually("under way") { await phone.server.waitingCount("POST /v1/bundles") == 1 }
        let store = try #require(await phone.ana.engine.store)
        let busy = Flag(), free = DispatchSemaphore(value: 0)
        defer { free.signal() }
        let writing = Task {
            try await store.write { _ in
                busy.set()
                free.wait()
            }
        }
        try await eventually("the store is busy") { busy.isSet }
        await phone.server.release("POST /v1/bundles")
        try await eventually("the try is lost") { phone.reach.isLost }
        let small = Task { try await phone.small() }
        try await eventually("answered") { !phone.reach.isLost }
        #expect(await phone.waiting().first?.attempts == 0)
        await phone.ana.engine.serverReturned()
        free.signal()
        try await writing.value
        try await small.value
        _ = try await phone.failedTries(1)
        try await eventually("the wait is cut short") { await phone.waiting().first.map { $0.next - phone.now } == 100 }
        await phone.stop()
    }

    @Test func onlySignedInAnswersCount() async throws {
        let phone = try await Phone.make()
        await phone.lose()
        _ = await phone.ana.send("lost", in: phone.conversation)
        _ = try await phone.failedTries(6)
        let before = await phone.server.requests.count
        _ = try? await phone.ana.engine.api.send(phone.ana.engine.api.request("GET", "/v1/handles/ben", token: nil))
        #expect(await phone.server.requests.count == before + 1)
        #expect(phone.reach.isLost)
        await phone.find()
        try await phone.small()
        #expect(!phone.reach.isLost)
        await phone.stop()
    }

    /// An account signed out while its request was under way: the answer is none of the next one's.
    @Test func anAnswerToAnotherSessionDoesNotCount() async throws {
        let phone = try await Phone.make()
        await phone.lose()
        _ = await phone.ana.send("lost", in: phone.conversation)
        let row = try await phone.failedTries(6)
        await phone.find()
        let before = await phone.server.requests.count
        _ = try? await phone.ana.engine.api.send(phone.ana.engine.api.request("GET", "/v1/handles/ben", token: "earlier"))
        #expect(await phone.server.requests.count == before + 1)
        #expect(phone.reach.isLost)
        #expect(await phone.waiting().map(\.next) == [row.next])
        await phone.stop()
    }

    @Test func theStreamStaysUpAfterAQuickReturn() async throws {
        let phone = try await Phone.make()
        try await phone.leavesAndReturns()
        #expect(await phone.ana.engine.hasStream)
        #expect(await phone.server.count("/typing") == 2)
        // Away for longer, it ends.
        await phone.ana.engine.setActive(false)
        #expect(await !phone.ana.engine.hasStream)
        await phone.stop()
    }

    @Test func thePathIsWatchedAfterAQuickReturn() async throws {
        let phone = try await Phone.make()
        try await phone.leavesAndReturns()
        #expect(await phone.ana.engine.watchesPath)
        try await eventually("the watch runs") { phone.path.withLock { $0 != nil } }
        await phone.stop()
    }

    /// The path is watched only while Plain is in front.
    @Test func thePathIsNotWatchedInTheBackground() async throws {
        let phone = try await Phone.make()
        await phone.lose()
        _ = await phone.ana.send("lost", in: phone.conversation)
        let row = try await phone.failedTries(6)
        await phone.ana.engine.setActive(false)
        try await eventually("no longer watched") { phone.path.withLock { $0 == nil } }
        #expect(await phone.waiting().map(\.next) == [row.next])
        // The outbox goes on by its own waits, for a send that ends on background time.
        let posted = await phone.posts
        try await phone.pass(to: row.next)
        try await eventually("the next try") { await phone.posts == posted + 1 }
        await phone.ana.engine.setActive(true)
        try await eventually("watched again") { phone.path.withLock { $0 != nil } }
        await phone.stop()
    }

    /// The first try arrives after the second, which went early and was refused.
    @Test func aTextTriedEarlyIsSettledByItsFirstCopy() async throws {
        let phone = try await Phone.make(benIsOpen: true)
        phone.random.withLock { $0 = 0.1 }
        try await eventually("Ben has hi") { await phone.ben.texts(in: phone.conversation) == ["hi"] }
        await phone.server.deferNextRequest("/v1/bundles", of: "ana")
        let id = await phone.ana.send("late", in: phone.conversation)
        let row = try await phone.failedTries(1)
        await phone.server.hold("POST /v1/bundles", of: "ana")
        try await phone.small()
        #expect(try await phone.nextTry(movedFrom: row.next) - phone.now == 100)
        try await phone.pass(0.1)
        try await eventually("the second try") { await phone.server.waitingCount("POST /v1/bundles") == 1 }
        try await phone.ana.engine.unsend(messageID: id, conversationID: phone.conversation)
        await phone.server.refuse("/v1/bundles", times: 1, status: 409, code: "prekey_stale", forAccount: "ana")
        await phone.server.release("POST /v1/bundles")
        try await eventually("gone here") { await phone.ana.texts(in: phone.conversation) == ["hi"] }
        #expect(await phone.ben.texts(in: phone.conversation) == ["hi"])
        await phone.server.commitDeferred()
        try await eventually("unsent on Ben's") { await phone.ben.texts(in: phone.conversation) == ["hi", "<unsent>"] }
        #expect(await phone.ana.texts(in: phone.conversation) == ["hi"])
        await phone.ben.engine.setActive(false)
        await phone.stop()
    }

    /// The old connection stays dead after the link is back: the try that goes early has a new one.
    @Test func theEarlyTryUsesANewConnection() async throws {
        let link = SessionLink()
        let phone = try await Phone.make(link: link)
        #expect(link.bundles == [1])
        link.isDown = true
        _ = await phone.ana.send("lost", in: phone.conversation)
        let row = try await phone.failedTries(6)
        #expect(row.next - phone.now == 30_000)
        link.dead = 1
        link.isDown = false
        await phone.returned()
        #expect(try await phone.nextTry(movedFrom: row.next) - phone.now == 500)
        try await phone.pass(0.5)
        try await eventually("sent") { await phone.waiting().isEmpty }
        #expect(link.bundles == [1, 1, 2, 2, 2, 2, 2, 2])
        #expect(link.sessions == 2)
        await phone.stop()
    }

    @Test func whatCountsAsAReturn() {
        let wifi = NetworkRoute(isUsable: true, interface: "en0")
        let cellular = NetworkRoute(isUsable: true, interface: "pdp_ip0")
        let none = NetworkRoute(isUsable: false, interface: nil)
        #expect(!wifi.isReturn(from: nil))
        #expect(!wifi.isReturn(from: wifi))
        #expect(!none.isReturn(from: wifi))
        #expect(wifi.isReturn(from: none))
        #expect(cellular.isReturn(from: wifi))
    }

    @Test func anAnswerCountsOnlyAfterATryThatHeardNothing() {
        let reach = ServerReach()
        reach.token = "ana"
        var asked = URLRequest(url: Pair.base)
        asked.setValue("Bearer ana", forHTTPHeaderField: "Authorization")
        #expect(!reach.answered(asked))
        let first = reach.mark
        #expect(!reach.answered(asked))
        #expect(!reach.noAnswer(since: first))
        #expect(!reach.answered(asked))
        let second = reach.mark
        #expect(!reach.noAnswer(since: second))
        // The next try is under way when the first answer comes.
        let third = reach.mark
        #expect(reach.answered(asked))
        #expect(!reach.answered(asked))
        #expect(reach.noAnswer(since: third))
    }
}

/// A settings pass the link or the server failed goes again by itself (docs/messages-account-data.md
/// §3, "Live").
@Suite(.serialized) struct SettingsReturnTests {
    private static let path = "/v1/account/settings"

    /// The stream stays up and nothing else is asked.
    @Test(arguments: ["GET", "PUT"]) func aFailedRequestGoesAgainByItself(method: String) async throws {
        let phone = try await Phone.make()
        await phone.server.fail("\(method) \(Self.path)", times: 1, of: "ana")
        await phone.ana.engine.setPinned(true, conversationID: phone.conversation)
        let at = try await phone.settingsRetry()
        #expect(at - phone.now == 30_500)
        #expect(await phone.ana.engine.pendingSettings().count == 1)
        let asked = await phone.reads
        try await phone.passSettings(to: at - 1)
        #expect(await phone.reads == asked)
        try await phone.passSettings(to: at)
        try await eventually("written") { await phone.ana.engine.pendingSettings().isEmpty }
        try await eventually("nothing owed") { await phone.ana.engine.settingsRetryAt == nil }
        #expect(await phone.reads == asked + 1)
        await phone.stop()
    }

    @Test func aSignThatTheServerIsBackBringsItForwardOnceInThirtySeconds() async throws {
        let phone = try await Phone.make()
        await phone.lose()
        #expect(await !phone.ana.engine.syncSettings())
        #expect(try await phone.settingsRetry() - phone.now == 30_500)
        let asked = await phone.reads
        await phone.returned()
        let first = try await phone.settingsRetry()
        #expect(first - phone.now == 500)
        // More signs are the same one try.
        await phone.returned()
        #expect(try await phone.settingsRetry() == first)
        try await phone.passSettings(to: first)
        try await eventually("the early try failed") { let at = await phone.ana.engine.settingsRetryAt ?? 0; return await phone.reads == asked + 1 && at > first }
        await phone.returned()
        #expect(try await phone.settingsRetry() == first + 30_500)
        try await phone.passSettings(to: first + 30_500)
        try await eventually("the next") { let at = await phone.ana.engine.settingsRetryAt ?? 0; return await phone.reads == asked + 2 && at > first + 30_500 }
        // An answer to anything else, with nothing in the outbox.
        await phone.find()
        phone.time.pass(31)
        try await phone.small()
        try await eventually("brought forward") { await phone.ana.engine.settingsRetryAt == phone.now + 500 }
        try await phone.passSettings(to: phone.now + 500)
        try await eventually("read") { await phone.ana.engine.settingsAreSettled }
        #expect(await phone.reads == asked + 3)
        await phone.stop()
    }

    /// The server came back while the try was still lost on the old connection.
    @Test func aPassUnderWayIsFollowedSoon() async throws {
        let phone = try await Phone.make()
        await phone.lose()
        await phone.server.hold("GET \(Self.path)", of: "ana")
        let pass = Task { await phone.ana.engine.syncSettings() }
        try await eventually("under way") { await phone.server.waitingCount("GET \(Self.path)") == 1 }
        await phone.returned()
        #expect(await phone.ana.engine.settingsRetryAt == nil)
        await phone.server.release("GET \(Self.path)")
        #expect(await !pass.value)
        #expect(try await phone.settingsRetry() - phone.now == 500)
        await phone.stop()
    }

    /// Everything else is answered: that never makes a fast loop, and it goes through in the end.
    @Test func answersToOthersMakeNoFastLoop() async throws {
        let phone = try await Phone.make()
        await phone.server.fail(Self.path, times: 1_000_000, of: "ana")
        await phone.ana.engine.setPinned(true, conversationID: phone.conversation)
        let start = phone.now, asked = await phone.reads
        var at = try await phone.settingsRetry()
        for wait in [30_500, 60_500, 120_500, 240_500, 480_500, 480_500] as [Int64] {
            #expect(at - phone.now <= wait)
            // An answer now is a return only the first time after a try that heard nothing.
            try await phone.smallAndSettled()
            at = try await phone.settingsRetry()
            let due = at
            try await phone.passSettings(to: due)
            try await eventually("failed again") { await phone.ana.engine.settingsRetryAt.map { $0 > due } == true }
            at = try await phone.settingsRetry()
        }
        let tries = await phone.reads - asked, seconds = Double(phone.now - start) / 1000
        print("MEASURE settings lost, others answered: \(tries) tries in \(Int(seconds)) s")
        // The change's own try, one brought forward at once, then one in each gap.
        #expect(tries <= 2 + Int(seconds / FixedChoices.messagesOutboxReturnGap))
        await phone.server.fail(Self.path, times: 0, of: "ana")
        try await phone.passSettings(to: at)
        try await eventually("written") { await phone.ana.engine.pendingSettings().isEmpty }
        await phone.stop()
    }

    struct Refused: Sendable { let status: Int, code: String, retryAfter: Double?, wait: Int64? }
    @Test(arguments: [
        Refused(status: 503, code: "unavailable", retryAfter: nil, wait: 30_500),
        Refused(status: 429, code: "rate_limited", retryAfter: 90, wait: 90_500),
        Refused(status: 400, code: "malformed", retryAfter: nil, wait: nil),
    ]) func theServersOwnAnswerKeepsItsTime(refused: Refused) async throws {
        let phone = try await Phone.make()
        await phone.server.refuse(Self.path, times: 1, status: refused.status, code: refused.code, retryAfter: refused.retryAfter)
        #expect(await !phone.ana.engine.syncSettings())
        await phone.returned()
        #expect(await phone.ana.engine.settingsRetryAt == refused.wait.map { phone.now + $0 })
        await phone.stop()
    }

    @Test(arguments: [false, true]) func nothingWaitsInTheBackgroundOrSignedOut(signsOut: Bool) async throws {
        let phone = try await Phone.make()
        await phone.lose()
        #expect(await !phone.ana.engine.syncSettings())
        _ = try await phone.settingsRetry()
        await phone.find()
        #expect(try await phone.ana.engine.leavingEndsTheRetry(signsOut: signsOut))
        if !signsOut {
            // Nor after a pass that fails there.
            await phone.lose()
            #expect(await !phone.ana.engine.syncSettings())
            #expect(await phone.ana.engine.settingsRetryAt == nil)
        }
        await phone.stop()
    }

    /// Plain ended while the change waited.
    @Test func aChangeWhoseWriteFailedOutlivesARelaunch() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-settings-return-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let phone = try await Phone.make(directory: directory)
        await phone.lose()
        let written = await phone.server.count("PUT \(Self.path)")
        await phone.ana.engine.setPinned(true, conversationID: phone.conversation)
        _ = try await phone.settingsRetry()
        let again = try await phone.relaunched(directory)
        #expect(await again.ana.engine.pendingSettings().count == 1)
        await again.ana.engine.setActive(true)
        let at = try await again.settingsRetry()
        #expect(await again.ana.engine.pendingSettings().count == 1)
        await again.find()
        try await again.passSettings(to: at)
        try await eventually("written") { await again.ana.engine.pendingSettings().isEmpty }
        #expect(await again.server.count("PUT \(Self.path)") > written)
        await again.stop()
    }

    /// A new phone hurries only until its first good read.
    @Test func aNewPhonesFirstReadGoesAgainSoon() async throws {
        let phone = try await Phone.make()
        // The return after an activation would try after 0.9 s.
        phone.random.withLock { $0 = 0.9 }
        let new = try await phone.newPhoneWithoutSettings()
        let first = try #require(await new.engine.settingsRetryAt)
        #expect(first - phone.now == 500)
        let asked = await phone.reads
        try await phone.passSettings(of: new, to: first)
        try await eventually("the second failed") { let at = await new.engine.settingsRetryAt ?? 0; return at > first }
        #expect(await new.engine.settingsRetryAt == first + 1000)
        await phone.find()
        try await phone.passSettings(of: new, to: first + 1000)
        try await eventually("read") { await new.engine.settingsAreSettled }
        #expect(await phone.reads == asked + 2)
        await phone.server.fail(Self.path, times: 1, of: "ana")
        #expect(await !new.engine.syncSettings())
        #expect(await new.engine.settingsRetryAt == phone.now + 30_900)
        // The next sign-in on the same store has read nothing yet.
        await new.engine.signInAnewForTest()
        await phone.server.fail(Self.path, times: 1, of: "ana")
        #expect(await !new.engine.syncSettings())
        #expect(await new.engine.settingsRetryAt == phone.now + 500)
        await phone.stop(new)
    }

    @Test func theShortWaitsEnd() async throws {
        let phone = try await Phone.make()
        phone.random.withLock { $0 = 0.9 }
        let new = try await phone.newPhoneWithoutSettings()
        for wait in [1000, 2000, 5000, 15_000, 30_900, 60_900] as [Int64] {
            let due = try #require(await new.engine.settingsRetryAt)
            try await phone.passSettings(of: new, to: due)
            try await eventually("failed again") { let at = await new.engine.settingsRetryAt ?? 0; return at > due }
            #expect(await new.engine.settingsRetryAt == due + wait)
        }
        await phone.stop(new)
    }

    @Test func aFailedWriteAfterAGoodReadWaitsAsUsual() async throws {
        let phone = try await Phone.make()
        await phone.ana.engine.signInAnewForTest()
        await phone.server.fail("PUT \(Self.path)", times: 1, of: "ana")
        await phone.ana.engine.setPinned(true, conversationID: phone.conversation)
        #expect(try await phone.settingsRetry() - phone.now == 30_500)
        await phone.stop()
    }

    @Test func aReturnIsNeverASecondTryBesideTheFirstReads() async throws {
        let phone = try await Phone.make()
        let new = try await phone.newPhoneWithoutSettings()
        for wait in [1000, 2000, 5000] as [Int64] {
            let due = try #require(await new.engine.settingsRetryAt)
            try await phone.passSettings(of: new, to: due)
            try await eventually("failed again") { let at = await new.engine.settingsRetryAt ?? 0; return at > due }
            #expect(await new.engine.settingsRetryAt == due + wait)
        }
        let asked = await phone.reads
        await new.engine.serverMayBeBack()
        await new.engine.serverMayBeBack()
        let early = phone.now + 500
        #expect(await new.engine.settingsRetryAt == early)
        try await phone.passSettings(of: new, to: early)
        try await eventually("failed again") { let at = await new.engine.settingsRetryAt ?? 0; return at > early }
        #expect(await phone.reads == asked + 1)
        // Inside the gap a return changes nothing.
        await new.engine.serverMayBeBack()
        #expect(await new.engine.settingsRetryAt == early + 15_000)
        await phone.stop(new)
    }

    /// Version 2: a newer Plain's. Version 1: sealed under no key of this account.
    @Test(arguments: [UInt8(1), 2]) func aRecordNobodyHereCanReadIsAnAnswer(version: UInt8) async throws {
        let phone = try await Phone.make()
        await phone.server.writeSettings("ana", Data([version]) + Data(repeating: 7, count: 1100))
        let new = try await phone.secondPhone()
        try await phone.settle(new)
        #expect(await new.engine.settingsRetryAt == nil)
        await phone.server.fail(Self.path, times: 1, of: "ana")
        #expect(await !new.engine.syncSettings())
        #expect(await new.engine.settingsRetryAt == phone.now + 30_500)
        await phone.stop(new)
    }

    struct FirstRefused: Sendable { let status: Int, code: String, retryAfter: Double?, wait: Int64? }
    @Test(arguments: [
        FirstRefused(status: 503, code: "unavailable", retryAfter: 40, wait: 40_500),
        FirstRefused(status: 429, code: "rate_limited", retryAfter: 90, wait: 90_500),
        FirstRefused(status: 503, code: "unavailable", retryAfter: nil, wait: 30_500),
        FirstRefused(status: 400, code: "malformed", retryAfter: nil, wait: nil),
    ]) func theServersAnswerToAFirstReadKeepsItsTime(refused: FirstRefused) async throws {
        let phone = try await Phone.make()
        let new = try await phone.newPhoneWithoutSettings()
        await phone.find()
        await phone.server.refuse(Self.path, times: 1, status: refused.status, code: refused.code, retryAfter: refused.retryAfter)
        #expect(await !new.engine.syncSettings())
        #expect(await new.engine.settingsRetryAt == refused.wait.map { phone.now + $0 })
        await phone.stop(new)
    }

    @Test func theFirstReadIsRememberedOverARelaunch() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-settings-return-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let phone = try await Phone.make(directory: directory)
        phone.random.withLock { $0 = 0.9 }
        await phone.server.fail(Self.path, times: 1_000_000, of: "ana")
        let again = try await phone.relaunched(directory)
        await again.ana.engine.setActive(true)
        // The return after an activation, or the usual wait; the first short wait is 0.5 s.
        #expect(try await again.settingsRetry() - again.now >= 900)
        await again.stop()
    }

    /// A change made on one phone reaches another whose read of it failed, its stream up all the while.
    @Test func theOtherPhoneFollowsAfterAFailedRead() async throws {
        let phone = try await Phone.make()
        phone.time.release()
        let other = try await phone.secondPhone()
        try await eventually("it has the chat") { await other.probe.conversations.contains { $0.id == phone.conversation } }
        try await phone.settle(other)
        phone.time.hold()
        let streams = await phone.server.count("GET /v1/events")
        await phone.server.hold("PUT \(Self.path)", of: "ana")
        await phone.ana.engine.setPinned(true, conversationID: phone.conversation)
        try await eventually("the write is under way") { await phone.server.waitingCount("PUT \(Self.path)") == 1 }
        await phone.server.fail("GET \(Self.path)", times: 1, of: "ana")
        await phone.server.release("PUT \(Self.path)")
        try await eventually("its read failed") { await other.engine.settingsRetryAt != nil }
        let at = try #require(await other.engine.settingsRetryAt)
        #expect(at - phone.now == 30_500)
        try await eventually("its wait runs") { phone.time.waits(until: at) }
        phone.time.pass(to: at)
        try await eventually("pinned there") { await other.probe.conversations.first { $0.id == phone.conversation }?.isPinned == true }
        #expect(await phone.server.count("GET /v1/events") == streams)
        await other.engine.setActive(false)
        await other.probe.stop()
        await phone.stop()
    }

    @Test func aGoodLinkAsksOnceForEachPass() async throws {
        let phone = try await Phone.make()
        let start = await phone.server.requests.count
        #expect(await phone.ana.engine.syncSettings())
        await phone.returned()
        #expect(await phone.ana.engine.settingsRetryAt == nil)
        phone.time.pass(1000)
        try await phone.small()
        #expect(await phone.server.requests.dropFirst(start).filter { $0.contains(Self.path) } == ["GET \(Self.path)"])
        await phone.stop()
    }
}

/// Ana's phone on a clock the test moves; Ben's is closed.
private struct Phone: Sendable {
    let server: FakeServer
    let ana: TestDevice
    let ben: TestDevice
    let conversation: String
    let time: HandTime
    let random: SharedValue<Double>
    /// The engine's watch of the network path; nil while it watches none.
    let path: SharedValue<AsyncStream<Void>.Continuation?>

    private static func device(
        _ server: FakeServer, _ time: HandTime, _ random: SharedValue<Double>, secrets: InMemorySecretStore = InMemorySecretStore(), directory: URL?,
        link: SessionLink? = nil
    ) async -> (device: TestDevice, path: SharedValue<AsyncStream<Void>.Continuation?>) {
        let path = SharedValue<AsyncStream<Void>.Continuation?>(nil)
        link?.server = server
        let device = await TestDevice.make(
            transport: link ?? server, baseURL: Pair.base, secret: "x", secrets: secrets, directory: directory, sleep: { await time.wait($0) },
            now: { time.clock.now },
            configure: {
                $0.random = { random.withLock { $0 } }
                $0.networkReturns = {
                    AsyncStream { continuation in
                        path.withLock { $0 = continuation }
                        continuation.onTermination = { _ in path.withLock { $0 = nil } }
                    }
                }
            }
        )
        return (device, path)
    }

    /// Ana's phone after Plain ended and was opened again, not active yet.
    func relaunched(_ directory: URL) async throws -> Phone {
        try await ana.engine.closeForTest()
        await ana.probe.stop()
        let (back, path) = await Self.device(server, time, random, secrets: ana.secrets, directory: directory)
        try await eventually("Ana is back") { await back.probe.account.isReady }
        return Phone(server: server, ana: back, ben: ben, conversation: conversation, time: time, random: random, path: path)
    }

    static func make(directory: URL? = nil, link: SessionLink? = nil, benIsOpen: Bool = false) async throws -> Phone {
        let server = FakeServer(), time = HandTime(), random = SharedValue(0.5)
        let (ana, path) = await device(server, time, random, directory: directory, link: link)
        let (ben, _) = await device(server, time, random, directory: nil)
        try await ana.signUp(name: "ana", handle: "ana")
        try await ben.signUp(name: "ben", handle: "ben")
        if benIsOpen { await ben.engine.setActive(true) } else { try await ben.engine.closeForTest() }
        await ana.engine.setActive(true)
        try await eventually("Ana's stream") { await ana.probe.connection == .connected }
        let friend = try await ana.engine.lookUp(handle: "ben")
        let conversation = try await ana.engine.openConversation(withAccount: friend.id)
        let phone = Phone(server: server, ana: ana, ben: ben, conversation: conversation, time: time, random: random, path: path)
        // The profile goes with the first message; nothing else is left to send.
        _ = await ana.send("hi", in: conversation)
        try await eventually("hi is sent") { await ana.item("hi", in: conversation)?.delivery ?? .sending >= .sent }
        try await eventually("nothing waits") { await phone.waiting().isEmpty }
        try await phone.settle(ana)
        time.hold()
        return phone
    }

    /// Everything `device` asked for is answered. A late answer, to an acknowledgement or a history
    /// upload, is a sign that the server is back, and brings an owed settings pass forward.
    func settle(_ device: TestDevice) async throws {
        let id = try #require(await device.engine.own?.device)
        try await eventually("nothing it asked for is open") {
            guard await server.queuedRows(of: id) == 0 else { return false }
            return await device.engine.owesNothing()
        }
    }

    var reach: ServerReach { ana.engine.liveReach.withLock { $0 } }
    var now: Int64 { Int64(time.clock.now) }
    var posts: Int { get async { await server.count("POST /v1/bundles") } }

    /// Nothing Ana asks is answered; a stream that is up stays.
    func lose() async { await server.fail("/v1/", times: 1_000_000, of: "ana") }
    func find() async { await server.fail("/v1/", times: 0, of: "ana") }

    /// A sign other than an answer, heard at once.
    func returned() async { await ana.engine.serverMayBeBack() }

    /// Plain is in front again while its way to the background still waits for a request.
    func leavesAndReturns() async throws {
        await ana.engine.setTyping(true, conversationID: conversation)
        try await eventually("typing is sent") { await server.count("/typing") == 1 }
        try await pass(4)
        await server.hold("/typing", of: "ana")
        let leaving = Task { await ana.engine.setActive(false) }
        try await eventually("typing's end is under way") { await server.waitingCount("/typing") == 1 }
        await ana.engine.setActive(true)
        await server.release("/typing")
        await leaving.value
    }

    var reads: Int { get async { await server.count("GET /v1/account/settings") } }

    /// When the owed settings pass goes, once one is owed.
    func settingsRetry() async throws -> Int64 {
        try await eventually("a settings pass is owed") { await ana.engine.settingsRetryAt != nil }
        return try #require(await ana.engine.settingsRetryAt)
    }

    /// As `pass(to:)`, for the settings' wait; Ana's first phone, or `other`.
    func passSettings(of other: TestDevice? = nil, to time: Int64) async throws {
        let engine = (other ?? ana).engine
        try await eventually("the settings' wait runs") {
            guard let at = await engine.settingsRetryAt, at > now else { return true }
            return self.time.waits(until: at)
        }
        self.time.pass(to: time)
    }

    /// A new phone in front whose settings requests all failed so far; the next is owed.
    func newPhoneWithoutSettings() async throws -> TestDevice {
        await server.fail("/v1/account/settings", times: 1_000_000, of: "ana")
        let new = try await secondPhone()
        try await settle(new)
        // `find` ends this one too.
        await server.fail("/v1/account/settings", times: 0, of: "ana")
        await lose()
        return new
    }

    func stop(_ other: TestDevice) async {
        await other.engine.setActive(false)
        await other.probe.stop()
        await stop()
    }

    /// Another phone of Ana's, with the account key and nothing else.
    func secondPhone() async throws -> TestDevice {
        let secrets = InMemorySecretStore()
        let account = try #require(ID16(uuidString: await ana.accountID))
        try secrets.store(try #require(try ana.secrets.accountKey(account)), account: account)
        let (new, _) = await Self.device(server, time, random, secrets: secrets, directory: nil)
        try await new.engine.signInForDevelopment(name: "ana")
        try await eventually("the new phone is ready") { await new.probe.account.isReady }
        await new.engine.setActive(true)
        try await eventually("its stream") { await new.probe.connection == .connected }
        return new
    }

    /// One small request, answered.
    func small() async throws { _ = try await ana.engine.lookUp(handle: "ben") }

    /// The same, and what follows from an answer that is a return has happened too.
    func smallAndSettled() async throws {
        let isReturn = reach.isLost
        try await small()
        if isReturn { await ana.engine.serverReturned() }
    }

    func waiting() async -> [(attempts: Int64, next: Int64, error: String?)] {
        let store = await ana.engine.store
        return (try? await store?.read { db in
            try Row.fetchAll(db, sql: "SELECT attempts, next_attempt_at, last_error FROM outbox WHERE kind = 0 ORDER BY id").map {
                (attempts: $0["attempts"] as Int64, next: $0["next_attempt_at"] as Int64, error: $0["last_error"] as String?)
            }
        }) ?? []
    }

    /// Moves the clock. The engine works out a wait from one look at the clock and starts it a little
    /// later, so its wait for the next try has to run first: moved in between, it would end too late.
    func pass(to time: Int64) async throws {
        try await eventually("the wait for the next try runs") {
            guard let next = await nextWait() else { return true }
            return self.time.waits(until: next)
        }
        self.time.pass(to: time)
    }

    func pass(_ seconds: Double) async throws { try await pass(to: now + Int64((seconds * 1000).rounded())) }

    /// When the outbox looks again; nil when nothing waits, or while a try is under way.
    private func nextWait() async -> Int64? {
        let store = await ana.engine.store, now = now
        return try? await store?.read { db -> Int64? in
            guard let first = try db.int("SELECT next_attempt_at FROM outbox WHERE state IN (1, 2) ORDER BY id LIMIT 1"), first > now else { return nil }
            return try db.int("SELECT min(next_attempt_at) FROM outbox WHERE state IN (1, 2) AND next_attempt_at > ?", [now])
        }
    }

    /// Passes each wait of the first text until it has failed `count` times.
    func failedTries(_ count: Int64) async throws -> (next: Int64, error: String?) {
        while true {
            let row = await waiting().first
            if let row, row.attempts >= count { return (row.next, row.error) }
            if let row, row.next > now { try await pass(to: row.next) }
            let seen = row?.attempts ?? 0
            try await eventually("try \(seen + 1) failed") { await waiting().first.map { $0.attempts > seen } == true }
        }
    }

    /// The first text's next try once it is no longer at `old`; `old` when it stays there.
    func nextTry(movedFrom old: Int64) async throws -> Int64 {
        try? await eventually("the wait is cut short", seconds: 5) { await waiting().first.map { $0.next != old } == true }
        return try #require(await waiting().first).next
    }

    /// Moves the clock in small steps until `condition` holds.
    func passing(_ what: String, _ condition: @escaping @Sendable () async -> Bool) async throws {
        try await eventually(what) {
            time.pass(0.1)
            return await condition()
        }
    }

    func stop() async {
        time.release()
        await ana.engine.setActive(false)
        await ana.probe.stop()
        await ben.probe.stop()
    }
}

private extension MessagesEngine {
    var hasStream: Bool { streamTask?.isCancelled == false }
    var watchesPath: Bool { scope?.pathTask?.isCancelled == false }
    var settingsRetryAt: Int64? { scope?.settingsRetry.map { Int64($0.at) } }
    func signInAnewForTest() { current.stored?.tokenID = "another" }
    /// The queue's events are applied and acknowledged, their history is uploaded, and no work runs.
    func owesNothing() async -> Bool {
        let isDone = try? await store?.read { db in
            try db.int("SELECT queue_acked >= queue_committed AND NOT EXISTS (SELECT 1 FROM history_out) FROM account WHERE id = 1") == 1
        }
        return isDone == true && loopsWorkEnded
    }
    var settingsAreSettled: Bool { scope?.settingsRetry == nil && !settingsSyncing }
    func leavingEndsTheRetry(signsOut: Bool) async throws -> Bool {
        let left = current
        if signsOut { try await signOut() } else { await setActive(false) }
        return left.settingsRetry == nil
    }
}

extension MessagesEngine {
    func forgetDevicesForTest() { scope?.offered = [:] }
}

private final class SharedValue<Value: Sendable>: Sendable {
    private let value: Mutex<Value>
    init(_ value: Value) { self.value = Mutex(value) }
    func withLock<T: Sendable>(_ body: @Sendable (inout Value) -> T) -> T { value.withLock { body(&$0) } }
}

/// Waits pass by themselves until `hold`; from then on only the test moves the clock.
final class HandTime: Sendable {
    let clock = TestClock()
    private let isHeld = Mutex(false)
    /// The ends of the waits that run while the test holds the clock.
    private let ends = Mutex<[Int64]>([])

    func hold() {
        clock.freeze()
        isHeld.withLock { $0 = true }
    }

    func release() { isHeld.withLock { $0 = false } }
    func pass(_ seconds: Double) { clock.advance(seconds) }
    func pass(to time: Int64) {
        let now = Int64(clock.now)
        // The half keeps `advance`, which cuts off, from ending a millisecond early.
        if time > now { clock.advance((Double(time - now) + 0.5) / 1000) }
    }

    func waits(until end: Int64) -> Bool { ends.withLock { $0.contains(end) } }

    /// The engine's wait. Both sleeps are the interval of a poll.
    func wait(_ seconds: TimeInterval) async {
        guard isHeld.withLock({ $0 }) else {
            clock.advance(seconds)
            try? await Task.sleep(for: .milliseconds(5))
            return
        }
        let end = Int64(clock.now) + Int64((seconds * 1000).rounded())
        ends.withLock { $0.append(end) }
        defer { ends.withLock { list in _ = list.firstIndex(of: end).map { list.remove(at: $0) } } }
        while Int64(clock.now) < end, isHeld.withLock({ $0 }), !Task.isCancelled { try? await Task.sleep(for: .milliseconds(5)) }
    }
}

/// Requests go through `URLSessionTransport`'s sessions to the fake server, streams straight to it.
private final class SessionLink: MessagesTransport {
    private struct State {
        var server: FakeServer?
        var isDown = false
        var dead = 0
        var sessions = 0
        var bundles: [Int] = []
    }

    private static let all = Mutex<[String: SessionLink]>([:])
    private let state: SharedValue<State>
    private let transport: URLSessionTransport

    init() {
        let id = UUID().uuidString, state = SharedValue(State())
        self.state = state
        transport = URLSessionTransport(protocolClasses: [Carrier.self], eachRequestSession: { configuration in
            let number = state.withLock { $0.sessions += 1; return $0.sessions }
            configuration.httpAdditionalHeaders = ["X-Link": id, "X-Session": String(number)]
        })
        Self.all.withLock { $0[id] = self }
    }

    static func known(_ id: String) -> SessionLink? { all.withLock { $0[id] } }

    var server: FakeServer? {
        get { state.withLock { $0.server } }
        set { state.withLock { $0.server = newValue } }
    }
    var isDown: Bool {
        get { state.withLock { $0.isDown } }
        set { state.withLock { $0.isDown = newValue } }
    }
    /// The sessions up to this one get no answer.
    var dead: Int {
        get { state.withLock { $0.dead } }
        set { state.withLock { $0.dead = newValue } }
    }
    var sessions: Int { state.withLock { $0.sessions } }
    /// The session of each bundle request.
    var bundles: [Int] { state.withLock { $0.bundles } }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) { try await transport.data(for: request) }
    func data(for request: URLRequest, limit: Int) async throws -> (Data, HTTPURLResponse) { try await transport.data(for: request, limit: limit) }
    func stream(for request: URLRequest) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, any Error>) {
        guard let server else { throw URLError(.notConnectedToInternet) }
        return try await server.stream(for: request)
    }

    fileprivate func carry(_ request: URLRequest, session: Int) async throws -> (Data, HTTPURLResponse) {
        let isLost = state.withLock {
            if request.url?.path == "/v1/bundles" { $0.bundles.append(session) }
            return $0.isDown || session <= $0.dead
        }
        guard !isLost, let server else { throw URLError(.timedOut) }
        return try await server.data(for: request)
    }
}

private final class Carrier: URLProtocol, @unchecked Sendable {
    private var loop: CFRunLoop?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        // Read here: URLSession hands a body over as a stream.
        var request = request
        if let stream = request.httpBodyStream {
            var body = Data(), part = [UInt8](repeating: 0, count: 16_384)
            stream.open()
            while case let n = stream.read(&part, maxLength: part.count), n > 0 { body.append(contentsOf: part[..<n]) }
            stream.close()
            request.httpBody = body
        }
        loop = CFRunLoopGetCurrent()
        let sent = request
        let session = request.value(forHTTPHeaderField: "X-Session").flatMap(Int.init) ?? 0
        let link = request.value(forHTTPHeaderField: "X-Link").flatMap(SessionLink.known)
        Task { @Sendable [self] in
            let result: Result<(Data, HTTPURLResponse), any Error>
            do {
                guard let link else { throw URLError(.badURL) }
                result = .success(try await link.carry(sent, session: session))
            } catch { result = .failure(error) }
            later { self.finish(result) }
        }
    }

    /// On the thread URLSession called `startLoading` on, as it asks.
    private func later(_ work: @escaping @Sendable () -> Void) {
        CFRunLoopPerformBlock(loop, CFRunLoopMode.commonModes.rawValue, work)
        CFRunLoopWakeUp(loop)
    }

    private func finish(_ result: Result<(Data, HTTPURLResponse), any Error>) {
        switch result {
        case .success((let data, let response)):
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        case .failure(let error): client?.urlProtocol(self, didFailWithError: error)
        }
    }
}
