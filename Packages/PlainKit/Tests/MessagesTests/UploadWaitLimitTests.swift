import BrowserCore
import Foundation
@testable import Messages
import MessagesCore
import PlainSQLite
import Testing

/// A 5xx that names a long wait holds photos and files no longer than `messagesServerWaitLimit`
/// (docs/messages-api.md §9).
@Suite(.serialized) struct UploadWaitLimitTests {
    private let media = MediaTests()

    enum Request: CaseIterable {
        case reserve, finalize, part, finalizeOfParts

        var path: String {
            switch self {
            case .reserve: "POST /v1/attachments"
            case .part: "PUT /v1/attachments/"
            case .finalize, .finalizeOfParts: "/finalize"
            }
        }
        var isInParts: Bool { self == .part || self == .finalizeOfParts }
    }

    private struct Sending {
        let pair: Pair
        let id: String

        func item() async throws -> (next: Int64, attempts: Int64) {
            let store = try #require(await pair.ana.engine.store)
            let row = try await store.read { db in
                try Row.fetchOne(db, sql: "SELECT next_attempt_at, attempts FROM attachment WHERE direction = 1").map {
                    (next: $0["next_attempt_at"] as Int64, attempts: $0["attempts"] as Int64)
                }
            }
            return try #require(row)
        }

        func waits() async -> Bool? { await MediaTests().item(id, on: pair.ana, in: pair.conversation)?.uploadWaits }
    }

    /// Refused, and the engine has let go of it. Waits of over 50 s last until `over` is set.
    private func refused(_ request: Request, times: Int, status: Int, wait: Double, _ over: Flag, _ picks: MediaTests.Picks) async throws -> Sending {
        let hold = ClockHold(bound: .seconds(60))
        hold.set { !over.isSet }
        let pair = try await Pair.make(beforeSleep: { if $0 > 50 { await hold.wait() } })
        try await media.introduce(pair)
        if request.isInParts {
            await pair.server.setTakesParts(true)
            let store = try #require(await pair.ana.engine.store)
            try await store.write { db in
                try db.execute(sql: """
                    CREATE TEMP TRIGGER in_parts AFTER INSERT ON main.attachment WHEN NEW.direction = 1
                    BEGIN UPDATE attachment SET whole_cut = 1 WHERE id = NEW.id; END
                    """)
            }
        }
        await pair.server.refuse(request.path, times: times, status: status, code: status == 429 ? "rate_limited" : "unavailable", retryAfter: wait)
        let file = OutgoingAttachment(kind: .file, file: picks.file("a.bin", bytes: 100_000), name: "a.bin")
        let id = await media.send([file], from: pair.ana, in: pair.conversation)
        let s = Sending(pair: pair, id: id)
        try await eventually("refused") {
            guard await pair.server.refusalsLeft(request.path) == times - 1, await pair.ana.engine.uploadCount == 0 else { return false }
            return ((try? await s.item())?.next ?? 0) > 0
        }
        return s
    }

    /// More refusals than an upload has tries: none of them counts, and it goes once the server is back.
    @Test(.timeLimit(.minutes(2)), arguments: Request.allCases) func anHourNamedByA503HoldsAMinute(request: Request) async throws {
        let over = Flag(), picks = MediaTests.Picks()
        defer { over.set() }
        let s = try await refused(request, times: FixedChoices.messagesTransferRetries.count + 2, status: 503, wait: 3_600, over, picks)
        let (next, attempts) = try await s.item()
        #expect(attempts == 0)
        let left = next - Int64(s.pair.clock.now)
        #expect(left > 0 && left <= 70_000)
        over.set()
        try await eventually("Ben has it", seconds: 60) { MediaTests.file(await media.item(s.id, on: s.pair.ben, in: s.pair.conversation)) != nil }
        #expect(await s.pair.server.refusalsLeft(request.path) == 0)
        #expect(!s.pair.sleeps.all.contains { $0 > 3_500 && $0 < 3_700 })
        await s.pair.stop()
    }

    /// A limit of Plain's own, such as a day's.
    @Test(.timeLimit(.minutes(2)), arguments: Request.allCases) func aDayNamedByA429StaysADay(request: Request) async throws {
        let over = Flag(), picks = MediaTests.Picks()
        defer { over.set() }
        let s = try await refused(request, times: 1, status: 429, wait: 86_400, over, picks)
        let (next, attempts) = try await s.item()
        #expect(attempts == 1)
        // The clock may have moved a little since.
        #expect(next - Int64(s.pair.clock.now) > 86_000_000)
        await s.pair.stop()
    }

    /// After ten minutes, by itself. A try that is refused again changes nothing; what goes up ends it.
    @Test(.timeLimit(.minutes(2)), arguments: Request.allCases) func anUploadHeldForLongSaysThatItWaits(request: Request) async throws {
        let over = Flag(), picks = MediaTests.Picks()
        defer { over.set() }
        let s = try await refused(request, times: 1_000, status: 503, wait: 3_600, over, picks)
        #expect(await s.waits() == false)
        let told = await s.pair.ana.probe.changes
        s.pair.clock.advance(FixedChoices.messagesOutboxGiveUpAfter)
        over.set()
        try await eventually("it says so") { await s.waits() == true }
        #expect(await s.pair.ana.probe.changes > told)
        await s.pair.server.hold(request.path)
        for _ in 0 ..< 3 {
            try await eventually("it asks again") { await s.pair.server.waitingCount(request.path) == 1 }
            #expect(await s.waits() == true)
            await s.pair.server.releaseNext(request.path)
        }
        try await eventually("once more") { await s.pair.server.waitingCount(request.path) == 1 }
        #expect(await media.item(s.id, on: s.pair.ana, in: s.pair.conversation)?.delivery == .sending)
        await s.pair.server.refuse(request.path, times: 0, status: 503, code: "unavailable")
        let next: String? = switch request {
        case .reserve: "PUT /bucket/"
        case .part: "/finalize"
        case .finalize, .finalizeOfParts: nil
        }
        if let next { await s.pair.server.hold(next) }
        await s.pair.server.release(request.path)
        if let next {
            try await eventually("it goes on") { await s.pair.server.waitingCount(next) == 1 }
            try await eventually("the bar is back") { await s.waits() == false }
            await s.pair.server.release(next)
        }
        try await eventually("Ben has it", seconds: 60) { MediaTests.file(await media.item(s.id, on: s.pair.ben, in: s.pair.conversation)) != nil }
        #expect(await s.waits() == false)
        await s.pair.stop()
    }

    /// Some of it is stored, and the next part is refused each minute. Each try asks the server what it has, and
    /// is told: that is no byte more, and the bar does not come back in between.
    @Test(.timeLimit(.minutes(2))) func whatTheServerHasDoesNotEndTheWords() async throws {
        let over = Flag(), picks = MediaTests.Picks(), part = Request.part.path
        defer { over.set() }
        let s = try await refused(.part, times: 1, status: 503, wait: 3_600, over, picks)
        let server = s.pair.server, probe = s.pair.ana.probe
        await server.hold(part)
        s.pair.clock.advance(FixedChoices.messagesOutboxGiveUpAfter)
        over.set()
        try await eventually("a part") { await server.waitingCount(part) == 1 }
        await server.releaseNext(part)
        try await eventually("it is stored, and the next one comes") {
            let stored = await server.partLog.count, waiting = await server.waitingCount(part)
            return stored == 1 && waiting == 1
        }
        await server.refuse(part, times: 1_000, status: 503, code: "unavailable", retryAfter: 3_600)
        await server.releaseNext(part)
        try await eventually("it says so") { await s.waits() == true }
        func questions() async -> Int { await server.requests.filter { $0.hasPrefix("GET /v1/attachments/") && $0.hasSuffix("/parts") }.count }
        try await eventually("the next try") { await server.waitingCount(part) == 1 }
        let told = await probe.changes, asked = await questions()
        for round in 1 ... 4 {
            await server.releaseNext(part)
            try await eventually("try \(round)") { await server.waitingCount(part) == 1 }
            #expect(await questions() == asked + round)
            #expect(await s.waits() == true)
        }
        #expect(await probe.changes == told, "the chat had nothing new to show")
        await server.refuse(part, times: 0, status: 503, code: "unavailable")
        await server.release(part)
        try await eventually("Ben has it", seconds: 60) { MediaTests.file(await media.item(s.id, on: s.pair.ben, in: s.pair.conversation)) != nil }
        #expect(await s.waits() == false)
        await s.pair.stop()
    }

    /// A new launch finds it in the store. A limit does not say so. A cut connection neither
    /// ends it nor brings it.
    @Test(.timeLimit(.minutes(2)), arguments: [503, 429]) func onlyAServerThatFailedSaysSo(status: Int) async throws {
        let over = Flag(), picks = MediaTests.Picks(), path = Request.reserve.path
        defer { over.set() }
        let s = try await refused(.reserve, times: 1, status: status, wait: 3_600, over, picks)
        let ana = s.pair.ana.engine, server = s.pair.server
        let store = try #require(await ana.store)
        try await store.write { db in
            try db.execute(sql: "UPDATE outbox SET created_at = created_at - ?", arguments: [Int64(FixedChoices.messagesOutboxGiveUpAfter * 1000)])
        }
        await ana.showHeldUploads()
        #expect(await s.waits() == (status == 503))
        await server.hold(path)
        over.set()
        try await eventually("it asks again") { await server.waitingCount(path) == 1 }
        #expect(await s.waits() == (status == 503))
        await server.fail("/v1/attachments", times: 1)
        await server.releaseNext(path)
        try await eventually("the try after the cut") { await server.waitingCount(path) == 1 }
        #expect(await s.waits() == (status == 503))
        await server.release(path)
        try await eventually("Ben has it", seconds: 60) { MediaTests.file(await media.item(s.id, on: s.pair.ben, in: s.pair.conversation)) != nil }
        await s.pair.stop()
    }

    @Test func onlyALongTimeOfA5xxIsCut() async throws {
        let pair = try await Pair.make(activate: false, configureAna: { $0.random = { 1 } })
        let ana = pair.ana.engine
        for (wait, status, named, isCut) in [(3_600.0, 503, 70.0, true), (61, 500, 70, true), (60, 503, 72, false), (3_600, 429, 3_630, false), (3_600, 409, 3_630, false)] {
            let now = await ana.nowMs, answer = await ana.timeNamed(wait, status: status)
            #expect(answer.isCut == isCut)
            #expect(answer.time >= now + UInt64(named * 1000) && answer.time < now + UInt64(named * 1000) + 5_000)
        }
        await pair.stop()
    }
}
