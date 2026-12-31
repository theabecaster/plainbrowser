import BrowserCore
import Foundation
@testable import Messages
import MessagesCore
import PlainSQLite
import Testing

/// Pages of the queue and the history log on a link too slow for a whole one.
@Suite(.serialized) struct PageSizeTests {
    private static let queue = "/v1/queue", history = "/v1/history/records"

    /// Ben is away while Ana sends `count` texts.
    private static func waiting(_ count: Int) async throws -> (pair: Pair, texts: [String]) {
        let pair = try await Pair.make()
        _ = await pair.ana.send("hi", in: pair.conversation)
        try await eventually("Ben has hi") { await pair.ben.texts(in: pair.conversation) == ["hi"] }
        try await pair.ben.engine.closeForTest()
        let texts = (0..<count).map { "text \($0)" }
        for text in texts { _ = await pair.ana.send(text, in: pair.conversation) }
        try await eventually("the server has them") { await pair.ana.item(texts.last ?? "", in: pair.conversation)?.delivery == .sent }
        return (pair, ["hi"] + texts)
    }

    @Test func aPageTheLinkCutsOffIsAskedForSmaller() async throws {
        let (pair, texts) = try await Self.waiting(40)
        let before = await pair.server.pageLimits(Self.queue, of: "ben").count
        await pair.server.carryRows(10, to: "ben")
        var drains = 0
        while drains < 20, await !pair.ben.engine.drainQueue() { drains += 1 }
        #expect(await pair.ben.texts(in: pair.conversation) == texts)
        let asked = await Array(pair.server.pageLimits(Self.queue, of: "ben").dropFirst(before))
        #expect(asked.starts(with: [200, 25, 7]), "\(asked)")
        // A better link: back to whole pages.
        for n in 0..<20 { _ = await pair.ana.send("more \(n)", in: pair.conversation) }
        try await eventually("the server has them") { await pair.ana.item("more 19", in: pair.conversation)?.delivery == .sent }
        #expect(await !pair.ben.engine.drainQueue())
        #expect(await pair.ben.engine.queuePageRows < FixedChoices.messagesQueuePage)
        await pair.server.carryRows(nil, to: "ben")
        #expect(await pair.ben.engine.drainQueue())
        #expect(await pair.ben.engine.queuePageRows == FixedChoices.messagesQueuePage)
        await pair.stop()
    }

    @Test func aGoodLinkTakesOneWholePage() async throws {
        let (pair, texts) = try await Self.waiting(40)
        let before = await pair.server.pageLimits(Self.queue, of: "ben").count
        #expect(await pair.ben.engine.drainQueue())
        #expect(await pair.server.pageLimits(Self.queue, of: "ben").dropFirst(before) == [FixedChoices.messagesQueuePage])
        #expect(await pair.ben.texts(in: pair.conversation) == texts)
        await pair.stop()
    }

    /// No network, or an answer that refuses: the page's size had no part in it.
    @Test func otherFailuresKeepTheSize() async throws {
        let (pair, _) = try await Self.waiting(1)
        let before = await pair.server.pageLimits(Self.queue, of: "ben").count
        await pair.server.fail(Self.queue, times: 1, of: "ben")
        #expect(await !pair.ben.engine.drainQueue())
        await pair.server.refuse("GET /v1/queue", times: 1, status: 503, code: "internal", forAccount: "ben")
        #expect(await !pair.ben.engine.drainQueue())
        #expect(await pair.ben.engine.drainQueue())
        #expect(await pair.server.pageLimits(Self.queue, of: "ben").dropFirst(before) == [200, 200, 200])
        await pair.stop()
    }

    @Test func theSizeFollowsTheLink() {
        let size = PageSize(whole: 200)
        size.wasCutOff(asked: 200)
        size.wasCutOff(asked: 200)
        #expect(size.rows == 25)
        // 20 kbit/s: the whole page would not come in time.
        size.arrived(rows: 25, after: .seconds(12))
        #expect(size.rows == 25)
        size.wasCutOff(asked: 25)
        size.wasCutOff(asked: 7)
        #expect(size.rows == 1)
        size.wasCutOff(asked: 1)
        #expect(size.rows == 1)
        // An empty page tells nothing of the speed.
        size.arrived(rows: 0, after: .milliseconds(100))
        #expect(size.rows == 1)
        // One step at a time, however fast.
        size.arrived(rows: 1, after: .milliseconds(20))
        #expect(size.rows == 7)
        size.arrived(rows: 7, after: .seconds(4))
        #expect(size.rows == 25)
        // A good link: whole at once. A slow page that did arrive takes nothing away.
        size.arrived(rows: 25, after: .milliseconds(300))
        #expect(size.rows == 200)
        size.arrived(rows: 200, after: .seconds(50))
        #expect(size.rows == 200)
    }

    @Test func aHistoryPageTheLinkCutsOffIsAskedForSmaller() async throws {
        let pair = try await Pair.make()
        for n in 0..<20 { _ = await pair.ana.send("text \(n)", in: pair.conversation) }
        // Ben's phone uploads a record for each message it has.
        try await eventually("Ben's log") { await pair.server.historyCount("ben") >= 20 }
        try await pair.ben.engine.closeForTest()
        let store = try #require(await pair.ben.engine.store)
        try await store.write { db in try db.setEngineValue("history.cursor", Data("0".utf8)) }
        let before = await pair.server.pageLimits(Self.history, of: "ben").count
        await pair.server.carryRows(10, to: "ben")
        // One pass: nothing else would start the next one.
        #expect(await pair.ben.engine.readHistory())
        let asked = await Array(pair.server.pageLimits(Self.history, of: "ben").dropFirst(before))
        #expect(asked.starts(with: [200, 25, 7]), "\(asked)")
        await pair.stop()
    }
}
