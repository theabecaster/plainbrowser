import BrowserCore
import Foundation
@testable import Messages
import MessagesCore
import PlainSQLite
import Synchronization
import Testing

/// Pages of the history log by the link's speed (docs/messages-account-data.md §4.4).
@Suite(.serialized) struct SmallHistoryPageTests {
    private static let history = "/v1/history/records", ask = "GET /v1/queue"
    /// Bytes a second at 5 kbit/s.
    private static let weak = 580.0

    /// Ben's log of 21 records is to be read again from the start.
    private static func unread(
        _ configure: @escaping @Sendable (inout MessagesEngineConfiguration) -> Void = { _ in }, link: CrawlingLink? = nil
    ) async throws -> (pair: Pair, texts: [String]) {
        let pair = try await Pair.make(configureAna: { made in
            configure(&made)
            if let link { made.transport = link.wrap(made.transport) }
        })
        // Ana's phone reads: hers is the one configured.
        let texts = (0..<21).map { "text \($0)" }
        for text in texts { _ = await pair.ana.send(text, in: pair.conversation) }
        try await eventually("Ana's log") { await pair.server.historyCount("ana") >= 21 }
        try await pair.ana.engine.closeForTest()
        let store = try #require(await pair.ana.engine.store)
        try await store.write { db in
            try db.setEngineValue("history.cursor", Data("0".utf8))
            try db.execute(sql: "DELETE FROM history_seen")
        }
        pair.ana.engine.pagePace.forget()
        return (pair, texts)
    }

    private static func expectAllRead(_ pair: Pair, _ texts: [String]) async throws {
        let store = try #require(await pair.ana.engine.store)
        let seen = try await store.read { db in try db.int("SELECT count(*) FROM history_seen") }
        #expect(await seen == Int64(pair.server.historyCount("ana")))
        #expect(await pair.ana.texts(in: pair.conversation) == texts)
    }

    @Test func historyAsksForAWholePageUntilTheLinkIsSlow() async throws {
        let (pair, texts) = try await Self.unread()
        let before = await pair.server.pageBytes(Self.history, of: "ana").count
        #expect(await pair.ana.engine.readHistory())
        #expect(await pair.server.pageBytes(Self.history, of: "ana").dropFirst(before) == [nil])
        try await Self.expectAllRead(pair, texts)
        await pair.stop()
    }

    @Test func historyComesInSmallPagesOnASlowLink() async throws {
        let link = CrawlingLink()
        let (pair, texts) = try await Self.unread({ $0.historyPageGap = 0.05 }, link: link)
        link.isSlow = true
        // The start as the engine has it: under load a request reaches the server any time later.
        let starts = Starts()
        link.onHistoryPage = { [engine = pair.ana.engine] in
            if let start = await engine.historyPageStart { starts.times.withLock { $0.append(start) } }
        }
        let pace = pair.ana.engine.pagePace
        pace.arrived(3_500, to: pace.queuePage, in: AnswerTime(wait: .seconds(1), transfer: .seconds(6)))
        let before = await pair.server.pageBytes(Self.history, of: "ana").count
        #expect(await pair.ana.engine.readHistory())
        let asked = await Array(pair.server.pageBytes(Self.history, of: "ana").dropFirst(before))
        #expect(asked.first == 3_000 && asked.count > 3 && !asked.contains(nil), "\(asked)")
        link.onHistoryPage = nil
        let times = starts.times.withLock { $0 }
        #expect(times.count == asked.count)
        #expect(zip(times, times.dropFirst()).allSatisfy { $1 - $0 >= .seconds(0.05) }, "each keeps its distance to the one before")
        #expect(3_600 / FixedChoices.messagesHistoryPageGap <= 300, "two phones stay within the account's 600 an hour")
        try await Self.expectAllRead(pair, texts)
        await pair.stop()
    }

    @Test func historyWaitsForTheQueueOnASlowLink() async throws {
        let (pair, _) = try await Self.unread { $0.historyPageGap = 0 }
        for n in 0..<9 { _ = await pair.ben.send("from Ben \(n)", in: pair.conversation) }
        try await eventually("the server has them") { await pair.ben.item("from Ben 8", in: pair.conversation)?.delivery == .sent }
        let server = pair.server, ana = pair.ana.engine
        await server.setLink("ana", perSecond: Self.weak)
        ana.pagePace.arrived(3_500, to: ana.pagePace.queuePage, in: AnswerTime(wait: .seconds(1), transfer: .seconds(6)))
        let before = await server.pageBytes(Self.history, of: "ana").count
        await ana.setActiveForTest()
        await server.hold(Self.ask, of: "ana")
        let drain = Task { await ana.drainQueue() }
        try await eventually("a page is asked") { await server.waitingCount(Self.ask) == 1 }
        let read = Task { await ana.readHistory() }
        try await eventually("the history read began") { await ana.historyReading }
        await server.releaseNext(Self.ask)
        try await eventually("the next is asked") { await server.waitingCount(Self.ask) == 1 }
        #expect(await server.pageBytes(Self.history, of: "ana").count == before)
        await server.release(Self.ask)
        #expect(await drain.value)
        #expect(await read.value)
        #expect(await server.pageBytes(Self.history, of: "ana").count > before)
        await pair.stop()
    }

    @Test func aQueueThatHangsHoldsHistoryOnlyForAWhile() async throws {
        let (pair, _) = try await Self.unread {
            $0.historyPageGap = 0
            $0.historyHoldLimit = 0.3
        }
        let server = pair.server, ana = pair.ana.engine
        ana.pagePace.arrived(3_500, to: ana.pagePace.queuePage, in: AnswerTime(wait: .seconds(1), transfer: .seconds(6)))
        await ana.setActiveForTest()
        await server.hold(Self.ask, of: "ana")
        let drain = Task { await ana.drainQueue() }
        try await eventually("a page is asked") { await server.waitingCount(Self.ask) == 1 }
        #expect(try await within("history is read") { await ana.readHistory() })
        #expect(await server.waitingCount(Self.ask) == 1, "the queue still hangs")
        await server.release(Self.ask)
        _ = await drain.value
        await pair.stop()
    }

    @Test func theLargestRecordGetsThroughASlowLink() async throws {
        let link = CrawlingLink()
        let (pair, texts) = try await Self.unread({ $0.historyPageGap = 0 }, link: link)
        // The largest blob the server takes. Not readable here, so it is only passed.
        await pair.server.restoreHistory("ana", [(id: Data(repeating: 7, count: 16), blob: Data(count: 32_829))])
        link.isSlow = true
        let pace = pair.ana.engine.pagePace
        pace.arrived(3_500, to: pace.queuePage, in: AnswerTime(wait: .seconds(1), transfer: .seconds(6)))
        #expect(await pair.ana.engine.readHistory())
        #expect(link.cutOffs == 2 && link.longPages == 1)
        let store = try #require(await pair.ana.engine.store)
        let cursor = try await store.read { db in try db.engineValue("history.cursor") }
        #expect(await cursor.map { String(decoding: $0, as: UTF8.self) } == String(pair.server.historyCount("ana")))
        #expect(await pair.ana.texts(in: pair.conversation) == texts)
        await pair.stop()
    }

    /// No smaller page is left to ask for, and nothing else would start the pass again.
    @Test func aPassGoesOnWhenItsOnlyRecordIsTheLargest() async throws {
        let link = CrawlingLink()
        let (pair, _) = try await Self.unread({ $0.historyPageGap = 0 }, link: link)
        let store = try #require(await pair.ana.engine.store), before = await pair.server.historyCount("ana")
        try await store.write { db in try db.setEngineValue("history.cursor", Data(String(before).utf8)) }
        await pair.server.restoreHistory("ana", [(id: Data(repeating: 7, count: 16), blob: Data(count: 32_829))])
        link.isSlow = true
        await pair.ana.engine.askForOneRecord()
        #expect(await pair.ana.engine.readHistory())
        #expect(link.cutOffs == 1 && link.longPages == 1)
        await pair.stop()
    }

    /// In the log or in the rescan: the stream may outlive the silence, and then nothing else starts it.
    @Test(arguments: [false, true]) func aPassOutlastsALinkThatIsSilentForAWhile(isRescan: Bool) async throws {
        let link = CrawlingLink()
        let (pair, texts) = try await Self.unread(link: link)
        let store = try #require(await pair.ana.engine.store)
        if isRescan { try await store.write { db in try db.setEngineValue("history.rescan-deletions", Data("1".utf8)) } }
        let before = await pair.server.pageLimits(Self.history, of: "ana").count
        link.loseHistoryPages(FixedChoices.messagesHistoryUnreachedTries, after: isRescan ? 1 : 0)
        #expect(await pair.ana.engine.readHistory())
        let asked = await pair.server.pageLimits(Self.history, of: "ana").dropFirst(before)
        #expect(!asked.isEmpty && asked.allSatisfy { $0 == 200 }, "no smaller page for it")
        #expect(try await store.read { db in try db.engineValue("history.rescan-deletions") } == nil)
        try await Self.expectAllRead(pair, texts)
        await pair.stop()
    }

    @Test func aPassGivesUpOnALinkThatStaysSilent() async throws {
        let link = CrawlingLink()
        let (pair, _) = try await Self.unread(link: link)
        link.loseHistoryPages(.max)
        let tries = Mutex(0)
        link.onHistoryPage = { tries.withLock { $0 += 1 } }
        #expect(await !pair.ana.engine.readHistory())
        #expect(tries.withLock { $0 } == FixedChoices.messagesHistoryUnreachedTries + 1)
        await pair.stop()
    }

    /// The most pages of one pass do not end the read below the head, in the log or in the rescan.
    @Test func aPassThatEndsBelowTheHeadGoesOn() async throws {
        let (pair, texts) = try await Self.unread {
            $0.historyPageGap = 0
            $0.historyPagesPerPass = 2
        }
        await pair.server.setLink("ana", perSecond: Self.weak)
        let store = try #require(await pair.ana.engine.store)
        try await store.write { db in try db.setEngineValue("history.rescan-deletions", Data("1".utf8)) }
        let pace = pair.ana.engine.pagePace
        pace.arrived(3_500, to: pace.queuePage, in: AnswerTime(wait: .seconds(1), transfer: .seconds(6)))
        let passes = await pair.ana.engine.historyReadPasses
        #expect(await pair.ana.engine.readHistory())
        #expect(await pair.ana.engine.historyReadPasses > passes + 2)
        #expect(try await store.read { db in try db.engineValue("history.rescan-deletions") } == nil)
        try await Self.expectAllRead(pair, texts)
        await pair.stop()
    }

    @Test func aPassThatGetsNowhereStops() async throws {
        let (pair, _) = try await Self.unread { $0.historyPagesPerPass = 0 }
        #expect(await !pair.ana.engine.readHistory())
        await pair.stop()
    }
}

private final class Starts: Sendable { let times = Mutex<[ContinuousClock.Instant]>([]) }

private extension MessagesEngine {
    var historyPageStart: ContinuousClock.Instant? { scope?.historyPageAsked }
    /// As small as after three cut-offs.
    func askForOneRecord() { scope?.historyPage.wasCutOff(asked: 7) }
}
