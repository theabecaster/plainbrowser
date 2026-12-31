import BrowserCore
import Foundation
@testable import Messages
import MessagesCore
import PlainSQLite
import Testing

extension MessagesEngine {
    fileprivate func showTransferForTest(_ message: String, _ share: Double) { transferShown[message] = share }
}

/// An upload that was cut goes on in parts (api §9 "Parts"), and ends as one object whatever is lost on
/// the way.
@Suite(.serialized) struct UploadPartsTests {
    private let media = MediaTests()
    private let ladder = FixedChoices.messagesTransferRetries.count
    fileprivate static let part = "PUT /v1/attachments/", ask = "GET /v1/attachments/"

    private struct Sending {
        let pair: Pair
        let picks: MediaTests.Picks
        let id: String
        let bytes: Data
        var server: FakeServer { pair.server }
        var ana: MessagesEngine { pair.ana.engine }

        func files(_ folder: String) async -> [String] {
            guard let all = await ana.attachmentsFolder() else { return [] }
            return (try? FileManager.default.contentsOfDirectory(atPath: all.appending(path: folder).path)) ?? []
        }

        func removeFiles(_ folder: String) async throws {
            let all = try #require(await ana.attachmentsFolder())
            for name in await files(folder) { try FileManager.default.removeItem(at: all.appending(path: folder).appending(path: name)) }
        }

        func int(_ sql: String) async throws -> Int64? {
            let store = try #require(await ana.store)
            return try await store.read { db in try db.int(sql) }
        }

        /// The uploads in parts the server was asked for, in no order.
        func uploads() async -> [ID16] { await server.attachments.filter { $0.value.unit != nil }.map(\.key) }

        /// How often the server was asked what it has.
        func asks() async -> Int { await server.requests.filter { $0.hasPrefix(UploadPartsTests.ask) && $0.hasSuffix("/parts") }.count }

        func hasEnded() async -> Bool { (try? await int("SELECT count(*) FROM upload_end")) == 0 }
    }

    /// Ana sends a file whose whole upload is cut. `before` sets the server up for what follows.
    private func send(
        folder: URL? = nil, before: (FakeServer) async -> Void = { _ in }, beforeSleep: (@Sendable (TimeInterval) async -> Void)? = nil
    ) async throws -> Sending {
        let pair = try await Pair.make(beforeSleep: beforeSleep, folder: folder)
        let picks = MediaTests.Picks()
        try await media.introduce(pair)
        await pair.server.setTakesParts(true)
        await pair.server.fail("PUT /bucket/", times: 1)
        await before(pair.server)
        let file = picks.file("a.bin", bytes: 100_000), bytes = try Data(contentsOf: file)
        let id = await media.send([OutgoingAttachment(kind: .file, file: file, name: "a.bin")], from: pair.ana, in: pair.conversation)
        return Sending(pair: pair, picks: picks, id: id, bytes: bytes)
    }

    /// One part is stored, its answer is lost, and then nothing gets through until the tries end.
    private func sendUntilNotDelivered() async throws -> Sending {
        let s = try await send {
            await $0.loseAnswer(Self.part, times: 1)
            await $0.hold(Self.ask)
        }
        try await eventually("what is there?") { await s.server.waitingCount(Self.ask) == 1 }
        await s.server.fail("/parts", times: 100)
        await s.server.release(Self.ask)
        try await eventually("Not Delivered", seconds: 60) { await isNotDelivered(s) }
        await s.server.fail("/parts", times: 0)
        #expect(await s.server.partLog.count == 1)
        return s
    }

    /// Ben has the file, and nothing of its upload is left.
    private func arrives(_ s: Sending) async throws {
        try await eventually("Ben has the message", seconds: 60) { MediaTests.file(await media.item(s.id, on: s.pair.ben, in: s.pair.conversation)) != nil }
        await s.pair.ben.engine.loadAttachment(messageID: s.id, index: 0, conversationID: s.pair.conversation)
        try await eventually("the file is here") { MediaTests.file(await media.item(s.id, on: s.pair.ben, in: s.pair.conversation))?.state == .ready }
        let file = try #require(MediaTests.file(await media.item(s.id, on: s.pair.ben, in: s.pair.conversation))?.file)
        #expect(try Data(contentsOf: file) == s.bytes)
        #expect(await s.server.notReadyAnswers == 0, "the message went before its object was final")
        #expect(await s.server.partsAtOnce.most <= 1)
        #expect(await s.files("Sending").isEmpty)
    }

    private func isNotDelivered(_ s: Sending) async -> Bool {
        await media.item(s.id, on: s.pair.ana, in: s.pair.conversation)?.delivery == .failed
    }

    /// No byte was stored twice, and all parts belong to one upload.
    private func checkParts(_ s: Sending) async {
        let log = await s.server.partLog
        #expect(Set(log.map(\.id)).count == 1)
        #expect(log.reduce(0) { $0 + $1.range.count } == AttachmentCipher.sealedLength(plaintextLength: 100_000))
    }

    @Test(.timeLimit(.minutes(2)), arguments: ["no answer", "400", "408"]) func aCutUploadGoesOnInParts(end: String) async throws {
        let s = try await send { server in
            guard let status = Int(end) else { return }
            await server.fail("PUT /bucket/", times: 0)
            await server.refuse("PUT /bucket/", times: 1, status: status, code: "RequestTimeout")
        }
        try await arrives(s)
        await checkParts(s)
        #expect(await s.server.resumableReserves == 1)
        #expect(await s.server.count("PUT /bucket/") == 1)
        #expect(await s.server.partLog.first?.range == 0 ..< 4096)
        // Reserved just now, there was nothing to ask.
        #expect(await s.asks() == 0)
        #expect(await s.server.count("DELETE /v1/attachments/") == 0)
        await s.pair.stop()
    }

    /// A refusal is no cut, and where nothing may be kept nothing is asked for in parts.
    @Test(.timeLimit(.minutes(2)), arguments: ["403", "in the backup"]) func otherwiseItGoesWholeAgain(why: String) async throws {
        let pair = try await Pair.make()
        let picks = MediaTests.Picks()
        try await media.introduce(pair)
        await pair.server.setTakesParts(true)
        if why == "403" {
            await pair.server.refuse("PUT /bucket/", times: 1, status: 403, code: "expired")
        } else {
            await pair.ana.engine.setIncomingIsBackedUpForTest(true)
            await pair.server.fail("PUT /bucket/", times: 1)
        }
        let file = picks.file("a.bin", bytes: 100_000), bytes = try Data(contentsOf: file)
        let id = await media.send([OutgoingAttachment(kind: .file, file: file, name: "a.bin")], from: pair.ana, in: pair.conversation)
        try await arrives(Sending(pair: pair, picks: picks, id: id, bytes: bytes))
        #expect(await pair.server.resumableReserves == 0)
        #expect(await pair.server.count("PUT /bucket/") == 2)
        await pair.stop()
    }

    /// Each part is stored and its answer lost, more often than the ladder has steps. A try that got
    /// further counts from the first step.
    @Test(.timeLimit(.minutes(2))) func everyCutKeepsWhatTheServerHas() async throws {
        let lost = ladder + 4
        let s = try await send { await $0.loseAnswer(Self.part, times: lost) }
        try await arrives(s)
        await checkParts(s)
        #expect(await s.asks() == lost)
        #expect(await s.server.resumableReserves == 1)
        await s.pair.stop()
    }

    /// Without a new part the ladder ends, and Retry goes on from what the server has.
    @Test(.timeLimit(.minutes(2))) func retryGoesOnFromTheStoredParts() async throws {
        let s = try await sendUntilNotDelivered()
        #expect(await s.files("Sending").count == 1)
        #expect(await s.server.count("DELETE /v1/attachments/") == 0)
        await s.ana.retry(messageID: s.id, conversationID: s.pair.conversation)
        try await arrives(s)
        await checkParts(s)
        #expect(await s.server.resumableReserves == 1)
        await s.pair.stop()
    }

    /// The app ended in the whole upload, between two parts, or before the object was final. A backup
    /// brings the database to another phone, and no sealed file.
    @Test(.timeLimit(.minutes(2)), arguments: ["whole", "parts", "parts, restored", "all parts, restored"]) func aRelaunchGoesOn(during step: String) async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "upload-parts-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let held = step == "whole" ? "PUT /bucket/" : step.hasPrefix("parts") ? Self.part : "/finalize"
        let s = try await send(folder: folder) { server in
            if step == "whole" { await server.fail("PUT /bucket/", times: 0) }
            await server.hold(held)
        }
        if step != "whole" {
            // The first part, or the question for the whole upload.
            try await eventually("the first one") { await s.server.waitingCount(held) == 1 }
            await s.server.releaseOne(held)
        }
        try await eventually("on its way") { await s.server.waitingCount(held) == 1 }
        let before = await s.uploads()
        // The file system as it stands: the engine that runs is left behind, as one that was killed.
        let copy = folder.appending(path: "again")
        await s.pair.ana.engine.setActive(false)
        await s.pair.ana.probe.stop()
        try FileManager.default.copyItem(at: folder.appending(path: "ana"), to: copy)
        if step.hasSuffix("restored") { try FileManager.default.removeItem(at: copy.appending(path: "Attachments/Sending")) }
        await s.server.dropCancelledRequests()
        let clock = s.pair.clock
        let back = await TestDevice.make(
            transport: s.server, baseURL: Pair.base, secret: "x", secrets: s.pair.ana.secrets, directory: copy, sleep: s.pair.sleep, now: { clock.now }
        )
        await s.pair.ana.engine.stopTransfers()
        await s.server.release(held)
        await back.engine.setActive(true)
        try await eventually("Ben has the message", seconds: 60) { MediaTests.file(await media.item(s.id, on: s.pair.ben, in: s.pair.conversation)) != nil }
        #expect(await s.server.resumableReserves == (step == "parts, restored" ? 2 : 1))
        if step == "parts" || step == "all parts, restored" { #expect(await s.uploads() == before) }
        if step != "parts, restored" { await checkParts(s) }
        #expect(await s.server.notReadyAnswers == 0)
        await back.engine.setActive(false)
        await back.probe.stop()
        await s.pair.stop()
    }

    /// The parts are all there and the phone has neither file any more: a restored phone, or one that
    /// was cleaned.
    @Test(.timeLimit(.minutes(2))) func aWholeUploadNeedsNoFile() async throws {
        let s = try await send { await $0.hold("/finalize") }
        // The first asks for the whole upload, which did not arrive.
        try await eventually("cut") { await s.server.waitingCount("/finalize") == 1 }
        await s.server.releaseOne("/finalize")
        try await eventually("all parts are there") { await s.server.waitingCount("/finalize") == 1 }
        await s.server.fail("/finalize", times: 100)
        await s.server.release("/finalize")
        try await eventually("Not Delivered", seconds: 60) { await isNotDelivered(s) }
        try await s.removeFiles("Sending")
        try await s.removeFiles("Outgoing")
        await s.server.fail("/finalize", times: 0)
        await s.ana.retry(messageID: s.id, conversationID: s.pair.conversation)
        try await arrives(s)
        #expect(await s.server.resumableReserves == 1)
        await s.pair.stop()
    }

    /// A part is missing and the sealed file did not come with the restore, or is damaged: another
    /// upload, under another key.
    @Test(.timeLimit(.minutes(2)), arguments: ["missing", "damaged"]) func withoutItsFileAnUploadIsReplaced(how: String) async throws {
        let s = try await sendUntilNotDelivered()
        let first = try #require(await s.uploads().first)
        if how == "missing" {
            try await s.removeFiles("Sending")
        } else {
            let folder = try #require(await s.ana.sendingFolder()), file = folder.appending(path: try #require(await s.files("Sending").first))
            try Data(contentsOf: file).dropLast().write(to: file)
        }
        await s.ana.retry(messageID: s.id, conversationID: s.pair.conversation)
        try await arrives(s)
        #expect(await s.server.resumableReserves == 2)
        #expect(Set(await s.server.attachments.values.map(\.sha256)).count == 2, "one sealed for the first two, one for the last")
        #expect(await s.server.exact("DELETE /v1/attachments/\(first.uuidString)") == 1)
        await s.pair.stop()
    }

    /// The server ends each upload. Three, then the person decides.
    @Test(.timeLimit(.minutes(2)), arguments: [Self.part, "/finalize"]) func anUploadThatEndsIsReplacedThreeTimes(at path: String) async throws {
        let s = try await send { await $0.refuse(path, times: 100, status: 410, code: "gone") }
        try await eventually("Not Delivered", seconds: 60) { await isNotDelivered(s) }
        let most = FixedChoices.messagesUploadReplacements
        #expect(await s.server.resumableReserves == most)
        try await eventually("each was ended") { await s.hasEnded() }
        #expect(await s.server.count("DELETE /v1/attachments/") == most)
        #expect(await s.files("Sending").isEmpty)
        #expect(try await s.int("SELECT count(*) FROM attachment WHERE direction = 1 AND state = 10 AND server_id IS NULL AND replaced = \(most)") == 1)
        // A reconnect does not bring it back.
        await s.ana.requeueUnanswered()
        #expect(await isNotDelivered(s))
        // Retry starts the count over.
        await s.server.refuse(path, times: most - 1, status: 410, code: "gone")
        await s.ana.retry(messageID: s.id, conversationID: s.pair.conversation)
        try await arrives(s)
        #expect(await s.server.resumableReserves == 2 * most)
        await s.pair.stop()
    }

    @Test(.timeLimit(.minutes(2)), arguments: [1, 2]) func twoConflictsInARowReplaceIt(conflicts: Int) async throws {
        let s = try await send { await $0.refuse(Self.part, times: conflicts, status: 409, code: "part_conflict") }
        try await arrives(s)
        #expect(await s.server.resumableReserves == conflicts)
        #expect(await s.asks() == 1)
        await s.pair.stop()
    }

    /// None of these says anything against the upload.
    @Test(.timeLimit(.minutes(2)), arguments: [(400, "malformed"), (409, "idempotency_in_progress"), (429, "rate_limited"), (500, "internal")])
    func aPartThatIsRefusedForNowGoesAgain(status: Int, code: String) async throws {
        let s = try await send { await $0.refuse(Self.part, times: 1, status: status, code: code) }
        try await arrives(s)
        await checkParts(s)
        #expect(await s.server.resumableReserves == 1)
        #expect(await s.asks() == 1)
        // The cut took the ladder's first step.
        let second = FixedChoices.messagesTransferRetries[1]
        #expect(s.pair.sleeps.all.contains { $0 > second - 2 && $0 <= second })
        await s.pair.stop()
    }

    /// One request met a server that does not know parts: nothing is lost, and it is asked again only
    /// after a while.
    @Test(.timeLimit(.minutes(2)), arguments: [404, 405]) func oneUnknownUploadIsAskedForAgain(status: Int) async throws {
        let s = try await send { await $0.refuse(Self.part, times: 1, status: status, code: "not_found") }
        try await arrives(s)
        await checkParts(s)
        #expect(await s.server.resumableReserves == 1)
        #expect(s.pair.sleeps.all.contains { $0 > FixedChoices.messagesPartsUnknownWait - 5 && $0 <= FixedChoices.messagesPartsUnknownWait })
        await s.pair.stop()
    }

    /// The server went back to a version without parts: the photo goes whole.
    @Test(.timeLimit(.minutes(2))) func anOlderServerGetsItWhole() async throws {
        let s = try await send {
            await $0.loseAnswer(Self.part, times: 1)
            await $0.hold(Self.ask)
        }
        try await eventually("what is there?") { await s.server.waitingCount(Self.ask) == 1 }
        await s.server.setTakesParts(false)
        await s.server.release(Self.ask)
        try await arrives(s)
        #expect(await s.server.count("PUT /bucket/") == 2)
        await s.pair.stop()
    }

    /// While the server puts the object together no message goes, however long it takes: apps in the
    /// field would meet an object that is not ready.
    @Test(.timeLimit(.minutes(2)), arguments: [3, 12]) func theMessageWaitsForTheFinalObject(asks: Int) async throws {
        let s = try await send { await $0.setAssemblyAsks(asks) }
        try await arrives(s)
        // One more asked for the whole upload.
        #expect(await s.server.count("/finalize") == asks + 2)
        #expect(await s.server.resumableReserves == 1)
        let requests = await s.server.requests
        let final = try #require(requests.lastIndex { $0.hasSuffix("/finalize") })
        let bundles = requests.indices.filter { requests[$0] == "POST /v1/bundles" }
        #expect(bundles.contains { $0 > final })
        #expect(requests[...final].filter { $0.hasPrefix("GET /v1/attachments/") && !$0.hasSuffix("/parts") }.isEmpty)
        await s.pair.stop()
    }

    @Test(.timeLimit(.minutes(2))) func aPartTheServerLostIsSentAgain() async throws {
        let s = try await send { await $0.loseAPart() }
        try await arrives(s)
        #expect(await s.server.resumableReserves == 1)
        #expect(await s.server.partLog.filter { $0.range.lowerBound == 0 }.count == 2)
        await s.pair.stop()
    }

    /// Neither a reconnect nor another look asks before the server's time.
    @Test(.timeLimit(.minutes(2)), arguments: [429, 503]) func theServersTimeHoldsParts(status: Int) async throws {
        let over = Flag(), hold = ClockHold(bound: .seconds(60))
        hold.set { !over.isSet }
        let s = try await send(
            before: { await $0.refuse(Self.part, times: 1, status: status, code: "unavailable", retryAfter: 3_600) },
            beforeSleep: { if $0 > 1_000 { await hold.wait() } }
        )
        try await eventually("refused") {
            guard await s.server.refusalsLeft(Self.part) == 0 else { return false }
            return await s.ana.uploadCount == 0
        }
        for _ in 0 ..< 3 {
            await s.ana.requeueUnanswered()
            await s.ana.startDueTransfers()
            try await eventually("looked at") { await s.ana.uploadCount == 0 }
        }
        #expect(await s.server.count(Self.part) == 1)
        #expect(await s.asks() == 0)
        #expect(await !isNotDelivered(s))
        over.set()
        try await arrives(s)
        await s.pair.stop()
    }

    /// A full quota is for new uploads.
    @Test(.timeLimit(.minutes(2))) func aFullQuotaLetsAnOpenUploadGoOn() async throws {
        let s = try await send { await $0.hold(Self.part) }
        try await eventually("the first part") { await s.server.waitingCount(Self.part) == 1 }
        await s.ana.noteReserveWait(until: s.pair.clock.now + 80_000_000, bytes: 1)
        await s.server.release(Self.part)
        try await arrives(s)
        #expect(s.pair.sleeps.all.allSatisfy { $0 < 70_000 })
        await s.pair.stop()
    }

    @Test(.timeLimit(.minutes(2))) func aWriteThatFailsSealsNothingTwice() async throws {
        let s = try await send { await $0.hold("/finalize") }
        try await eventually("cut") { await s.server.waitingCount("/finalize") == 1 }
        let store = try #require(await s.ana.store)
        // As a full disk would: only the write that keeps the upload.
        try await store.write { db in
            try db.execute(sql: """
                CREATE TEMP TRIGGER no_upload BEFORE UPDATE OF server_id ON main.attachment WHEN NEW.server_id IS NOT NULL
                BEGIN SELECT abs(-9223372036854775807 - 1); END
                """)
        }
        await s.server.release("/finalize")
        try await eventually("asked again", seconds: 60) { await s.server.reserveTimes.count >= 3 }
        #expect(await s.server.partLog.isEmpty)
        try await store.write { db in try db.execute(sql: "DROP TRIGGER temp.no_upload") }
        try await arrives(s)
        #expect(await s.server.resumableReserves == 1)
        // The answer given again says nothing of what the server has now.
        #expect(await s.asks() == 1)
        #expect(Set(await s.server.attachments.values.map(\.sha256)).count == 1)
        await s.pair.stop()
    }

    enum Leaving: String, CaseIterable, Sendable { case delete, unsend, signOut }
    enum Moment: String, CaseIterable, Sendable { case reserve, part, finalize }

    /// Whatever is under way, the upload ends, and the server hears of it once; not after a sign-out.
    @Test(.timeLimit(.minutes(2)), arguments: Leaving.allCases, Moment.allCases) func aMessageThatGoesEndsItsUpload(by leaving: Leaving, during moment: Moment) async throws {
        let s = try await send { await $0.hold(moment == .part ? Self.part : "/finalize") }
        if moment != .part {
            // It asks for the whole upload, which did not arrive.
            try await eventually("cut") { await s.server.waitingCount("/finalize") == 1 }
        }
        switch moment {
        case .reserve:
            await s.server.holdAnswers("/v1/attachments")
            await s.server.release("/finalize")
            try await eventually("nothing there") { await s.server.answersWaiting("/v1/attachments") == 1 }
            await s.server.releaseFirstAnswer("/v1/attachments")
            try await eventually("reserved") { await s.server.answersWaiting("/v1/attachments") == 1 }
            #expect(await s.server.resumableReserves == 1)
        case .part: try await eventually("a part") { await s.server.waitingCount(Self.part) == 1 }
        case .finalize:
            await s.server.releaseOne("/finalize")
            try await eventually("all parts are there") { await s.server.waitingCount("/finalize") == 1 }
        }
        async let left: Void = { () async throws -> Void in
            switch leaving {
            case .delete: await s.ana.deleteLocally(messageID: s.id, conversationID: s.pair.conversation)
            case .unsend: try await s.ana.unsend(messageID: s.id, conversationID: s.pair.conversation)
            case .signOut: try await s.ana.signOut()
            }
        }()
        try await eventually("it left") { await s.ana.uploadCount == 0 }
        // The answer comes although nobody waits for it.
        await s.server.releaseAnswers("/v1/attachments")
        await s.server.release(Self.part)
        await s.server.release("/finalize")
        try await left
        if leaving == .signOut {
            #expect(await s.server.count("DELETE /v1/attachments/") == 0)
        } else {
            try await eventually("the server heard of it") { await s.server.count("DELETE /v1/attachments/") == 1 }
            try await eventually("nothing is left") { await s.hasEnded() }
            #expect(await s.files("Sending").isEmpty)
        }
        await s.pair.stop()
    }

    /// The sealed file of a message that is Not Delivered stays for Retry as long as the server keeps
    /// the parts. One that still has tries asks the server.
    @Test(.timeLimit(.minutes(2)), arguments: ["not yet", "ended", "held", "has tries"]) func anEndedUploadIsGivenUp(when: String) async throws {
        let s = try await sendUntilNotDelivered()
        let store = try #require(await s.ana.store)
        if when == "held" || when == "has tries" {
            let mark = when == "held" ? MessagesEngine.uploadHeld : nil
            try await store.write { db in try db.execute(sql: "UPDATE outbox SET state = 6, last_error = ? WHERE kind = 0 AND state = 3", arguments: [mark]) }
        }
        let ends = try #require(try await s.int("SELECT expires_at FROM attachment WHERE direction = 1 AND state = 10"))
        let far = when == "not yet" ? ends - 60_000 : ends + 1
        // Server time runs on the device's own clock, which the test's does not move.
        await s.ana.config.serverTime.observe(serverMs: UInt64(far))
        await s.ana.sweepAttachmentFiles()
        let isGivenUp = when == "ended" || when == "held"
        #expect(await s.files("Sending").isEmpty == isGivenUp)
        #expect(try await s.int("SELECT count(*) FROM attachment WHERE direction = 1 AND state = 10 AND server_id IS NULL AND key IS NULL AND expires_at IS NULL") == (isGivenUp ? 1 : 0))
        if isGivenUp {
            await s.ana.startDueTransfers()
            try await eventually("the server heard of it") { await s.server.count("DELETE /v1/attachments/") == 1 }
        }
        await s.pair.stop()
    }

    /// A photo's place is wanted by another: the item stays, and Retry begins anew.
    @Test(.timeLimit(.minutes(2))) func anUploadThatIsGivenUpGoesUpAgain() async throws {
        let s = try await sendUntilNotDelivered()
        let row = try #require(try await s.int("SELECT id FROM attachment WHERE direction = 1 AND state = 10"))
        let upload = try #require(await s.uploads().first)
        await s.ana.giveUpUpload(row: row, serverID: upload.uuidString)
        #expect(await s.files("Sending").isEmpty)
        try await eventually("the server heard of it") { await s.server.exact("DELETE /v1/attachments/\(upload.uuidString)") == 1 }
        await s.ana.retry(messageID: s.id, conversationID: s.pair.conversation)
        try await arrives(s)
        #expect(await s.server.resumableReserves == 2)
        await s.pair.stop()
    }

    @Test(.timeLimit(.minutes(2))) func twoUploadsSendOnePartAtATime() async throws {
        let s = try await send {
            await $0.fail("PUT /bucket/", times: 2)
            await $0.hold(Self.part)
        }
        let other = await media.send(
            [OutgoingAttachment(kind: .file, file: s.picks.file("b.bin", bytes: 100_000), name: "b.bin")], from: s.pair.ana, in: s.pair.conversation
        )
        try await eventually("both are kept") { await s.files("Sending").count == 2 }
        for _ in 0 ..< 6 {
            try await eventually("a part") { await s.server.waitingCount(Self.part) >= 1 }
            await s.server.releaseOne(Self.part)
        }
        await s.server.release(Self.part)
        try await eventually("Ben has the other", seconds: 60) { MediaTests.file(await media.item(other, on: s.pair.ben, in: s.pair.conversation)) != nil }
        try await arrives(s)
        await s.pair.stop()
    }

    /// The bar stood near the end of the cut upload, whose bytes the server does not have.
    @Test(.timeLimit(.minutes(2))) func theBarStartsAgainWithTheFirstPart() async throws {
        let s = try await send {
            await $0.hold(Self.part)
            await $0.hold("/finalize")
        }
        try await eventually("cut") { await s.server.waitingCount("/finalize") == 1 }
        await s.ana.showTransferForTest(s.id, 0.95)
        await s.server.release("/finalize")
        try await eventually("the first part") { await s.server.waitingCount(Self.part) == 1 }
        try await eventually("the bar is back") { (await s.ana.transferShown[s.id] ?? 1) < 0.5 }
        await s.server.release(Self.part)
        try await arrives(s)
        await s.pair.stop()
    }

    // MARK: The grid, the pace and the turn

    @Test func aPartIsWholeUnitsWithinItsGap() throws {
        let size = 100 << 20, unit = 52 << 10, most = (1 << 20) / unit * unit
        var parts = try #require(StoredParts(size: size, unit: UInt64(unit), max: UInt64(most)))
        #expect(parts.next(0) == 0 ..< unit)
        #expect(parts.next(FixedChoices.messagesPartCrowdedBytes) == 0 ..< unit)
        #expect(parts.next(.max) == 0 ..< most)
        parts.add(0 ..< unit)
        parts.add(3 * unit ..< 5 * unit)
        #expect(parts.next(.max) == unit ..< 3 * unit)
        #expect(parts.next(unit * 2 - 1) == unit ..< 2 * unit)
        parts.add(unit ..< 3 * unit)
        #expect(parts.ranges == [0 ..< 5 * unit] && parts.bytes == 5 * unit)
        // The end of the object is no whole unit.
        let last = size / unit * unit
        parts.add(5 * unit ..< last)
        #expect(parts.next(0) == last ..< size && parts.next(.max) == last ..< size)
        parts.add(last ..< size)
        #expect(parts.next(.max) == nil && parts.bytes == size)
    }

    @Test func rangesOffTheGridAreNoAnswer() {
        func parts(_ received: [[UInt64]], unit: UInt64 = 4096, max: UInt64 = 8192) -> StoredParts? {
            StoredParts(size: 10_000, unit: unit, max: max, received: received)
        }
        #expect(parts([[8192, 10_000], [0, 4096]])?.next(1) == 4096 ..< 8192)
        for wrong: [[UInt64]] in [[[0, 5000]], [[1, 4096]], [[0, 12_288]], [[4096, 4096]], [[0]], [[.max, .max]]] { #expect(parts(wrong) == nil) }
        #expect(parts([], unit: 0) == nil && parts([], max: 4095) == nil)
    }

    @Test func aPartTakesAboutTheSameTimeOnEachLink() {
        let pace = PartPace()
        #expect(pace.bytes == 0)
        // Twice as much at most until four were answered, then four times.
        for step in 1 ... 5 {
            pace.stored(4096, in: .milliseconds(10))
            #expect(pace.bytes == 4096 * (step < 4 ? 2 : 4))
        }
        pace.stored(20_000, in: .seconds(10))
        #expect(pace.bytes == 10_000)
        pace.stored(500_000, in: .seconds(5))
        pace.crowded()
        #expect(pace.bytes == FixedChoices.messagesPartCrowdedBytes)
        for _ in 0 ..< 4 { pace.stored(65_536, in: .seconds(1)) }
        #expect(pace.bytes == 4 * 65_536)
        pace.lost()
        #expect(pace.bytes == 0)
        pace.stored(4096, in: .milliseconds(10))
        #expect(pace.bytes == 4 * 4096)
        pace.forget()
        pace.stored(4096, in: .milliseconds(10))
        #expect(pace.bytes == 2 * 4096)
    }

    /// One that is cancelled leaves the line, and the next still gets its turn.
    @Test(.timeLimit(.minutes(1))) func aCancelledOneLeavesTheLine() async throws {
        let turn = PartTurn(), mine = Flag()
        try await turn.take()
        let gone = Task { try await turn.take() }
        let next = Task {
            try await turn.take()
            mine.set()
        }
        gone.cancel()
        await #expect(throws: CancellationError.self) { try await gone.value }
        #expect(!mine.isSet)
        turn.give()
        try await next.value
        turn.give()
        try await turn.take()
    }
}
