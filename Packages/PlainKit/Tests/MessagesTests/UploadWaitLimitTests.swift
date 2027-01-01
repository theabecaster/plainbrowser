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
