import BrowserCore
import Foundation
@testable import Messages
import MessagesCore
import PlainSQLite
import Synchronization
import Testing

/// When a photo or file that did not go up tries again: each item counts its own tries, and the
/// server's `Retry-After` stands whatever else asks for a try.
@Suite(.serialized) struct UploadTriesTests {
    private let media = MediaTests()
    private let ladder = FixedChoices.messagesTransferRetries.count

    private func ready(_ id: String, on device: TestDevice, in pair: Pair) async -> Bool {
        let item = await media.item(id, on: device, in: pair.conversation)
        let all = MediaTests.media(item) + (MediaTests.file(item).map { [$0] } ?? [])
        return !all.isEmpty && all.allSatisfy { $0.state == .ready || $0.kind == .file }
    }

    /// When the open items of a message may try next; empty once all are up.
    private func nextTries(_ id: String, on device: TestDevice) async throws -> [Int64] {
        let client = try #require(ID16(uuidString: id)).bytes
        let store = try #require(await device.engine.store)
        return try await store.read { db in
            try Int64.fetchAll(
                db,
                sql: """
                    SELECT a.next_attempt_at FROM attachment a JOIN message m ON m.id = a.message_id
                    WHERE m.client_id = ? AND a.direction = 1 AND a.state IN (10, 11)
                    """,
                arguments: [client]
            )
        }
    }

    /// The engine has looked at the message and left it: all of its items are up, or one waits.
    private func isSettled(_ id: String, on device: TestDevice) async -> Bool {
        guard await device.engine.uploadCount == 0, let next = try? await nextTries(id, on: device) else { return false }
        return next.isEmpty || next.contains { $0 > 0 }
    }

    /// A pair whose waits of over 1,000 s last until `over` is set.
    private func held(_ over: Flag) async throws -> Pair {
        let hold = ClockHold(bound: .seconds(60))
        hold.set { !over.isSet }
        let pair = try await Pair.make(beforeSleep: { if $0 > 1_000 { await hold.wait() } })
        await pair.server.useClock(pair.clock)
        try await media.introduce(pair)
        return pair
    }

    /// The first item needs every try it has, and the second fails once.
    @Test(.timeLimit(.minutes(3))) func eachItemOfAnAlbumHasItsOwnTries() async throws {
        let pair = try await Pair.make()
        let picks = MediaTests.Picks()
        try await media.introduce(pair)
        await pair.server.hold("PUT /bucket/")
        let photos = (0..<10).map { _ in OutgoingAttachment(kind: .photo, file: picks.photo(320, 240)) }
        let id = await media.send(photos, from: pair.ana, in: pair.conversation)
        for step in 0..<ladder + 2 {
            try await eventually("an item goes up", seconds: 60) { await pair.server.waitingCount("PUT /bucket/") == 1 }
            await pair.server.fail("PUT /bucket/", times: step == ladder ? 0 : 1)
            await pair.server.releaseOne("PUT /bucket/")
        }
        await pair.server.release("PUT /bucket/")
        try await eventually("it ended", seconds: 90) {
            if await self.media.item(id, on: pair.ana, in: pair.conversation)?.delivery == .failed { return true }
            return await self.ready(id, on: pair.ben, in: pair)
        }
        #expect(await media.item(id, on: pair.ana, in: pair.conversation)?.delivery != .failed)
        #expect(await pair.server.exact("POST /v1/attachments") == 10 + ladder + 1)
        await pair.stop()
    }

    @Test(.timeLimit(.minutes(3))) func reconnectsAndRetryLeaveTheServersTime() async throws {
        let over = Flag()
        let pair = try await held(over)
        let picks = MediaTests.Picks()
        await pair.server.fail("/v1/attachments", times: ladder + 1)
        let failed = await media.send([OutgoingAttachment(kind: .photo, file: picks.photo())], from: pair.ana, in: pair.conversation)
        try await eventually("Not Delivered") { await self.media.item(failed, on: pair.ana, in: pair.conversation)?.delivery == .failed }

        let before = await pair.server.reserveTimes.count
        await pair.server.refuse("POST /v1/attachments", times: 1, status: 429, code: "rate_limited", retryAfter: 3_600)
        let refused = await media.send([OutgoingAttachment(kind: .photo, file: picks.photo())], from: pair.ana, in: pair.conversation)
        try await eventually("refused") {
            guard await pair.server.reserveTimes.count > before else { return false }
            return await self.isSettled(refused, on: pair.ana)
        }
        await pair.ana.engine.retry(messageID: failed, conversationID: pair.conversation)
        try await eventually("Retry was looked at") { await self.isSettled(failed, on: pair.ana) }
        for _ in 0..<FixedChoices.messagesTransferRetries.count + 1 {
            await pair.ana.engine.requeueUnanswered()
            try await eventually("the reconnect was looked at") {
                guard await self.isSettled(failed, on: pair.ana) else { return false }
                return await self.isSettled(refused, on: pair.ana)
            }
        }
        #expect(await pair.server.reserveTimes.count == before + 1)
        #expect(await media.item(refused, on: pair.ana, in: pair.conversation)?.delivery == .sending)
        #expect(await media.item(failed, on: pair.ana, in: pair.conversation)?.delivery == .sending)

        over.set()
        try await eventually("both arrive", seconds: 60) {
            guard await self.ready(failed, on: pair.ben, in: pair) else { return false }
            return await self.ready(refused, on: pair.ben, in: pair)
        }
        let times = await pair.server.reserveTimes.dropFirst(before)
        let first = try #require(times.first)
        #expect(times.dropFirst().allSatisfy { $0 >= first + 3_600_000 })
        await pair.stop()
    }

    /// A quota has room for a smaller object; any other limit is for all.
    @Test(.timeLimit(.minutes(2)), arguments: ["quota", "rate_limited"]) func aSmallerFileGoesWhereAQuotaRefusedAPhoto(code: String) async throws {
        let over = Flag()
        let pair = try await held(over)
        let picks = MediaTests.Picks()
        let before = await pair.server.reserveTimes.count
        await pair.server.refuse("POST /v1/attachments", times: 1, status: 429, code: code, retryAfter: 3_600)
        let photo = await media.send([OutgoingAttachment(kind: .photo, file: picks.photo())], from: pair.ana, in: pair.conversation)
        try await eventually("refused") {
            guard await pair.server.reserveTimes.count > before else { return false }
            return await self.isSettled(photo, on: pair.ana)
        }
        let file = await media.send(
            [OutgoingAttachment(kind: .file, file: picks.file("a.txt", bytes: 300), name: "a.txt")], from: pair.ana, in: pair.conversation
        )
        try await eventually("the file was looked at") { await self.isSettled(file, on: pair.ana) }
        #expect(try await nextTries(file, on: pair.ana).isEmpty == (code == "quota"))
        #expect(await pair.server.reserveTimes.count == before + (code == "quota" ? 2 : 1))
        over.set()
        try await eventually("both arrive", seconds: 60) {
            guard await self.ready(photo, on: pair.ben, in: pair) else { return false }
            return await self.ready(file, on: pair.ben, in: pair)
        }
        await pair.stop()
    }

    @Test(.timeLimit(.minutes(2))) func aFullQuotaLetsAnObjectThatIsUpFinish() async throws {
        let over = Flag()
        let pair = try await held(over)
        let picks = MediaTests.Picks()
        await pair.server.hold("/finalize")
        let first = await media.send([OutgoingAttachment(kind: .photo, file: picks.photo())], from: pair.ana, in: pair.conversation)
        try await eventually("up") { await pair.server.waitingCount("/finalize") == 1 }
        await pair.server.refuse("POST /v1/attachments", times: 1, status: 429, code: "quota", retryAfter: 3_600)
        let second = await media.send([OutgoingAttachment(kind: .photo, file: picks.photo())], from: pair.ana, in: pair.conversation)
        try await eventually("refused") {
            guard await pair.server.refusalsLeft("POST /v1/attachments") == 0 else { return false }
            return ((try? await self.nextTries(second, on: pair.ana)) ?? []).contains { $0 > 0 }
        }
        await pair.server.release("/finalize")
        try await eventually("the first arrives") { await self.ready(first, on: pair.ben, in: pair) }
        #expect(await media.item(second, on: pair.ana, in: pair.conversation)?.delivery == .sending)
        over.set()
        try await eventually("the second arrives", seconds: 60) { await self.ready(second, on: pair.ben, in: pair) }
        await pair.stop()
    }

    /// The refusal comes while the first photo is sealed, or while it goes up.
    @Test(.timeLimit(.minutes(2)), arguments: ["sealed", "goes up"]) func aRefusalMeanwhileHoldsTheNextRequest(while step: String) async throws {
        let over = Flag()
        let pair = try await held(over)
        let picks = MediaTests.Picks()
        let sealed = Flag(), goOn = Flag()
        let pause = ClockHold(bound: .seconds(60))
        pause.set { !goOn.isSet }
        if step == "sealed" {
            await pair.ana.engine.setUploadSealedForTest {
                if sealed.isSet { return }
                sealed.set()
                await pause.wait()
            }
        } else {
            await pair.server.hold("PUT /bucket/")
        }
        let first = await media.send([OutgoingAttachment(kind: .photo, file: picks.photo())], from: pair.ana, in: pair.conversation)
        try await eventually("the first photo is \(step)") {
            if step == "sealed" { return sealed.isSet }
            return await pair.server.waitingCount("PUT /bucket/") == 1
        }
        await pair.server.refuse("POST /v1/attachments", times: 1, status: 429, code: "rate_limited", retryAfter: 3_600)
        let second = await media.send([OutgoingAttachment(kind: .photo, file: picks.photo())], from: pair.ana, in: pair.conversation)
        try await eventually("refused") { ((try? await self.nextTries(second, on: pair.ana)) ?? []).contains { $0 > 0 } }
        let reserves = await pair.server.reserveTimes.count
        goOn.set()
        await pair.server.release("PUT /bucket/")
        try await eventually("the first photo was looked at") { await self.isSettled(first, on: pair.ana) }
        #expect(await pair.server.reserveTimes.count == reserves)
        #expect(await pair.server.count("/finalize") == 0)
        over.set()
        try await eventually("both arrive", seconds: 60) {
            guard await self.ready(first, on: pair.ben, in: pair) else { return false }
            return await self.ready(second, on: pair.ben, in: pair)
        }
        await pair.stop()
    }

    /// The times were stored while the device's clock was a month ahead.
    @Test(.timeLimit(.minutes(2))) func aClockPutBackLeavesNoPhotoWaiting() async throws {
        let over = Flag()
        let pair = try await held(over)
        let picks = MediaTests.Picks()
        await pair.server.refuse("POST /v1/attachments", times: 1, status: 429, code: "rate_limited", retryAfter: 3_600)
        let photo = await media.send([OutgoingAttachment(kind: .photo, file: picks.photo())], from: pair.ana, in: pair.conversation)
        try await eventually("refused") {
            guard await pair.server.refusalsLeft("POST /v1/attachments") == 0 else { return false }
            return await self.isSettled(photo, on: pair.ana)
        }
        let month: UInt64 = 30 * 86_400_000
        var ahead = ReserveWaits()
        ahead.add(until: pair.clock.now + month + 3_600_000, bytes: 0, now: pair.clock.now + month)
        let stored = try JSONEncoder().encode(ahead)
        let store = try #require(await pair.ana.engine.store)
        try await store.write { db in
            try db.setEngineValue("uploads.reserve-waits", stored)
            try db.execute(sql: "UPDATE attachment SET next_attempt_at = next_attempt_at + ? WHERE next_attempt_at > 0", arguments: [Int64(month)])
        }
        await pair.ana.engine.startDueTransfers()
        try await eventually("it arrives", seconds: 20) { await self.ready(photo, on: pair.ben, in: pair) }
        over.set()
        await pair.stop()
    }

    @Test func aWaitHoldsWhatIsAtLeastAsLarge() {
        var waits = ReserveWaits()
        waits.add(until: 5_000, bytes: 100, now: 1_000)
        #expect(waits.until(bytes: 100, now: 1_000) == 5_000 && waits.until(bytes: 99, now: 1_000) == nil)
        waits.add(until: 3_000, bytes: 40, now: 1_000)
        #expect(waits.until(bytes: 50, now: 1_000) == 3_000 && waits.until(bytes: 100, now: 1_000) == 5_000)
        // Over.
        #expect(waits.until(bytes: 50, now: 3_000) == nil)
        // A later one for smaller objects says all that the others do.
        waits.add(until: 9_000, bytes: 0, now: 1_000)
        #expect(waits.waits == [.init(until: 9_000, bytes: 0)])
    }

    @Test func aClockPutBackEndsAWait() {
        var waits = ReserveWaits()
        let day = UInt64(FixedChoices.messagesRetryAfterRange.upperBound * 1000)
        waits.add(until: 10 * day, bytes: 0, now: 9 * day)
        #expect(waits.until(bytes: 1, now: 9 * day) == 10 * day)
        let spread = UInt64(FixedChoices.messagesTransferServerSpread * 1000)
        #expect(waits.until(bytes: 1, now: 9 * day - spread) == 10 * day)
        #expect(waits.until(bytes: 1, now: 9 * day - spread - 1) == nil)
    }

    /// Phones that failed together ask again at different times, and none before the server said.
    @Test func theWaitsOfATransferAreSpread() async throws {
        let random = Mutex(0.0)
        let pair = try await Pair.make(configureAna: { $0.random = { random.withLock { $0 } } })
        let ana = pair.ana.engine, step = FixedChoices.messagesTransferRetries[1]
        for (value, share, named) in [(0.0, 0.8, 60.0), (0.5, 1.0, 66.0), (1.0, 1.2, 72.0)] {
            random.withLock { $0 = value }
            #expect(abs(await ana.transferWait(1) - step * share) < 0.001)
            let now = await ana.nowMs, time = await ana.timeNamed(60, status: 503).time
            #expect(time >= now + UInt64(named * 1000) && time < now + UInt64(named * 1000) + 5000)
            // A long one by no more than the limit, which a stored time may have too.
            let day = await ana.timeNamed(FixedChoices.messagesRetryAfterRange.upperBound, status: 429).time
            #expect(day <= ReserveWaits.furthest(from: await ana.nowMs))
        }
        await pair.stop()
    }

    @Test(arguments: [true, false]) func aTransferThatFailedWaitsASpreadTime(isUpload: Bool) async throws {
        let pair = try await Pair.make(configureAna: { $0.random = { 1 } })
        let picks = MediaTests.Picks(), (from, to) = isUpload ? (pair.ana, pair.ben) : (pair.ben, pair.ana)
        try await media.introduce(pair)
        if isUpload { await pair.server.refuse("POST /v1/attachments", times: 1, status: 500, code: "internal") }
        let file = OutgoingAttachment(kind: .file, file: picks.file("a.bin", bytes: 20_000), name: "a.bin")
        let id = await media.send([file], from: from, in: pair.conversation)
        try await eventually("the message is there") { MediaTests.file(await media.item(id, on: to, in: pair.conversation)) != nil }
        if !isUpload {
            await pair.server.cutDownloads(after: [0])
            await to.engine.loadAttachment(messageID: id, index: 0, conversationID: pair.conversation)
            try await eventually("the file is here") { MediaTests.file(await media.item(id, on: to, in: pair.conversation))?.state == .ready }
        }
        let first = FixedChoices.messagesTransferRetries[0], longest = first * (1 + FixedChoices.messagesTransferJitter)
        #expect(pair.sleeps.all.contains { $0 > first && $0 <= longest })
        await pair.stop()
    }
}
