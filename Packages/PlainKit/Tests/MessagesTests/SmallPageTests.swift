import BrowserCore
import Foundation
@testable import Messages
import MessagesCore
import PlainSQLite
import Testing

/// Pages of the queue and the history log by the link's speed (api §6 "Page size in bytes").
@Suite(.serialized) struct SmallPageTests {
    private static let queue = "/v1/queue", history = "/v1/history/records"
    private static let ask = "GET /v1/queue"
    private static let small = FixedChoices.messagesFirstPageBytes
    /// Bytes a second at 5 kbit/s, and on a good link.
    private static let weak = 580.0, good = 5_000_000.0

    /// Ben has "hi", is away, and `count` texts wait for him. Nothing is known of his link.
    private static func waiting(_ count: Int) async throws -> (pair: Pair, texts: [String]) {
        let pair = try await Pair.make()
        _ = await pair.ana.send("hi", in: pair.conversation)
        try await eventually("Ben has hi") { await pair.ben.texts(in: pair.conversation) == ["hi"] }
        try await pair.ben.engine.closeForTest()
        let texts = try await send(count, "text", in: pair)
        pair.ben.engine.pagePace.forget()
        // In front, with the reads a test starts and no other.
        await pair.ben.engine.setActiveForTest()
        return (pair, ["hi"] + texts)
    }

    @discardableResult
    private static func send(_ count: Int, _ name: String, in pair: Pair) async throws -> [String] {
        let texts = (0..<count).map { "\(name) \($0)" }
        for text in texts { _ = await pair.ana.send(text, in: pair.conversation) }
        try await eventually("the server has them") { await pair.ana.item(texts.last ?? "", in: pair.conversation)?.delivery == .sent }
        return texts
    }

    private static func asked(_ pair: Pair, _ path: String = queue, since before: Int) async -> [Int?] {
        await Array(pair.server.pageBytes(path, of: "ben").dropFirst(before))
    }

    private static func count(_ pair: Pair, _ path: String = queue) async -> Int { await pair.server.pageBytes(path, of: "ben").count }

    private static func time(_ transfer: Double, wait: Double = 0.05) -> AnswerTime {
        AnswerTime(wait: .seconds(wait), transfer: .seconds(transfer))
    }

    // MARK: The speed

    @Test func oneQuickSmallPageBringsWholePages() {
        let pace = PagePace()
        #expect(pace.queuePage.bytes == Self.small)
        pace.arrived(3_500, to: pace.queuePage, in: Self.time(0.056))
        #expect(pace.queuePage.bytes == nil, "500 kbit/s")
    }

    @Test func aSlowSmallPageSaysHowLargeTheNextIs() throws {
        let pace = PagePace()
        pace.arrived(3_500, to: pace.queuePage, in: Self.time(6, wait: 1))
        #expect(pace.queuePage.bytes == 6_000, "5 kbit/s: what comes in 12 s")
        // The link gets better: four times at most.
        pace.arrived(6_000, to: pace.queuePage, in: Self.time(0.01))
        #expect(pace.queuePage.bytes == 24_000)
        pace.arrived(24_000, to: pace.queuePage, in: Self.time(0.01))
        #expect(pace.queuePage.bytes == 96_000)
        pace.arrived(96_000, to: pace.queuePage, in: Self.time(0.02))
        #expect(pace.queuePage.bytes == nil)
        // A whole page that crawls makes the next small.
        pace.arrived(226_000, to: pace.queuePage, in: Self.time(50))
        #expect(try #require(pace.queuePage.bytes) == 54_185)
    }

    /// One page of a middle size, large enough to be timed, and history goes on as on any good link.
    @Test func aLongRoundTripIsNoSlowLink() throws {
        let pace = PagePace()
        pace.arrived(3_500, to: pace.queuePage, in: Self.time(0.01, wait: 0.6))
        let middle = try #require(pace.queuePage.bytes)
        #expect(middle > 60_000)
        #expect(pace.historyPage.bytes == nil)
        pace.arrived(middle, to: pace.queuePage, in: Self.time(0.7, wait: 0.6))
        #expect(pace.queuePage.bytes == nil)
    }

    /// As one TLS record the first 16 KB show with their last byte: no page may take the link for
    /// longer than it was meant to.
    @Test(arguments: [5.0, 10, 20, 33, 50, 70, 100, 150]) func noPageCrawlsWhereEachRecordComesInOnePiece(_ kbit: Double) {
        let pace = PagePace(), perSecond = kbit * 1_000 / 8 * 0.95
        for n in 0..<12 {
            let ask = pace.queuePage
            let size = Double(ask.bytes ?? FixedChoices.messagesWholePageBytes), record = min(size, 16_384)
            #expect(size / perSecond <= 13, "page \(n) has \(size) bytes")
            pace.arrived(Int(size), to: ask, in: Self.time((size - record) / perSecond, wait: 0.1 + record / perSecond))
        }
    }

    @Test func aCutOffPageIsAskedForSmaller() {
        let pace = PagePace()
        pace.arrived(3_500, to: pace.queuePage, in: Self.time(0.01))
        pace.wasCutOff(pace.queuePage)
        #expect(pace.queuePage.bytes == Self.small)
        pace.wasCutOff(pace.queuePage)
        #expect(pace.queuePage.bytes == 2_048)
        pace.wasCutOff(pace.queuePage)
        pace.wasCutOff(pace.queuePage)
        #expect(pace.queuePage.bytes == 1_024, "the server's least")
        // A quick one is not believed at once after that.
        pace.arrived(1_000, to: pace.queuePage, in: Self.time(0.001, wait: 0.01))
        #expect(pace.queuePage.bytes == 4_096)
    }

    @Test func aShortAnswerTeachesNothing() {
        let pace = PagePace()
        pace.arrived(100, to: pace.queuePage, in: Self.time(0.01))
        #expect(pace.queuePage.bytes == Self.small)
    }

    /// A small rest would cost a round trip of its own.
    @Test func aPageThatIsNearlyAllTheRestBringsAllOfIt() {
        let pace = PagePace()
        pace.arrived(3_500, rows: 3, to: pace.queuePage, in: Self.time(6, wait: 1))
        #expect(pace.queuePage(rowsLeft: 6).bytes == 7_500)
        #expect(pace.queuePage(rowsLeft: 7).bytes == 6_000)
        #expect(pace.queuePage.bytes == 6_000)
    }

    @Test func theSpeedIsKeptForAWhile() {
        let clock = TestInstant()
        let pace = PagePace { clock.now }
        pace.arrived(3_500, to: pace.queuePage, in: Self.time(0.01))
        clock.advance(FixedChoices.messagesPageSpeedKept - .seconds(1))
        #expect(pace.queuePage.bytes == nil)
        clock.advance(.seconds(1))
        #expect(pace.queuePage.bytes == Self.small)
    }

    @Test func anAnswerOfTheOldNetworkSaysNothingOfTheNew() {
        let pace = PagePace()
        let old = pace.queuePage
        pace.forget()
        pace.arrived(3_500, to: old, in: Self.time(0.01))
        #expect(pace.queuePage.bytes == Self.small)
        pace.arrived(3_500, to: pace.queuePage, in: Self.time(0.01))
        pace.wasCutOff(old)
        #expect(pace.queuePage.bytes == nil)
    }

    // MARK: The queue

    @Test func aGoodLinkTakesOneSmallPageThenWholeOnes() async throws {
        let (pair, texts) = try await Self.waiting(40)
        await pair.server.setLink("ben", perSecond: Self.good)
        let before = await Self.count(pair)
        #expect(await pair.ben.engine.drainQueue())
        #expect(await Self.asked(pair, since: before) == [Self.small, nil])
        #expect(await pair.ben.texts(in: pair.conversation) == texts)
        let more = try await Self.send(5, "more", in: pair)
        #expect(await pair.ben.engine.drainQueue())
        #expect(await Self.asked(pair, since: before).dropFirst(2) == [nil], "the speed is still known")
        #expect(await pair.ben.texts(in: pair.conversation) == texts + more)
        await pair.stop()
    }

    /// The link changes under way, and one page is cut off: each text comes once and in order.
    @Test func eachTextComesOnceWhileTheSizeChanges() async throws {
        let (pair, texts) = try await Self.waiting(60)
        let server = pair.server, ben = pair.ben.engine, before = await Self.count(pair)
        await server.hold(Self.ask, of: "ben")
        var results: [Bool] = []
        for step in [Self.weak, 100, 20_000, nil, Self.weak, Self.good] {
            let drain = Task { await ben.drainQueue() }
            try await eventually("a page is asked") { await server.waitingCount(Self.ask) == 1 }
            if let step { await server.setLink("ben", perSecond: step) } else { await server.carryRows(0, to: "ben") }
            let pages = await Self.count(pair)
            await server.releaseNext(Self.ask)
            // The next page, or the end of this read.
            let isDone = Flag()
            Task {
                _ = await drain.value
                isDone.set()
            }
            try await eventually("it came or was cut off") {
                let waits = await server.waitingCount(Self.ask)
                return waits == 1 || isDone.isSet
            }
            await server.carryRows(nil, to: "ben")
            if !isDone.isSet {
                // Ends this read; the next starts at the place it left.
                await server.timeOut(Self.ask, times: 1)
                // One may still be on its way.
                await ben.acknowledgeAgainForTest()
                await server.releaseNext(Self.ask)
            }
            try await eventually("this read ends") { isDone.isSet }
            results.append(await drain.value)
            #expect(await Self.count(pair) > pages)
        }
        await server.release(Self.ask)
        try await eventually("all are read") { await ben.drainQueue() }
        #expect(results.contains(false))
        #expect(await pair.ben.texts(in: pair.conversation) == texts)
        #expect(await Set(Self.asked(pair, since: before)).count > 3, "the size did change")
        try await eventually("all acknowledged") { await server.queuedEnvelopes("ben") == 0 }
        await pair.stop()
    }

    /// It was asked for before the first page was stored: that one stays, and is not asked for again.
    @Test func aNextPageThatFailsLeavesTheFirst() async throws {
        let (pair, texts) = try await Self.waiting(9)
        let server = pair.server, ben = pair.ben.engine, isFirst = Flag(), wasEarly = Flag()
        await server.setLink("ben", perSecond: Self.weak)
        await server.hold(Self.ask, of: "ben")
        await ben.setQueueRowBeforeHandle {
            guard !isFirst.isSet else { return }
            isFirst.set()
            // No row of the first page is stored yet.
            try? await eventually("the second is asked") { await server.waitingCount(Self.ask) == 1 }
            if await server.waitingCount(Self.ask) == 1 { wasEarly.set() }
        }
        let drain = Task { await ben.drainQueue() }
        try await eventually("the first page is asked") { await server.waitingCount(Self.ask) == 1 }
        await server.releaseNext(Self.ask)
        try await eventually("the second is asked before the first is stored") { wasEarly.isSet }
        await server.timeOut(Self.ask, times: 1)
        await server.release(Self.ask)
        #expect(await !drain.value)
        let shown = await pair.ben.texts(in: pair.conversation)
        #expect(shown.count > 1 && shown.count < texts.count && texts.starts(with: shown))
        try await eventually("only the first is acknowledged") { await server.queuedEnvelopes("ben") == texts.count - shown.count }
        #expect(await ben.drainQueue())
        #expect(await pair.ben.texts(in: pair.conversation) == texts)
        await pair.stop()
    }

    @Test func theNextReadAsksForLessThanWasCutOff() async throws {
        let (pair, texts) = try await Self.waiting(9)
        await pair.server.carryRows(1, to: "ben")
        let before = await Self.count(pair)
        #expect(await !pair.ben.engine.drainQueue())
        await pair.server.carryRows(nil, to: "ben")
        #expect(await pair.ben.engine.drainQueue())
        #expect(await Self.asked(pair, since: before).prefix(2) == [Self.small, Self.small / 2])
        #expect(await pair.ben.texts(in: pair.conversation) == texts)
        await pair.stop()
    }

    @Test func aRowLargerThanThePageGetsThrough() async throws {
        let (pair, texts) = try await Self.waiting(1)
        await pair.server.setLink("ben", perSecond: Self.weak)
        let large = String(repeating: "\u{8A9E}", count: 3_900)
        _ = await pair.ana.send(large, in: pair.conversation)
        let last = try await Self.send(1, "last", in: pair)
        #expect(await pair.ben.engine.drainQueue())
        #expect(await pair.ben.texts(in: pair.conversation) == texts + [large] + last)
        await pair.stop()
    }

    /// Plain may be stopped at any page: on a slow link what came is stored and acknowledged while the
    /// next is on its way.
    @Test func aSlowReadKeepsEachPage() async throws {
        let (pair, texts) = try await Self.waiting(9)
        let server = pair.server, ben = pair.ben.engine
        await server.setLink("ben", perSecond: Self.weak)
        await server.hold(Self.ask, of: "ben")
        let drain = Task { await ben.drainQueue() }
        try await eventually("the first page is asked") { await server.waitingCount(Self.ask) == 1 }
        await server.releaseNext(Self.ask)
        try await eventually("the second is asked") { await server.waitingCount(Self.ask) == 1 }
        try await eventually("the first page is stored") { await pair.ben.texts(in: pair.conversation).count > 1 }
        let shown = await pair.ben.texts(in: pair.conversation)
        #expect(shown.count < texts.count && texts.starts(with: shown))
        try await eventually("it is acknowledged") { await server.queuedEnvelopes("ben") == texts.count - shown.count }
        await server.release(Self.ask)
        #expect(await drain.value)
        #expect(await pair.ben.texts(in: pair.conversation) == texts)
        await pair.stop()
    }

    /// The queue starts again at a lower number between two small pages.
    @Test func aResetBetweenTwoPagesLosesNothing() async throws {
        let (pair, texts) = try await Self.waiting(9)
        let server = pair.server, ben = pair.ben.engine
        let device = try #require(await ben.own?.device)
        await server.setLink("ben", perSecond: Self.weak)
        await server.hold(Self.ask, of: "ben")
        let drain = Task { await ben.drainQueue() }
        try await eventually("the first page is asked") { await server.waitingCount(Self.ask) == 1 }
        await server.releaseNext(Self.ask)
        try await eventually("the second is asked") { await server.waitingCount(Self.ask) == 1 }
        let shown = await pair.ben.texts(in: pair.conversation)
        #expect(shown.count < texts.count)
        // What still waited is gone with the copy.
        await server.takeBackQueue(of: device, by: 9)
        await server.release(Self.ask)
        #expect(await drain.value == false)
        let new = try await Self.send(12, "new", in: pair)
        #expect(await ben.drainQueue())
        #expect(await pair.ben.texts(in: pair.conversation) == shown + new)
        try await eventually("all acknowledged") { await server.queuedRows(of: device) == 0 }
        await pair.stop()
    }

    @Test func anExpiryBetweenTwoPagesSkipsOnlyWhatIsGone() async throws {
        let (pair, texts) = try await Self.waiting(9)
        let server = pair.server, ben = pair.ben.engine
        let device = try #require(await ben.own?.device)
        await server.setLink("ben", perSecond: Self.weak)
        await server.hold(Self.ask, of: "ben")
        let drain = Task { await ben.drainQueue() }
        try await eventually("the first page is asked") { await server.waitingCount(Self.ask) == 1 }
        await server.releaseNext(Self.ask)
        try await eventually("the second is asked") { await server.waitingCount(Self.ask) == 1 }
        let shown = await pair.ben.texts(in: pair.conversation)
        #expect(shown.count < texts.count)
        await server.expireQueue(of: device)
        let new = try await Self.send(12, "new", in: pair)
        await server.release(Self.ask)
        #expect(await drain.value)
        #expect(await pair.ben.texts(in: pair.conversation) == shown + new)
        try await eventually("all acknowledged") { await server.queuedRows(of: device) == 0 }
        await pair.stop()
    }

    /// Whole pages of rows that wait for a list, then the queue begins again and gives them once more.
    @Test func whatWaitsComesOnceOverSmallPagesAndAReset() async throws {
        let phone = try await WaitingPhone.make()
        let server = phone.server.base, ben = phone.engine
        await server.setLink("ben", perSecond: Self.weak)
        await ben.setActiveForTest()
        var group = try await WaitingGroup(phone)
        var rows = [group.invitation], words: [String] = []
        for i in 0..<15 {
            words.append("text \(i)")
            rows.append(try group.said("text \(i)"))
        }
        for row in rows { await phone.give(row) }
        var before = await server.pageBytes(Self.queue, of: "ben").count
        #expect(await ben.drainQueue())
        #expect(await server.pageBytes(Self.queue, of: "ben").count >= before + 3)
        #expect(try await group.waiting().envelopes == 15)
        #expect(await group.said() == [])

        await phone.beginQueueAnew()
        for row in rows { await phone.give(row) }
        await phone.give(await group.listRow())
        await phone.give(try group.said("last"))
        before = await server.pageBytes(Self.queue, of: "ben").count
        #expect(await ben.drainQueue())
        #expect(await server.pageBytes(Self.queue, of: "ben").count >= before + 3)
        let settled = group
        try await eventually("nothing waits") {
            guard let waiting = try? await settled.waiting() else { return false }
            return waiting == (0, 0)
        }
        #expect(await group.said() == words + ["last"])
        #expect(try await group.failures() == [])
        try await eventually("all acknowledged") { await server.queuedRows(of: phone.device) == 0 }
        await phone.stop()
    }

    /// Messages of a friend for a group that is not here, the last three with room for their header only.
    /// On a good link two pages are one batch. Each waits once, also when the queue begins again, and
    /// counts as stored with its page.
    @Test(arguments: [good, weak]) func whatWaitsForItsGroupIsAcknowledgedWithItsPage(link: Double) async throws {
        let phone = try await WaitingPhone.make(hold: .seconds(60))
        let server = phone.server.base, ben = phone.engine
        await server.setLink("ben", perSecond: link)
        await ben.setActiveForTest()
        var group = try await WaitingGroup(phone)
        try await phone.execute("INSERT INTO friend (account_id, handle) VALUES ('\(group.ana.uuidString)', 'ana')")
        try await phone.execute("""
            WITH RECURSIVE k(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM k WHERE n < \(FixedChoices.messagesHeldEnvelopesPerSender - 3))
            INSERT INTO held_envelope (queue_number, seq, conversation_server_id, sender_account, sender_device, client_id, reason, plaintext, received_at)
            SELECT 1, 1, 'c' || n, '\(group.ana.uuidString)', 'd', CAST('i' || n AS BLOB), 3, x'00', \(phone.clock.now) FROM k
            """)
        let words = (0..<6).map { "text \($0)" }
        var rows: [[String: any Sendable]] = []
        for text in words { rows.append(try group.said(text, by: group.first)) }
        let sent = group
        for isAgain in [false, true] {
            if isAgain { await phone.beginQueueAnew() }
            ben.pagePace.forget()
            let place = await ben.committedQueue(), acked = await server.ackPlaces["ben"]
            await server.hold(Self.ask, of: "ben")
            for row in rows { await phone.give(row) }
            let drain = Task { await ben.drainQueue() }
            try await eventually("the first page is asked") { await server.waitingCount(Self.ask) == 1 }
            await server.releaseNext(Self.ask)
            try await eventually("the second is asked") { await server.waitingCount(Self.ask) == 1 }
            if link == Self.good {
                #expect(await ben.heldQueuePages == 1)
                #expect(await ben.committedQueue() == place)
                #expect(await server.ackPlaces["ben"] == acked)
            } else {
                try await eventually("the first page is stored") { await ben.committedQueue() > place }
            }
            await server.release(Self.ask)
            #expect(await drain.value)
            #expect(await ben.committedQueue() == place + 6)
            #expect(try await sent.waiting().envelopes == 6)
            #expect(try await phone.int("SELECT count(*) FROM held_envelope WHERE reason = 4") == 3)
            try await eventually("acknowledged") { await server.queuedRows(of: phone.device) == 0 }
        }
        await phone.give(group.invitation)
        #expect(await ben.drainQueue())
        #expect(try await group.waiting() == (0, 0))
        #expect(await Array(group.said().prefix(3)) == Array(words.prefix(3)))
        // Each of the other three shows that a message is missing.
        #expect(try await group.failures() == [0, 0, 0])
        await phone.stop()
    }

    @Test func anotherNetworkForgetsTheSpeed() async throws {
        let (returns, change) = AsyncStream<Void>.makeStream()
        let pair = try await Pair.make(configureAna: { $0.networkReturns = { returns } })
        let pace = pair.ana.engine.pagePace
        pace.arrived(3_500, to: pace.queuePage, in: Self.time(0.01))
        #expect(pace.queuePage.bytes == nil)
        change.yield()
        try await eventually("nothing is known") { pace.queuePage.bytes == Self.small }
        await pair.stop()
    }

    @Test func leavingPlainForgetsTheSpeed() async throws {
        let pair = try await Pair.make()
        let pace = pair.ana.engine.pagePace
        pace.arrived(3_500, to: pace.queuePage, in: Self.time(0.01))
        #expect(pace.queuePage.bytes == nil)
        await pair.ana.engine.setActive(false)
        #expect(pace.queuePage.bytes == Self.small)
        await pair.stop()
    }

    // MARK: A row larger than a page

    @Test func onlyTheSecondCutOffInARowIsALargeRow() {
        let size = PageSize(whole: 200), first = Self.small
        size.wasCutOff(asked: 200, bytes: first)
        #expect(!size.needsTime)
        // Another read of the same page.
        size.wasCutOff(asked: 200, bytes: first)
        #expect(!size.needsTime)
        size.arrived(rows: 3, after: .seconds(1))
        size.wasCutOff(asked: 200, bytes: first)
        #expect(!size.needsTime, "a page came between")
        size.wasCutOff(asked: 25, bytes: first / 2)
        #expect(size.needsTime)
        size.arrived(rows: 1, after: .seconds(80))
        #expect(!size.needsTime)
    }

    @Test func aConnectionThatNeverCameUpSaysNothingOfThePage() async throws {
        let api = MessagesAPI(baseURL: Pair.base, clientHeader: "ios/1/1", transport: UnreachedServer())
        let size = PageSize(whole: 200), pace = PagePace()
        for _ in 0..<3 {
            await #expect(throws: APIError.self) {
                let _: Wire.QueuePage = try await api.page("/v1/queue?after=0&limit=", size: size, ask: pace.queuePage, pace: pace, token: nil)
            }
        }
        #expect(size.rows == 200 && !size.needsTime)
        #expect(pace.queuePage.bytes == Self.small)
    }

    /// The largest a row can be, at 5 kbit/s: cut off twice, then it has the time it needs.
    @Test func theLargestRowGetsThroughASlowLink() async throws {
        let link = CrawlingLink()
        let pair = try await Pair.make(configureBen: { $0.transport = link.wrap($0.transport) })
        _ = await pair.ana.send("hi", in: pair.conversation)
        try await eventually("Ben has hi") { await pair.ben.texts(in: pair.conversation) == ["hi"] }
        try await pair.ben.engine.closeForTest()
        let ciphertext = Data(count: MessagesRules.resendBucket + 16)
        await pair.server.damageNextMessage(to: "ben", ["ct": Base64URL.encode(ciphertext)])
        try await Self.send(3, "text", in: pair)
        link.isSlow = true
        await pair.ben.engine.setActiveForTest()
        var reads = 1
        while reads < 9, await !pair.ben.engine.drainQueue() { reads += 1 }
        #expect(reads == 3)
        #expect(link.cutOffs == 2)
        #expect(await pair.ben.texts(in: pair.conversation) == ["hi", "<unreadable>", "text 1", "text 2"])
        #expect(link.longPages == 1, "the rows after it have the usual time")
        await pair.stop()
    }
}

/// Fails as a request does whose connection never came up.
private struct UnreachedServer: MessagesTransport {
    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        throw URLError(.timedOut, userInfo: [PageSize.neverConnectedKey: true])
    }
    func stream(for request: URLRequest) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, any Error>) { throw URLError(.timedOut) }
}

private final class TestInstant: @unchecked Sendable {
    private let lock = NSLock()
    private var instant = ContinuousClock.now
    var now: ContinuousClock.Instant { lock.withLock { instant } }
    func advance(_ by: Duration) { lock.withLock { instant += by } }
}

extension MessagesEngine {
    /// In front, without the loops: the speed is kept from read to read.
    func setActiveForTest() { active = true }
}

/// 5 kbit/s with 16 KB TLS records, in no real time: cuts an answer off where URLSession would.
final class CrawlingLink: MessagesTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var server: (any MessagesTransport)?
    private var slow = false, cuts = 0, long = 0
    var isSlow: Bool { get { lock.withLock { slow } } set { lock.withLock { slow = newValue } } }
    var cutOffs: Int { lock.withLock { cuts } }
    var longPages: Int { lock.withLock { long } }
    /// Runs as each history page is asked for.
    var onHistoryPage: (@Sendable () async -> Void)? {
        get { lock.withLock { historyPage } }
        set { lock.withLock { historyPage = newValue } }
    }
    private var historyPage: (@Sendable () async -> Void)?
    /// History pages that fail as if their connection never came up, once `reached` more came.
    func loseHistoryPages(_ count: Int, after reached: Int = 0) { lock.withLock { lost = (reached, count) } }
    private var lost = (after: 0, count: 0)
    private func isLost() -> Bool {
        lock.withLock {
            if lost.after > 0 { lost.after -= 1; return false }
            lost.count -= 1
            return lost.count >= 0
        }
    }

    func wrap(_ server: any MessagesTransport) -> any MessagesTransport {
        lock.withLock { self.server = server }
        return self
    }
    private var base: any MessagesTransport { lock.withLock { server! } }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) { try await base.data(for: request) }
    func stream(for request: URLRequest) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, any Error>) { try await base.stream(for: request) }
    func timedData(for request: URLRequest, forLargeRow: Bool) async throws -> (Data, HTTPURLResponse, AnswerTime) {
        if request.httpMethod == "GET", request.url?.path == "/v1/history/records" {
            await onHistoryPage?()
            if isLost() { throw URLError(.timedOut, userInfo: [PageSize.neverConnectedKey: true]) }
        }
        let (data, response) = try await base.data(for: request)
        guard isSlow, request.httpMethod == "GET" else { return (data, response, AnswerTime(wait: .zero, transfer: .zero)) }
        let perSecond = 580.0, record = min(data.count, 16_384)
        let wait = 1 + Double(record) / perSecond, transfer = Double(data.count - record) / perSecond
        let silence = forLargeRow ? FixedChoices.messagesLargeRowSilence : FixedChoices.messagesRequestTimeout
        let most = forLargeRow ? FixedChoices.messagesTransferTimeout : FixedChoices.messagesRequestTimeout * 3
        lock.withLock { long += forLargeRow ? 1 : 0 }
        guard wait <= silence, wait + transfer <= most else {
            lock.withLock { cuts += 1 }
            throw URLError(.timedOut)
        }
        return (data, response, AnswerTime(wait: .seconds(wait), transfer: .seconds(transfer)))
    }
}

private extension MessagesEngine {
    /// An acknowledgement that moves nothing.
    func acknowledgeAgainForTest() async {
        guard let token = scope?.token else { return }
        let answer: Wire.AckResponse? = try? await api.call("POST", "/v1/queue/ack", token: token, body: Wire.AckRequest(through: 0))
        #expect(answer != nil, "it is answered: only the page is cut off")
    }
}
