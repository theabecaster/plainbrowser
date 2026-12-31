import BrowserCore
import Foundation
@testable import Messages
import MessagesCore
import PlainSQLite
import Testing

extension MessagesEngine {
    var openReserves: [String: OpenReserve] { scope?.openReserves ?? [:] }
    var stagingPath: String? { scope?.stagingFolder?.path }

    /// The sealed files this session has on disk.
    var sealedFiles: [String] {
        guard let folder = scope?.stagingFolder else { return [] }
        return ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0.hasSuffix(".sealed") }
    }
}

/// One upload makes one object on the server, whatever answer or write is lost on the way, and leaves
/// nothing behind.
@Suite(.serialized) struct UploadReserveTests {
    private let media = MediaTests()
    private let ladder = FixedChoices.messagesTransferRetries.count

    private func states(_ id: String, on device: TestDevice, in pair: Pair) async -> [MessageAttachment.State] {
        MediaTests.media(await media.item(id, on: device, in: pair.conversation)).map(\.state)
    }

    private func arrives(_ id: String, in pair: Pair) async throws {
        try await eventually("Ben has it", seconds: 60) {
            let all = await self.states(id, on: pair.ben, in: pair)
            return !all.isEmpty && all.allSatisfy { $0 == .ready }
        }
    }

    private func photo(_ picks: MediaTests.Picks) -> OutgoingAttachment { OutgoingAttachment(kind: .photo, file: picks.photo(320, 240)) }

    /// The running upload of the only message that has one.
    private func upload(on device: TestDevice) async throws -> (message: Int64, upload: UploadTask) {
        let running = await device.engine.uploadTasks
        #expect(running.count == 1)
        let first = try #require(running.first)
        return (first.key, first.value)
    }

    @Test(.timeLimit(.minutes(2)), arguments: ["POST /v1/attachments", "PUT /bucket/", "/finalize"]) func aLostAnswerMakesNoSecondObject(path: String) async throws {
        let pair = try await Pair.make()
        let picks = MediaTests.Picks()
        try await media.introduce(pair)
        await pair.server.loseAnswer(path, times: 2)
        let id = await media.send([photo(picks)], from: pair.ana, in: pair.conversation)
        try await arrives(id, in: pair)
        #expect(await pair.server.attachments.count == 1)
        #expect(await pair.server.count("PUT /bucket/") == 1)
        #expect(await pair.ana.engine.openReserves.isEmpty)
        #expect(await pair.ana.engine.sealedFiles.isEmpty)
        await pair.stop()
    }

    /// The bytes did not get there: the same ones go to the same object.
    @Test(.timeLimit(.minutes(2)), arguments: ["no answer", "503"]) func aPutThatDidNotArriveIsRepeated(after end: String) async throws {
        let pair = try await Pair.make()
        let picks = MediaTests.Picks()
        try await media.introduce(pair)
        if end == "503" {
            await pair.server.refuse("PUT /bucket/", times: 1, status: 503, code: "unavailable")
        } else {
            await pair.server.fail("PUT /bucket/", times: 1)
        }
        let id = await media.send([photo(picks)], from: pair.ana, in: pair.conversation)
        try await arrives(id, in: pair)
        // Cut, it asks for parts, which this server does not know: another reserve, of the same bytes.
        #expect(await pair.server.attachments.count == (end == "503" ? 1 : 2))
        #expect(await pair.server.count("PUT /bucket/") == 2)
        #expect(await pair.ana.engine.openReserves.isEmpty)
        #expect(await pair.ana.engine.sealedFiles.isEmpty)
        await pair.stop()
    }

    /// Storage ends a body that stood still with a 400 or a 408, and has nothing of it.
    @Test(.timeLimit(.minutes(2)), arguments: [400, 408]) func aStalledPutMakesANewReserve(status: Int) async throws {
        let pair = try await Pair.make()
        let picks = MediaTests.Picks()
        try await media.introduce(pair)
        await pair.server.refuse("PUT /bucket/", times: ladder, status: status, code: "RequestTimeout")
        let id = await media.send([photo(picks)], from: pair.ana, in: pair.conversation)
        try await eventually("it ended", seconds: 60) {
            if await self.media.item(id, on: pair.ana, in: pair.conversation)?.delivery == .failed { return true }
            return await self.states(id, on: pair.ben, in: pair) == [.ready]
        }
        #expect(await media.item(id, on: pair.ana, in: pair.conversation)?.delivery != .failed)
        #expect(await pair.server.attachments.count == ladder + 1)
        #expect(await pair.server.count("/finalize") == 1)
        #expect(await pair.ana.engine.sealedFiles.isEmpty)
        await pair.stop()
    }

    /// One refused each time still ends, and any other refusal ends it at once.
    @Test(.timeLimit(.minutes(2)), arguments: [400, 411]) func aRefusedPutEnds(status: Int) async throws {
        let pair = try await Pair.make()
        let picks = MediaTests.Picks()
        try await media.introduce(pair)
        await pair.server.refuse("PUT /bucket/", times: 100, status: status, code: "refused")
        let id = await media.send([photo(picks)], from: pair.ana, in: pair.conversation)
        try await eventually("Not Delivered", seconds: 60) { await self.media.item(id, on: pair.ana, in: pair.conversation)?.delivery == .failed }
        #expect(await pair.server.count("PUT /bucket/") == (status == 400 ? ladder + 1 : 1))
        await pair.stop()
    }

    /// The server ended the object while its finalize had no answer, and the photo is on its last try.
    @Test(.timeLimit(.minutes(2)), arguments: [410: "gone", 404: "not_found", 422: "checksum_mismatch"].sorted { $0.key < $1.key })
    func anObjectThatEndedIsReplacedInTheSameTry(status: Int, code: String) async throws {
        let pair = try await Pair.make()
        let picks = MediaTests.Picks()
        try await media.introduce(pair)
        await pair.server.fail("/finalize", times: ladder)
        await pair.server.refuse("/finalize", times: 1, status: status, code: code)
        let id = await media.send([photo(picks)], from: pair.ana, in: pair.conversation)
        try await eventually("it ended", seconds: 60) {
            if await self.media.item(id, on: pair.ana, in: pair.conversation)?.delivery == .failed { return true }
            return await self.states(id, on: pair.ben, in: pair) == [.ready]
        }
        #expect(await media.item(id, on: pair.ana, in: pair.conversation)?.delivery != .failed)
        #expect(await pair.server.attachments.count == 2)
        await pair.stop()
    }

    /// The first photo is up without an answer, and the second meets a full quota.
    @Test(.timeLimit(.minutes(2))) func aFullQuotaLetsAFinalizeBeRepeated() async throws {
        let over = Flag()
        let hold = ClockHold(bound: .seconds(60))
        hold.set { !over.isSet }
        let pair = try await Pair.make(beforeSleep: { if $0 > 1_000 { await hold.wait() } })
        await pair.server.useClock(pair.clock)
        let picks = MediaTests.Picks()
        try await media.introduce(pair)
        await pair.server.hold("/finalize")
        let first = await media.send([photo(picks)], from: pair.ana, in: pair.conversation)
        try await eventually("up") { await pair.server.waitingCount("/finalize") == 1 }
        let reserves = await pair.server.reserveTimes.count
        await pair.server.refuse("POST /v1/attachments", times: 1, status: 429, code: "quota", retryAfter: 3_600)
        let second = await media.send([photo(picks)], from: pair.ana, in: pair.conversation)
        try await eventually("refused") {
            guard await pair.server.refusalsLeft("POST /v1/attachments") == 0 else { return false }
            return await pair.ana.engine.uploadCount == 1
        }
        await pair.server.loseAnswer("/finalize", times: 1)
        await pair.server.release("/finalize")
        try await eventually("the first arrives", seconds: 20) { await self.states(first, on: pair.ben, in: pair) == [.ready] }
        #expect(await pair.server.count("/finalize") == 2)
        #expect(await pair.server.reserveTimes.count == reserves + 1)
        #expect(await media.item(second, on: pair.ana, in: pair.conversation)?.delivery == .sending)
        over.set()
        try await arrives(second, in: pair)
        await pair.stop()
    }

    /// The server gives its first answer again, whose address lived 5 minutes. The ladder's last try is
    /// the first after that.
    @Test(.timeLimit(.minutes(2)), arguments: ["reserve", "PUT"]) func anAddressThatRanOutMakesANewReserve(without answer: String) async throws {
        let pair = try await Pair.make()
        let picks = MediaTests.Picks()
        await pair.server.useClock(pair.clock)
        try await media.introduce(pair)
        if answer == "PUT" {
            await pair.server.fail("PUT /bucket/", times: ladder)
        } else {
            await pair.server.loseAnswer("POST /v1/attachments", times: ladder)
        }
        let id = await media.send([photo(picks)], from: pair.ana, in: pair.conversation)
        try await eventually("it ended", seconds: 60) {
            if await self.media.item(id, on: pair.ana, in: pair.conversation)?.delivery == .failed { return true }
            return await self.states(id, on: pair.ben, in: pair) == [.ready]
        }
        #expect(await media.item(id, on: pair.ana, in: pair.conversation)?.delivery != .failed)
        // The first try after a cut asks for parts under a key of its own.
        #expect(await pair.server.attachments.count == (answer == "PUT" ? 3 : 2))
        #expect(await pair.server.count("PUT /bucket/") == (answer == "PUT" ? ladder + 1 : 1))
        await pair.stop()
    }

    /// From the reserve or from the finalize on, no write to the row is stored.
    @Test(.timeLimit(.minutes(2)), arguments: ["POST /v1/attachments", "/finalize"]) func aWriteThatFailsMakesNoSecondObject(from path: String) async throws {
        let pair = try await Pair.make()
        let picks = MediaTests.Picks()
        try await media.introduce(pair)
        await pair.server.hold(path)
        let id = await media.send([photo(picks)], from: pair.ana, in: pair.conversation)
        try await eventually("asked") { await pair.server.waitingCount(path) == 1 }
        try await pair.ana.failWrites(.update, on: "attachment")
        await pair.server.release(path)
        try await eventually("finalized again") { await pair.server.count("/finalize") >= 2 }
        try await pair.ana.healWrites(.update, on: "attachment")
        try await arrives(id, in: pair)
        #expect(await pair.server.attachments.count == 1)
        #expect(await pair.server.count("PUT /bucket/") == 1)
        await pair.stop()
    }

    /// The first photo is up, the second is not, and Retry comes after the server deleted the first.
    @Test(.timeLimit(.minutes(3))) func retryAfterAnObjectExpiredSendsItAgain() async throws {
        let pair = try await Pair.make()
        let picks = MediaTests.Picks()
        await pair.server.useClock(pair.clock)
        try await media.introduce(pair)
        await pair.server.setAttachmentLife(2 * 86_400)
        await pair.server.hold("/finalize")
        let id = await media.send([photo(picks), photo(picks)], from: pair.ana, in: pair.conversation)
        try await eventually("the first is up") { await pair.server.waitingCount("/finalize") == 1 }
        await pair.server.fail("PUT /bucket/", times: ladder + 1)
        await pair.server.release("/finalize")
        try await eventually("Not Delivered", seconds: 60) { await self.media.item(id, on: pair.ana, in: pair.conversation)?.delivery == .failed }
        pair.clock.advance(2 * 86_400)
        // Server time runs on the device's own clock, which the test's does not move.
        await pair.ana.engine.config.serverTime.observe(serverMs: pair.clock.now)
        await pair.server.setAttachmentLife(30 * 86_400)
        await pair.ana.engine.retry(messageID: id, conversationID: pair.conversation)
        try await eventually("both were loaded", seconds: 60) {
            let all = await self.states(id, on: pair.ben, in: pair)
            return all.count == 2 && all.allSatisfy { $0 == .ready || $0 == .unavailable }
        }
        #expect(await states(id, on: pair.ben, in: pair) == [.ready, .ready])
        await pair.stop()
    }

    /// The first photo's object has 2 days when the second is up. 12 hours before its end a message
    /// could still be on its way; past it, it is gone.
    @Test(.timeLimit(.minutes(2)), arguments: [1.5, 3]) func anObjectThatEndsWhileTheAlbumGoesUpIsReplaced(days: Double) async throws {
        let pair = try await Pair.make()
        let picks = MediaTests.Picks()
        await pair.server.useClock(pair.clock)
        try await media.introduce(pair)
        await pair.server.setAttachmentLife(2 * 86_400)
        await pair.server.hold("/finalize")
        let id = await media.send([photo(picks), photo(picks)], from: pair.ana, in: pair.conversation)
        try await eventually("the first is up") { await pair.server.waitingCount("/finalize") == 1 }
        // The second takes two tries, so the message is read again with the first one up.
        await pair.server.refuse("PUT /bucket/", times: 1, status: 403, code: "expired")
        await pair.server.releaseOne("/finalize")
        try await eventually("the second is up") { await pair.server.waitingCount("/finalize") == 1 }
        pair.clock.advance(days * 86_400)
        // Server time runs on the device's own clock, which the test's does not move.
        await pair.ana.engine.config.serverTime.observe(serverMs: pair.clock.now)
        await pair.server.setAttachmentLife(30 * 86_400)
        await pair.server.release("/finalize")
        try await eventually("both were loaded", seconds: 60) {
            let all = await self.states(id, on: pair.ben, in: pair)
            return all.count == 2 && all.allSatisfy { $0 == .ready || $0 == .unavailable }
        }
        #expect(await states(id, on: pair.ben, in: pair) == [.ready, .ready])
        // The second's refused one is the fourth.
        #expect(await pair.server.attachments.count == 4)
        await pair.stop()
    }

    /// A reconnect starts the message over after its last try, and before that try's task has ended.
    @Test(.timeLimit(.minutes(2))) func aMessageDueBeforeItsTaskEndedGoesUp() async throws {
        let pair = try await Pair.make()
        let picks = MediaTests.Picks()
        try await media.introduce(pair)
        await pair.server.fail("/v1/attachments", times: ladder + 1)
        let engine = pair.ana.engine
        await engine.setUploadFailedForTest {
            await engine.requeueUnanswered()
            await engine.startDueTransfers()
        }
        let id = await media.send([photo(picks)], from: pair.ana, in: pair.conversation)
        try await eventually("it arrives", seconds: 20) { await self.states(id, on: pair.ben, in: pair) == [.ready] }
        await engine.setUploadFailedForTest(nil)
        await pair.stop()
    }

    enum Leaving: String, CaseIterable, Sendable { case delete, unsend, signOut }

    @Test(.timeLimit(.minutes(2)), arguments: Leaving.allCases) func aMessageThatGoesDuringItsReserveLeavesNothing(by leaving: Leaving) async throws {
        let pair = try await Pair.make()
        let picks = MediaTests.Picks()
        try await media.introduce(pair)
        await pair.server.hold("POST /v1/attachments", of: "ana")
        let id = await media.send([photo(picks)], from: pair.ana, in: pair.conversation)
        try await eventually("asked") { await pair.server.waitingCount("POST /v1/attachments") == 1 }
        let running = try await upload(on: pair.ana).upload
        let staging = try #require(await pair.ana.engine.stagingPath)
        #expect(await pair.ana.engine.sealedFiles.count == 1)
        switch leaving {
        case .delete: await pair.ana.engine.deleteLocally(messageID: id, conversationID: pair.conversation)
        case .unsend: try await pair.ana.engine.unsend(messageID: id, conversationID: pair.conversation)
        case .signOut: try await pair.ana.engine.signOut()
        }
        await pair.server.release("POST /v1/attachments")
        try await within("the upload ended") { await running.task.value }
        let left = ((try? FileManager.default.contentsOfDirectory(atPath: staging)) ?? []).filter { $0.hasSuffix(".sealed") }
        #expect(left.isEmpty)
        #expect(await pair.ana.engine.openReserves.isEmpty)
        #expect(await pair.server.count("PUT /bucket/") == 0)
        #expect(await pair.server.count("/finalize") == 0)
        await pair.stop()
    }

    @Test(.timeLimit(.minutes(2))) func aMessageDeletedBetweenTwoTriesTakesItsSealedFile() async throws {
        let over = Flag()
        let gap = ClockHold(bound: .seconds(60))
        gap.set { !over.isSet }
        let first = FixedChoices.messagesTransferRetries[0]
        let pair = try await Pair.make(beforeSleep: { if $0 > first - 0.5, $0 <= first { await gap.wait() } })
        let picks = MediaTests.Picks()
        try await media.introduce(pair)
        await pair.server.loseAnswer("POST /v1/attachments", times: 1)
        let id = await media.send([photo(picks)], from: pair.ana, in: pair.conversation)
        try await eventually("between two tries") {
            guard await pair.server.attachments.count == 1 else { return false }
            return await pair.ana.engine.uploadCount == 0
        }
        #expect(await pair.ana.engine.sealedFiles.count == 1)
        await pair.ana.engine.deleteLocally(messageID: id, conversationID: pair.conversation)
        #expect(await pair.ana.engine.sealedFiles.isEmpty)
        #expect(await pair.ana.engine.openReserves.isEmpty)
        over.set()
        await pair.stop()
    }

    /// The next message takes the row number of the deleted one, and its upload begins before the
    /// deleted one's has ended.
    @Test(.timeLimit(.minutes(2))) func aLateEndLeavesTheNextUploadRunning() async throws {
        let pair = try await Pair.make()
        let picks = MediaTests.Picks()
        try await media.introduce(pair)
        await pair.server.hold("PUT /bucket/")
        let gone = await media.send([photo(picks)], from: pair.ana, in: pair.conversation)
        try await eventually("the first goes up") { await pair.server.waitingCount("PUT /bucket/") == 1 }
        let old = try await upload(on: pair.ana)
        await pair.ana.engine.deleteLocally(messageID: gone, conversationID: pair.conversation)
        let next = await media.send([photo(picks)], from: pair.ana, in: pair.conversation)
        try await eventually("the next goes up") { await pair.server.waitingCount("PUT /bucket/") == 2 }
        #expect(try await upload(on: pair.ana).message == old.message)
        await pair.server.releaseOne("PUT /bucket/")
        try await within("the first ended") { await old.upload.task.value }
        #expect(await pair.ana.engine.uploadCount == 1)
        await pair.server.release("PUT /bucket/")
        try await arrives(next, in: pair)
        #expect(await pair.server.count("PUT /bucket/") == 2)
        await pair.stop()
    }

    @Test func theOldestKeptFilesGoFirst() {
        func open(_ size: Int, idle: UInt64?, up: Bool = false) -> OpenReserve {
            OpenReserve(
                idempotencyKey: "", key: Data(), size: size, sha256: Crypto.sha256(Data()), file: up ? nil : URL(filePath: "/dev/null"),
                object: up ? ID16.random() : nil, idleSince: idle
            )
        }
        let all = ["old": open(60, idle: 1), "new": open(60, idle: 3), "middle": open(30, idle: 2), "running": open(90, idle: nil), "up": open(90, idle: 0, up: true)]
        #expect(OpenReserve.past(150, in: all).isEmpty)
        #expect(OpenReserve.past(100, in: all) == ["old"])
        #expect(OpenReserve.past(60, in: all) == ["old", "middle"])
    }
}
