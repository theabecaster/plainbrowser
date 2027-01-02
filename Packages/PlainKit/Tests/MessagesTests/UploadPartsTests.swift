import BrowserCore
import Foundation
@testable import Messages
import MessagesCore
import PlainSQLite
import Synchronization
import Testing

extension MessagesEngine {
    /// The folder as a kill leaves it. Between two writes: leaving the screen folds the log into the
    /// database, and a copy made meanwhile would miss what was just written.
    fileprivate func copyForTest(_ folder: URL, to copy: URL) async throws {
        let store = try #require(await self.store)
        try await store.write { _ in try FileManager.default.copyItem(at: folder, to: copy) }
    }
    /// As after a relaunch: what runs is forgotten, and the rows are to be marked.
    fileprivate func forgetTransfersForTest() {
        scope?.openReserves = [:]
        scope?.places = UploadPlaces()
        scope?.transfersRecovered = false
    }
    fileprivate var isMarkingForTest: Bool { scope?.recoveringTransfers == true }
    /// As while a sign-out is made up for: another lease of the same file for a while.
    fileprivate func lendStoreForTest() -> (store: SessionStore?, marked: Bool) {
        let own = (current.store, current.transfersRecovered)
        current.store = own.0.map { SessionStore(base: $0.base) }
        return own
    }
    fileprivate func takeBackForTest(_ own: (store: SessionStore?, marked: Bool)) {
        current.store?.lease.revoke()
        takeBack(own.store, transfersMarked: own.marked)
    }
    fileprivate var isGrantingForTest: Bool { scope?.grantingPlaces.isRunning == true }
    /// Sealed objects on the phone: kept ones, and those of a reserve.
    fileprivate func sealedForTest() -> Int {
        let kept = sendingFolder().flatMap { try? FileManager.default.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil) } ?? []
        let reserved = scope?.openReserves.values.compactMap(\.file) ?? []
        // One that is being kept has two names for a moment.
        return Set((kept + reserved).compactMap { try? FileManager.default.attributesOfItem(atPath: $0.path)[.systemFileNumber] as? Int }).count
    }
    fileprivate var placesForTest: UploadPlaces? { scope?.places }
    /// The staged files between two tries.
    fileprivate var idleReservesForTest: [URL] { scope?.openReserves.values.filter { $0.idleSince != nil }.compactMap(\.file) ?? [] }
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
        folder: URL? = nil, before: (FakeServer) async -> Void = { _ in }, beforeSleep: (@Sendable (TimeInterval) async -> Void)? = nil,
        configureAna: (@Sendable (inout MessagesEngineConfiguration) -> Void)? = nil
    ) async throws -> Sending {
        let pair = try await Pair.make(beforeSleep: beforeSleep, folder: folder, configureAna: configureAna)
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
        #expect(await s.ana.placesForTest?.held.isEmpty == true, "a place that nobody has any more")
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

    /// Nothing is kept to be sent again while its file is on its way up, so no answer names an object
    /// that is not whole; one that did not open comes back with its file.
    @Test(.timeLimit(.minutes(2))) func aMessageAskedForHasAFinishedFile() async throws {
        let s = try await send {
            await $0.hold(Self.part)
            await $0.damageNextMessage(to: "ben", ["ct": Base64URL.encode(Data(repeating: 7, count: 272))])
        }
        try await eventually("a part is on its way") { await s.server.waitingCount(Self.part) == 1 }
        let client = try #require(ID16(uuidString: s.id)).bytes.map { String(format: "%02x", $0) }.joined()
        #expect(try await s.int("SELECT count(*) FROM sent_record WHERE client_id = x'\(client)'") == 0)
        #expect(try await s.int("SELECT count(*) FROM outbox WHERE state = 6") == 1)
        await s.server.release(Self.part)
        try await arrives(s)
        await checkParts(s)
        #expect(try await s.int("SELECT sum(a.answers) FROM sent_audience a WHERE a.client_id = x'\(client)'") == 1)
        await s.pair.stop()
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

    // MARK: Parts from the start

    private static let reserve = "POST /v1/attachments"

    /// Ana sends a file that nothing cuts, after `before` told of the link.
    private func sendUncut(slowPost: Duration = .seconds(60), before: (Pair) async throws -> Void) async throws -> Sending {
        let pair = try await Pair.make(configureAna: { $0.slowPost = slowPost })
        let picks = MediaTests.Picks()
        try await media.introduce(pair)
        await pair.server.setTakesParts(true)
        pair.ana.engine.uploadPace.setSlowForTest(false)
        try await before(pair)
        let file = picks.file("a.bin", bytes: 100_000), bytes = try Data(contentsOf: file)
        let id = await media.send([OutgoingAttachment(kind: .file, file: file, name: "a.bin")], from: pair.ana, in: pair.conversation)
        return Sending(pair: pair, picks: picks, id: id, bytes: bytes)
    }

    @Test(.timeLimit(.minutes(2)), arguments: [true, false]) func aKnownSlowLinkGetsPartsAtOnce(isSlow: Bool) async throws {
        let s = try await sendUncut { $0.ana.engine.uploadPace.setSlowForTest(isSlow) }
        try await arrives(s)
        #expect(await s.server.resumableReserves == (isSlow ? 1 : 0))
        #expect(await s.server.count("PUT /bucket/") == (isSlow ? 0 : 1))
        // One reserve either way; the other is the finalize.
        #expect(await s.server.count(Self.reserve) == 2)
        if isSlow { await checkParts(s) }
        await s.pair.stop()
    }

    /// A text that took long is all it needs; one that only took long to connect says nothing.
    @Test(.timeLimit(.minutes(2)), arguments: [true, false]) func aSlowTextTellsOfTheLink(isLink: Bool) async throws {
        let s = try await sendUncut(slowPost: .seconds(1)) { pair in
            let path = "POST /v1/bundles"
            if isLink {
                await pair.server.setLink("ana", roundTrip: .milliseconds(1_400), perSecond: 1_000_000)
            } else {
                pair.ana.engine.uploadPace.setSlowForTest(true)
                await pair.server.hold(path)
            }
            _ = await pair.ana.send("hi", in: pair.conversation)
            if !isLink {
                try await eventually("the text is on its way") { await pair.server.waitingCount(path) >= 1 }
                // The set-up's own time.
                try await Task.sleep(for: .milliseconds(1_300))
                await pair.server.release(path)
            }
            try await eventually("the link is known") { pair.ana.engine.uploadPace.isSlow == isLink }
        }
        try await arrives(s)
        #expect(await s.server.resumableReserves == (isLink ? 1 : 0))
        #expect(await s.server.count("PUT /bucket/") == (isLink ? 0 : 1))
        await s.pair.stop()
    }

    /// A text that is slow beside an own upload tells nothing; the whole object or the part is held, and the
    /// link is a good one.
    @Test(.timeLimit(.minutes(2)), arguments: ["PUT /bucket/", part]) func aTextBesideAnUploadTellsNothing(upload: String) async throws {
        let isWhole = upload != Self.part
        let pair = try await Pair.make(configureAna: { $0.slowPost = .seconds(1) })
        try await media.introduce(pair)
        if isWhole { await pair.server.setTakesParts(true) } else { try await allInParts(pair) }
        let pace = pair.ana.engine.uploadPace
        pace.setSlowForTest(false)
        await pair.server.hold(upload)
        let id = try await sendFile("a.bin", bytes: 300_000, pair, MediaTests.Picks())
        try await eventually("it goes up") { await pair.server.waitingCount(upload) == 1 }
        await pair.server.setLink("ana", roundTrip: .milliseconds(1_400), perSecond: 1_000_000)
        let hi = try #require(await pair.ana.engine.messages(conversationID: pair.conversation, limit: 50).items.first { $0.text == "hi" }?.id)
        let sent = await pair.server.count("POST /v1/bundles")
        try await pair.ana.engine.react(emoji: "👍", messageID: hi, conversationID: pair.conversation)
        let store = try #require(await pair.ana.engine.store)
        try await eventually("the reaction is sent") { (try? await store.read { try $0.int("SELECT count(*) FROM outbox WHERE kind != 0 AND state IN (1, 2)") }) == 0 }
        #expect(await pair.server.count("POST /v1/bundles") > sent)
        #expect(!pace.isSlow)
        await pair.server.release(upload)
        try await eventually("Ben has it", seconds: 60) { MediaTests.file(await media.item(id, on: pair.ben, in: pair.conversation)) != nil }
        await pair.stop()
    }

    /// A text the link cut off tells as much.
    @Test(.timeLimit(.minutes(2))) func aTextThatWasCutOffTellsOfTheLink() async throws {
        let pair = try await Pair.make(configureAna: { $0.slowPost = .zero })
        try await media.introduce(pair)
        pair.ana.engine.uploadPace.setSlowForTest(false)
        await pair.server.timeOut("POST /v1/bundles", times: 100)
        _ = await pair.ana.send("hi", in: pair.conversation)
        try await eventually("the link is known") { pair.ana.engine.uploadPace.isSlow }
        await pair.stop()
    }

    /// Each part tells of the link: the first is lost, the next ones are quick.
    @Test(.timeLimit(.minutes(2))) func partsTellOfTheLink() async throws {
        let isSlow = Mutex<[Bool]>([])
        let s = try await sendUncut(slowPost: .zero) { pair in
            let pace = pair.ana.engine.uploadPace
            pace.setSlowForTest(true)
            await pair.server.loseAnswer(Self.part, times: 1)
            await pair.ana.engine.setPartReadForTest {
                isSlow.withLock { $0.append(pace.isSlow) }
                // Only the loss of this part can make it slow again.
                if isSlow.withLock({ $0.count }) == 1 { pace.setSlowForTest(false) }
            }
        }
        try await arrives(s)
        #expect(isSlow.withLock { Array($0.prefix(3)) } == [true, true, false])
        await s.pair.stop()
    }

    /// So does a whole object, arrived or cut.
    @Test(.timeLimit(.minutes(2)), arguments: ["arrived", "no answer", "408"]) func aWholeUploadTellsOfTheLink(end: String) async throws {
        let finalize = "/finalize", put = "PUT /bucket/", isCut = end != "arrived"
        let atReserves = Mutex<[Bool]>([])
        let s = try await sendUncut(slowPost: .zero) { pair in
            let pace = pair.ana.engine.uploadPace
            pace.setSlowForTest(false)
            if end == "no answer" { await pair.server.loseAnswer(put, times: 1) }
            if end == "408" { await pair.server.refuse(put, times: 1, status: 408, code: "RequestTimeout") }
            await pair.server.hold(finalize)
            // When the way is chosen.
            await pair.server.setBeforeUploadRequest {
                atReserves.withLock { $0.append(pace.isSlow) }
                if atReserves.withLock({ $0.count }) == 1 { pace.setSlowForTest(!isCut) }
            }
        }
        try await eventually("its finalize") { await s.server.waitingCount(finalize) == 1 }
        if end == "408" {
            // Nothing is there to finalize: it is reserved again.
            #expect(atReserves.withLock { Array($0.prefix(2)) } == [false, true])
        } else {
            #expect(s.ana.uploadPace.isSlow == isCut)
        }
        await s.server.release(finalize)
        try await arrives(s)
        await s.pair.stop()
    }

    /// A reserve without an answer may have been taken: it is repeated under its key with the same body.
    @Test(.timeLimit(.minutes(2)), arguments: [true, false]) func aReserveIsRepeatedAsItWas(wasSlow: Bool) async throws {
        let places = Mutex<[Int]>([])
        let s = try await sendUncut { pair in
            pair.ana.engine.uploadPace.setSlowForTest(wasSlow)
            await pair.server.loseAnswer(Self.reserve, times: 1)
            let engine = pair.ana.engine
            await pair.server.setBeforeUploadRequest {
                let held = await engine.placesForTest?.held.count ?? 0
                places.withLock { $0.append(held) }
                engine.uploadPace.setSlowForTest(!wasSlow)
            }
        }
        try await arrives(s)
        #expect(places.withLock { $0.count } >= 2)
        #expect(places.withLock { $0 }.allSatisfy { $0 == (wasSlow ? 1 : 0) }, "only an upload in parts has a place")
        #expect(await s.server.attachments.count == 1)
        #expect(await s.server.resumableReserves == (wasSlow ? 1 : 0))
        #expect(await s.server.count("PUT /bucket/") == (wasSlow ? 0 : 1))
        await s.pair.stop()
    }

    /// What waits for a place only because the link was slow goes up whole on the next network.
    @Test(.timeLimit(.minutes(2))) func anotherNetworkNeedsNoPlace() async throws {
        let pair = try await Pair.make()
        let picks = MediaTests.Picks(), engine = pair.ana.engine
        try await media.introduce(pair)
        await pair.server.setTakesParts(true)
        engine.uploadPace.forget()
        engine.uploadPace.setSlowForTest(true)
        await pair.server.hold(Self.part)
        var ids: [String] = []
        for n in 0 ..< 3 { ids.append(try await sendFile("\(n).bin", bytes: 20_000, pair, picks)) }
        try await eventually("one waits") { await engine.placesForTest?.waiting.count == 1 }
        engine.uploadPace.forget()
        await engine.placesAskAnew()
        try await eventually("it went up whole") { await pair.server.count("PUT /bucket/") == 1 }
        await pair.server.release(Self.part)
        for id in ids {
            try await eventually("Ben has it", seconds: 60) { MediaTests.file(await media.item(id, on: pair.ben, in: pair.conversation)) != nil }
        }
        #expect(await engine.placesForTest?.held.isEmpty == true)
        await pair.stop()
    }

    /// One that got its place when the link was quick again goes up whole, and keeps no place from others.
    @Test(.timeLimit(.minutes(2))) func aWholeUploadHoldsNoPlace() async throws {
        let pair = try await Pair.make()
        let picks = MediaTests.Picks(), server = pair.server, engine = pair.ana.engine
        try await media.introduce(pair)
        await server.setTakesParts(true)
        engine.uploadPace.setSlowForTest(true)
        await server.hold(Self.part)
        var ids: [String] = []
        for n in 0 ..< 3 { ids.append(try await sendFile("\(n).bin", bytes: 20_000, pair, picks)) }
        try await eventually("one waits") { await engine.placesForTest?.waiting.count == 1 }
        let name = try #require(await engine.placesForTest?.waiting.first?.name)
        let hadPlace = Mutex<[Bool]>([])
        await server.setBeforeUploadRequest {
            guard await server.reserveTimes.count == 3 else { return }
            let isHeld = await engine.placesForTest?.held[name] != nil
            hadPlace.withLock { $0.append(isHeld) }
        }
        // The parts are quick from now on.
        await server.release(Self.part)
        for id in ids {
            try await eventually("Ben has it", seconds: 60) { MediaTests.file(await media.item(id, on: pair.ben, in: pair.conversation)) != nil }
        }
        #expect(await server.count("PUT /bucket/") == 1)
        #expect(hadPlace.withLock { !$0.isEmpty && !$0.contains(true) })
        await pair.stop()
    }

    @Test func aLinkIsSlowOnlyByWhatItShowedLately() {
        let time = Mutex(ContinuousClock.now)
        let pace = UploadPace(slow: .seconds(1)) { time.withLock { $0 } }
        #expect(!pace.isSlow, "not known")
        pace.sent(15, in: .seconds(3))
        #expect(!pace.isSlow, "an acknowledgement tells nothing")
        pace.sent(2_071, in: .milliseconds(1_400))
        #expect(pace.isSlow, "a text at 20 kbit/s")
        time.withLock { $0 += FixedChoices.messagesUploadSpeedKept }
        #expect(!pace.isSlow, "too long ago")
        pace.wasCutOff(2_071, after: .milliseconds(5))
        #expect(!pace.isSlow, "an old connection had ended")
        pace.wasCutOff(2_071, after: .seconds(30))
        #expect(pace.isSlow)
        pace.sent(2_071, in: .milliseconds(500))
        #expect(!pace.isSlow, "the last one counts")
        pace.sent(4_096, in: .seconds(7))
        #expect(pace.isSlow)
        pace.sent(6_000_000, in: .seconds(10))
        #expect(!pace.isSlow, "long because it is large")
        pace.sent(300_000, in: .seconds(56))
        #expect(!pace.isSlow, "50 kbit/s")
        pace.sent(8_192, in: .seconds(4))
        #expect(pace.isSlow, "20 kbit/s")
        pace.sent(4_096, in: .milliseconds(1_040))
        #expect(!pace.isSlow, "a first part at 50 kbit/s")
        pace.sent(4_096, in: .seconds(7))
        pace.forget()
        #expect(!pace.isSlow, "another network")
        time.withLock { $0 += .seconds(20) }
        pace.wasCutOff(4_096, after: .seconds(30))
        pace.sent(4_096, in: .seconds(25))
        #expect(!pace.isSlow, "they began on the network before")
        pace.sent(4_096, in: .seconds(7))
        #expect(pace.isSlow, "this one began on it")
    }

    /// Beside an own upload only a slow text is not heard.
    @Test func aPaceBesideAnUpload() async {
        let time = Mutex(ContinuousClock.now), text = 3_437, slow = Duration.seconds(2), quick = Duration.milliseconds(200)
        func pass(_ passed: Duration) { time.withLock { $0 += passed } }
        let pace = UploadPace(slow: .seconds(1)) { time.withLock { $0 } }
        await pace.uploading {
            await pace.uploading { pass(slow) }
            pace.sent(text, in: slow, text: slow)
            #expect(!pace.isSlow, "two were under way, and one is")
            pace.forget()
            pass(slow)
            pace.sent(text, in: slow, text: slow)
            #expect(!pace.isSlow, "another network ends no upload")
            pace.sent(4_096, in: slow)
            #expect(pace.isSlow, "a part that is slow")
            pace.sent(text, in: slow, text: slow)
            #expect(pace.isSlow, "nor does a slow text clear it")
            pace.sent(text, in: quick, text: quick)
            #expect(!pace.isSlow, "a quick text does")
            pace.wasCutOff(text, after: slow)
            #expect(pace.isSlow, "a text that was cut off")
            pace.sent(text, in: quick, text: quick)
        }
        pass(.seconds(1))
        pace.sent(text, in: slow, text: slow)
        #expect(!pace.isSlow, "it began beside it")
        pass(slow - .seconds(1))
        pace.sent(text, in: slow, text: slow + .milliseconds(100))
        #expect(!pace.isSlow, "the answer's last bytes took a little longer")
        pass(slow)
        pace.sent(text, in: slow, text: slow)
        #expect(pace.isSlow, "it began after it")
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
        try await s.pair.ana.engine.copyForTest(folder.appending(path: "ana"), to: copy)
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

    /// A second kick while the rows of a run that died are being marked starts nothing from them: read
    /// too early, the cut upload would go up whole again. Marking that fails is tried again by itself.
    @Test(.timeLimit(.minutes(2)), arguments: [false, true]) func nothingStartsBeforeTheRowsAreMarked(failsFirst: Bool) async throws {
        // On disk, where a read does not wait for the writer.
        let folder = FileManager.default.temporaryDirectory.appending(path: "upload-marks-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let s = try await send(folder: folder) { server in
            await server.fail("PUT /bucket/", times: 0)
            await server.hold("PUT /bucket/")
        }
        try await eventually("on its way") { await s.server.waitingCount("PUT /bucket/") == 1 }
        await s.server.dropCancelledRequests()
        await s.ana.stopTransfers()
        await s.server.release("PUT /bucket/")
        #expect(try await s.int("SELECT state FROM attachment WHERE direction = 1") == 11)
        await s.ana.forgetTransfersForTest()

        // The store's writer is busy, so the marking waits.
        let store = try #require(await s.ana.store), isBusy = Flag(), gate = DispatchSemaphore(value: 0)
        let busy = Task {
            try await store.write { db in
                if failsFirst {
                    try db.execute(sql: "CREATE TEMP TRIGGER refuse_marks BEFORE UPDATE OF whole_cut ON main.attachment BEGIN SELECT RAISE(ABORT, 'refused'); END")
                }
                isBusy.set()
                _ = gate.wait(timeout: .now() + 20)
            }
        }
        try await eventually("the writer is busy") { isBusy.isSet }
        let first = Task { await s.ana.startDueTransfers() }
        try await eventually("the marking waits") { await s.ana.isMarkingForTest }
        await s.ana.startDueTransfers()
        #expect(await s.ana.uploadTasks.isEmpty)
        gate.signal()
        try await busy.value
        await first.value
        if failsFirst {
            #expect(await s.ana.uploadTasks.isEmpty)
            try await store.write { try $0.execute(sql: "DROP TRIGGER temp.refuse_marks") }
        }
        try await arrives(s)
        await checkParts(s)
        #expect(await s.server.resumableReserves == 1)
        #expect(await s.server.count("PUT /bucket/") == 1)
        await s.pair.stop()
    }

    /// Another lease has the session's place for a while: its marking, or one that ended meanwhile, is
    /// none of the session's own store.
    @Test(.timeLimit(.minutes(2)), arguments: ["during the marking", "before it"]) func aStoreThatWasLentOutIsMarked(lent: String) async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "upload-lent-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let s = try await send(folder: folder) { server in
            await server.fail("PUT /bucket/", times: 0)
            await server.hold("PUT /bucket/")
        }
        try await eventually("on its way") { await s.server.waitingCount("PUT /bucket/") == 1 }
        await s.server.dropCancelledRequests()
        await s.ana.stopTransfers()
        let store = try #require(await s.ana.store)
        await s.ana.forgetTransfersForTest()
        if lent == "before it" {
            // Not begun yet: the lent one begins it, whole, and ends in the middle.
            try await store.write { try $0.execute(sql: "UPDATE attachment SET state = 10 WHERE direction = 1") }
            let own = await s.ana.lendStoreForTest()
            await s.ana.startDueTransfers()
            try await eventually("begun on the lent one") { await s.server.count("PUT /bucket/") == 2 }
            await s.ana.takeBackForTest(own)
            await s.ana.stopTransfers()
            await s.server.release("PUT /bucket/")
        } else {
            await s.server.release("PUT /bucket/")
            let isBusy = Flag(), gate = DispatchSemaphore(value: 0)
            let busy = Task {
                try await store.write { _ in
                    isBusy.set()
                    _ = gate.wait(timeout: .now() + 20)
                }
            }
            try await eventually("the writer is busy") { isBusy.isSet }
            let first = Task { await s.ana.startDueTransfers() }
            try await eventually("the marking waits") { await s.ana.isMarkingForTest }
            let own = await s.ana.lendStoreForTest()
            gate.signal()
            try await busy.value
            await first.value
            await s.ana.takeBackForTest(own)
        }
        await s.ana.startDueTransfers()
        try await arrives(s)
        await checkParts(s)
        #expect(await s.server.resumableReserves == 1)
        #expect(await s.server.count("PUT /bucket/") == (lent == "before it" ? 2 : 1))
        await s.pair.stop()
    }

    /// What takes a store back to before a migration.
    struct Missing: Sendable, CustomTestStringConvertible {
        let migration: String, undo: [String]
        /// Rows that only builds with it write.
        var clear: [String] = []
        var testDescription: String { migration }

        /// Columns that came to the same table later are taken back with it: one added late would stand
        /// behind them, and the store would not read as a new one.
        var migrations: Set<String> { undo.contains("DROP TABLE device_can") ? [migration, "m34.awaited-photo"] : [migration] }

        static let parts = Missing(migration: "m30.upload-parts", undo: AwaitedStoreTests.undo + [
            "DROP TRIGGER attachment_upload_ad", "DROP TRIGGER attachment_upload_au", "DROP TABLE upload_end",
            "ALTER TABLE attachment DROP COLUMN whole_cut", "ALTER TABLE attachment DROP COLUMN replaced",
        ], clear: awaitedPhoto.clear)
        static let heldRoom = Missing(migration: "m32.held-room", undo: [
            "DROP INDEX held_envelope_on_conversation", "DROP INDEX held_envelope_on_version", "DROP INDEX held_envelope_on_sender",
            "DROP INDEX held_commit_on_actor", "ALTER TABLE held_envelope DROP COLUMN membership_version",
            "CREATE INDEX held_envelope_on_conversation ON held_envelope(conversation_server_id, reason)",
        ])
        static let askAgain = Missing(migration: "m33.ask-again", undo: [
            "DROP TRIGGER sent_record_ad", "DROP TRIGGER sent_record_unsent", "DROP TRIGGER sent_record_renewed",
            "DROP INDEX sent_record_on_target", "DROP INDEX sent_audience_on_asked", "DROP INDEX sent_audience_on_answered",
            "DROP INDEX receive_failure_to_ask", "ALTER TABLE sent_audience DROP COLUMN notify",
            "ALTER TABLE sent_audience DROP COLUMN asked_at", "ALTER TABLE sent_audience DROP COLUMN answered_at",
        ], clear: ["DELETE FROM sent_record"])
        static let awaitedPhoto = Missing(migration: "m34.awaited-photo", undo: AwaitedStoreTests.undo, clear: ["DELETE FROM device_can"])
    }

    /// A phone may lack any one of these migrations and have the later ones: the one it lacks is applied late, the
    /// store is then as a new one, and the whole upload that waited goes on.
    @Test(.timeLimit(.minutes(2)), arguments: [Missing.parts, .heldRoom, .askAgain, .awaitedPhoto])
    func aStoreTakesAMigrationItLacksLate(missing: Missing) async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "upload-late-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let s = try await send(folder: folder) { server in
            await server.fail("PUT /bucket/", times: 0)
            await server.hold("PUT /bucket/")
        }
        try await eventually("on its way") { await s.server.waitingCount("PUT /bucket/") == 1 }
        let copy = folder.appending(path: "again"), clock = s.pair.clock
        await s.pair.ana.engine.setActive(false)
        await s.pair.ana.probe.stop()
        try await s.pair.ana.engine.copyForTest(folder.appending(path: "ana"), to: copy)
        await s.server.dropCancelledRequests()
        await s.pair.ana.engine.stopTransfers()

        // Every table, column, index and trigger, and every row.
        let schema: @Sendable (Database) throws -> [String] = { db in
            try Row.fetchAll(db, sql: "SELECT type, name, tbl_name, sql FROM sqlite_master WHERE name NOT LIKE 'sqlite_%' ORDER BY type, name").map {
                let sql: String? = $0["sql"]
                return "\($0["type"] as String) \($0["name"] as String) \($0["tbl_name"] as String) "
                    + (sql ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ")
            }
        }
        let columns: @Sendable (Database) throws -> [String: [String]] = { db in
            var out: [String: [String]] = [:]
            for table in try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%' AND name != 'grdb_migrations'") {
                out[table] = try String.fetchAll(db, sql: "SELECT name FROM pragma_table_info('\(table)') ORDER BY cid")
            }
            return out
        }
        let contents: @Sendable (Database) throws -> [String: [String]] = { db in
            try columns(db).reduce(into: [:]) { out, table in
                let list = table.value.map { "quote(\"\($0)\")" }.joined(separator: " || '|' || ")
                out[table.key] = try String.fetchAll(db, sql: "SELECT \(list) FROM \"\(table.key)\" ORDER BY 1")
            }
        }
        let fresh = try MessagesStore.inMemory()
        let new = try await fresh.read { try schema($0) }, newColumns = try await fresh.read { try columns($0) }
        let pool = try DatabasePool(path: copy.appending(path: "messages.sqlite").path, label: "upload.late") { _ in }
        try await pool.write { db in for sql in missing.clear { try db.execute(sql: sql) } }
        let rows = try await pool.read { try contents($0) }
        #expect(rows["attachment"]?.count == 1 && rows["outbox"]?.isEmpty == false)
        try await pool.write { db in
            for sql in missing.undo { try db.execute(sql: sql) }
            for one in missing.migrations { try db.execute(sql: "DELETE FROM grdb_migrations WHERE identifier = ?", arguments: [one]) }
        }
        #expect(try await pool.read { try MessagesStore.migrator.appliedMigrations($0) } == MessagesStore.migrator.identifiers.filter { !missing.migrations.contains($0) })
        #expect(try await pool.read { try schema($0) } != new)
        try MessagesStore.migrator.migrate(pool)
        #expect(try await pool.read { try schema($0) } == new)
        #expect(try await pool.read { try columns($0) } == newColumns)
        #expect(try await pool.read { try contents($0) } == rows)
        #expect(try await pool.read { try MessagesStore.migrator.appliedMigrations($0) } == MessagesStore.migrator.identifiers)
        try pool.close()

        let back = await TestDevice.make(
            transport: s.server, baseURL: Pair.base, secret: "x", secrets: s.pair.ana.secrets, directory: copy, sleep: s.pair.sleep, now: { clock.now }
        )
        await back.engine.boot()
        await s.server.release("PUT /bucket/")
        await back.engine.setActive(true)
        try await eventually("Ben has the message", seconds: 60) { MediaTests.file(await media.item(s.id, on: s.pair.ben, in: s.pair.conversation)) != nil }
        #expect(await s.server.resumableReserves == 1)
        await checkParts(s)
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
    @Test(.timeLimit(.minutes(2)), arguments: [3, 25]) func theMessageWaitsForTheFinalObject(asks: Int) async throws {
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

    /// Whenever the server is done, it is asked within a second, and no more often than it says.
    @Test(arguments: [0.3, 1.2, 3.6, 8.4, 14.9]) func theBarStandsFullOnlyForTheServer(serverTakes: TimeInterval) {
        var asked: TimeInterval = 0
        let waits = FixedChoices.messagesPartsFinalWaits
        for wait in waits where asked < serverTakes { asked += wait }
        #expect(asked >= serverTakes && asked - serverTakes <= 1)
        #expect(waits.allSatisfy { $0 >= 1 })
        // All tries of an upload the server never finishes, beside its 2,400 requests an hour.
        #expect((waits.count + 1) * (ladder + 1) <= 240)
    }

    /// Once the first part is under way, the server answers finalizes with 409 and its time.
    private func sendWhileJoining(times: Int, retryAfter: TimeInterval, beforeSleep: (@Sendable (TimeInterval) async -> Void)? = nil) async throws -> Sending {
        let s = try await send(before: { await $0.hold(Self.part) }, beforeSleep: beforeSleep)
        try await eventually("the first part") { await s.server.waitingCount(Self.part) == 1 }
        await s.server.refuse("/finalize", times: times, status: 409, code: "idempotency_in_progress", retryAfter: retryAfter)
        await s.server.release(Self.part)
        return s
    }

    @Test(.timeLimit(.minutes(2))) func theServersTimeWhileItJoinsIsKept() async throws {
        let s = try await sendWhileJoining(times: 4, retryAfter: 7)
        try await arrives(s)
        #expect(s.pair.sleeps.all.filter { $0 == 7 }.count == 4)
        // In the same try: the server was not asked what it has.
        #expect(await s.asks() == 0)
        await s.pair.stop()
    }

    /// One longer than a try asks ends the try, and nothing asks before it.
    @Test(.timeLimit(.minutes(2))) func aLongTimeWhileItJoinsEndsTheTry() async throws {
        let over = Flag(), hold = ClockHold(bound: .seconds(60))
        hold.set { !over.isSet }
        defer { over.set() }
        let s = try await sendWhileJoining(times: 1, retryAfter: 3_600, beforeSleep: { if $0 > 1_000 { await hold.wait() } })
        try await eventually("the try ended") {
            guard await s.server.refusalsLeft("/finalize") == 0 else { return false }
            return await s.ana.uploadCount == 0
        }
        for _ in 0 ..< 3 {
            await s.ana.requeueUnanswered()
            await s.ana.startDueTransfers()
            try await eventually("looked at") { await s.ana.uploadCount == 0 }
        }
        // The question for the whole upload, and the refused one.
        #expect(await s.server.count("/finalize") == 2)
        #expect(await s.ana.reserveWait(bytes: 0) == nil, "another upload waits for this one")
        #expect(await !isNotDelivered(s))
        over.set()
        try await arrives(s)
        await s.pair.stop()
    }

    /// A server that is never done: the tries end, as with any other failure.
    @Test(.timeLimit(.minutes(2))) func aServerThatNeverEndsJoiningEndsTheTries() async throws {
        let s = try await send { await $0.setAssemblyAsks(.max) }
        try await eventually("Not Delivered", seconds: 60) { await isNotDelivered(s) }
        #expect(await s.server.count("/finalize") <= (FixedChoices.messagesPartsFinalWaits.count + 1) * (ladder + 1) + 1)
        #expect(await s.ana.reserveWait(bytes: 0) == nil)
        await s.server.setAssemblyAsks(0)
        await s.ana.retry(messageID: s.id, conversationID: s.pair.conversation)
        try await arrives(s)
        #expect(await s.server.resumableReserves == 1)
        await s.pair.stop()
    }

    @Test(.timeLimit(.minutes(2))) func aPartTheServerLostIsSentAgain() async throws {
        let s = try await send { await $0.loseParts(1) }
        try await arrives(s)
        #expect(await s.server.resumableReserves == 1)
        #expect(await s.server.partLog.filter { $0.range.lowerBound == 0 }.count == 2)
        await s.pair.stop()
    }

    /// One that is lost again and again takes the ladder, which ends.
    @Test(.timeLimit(.minutes(2))) func aServerThatKeepsLosingAPartEndsTheTries() async throws {
        let s = try await send { await $0.loseParts(.max) }
        try await eventually("Not Delivered", seconds: 60) { await isNotDelivered(s) }
        #expect(await s.server.resumableReserves == 1)
        await s.pair.stop()
    }

    /// The server named another length than the one counted from the row: the file was sealed in chunks
    /// of another build.
    @Test(.timeLimit(.minutes(2)), arguments: [true, false]) func anUploadOfAnotherLengthIsReplaced(isWhole: Bool) async throws {
        let s = try await send {
            await $0.loseAnswer(Self.part, times: 1)
            await $0.hold(Self.ask)
        }
        try await eventually("the question") { await s.server.waitingCount(Self.ask) == 1 }
        let upload = try #require(await s.uploads().first)
        await s.server.setUploadSize(upload, AttachmentCipher.sealedLength(plaintextLength: 100_000) + 16, isWhole: isWhole)
        await s.server.release(Self.ask)
        try await arrives(s)
        #expect(await s.server.resumableReserves == 2)
        await s.pair.stop()
    }

    /// The object was final long before the phone heard of it.
    @Test(.timeLimit(.minutes(2)), arguments: [true, false]) func anObjectThatEndsSoonIsNotSent(endsSoon: Bool) async throws {
        let s = try await send { await $0.hold(Self.part) }
        try await eventually("the first part") { await s.server.waitingCount(Self.part) == 1 }
        await s.server.loseAnswer("/finalize", times: 1)
        await s.server.hold(Self.ask)
        await s.server.release(Self.part)
        try await eventually("the question") { await s.server.waitingCount(Self.ask) == 1 }
        let upload = try #require(await s.uploads().first)
        if endsSoon { await s.server.setObjectEnd(upload, s.pair.clock.now + 3_600_000) }
        await s.server.release(Self.ask)
        try await arrives(s)
        #expect(await s.server.resumableReserves == (endsSoon ? 2 : 1))
        await s.pair.stop()
    }

    /// The app ended between the last replacement and the message's end.
    @Test(.timeLimit(.minutes(2))) func theLastReplacementHoldsAfterARelaunch() async throws {
        let s = try await send { await $0.hold(Self.part) }
        try await eventually("the first part") { await s.server.waitingCount(Self.part) == 1 }
        await s.server.dropCancelledRequests()
        await s.ana.stopTransfers()
        let store = try #require(await s.ana.store)
        try await store.write { db in
            try db.execute(
                sql: "UPDATE attachment SET state = 10, server_id = NULL, key = NULL, sha256 = NULL, replaced = ? WHERE direction = 1",
                arguments: [FixedChoices.messagesUploadReplacements]
            )
        }
        // As the sweep of the next launch does.
        try await s.removeFiles("Sending")
        await s.server.release(Self.part)
        await s.ana.startDueTransfers()
        try await eventually("Not Delivered") { await isNotDelivered(s) }
        #expect(await s.server.resumableReserves == 1)
        await s.ana.retry(messageID: s.id, conversationID: s.pair.conversation)
        try await arrives(s)
        #expect(await s.server.resumableReserves == 2)
        await s.pair.stop()
    }

    /// Whether the question is answered or not.
    @Test(.timeLimit(.minutes(2))) func partsThatStayUnknownEndTheUpload() async throws {
        let s = try await send { await $0.refuse(Self.part, times: 2, status: 404, code: "not_found") }
        try await arrives(s)
        #expect(await s.asks() >= 1)
        #expect(await s.server.resumableReserves == 2)
        await s.pair.stop()
    }

    /// A file that can't be read for now is no damaged one.
    @Test(.timeLimit(.minutes(2))) func aFileOutOfReachIsNotReplaced() async throws {
        let s = try await send {
            await $0.loseAnswer(Self.part, times: 1)
            await $0.hold(Self.ask)
        }
        try await eventually("the question") { await s.server.waitingCount(Self.ask) == 1 }
        let folder = try #require(await s.ana.attachmentsFolder()).appending(path: "Sending")
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: folder.path)
        await s.server.releaseOne(Self.ask)
        try await eventually("the next question") { await s.asks() == 2 }
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        await s.server.release(Self.ask)
        try await arrives(s)
        #expect(await s.server.resumableReserves == 1)
        await s.pair.stop()
    }

    /// Progress has counted only once the ladder's step is stored.
    @Test(.timeLimit(.minutes(2))) func aStepThatIsNotStoredCountsNoProgress() async throws {
        let s = try await send {
            await $0.loseAnswer(Self.part, times: 1)
            await $0.hold(Self.ask)
        }
        try await eventually("the question") { await s.server.waitingCount(Self.ask) == 1 }
        let store = try #require(await s.ana.store)
        try await store.write { db in
            try db.execute(sql: "UPDATE attachment SET attempts = 4 WHERE direction = 1")
            try db.execute(sql: """
                CREATE TEMP TRIGGER no_step BEFORE UPDATE OF attempts ON main.attachment
                BEGIN SELECT abs(-9223372036854775807 - 1); END
                """)
        }
        await s.server.refuse(Self.part, times: 2, status: 500, code: "internal")
        await s.server.releaseOne(Self.ask)
        try await eventually("the next question") { await s.asks() == 2 }
        try await store.write { db in try db.execute(sql: "DROP TRIGGER temp.no_step") }
        await s.server.releaseOne(Self.ask)
        try await eventually("the one after it") { await s.asks() == 3 }
        #expect(try await s.int("SELECT attempts FROM attachment WHERE direction = 1") == 1)
        await s.server.release(Self.ask)
        try await arrives(s)
        await s.pair.stop()
    }

    /// The server's time on a finalize is for finalizes and reserves, and holds no part.
    @Test(.timeLimit(.minutes(2))) func theServersTimeOnAFinalizeHoldsNoPart() async throws {
        let over = Flag(), hold = ClockHold(bound: .seconds(60))
        hold.set { !over.isSet }
        defer { over.set() }
        let s = try await send(before: { await $0.hold(Self.part) }, beforeSleep: { if $0 > 50 { await hold.wait() } })
        try await eventually("the first part") { await s.server.waitingCount(Self.part) == 1 }
        await s.server.refuse("/finalize", times: 1, status: 503, code: "unavailable", retryAfter: 3_600)
        await s.server.release(Self.part)
        try await eventually("refused") {
            guard await s.server.refusalsLeft("/finalize") == 0 else { return false }
            return await s.ana.uploadCount == 0
        }
        #expect(await s.ana.reserveWait(bytes: 0) != nil)
        #expect(await s.ana.reserveWait(bytes: 0, key: MessagesEngine.partWaitsKey) == nil)
        over.set()
        try await arrives(s)
        await s.pair.stop()
    }

    /// Neither a reconnect nor another look asks before the server's time.
    @Test(.timeLimit(.minutes(2)), arguments: [429, 503]) func theServersTimeHoldsParts(status: Int) async throws {
        let over = Flag(), hold = ClockHold(bound: .seconds(60))
        hold.set { !over.isSet }
        let s = try await send(
            before: { await $0.refuse(Self.part, times: 1, status: status, code: "unavailable", retryAfter: 3_600) },
            beforeSleep: { if $0 > 50 { await hold.wait() } }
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
    @Test(.timeLimit(.minutes(2)), arguments: ["not yet", "ended", "ended, restored", "held", "has tries"]) func anEndedUploadIsGivenUp(when: String) async throws {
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
        // A backup brings the row and no file.
        if when == "ended, restored" { try await s.removeFiles("Sending") }
        await s.ana.sweepAttachmentFiles()
        let isGivenUp = when.hasPrefix("ended") || when == "held"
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

    /// The one with the least left goes first, and every fourth turn the one that waited longest. One
    /// that goes on is among them.
    @Test(.timeLimit(.minutes(1))) func turnsGoToTheSmallestAndNowAndThenToTheOldest() async throws {
        let turn = PartTurn(), order = Mutex<[String]>([])
        func upload(_ name: String, left: Int, parts: Int) -> Task<Void, any Error> {
            Task {
                var mine: UUID?
                for part in 0 ..< parts {
                    mine = try await turn.take(left: left - part, after: mine)
                    order.withLock { $0.append(name) }
                }
                if let mine { turn.give(mine) }
            }
        }
        let gate = try await turn.take(left: 0)
        let large = upload("L", left: 1000, parts: 4)
        try await eventually("the large one waits") { turn.waitingForTest == 1 }
        let small = upload("s", left: 100, parts: 7)
        try await eventually("both wait") { turn.waitingForTest == 2 }
        turn.give(gate)
        try await large.value
        try await small.value
        // The gate's was the first pick.
        #expect(order.withLock { $0 }.joined() == "ssLsssLssLL")
    }

    @Test(.timeLimit(.minutes(1))) func aTurnThatEndedFreesNoOther() async throws {
        let turn = PartTurn(), mine = Flag()
        let old = try await turn.take(left: 1)
        turn.give(old)
        let now = try await turn.take(left: 1)
        let next = Task {
            let id = try await turn.take(left: 1)
            mine.set()
            turn.give(id)
        }
        try await eventually("it waits") { turn.waitingForTest == 1 }
        turn.give(old)
        #expect(turn.waitingForTest == 1 && !mine.isSet)
        turn.give(now)
        try await next.value
    }

    /// One that is cancelled leaves the line, and the next still gets its turn.
    @Test(.timeLimit(.minutes(1))) func aCancelledOneLeavesTheLine() async throws {
        let turn = PartTurn()
        let first = try await turn.take(left: 1)
        let gone = Task { try await turn.take(left: 1) }
        try await eventually("it waits") { turn.waitingForTest == 1 }
        let next = Task { try await turn.take(left: 2) }
        try await eventually("both wait") { turn.waitingForTest == 2 }
        gone.cancel()
        await #expect(throws: CancellationError.self) { try await gone.value }
        turn.give(first)
        turn.give(try await next.value)
        // One cancelled before it asks keeps nothing, and its last turn ends.
        let last = try await turn.take(left: 1)
        let late = Task {
            while !Task.isCancelled { await Task.yield() }
            return try await turn.take(left: 1, after: last)
        }
        late.cancel()
        await #expect(throws: CancellationError.self) { try await late.value }
        turn.give(try await turn.take(left: 1))
    }

    // MARK: Places

    private func item(_ name: String, _ size: Int, row: Int64 = 0) -> UploadPlaces.Item {
        UploadPlaces.Item(name: name, row: row, size: size, message: row, client: Data(name.utf8))
    }

    private func grants(_ places: inout UploadPlaces, _ names: [String], at location: SourceLocation = #_sourceLocation) {
        let granted = places.grant()
        #expect(granted == names, sourceLocation: location)
    }

    private var ready: UploadPlaces {
        var places = UploadPlaces()
        places.isReady = true
        return places
    }

    @Test func twoGoAtOnceAndOneOfThemMayBeLarge() {
        var places = ready
        let large = 90 << 20
        for n in 0 ..< 6 { places.wait(item("L\(n)", large)) }
        grants(&places, ["L0"])
        places.wait(item("s", 1 << 20))
        grants(&places, ["s"])
        grants(&places, [])
        #expect(places.held.count == 2 && places.waiting.count == 5)
        places.end("s")
        grants(&places, [])
        places.end("L0")
        grants(&places, ["L1"])
    }

    @Test func aStreamOfPhotosDoesNotStopAVideo() {
        var places = ready
        places.wait(item("video", 90 << 20))
        for n in 0 ..< 2 { places.wait(item("p\(n)", 1000)) }
        var order = places.grant()
        for n in 2 ..< 8 {
            places.wait(item("p\(n)", 1000))
            places.end(places.held.keys.filter { $0 != "video" }.sorted()[0])
            order += places.grant()
        }
        #expect(order.firstIndex(of: "video") == FixedChoices.messagesUploadFairTurn - 1)
    }

    @Test func aTryThatEndsLateLeavesTheNextOnesPlace() {
        var places = ready
        let old = UUID(), new = UUID()
        places.wait(item("a", 1))
        grants(&places, ["a"])
        places.enter("a", by: old)
        places.enter("a", by: new)
        let late = places.leave("a", by: old, keeps: false)
        #expect(!late && places.held["a"]?.by == new)
        let kept = places.leave("a", by: new, keeps: true)
        #expect(!kept && places.held["a"] != nil)
        places.enter("a", by: new)
        let isFree = places.leave("a", by: new, keeps: false)
        #expect(isFree && places.held.isEmpty)
        let isIn = places.enter("a", by: new)
        #expect(!isIn)
    }

    @Test func nobodyGetsAPlaceBeforeTheKeptUploadsHaveTheirs() {
        var places = UploadPlaces()
        places.wait(item("new", 1))
        grants(&places, [])
        places.hold(item("a", 1))
        places.hold(item("b", 1))
        places.isReady = true
        grants(&places, [])
        #expect(places.isWaiting(message: 0, client: Data("new".utf8)))
    }

    @Test func onlyAPlaceThatHelpsIsTakenAway() {
        var places = ready
        places.hold(item("video", 90 << 20, row: 1))
        places.hold(item("photo", 1, row: 2))
        #expect(places.toGiveUp(among: ["video", "photo"]) == nil)
        places.wait(item("other video", 50 << 20))
        #expect(places.toGiveUp(among: ["photo"]) == nil)
        #expect(places.toGiveUp(among: ["video", "photo"])?.name == "video")
        #expect(places.toGiveUp(among: []) == nil)
    }

    /// From now on every item goes in parts from its first try.
    private func allInParts(_ pair: Pair, from position: Int = 0) async throws {
        await pair.server.setTakesParts(true)
        let store = try #require(await pair.ana.engine.store)
        try await store.write { db in
            try db.execute(sql: """
                CREATE TEMP TRIGGER all_in_parts AFTER INSERT ON main.attachment WHEN NEW.direction = 1 AND NEW.position >= \(position)
                BEGIN UPDATE attachment SET whole_cut = 1 WHERE id = NEW.id; END
                """)
        }
    }

    private func sendFile(_ name: String, bytes: Int, _ pair: Pair, _ picks: MediaTests.Picks) async throws -> String {
        let file = picks.folder.appending(path: name)
        try Data(count: bytes).write(to: file)
        return await media.send([OutgoingAttachment(kind: .file, file: file, name: name)], from: pair.ana, in: pair.conversation)
    }

    /// However many wait, two are sealed and reserved, and of large ones one.
    @Test(.timeLimit(.minutes(3)), arguments: [(51, 20_000, 2), (6, 9 << 20, 1)])
    func manyUploadsTakeFewPlaces(count: Int, bytes: Int, most: Int) async throws {
        let pair = try await Pair.make()
        let picks = MediaTests.Picks()
        try await media.introduce(pair)
        try await allInParts(pair)
        let sealed = Mutex(0), engine = pair.ana.engine
        await pair.server.setBeforeUploadRequest {
            let now = await engine.sealedForTest()
            sealed.withLock { $0 = max($0, now) }
        }
        await pair.server.hold(Self.part)
        var ids: [String] = []
        for n in 0 ..< count { ids.append(try await sendFile("\(n).bin", bytes: bytes, pair, picks)) }
        try await eventually("the others wait") { await engine.placesForTest?.waiting.count == count - most }
        await pair.server.release(Self.part)
        for id in ids {
            try await eventually("Ben has it", seconds: 120) { MediaTests.file(await media.item(id, on: pair.ben, in: pair.conversation)) != nil }
        }
        #expect(await pair.server.resumableReserves == count)
        #expect(await pair.server.openUploadsMost == most)
        #expect(sealed.withLock { $0 } == most)
        #expect(await engine.placesForTest?.held.isEmpty == true)
        #expect(await pair.server.count("PUT /bucket/") == 0)
        await pair.stop()
    }

    /// While both have something to send, the smaller one gets three of four turns.
    @Test(.timeLimit(.minutes(2))) func theSmallerUploadGoesFirst() async throws {
        let pair = try await Pair.make()
        let picks = MediaTests.Picks()
        try await media.introduce(pair)
        try await allInParts(pair)
        await pair.server.hold(Self.part)
        let large = try await sendFile("large.bin", bytes: 20 << 20, pair, picks)
        try await eventually("the first part") { await pair.server.waitingCount(Self.part) == 1 }
        let first = try #require(await pair.server.attachments.first { $0.value.unit != nil }?.key)
        let small = try await sendFile("small.bin", bytes: 7 << 20, pair, picks)
        try await eventually("both have a place") { await pair.ana.engine.partTurn.waitingForTest == 1 }
        await pair.server.release(Self.part)
        for id in [small, large] {
            try await eventually("Ben has it", seconds: 60) { MediaTests.file(await media.item(id, on: pair.ben, in: pair.conversation)) != nil }
        }
        let log = await pair.server.partLog.map { $0.id == first }
        let from = try #require(log.firstIndex(of: false)), to = try #require(log.lastIndex(of: false))
        let ofLarge = log[from ... to].filter { $0 }.count, ofSmall = to - from + 1 - ofLarge
        #expect(ofSmall >= 8)
        #expect(ofLarge >= 2)
        #expect(ofLarge * 3 <= ofSmall + 3, "\(ofLarge) of the large one beside \(ofSmall)")
        await pair.stop()
    }

    /// A large part on a link that turned slow is given up early, once: the next is one unit, and each
    /// part after it is chosen by the new pace.
    @Test(.timeLimit(.minutes(2))) func aPartOnALinkThatTurnsSlowIsLostOnce() async throws {
        let s = try await send { await $0.hold(Self.part) }
        try await eventually("the first part") { await s.server.waitingCount(Self.part) == 1 }
        for _ in 0 ..< 4 { await s.ana.partPace.stored(1 << 14, in: .seconds(3)) }
        await s.server.releaseOne(Self.part)
        try await eventually("a large one") { await s.server.partLimits.count == 2 }
        await s.server.timeOut("/parts", times: 1)
        await s.server.releaseOne(Self.part)
        try await eventually("the next one") { await s.server.partLimits.count == 3 }
        let sent = await s.server.partLimits
        #expect(sent.map(\.bytes) == [4096, 1 << 14, 4096])
        #expect(sent[1].seconds == FixedChoices.messagesRequestTimeout)
        #expect(sent[1].seconds < FixedChoices.messagesRequestTimeout(bytes: sent[1].bytes))
        await s.server.release(Self.part)
        try await arrives(s)
        await checkParts(s)
        #expect(await s.asks() == 1)
        await s.pair.stop()
    }

    @Test func aPartOfAKnownPaceHasTheUsualTimeLimit() {
        let pace = PartPace(), usual = FixedChoices.messagesRequestTimeout, long = FixedChoices.messagesRequestTimeout(bytes: 24_576)
        // It leaves room for a link that stands still for 10 s.
        #expect(usual - FixedChoices.messagesPartAim >= 10 && long > usual)
        for _ in 1 ..< FixedChoices.messagesPartsUntilKnown {
            pace.stored(24_576, in: .seconds(4))
            #expect(pace.timeLimit(of: 24_576) == long)
        }
        pace.stored(24_576, in: .seconds(4))
        #expect(pace.timeLimit(of: 24_576) == usual)
        // More than the pace asked for, as a large unit is.
        #expect(pace.timeLimit(of: 1 << 16) == FixedChoices.messagesRequestTimeout(bytes: 1 << 16))
        pace.lost()
        #expect(pace.timeLimit(of: 24_576) == long)
        pace.stored(24_576, in: .seconds(4))
        #expect(pace.timeLimit(of: 24_576) == usual)
        pace.forget()
        #expect(pace.timeLimit(of: 24_576) == long)
    }

    /// The link changed while it waited for its turn.
    @Test(.timeLimit(.minutes(2))) func aPartIsAsLargeAsTheLinkIsAtItsTurn() async throws {
        let pair = try await Pair.make()
        let picks = MediaTests.Picks()
        try await media.introduce(pair)
        try await allInParts(pair)
        await pair.server.hold(Self.part)
        let first = try await sendFile("first.bin", bytes: 4 << 20, pair, picks)
        try await eventually("the first part") { await pair.server.waitingCount(Self.part) == 1 }
        let pace = await pair.ana.engine.partPace
        for _ in 0 ..< 5 { pace.stored(1 << 20, in: .milliseconds(100)) }
        let second = try await sendFile("second.bin", bytes: 3 << 20, pair, picks)
        try await eventually("it waits for its turn") { await pair.ana.engine.partTurn.waitingForTest == 1 }
        pace.lost()
        await pair.server.release(Self.part)
        for id in [first, second] {
            try await eventually("Ben has it", seconds: 60) { MediaTests.file(await media.item(id, on: pair.ben, in: pair.conversation)) != nil }
        }
        let log = await pair.server.partLog, one = try #require(log.first)
        let after = try #require(log.first { $0.id != one.id })
        #expect(after.range.count < 1 << 18)
        await pair.stop()
    }

    /// Two photos, and the first one's object ended while the second was open: what is open goes first,
    /// since the other may need its place, and the message keeps its order.
    @Test(.timeLimit(.minutes(2))) func anOpenUploadGoesBeforeOneThatGoesAgain() async throws {
        let pair = try await Pair.make()
        let picks = MediaTests.Picks()
        try await media.introduce(pair)
        try await allInParts(pair)
        let photos = [picks.photo(1200, 900), picks.photo(900, 1200)].map { OutgoingAttachment(kind: .photo, file: $0) }
        await pair.server.hold(Self.part)
        let id = await media.send(photos, from: pair.ana, in: pair.conversation)
        let engine = pair.ana.engine, store = try #require(await engine.store)
        try await eventually("the second is open") {
            let done = try? await store.read { db in try db.int("SELECT count(*) FROM attachment WHERE direction = 1 AND state = 12") }
            if done == 0 { await pair.server.releaseOne(Self.part) }
            let waits = await pair.server.waitingCount(Self.part)
            return done == 1 && waits == 1
        }
        await pair.server.dropCancelledRequests()
        await engine.stopTransfers()
        try await store.write { db in
            try db.execute(sql: "UPDATE attachment SET expires_at = 1 WHERE direction = 1 AND state = 12")
            try db.execute(sql: "UPDATE attachment SET state = 10 WHERE direction = 1 AND state = 11")
        }
        await pair.server.hold(Self.ask)
        await pair.server.release(Self.part)
        await engine.startDueTransfers()
        try await eventually("the open one is asked for") { await pair.server.waitingCount(Self.ask) == 1 }
        #expect(await pair.server.reserveTimes.count == 2)
        await pair.server.release(Self.ask)
        try await eventually("Ben has both", seconds: 60) {
            MediaTests.media(await media.item(id, on: pair.ben, in: pair.conversation)).map { $0.width > $0.height } == [true, false]
        }
        #expect(await pair.server.reserveTimes.count == 3)
        await pair.stop()
    }

    /// The same with a second one whose reserve got no answer: it has a place and nothing on its row. The
    /// other place is another message's, so the first would wait for ever.
    @Test(.timeLimit(.minutes(2))) func aPlaceOfItsOwnMessageIsNotWaitedFor() async throws {
        let rests = Flag(), over = Flag(), hold = ClockHold(bound: .seconds(60))
        hold.set { rests.isSet && !over.isSet }
        defer { over.set() }
        let pair = try await Pair.make(beforeSleep: { _ in await hold.wait() })
        let picks = MediaTests.Picks(), server = pair.server, engine = pair.ana.engine
        try await media.introduce(pair)
        try await allInParts(pair)
        await server.setBeforeUploadRequest {
            guard await server.reserveTimes.count == 2, !rests.isSet else { return }
            rests.set()
            await server.loseAnswer(Self.reserve, times: 1)
        }
        let photos = [picks.photo(1200, 900), picks.photo(900, 1200)].map { OutgoingAttachment(kind: .photo, file: $0) }
        let id = await media.send(photos, from: pair.ana, in: pair.conversation)
        try await eventually("the second waits with its place") { await engine.idleReservesForTest.count == 1 }
        await server.hold(Self.part)
        let other = try await sendFile("other.bin", bytes: 20_000, pair, picks)
        try await eventually("the other place is taken") { await server.waitingCount(Self.part) == 1 }
        let store = try #require(await engine.store)
        try await store.write { db in try db.execute(sql: "UPDATE attachment SET expires_at = 1 WHERE direction = 1 AND state = 12") }
        engine.uploadPace.setSlowForTest(true)
        over.set()
        try await eventually("the second goes on") {
            (try? await store.read { db in try db.int("SELECT count(*) FROM attachment WHERE direction = 1 AND server_id IS NOT NULL AND state IN (10, 11)") }) == 2
        }
        await server.release(Self.part)
        try await eventually("Ben has both", seconds: 60) {
            MediaTests.media(await media.item(id, on: pair.ben, in: pair.conversation)).map { $0.width > $0.height } == [true, false]
        }
        try await eventually("and the other") { MediaTests.file(await media.item(other, on: pair.ben, in: pair.conversation)) != nil }
        await pair.stop()
    }

    /// Its staged file went while it was thought to be up: it is sealed anew, and needs a place.
    @Test(.timeLimit(.minutes(2))) func anUploadSealedAnewNeedsAPlace() async throws {
        let rests = Flag(), over = Flag(), hold = ClockHold(bound: .seconds(60))
        hold.set { rests.isSet && !over.isSet }
        defer { over.set() }
        let pair = try await Pair.make(beforeSleep: { _ in await hold.wait() })
        let picks = MediaTests.Picks()
        try await media.introduce(pair)
        await pair.server.setTakesParts(true)
        await pair.server.fail("PUT /bucket/", times: 1)
        await pair.server.hold(Self.part)
        let first = try await sendFile("first.bin", bytes: 9 << 20, pair, picks)
        try await eventually("the first has the place") { await pair.server.waitingCount(Self.part) == 1 }
        rests.set()
        await pair.server.fail("PUT /bucket/", times: 1)
        let second = try await sendFile("second.bin", bytes: 9 << 20, pair, picks), engine = pair.ana.engine
        try await eventually("the second was cut") { await engine.idleReservesForTest.count == 1 }
        for file in await engine.idleReservesForTest { try FileManager.default.removeItem(at: file) }
        over.set()
        try await eventually("it waits") { await engine.placesForTest?.waiting.count == 1 }
        await pair.server.release(Self.part)
        for id in [first, second] {
            try await eventually("Ben has it", seconds: 60) { MediaTests.file(await media.item(id, on: pair.ben, in: pair.conversation)) != nil }
        }
        #expect(await pair.server.openUploadsMost == 1)
        await pair.stop()
    }

    /// The row went, and another has its number.
    @Test(.timeLimit(.minutes(2))) func givingUpTakesNoOtherUploadsPlace() async throws {
        let s = try await send { await $0.hold(Self.part) }
        try await eventually("the first part") { await s.server.waitingCount(Self.part) == 1 }
        let row = try #require(try await s.int("SELECT id FROM attachment WHERE direction = 1"))
        let store = try #require(await s.ana.store)
        // Not one that tries: that is another reason to leave it.
        try await store.write { db in try db.execute(sql: "UPDATE outbox SET last_error = ? WHERE kind = 0 AND state = 6", arguments: [MessagesEngine.uploadHeld]) }
        #expect(await !s.ana.giveUpUpload(row: row, serverID: ID16.random().uuidString))
        #expect(await s.ana.placesForTest?.held.count == 1)
        try await store.write { db in try db.execute(sql: "UPDATE outbox SET last_error = NULL WHERE kind = 0 AND state = 6") }
        await s.server.release(Self.part)
        try await arrives(s)
        await s.pair.stop()
    }

    /// A place goes with a message that is Not Delivered when another needs it, and one that still
    /// tries keeps its own, also after a relaunch.
    @Test(.timeLimit(.minutes(2)), arguments: ["not delivered", "not delivered, not stored at first", "still tries", "still tries, relaunched"]) func aPlaceIsTakenOnlyFromOneThatRests(how: String) async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "upload-places-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let over = Flag(), hold = ClockHold(bound: .seconds(90))
        hold.set { !over.isSet }
        defer { over.set() }
        let pair = try await Pair.make(beforeSleep: { if $0 > 1_000 { await hold.wait() } }, folder: folder)
        let picks = MediaTests.Picks()
        try await media.introduce(pair)
        try await allInParts(pair)
        await pair.server.refuse(Self.part, times: 1_000, status: 500, code: "internal")
        var ids: [String] = []
        for n in 0 ..< 2 { ids.append(try await sendFile("\(n).bin", bytes: 20_000, pair, picks)) }
        for id in ids {
            try await eventually("Not Delivered", seconds: 60) { await media.item(id, on: pair.ana, in: pair.conversation)?.delivery == .failed }
        }
        #expect(await pair.server.resumableReserves == 2)
        #expect(await pair.ana.engine.placesForTest?.held.count == 2)
        let store = try #require(await pair.ana.engine.store)
        let rests = how.hasPrefix("not delivered")
        if how.hasSuffix("not stored at first") {
            try await store.write { db in
                try db.execute(sql: """
                    CREATE TEMP TRIGGER no_end BEFORE UPDATE OF server_id ON main.attachment WHEN NEW.server_id IS NULL
                    BEGIN SELECT abs(-9223372036854775807 - 1); END
                    """)
            }
        }
        if !rests {
            // They wait for their next try.
            let later = Int64(pair.clock.now) + 3_600_000
            try await store.write { db in
                try db.execute(sql: "UPDATE outbox SET state = 6, last_error = NULL WHERE kind = 0 AND state = 3")
                try db.execute(sql: "UPDATE attachment SET next_attempt_at = ? WHERE direction = 1 AND state = 10", arguments: [later])
            }
        }
        var device = pair.ana
        if how == "still tries, relaunched" {
            await pair.server.hold("POST /v1/attachments")
            ids.append(try await sendFile("2.bin", bytes: 20_000, pair, picks))
            try await eventually("it waits") { await pair.ana.engine.placesForTest?.waiting.count == 1 }
            await pair.ana.engine.setActive(false)
            await pair.ana.probe.stop()
            await pair.ana.engine.stopTransfers()
            let copy = folder.appending(path: "again"), clock = pair.clock
            try await pair.ana.engine.copyForTest(folder.appending(path: "ana"), to: copy)
            await pair.server.release("POST /v1/attachments")
            // A connect makes them due: they ask, and hear nothing.
            await pair.server.hold(Self.ask)
            device = await TestDevice.make(
                transport: pair.server, baseURL: Pair.base, secret: "x", secrets: pair.ana.secrets, directory: copy, sleep: pair.sleep, now: { clock.now }
            )
            await device.engine.setActive(true)
        } else {
            if rests { await pair.server.refuse(Self.part, times: 0, status: 500, code: "internal") }
            ids.append(try await sendFile("2.bin", bytes: 20_000, pair, picks))
        }
        if how.hasSuffix("not stored at first") {
            try await eventually("nothing was given up") {
                let waits = await pair.ana.engine.placesForTest?.waiting.count == 1
                return await !pair.ana.engine.isGrantingForTest && waits
            }
            try await store.write { db in try db.execute(sql: "DROP TRIGGER temp.no_end") }
        }
        let engine = device.engine
        if rests {
            let third = ids[2]
            try await eventually("Ben has the third", seconds: 60) { MediaTests.file(await media.item(third, on: pair.ben, in: pair.conversation)) != nil }
            try await eventually("one was given up") { await pair.server.count("DELETE /v1/attachments/") == 1 }
            #expect(await engine.placesForTest?.held.count == 1)
            #expect(await pair.server.resumableReserves == 3)
        } else {
            try await eventually("it waits") { await engine.placesForTest?.waiting.count == 1 }
            // What takes a place away asks once more whether its message still tries.
            let row = try #require(try await store.read { db in
                try Row.fetchOne(db, sql: "SELECT id, server_id FROM attachment WHERE direction = 1 AND server_id IS NOT NULL AND state = 10").map {
                    (id: $0["id"] as Int64, serverID: $0["server_id"] as String)
                }
            })
            await engine.giveUpUpload(row: row.id, serverID: row.serverID)
            #expect(await engine.placesForTest?.held.count == 2)
            #expect(await pair.server.resumableReserves == 2)
            #expect(await pair.server.count("DELETE /v1/attachments/") == 0)
        }
        if how == "still tries, relaunched" {
            await engine.setActive(false)
            await engine.stopTransfers()
            await pair.server.release(Self.ask)
            await device.probe.stop()
        }
        await pair.stop()
    }

    /// Deleting the messages that hold the places lets the next one go.
    @Test(.timeLimit(.minutes(2))) func aDeletedMessageLeavesItsPlace() async throws {
        let pair = try await Pair.make()
        let picks = MediaTests.Picks()
        try await media.introduce(pair)
        try await allInParts(pair)
        await pair.server.hold(Self.part)
        var ids: [String] = []
        for n in 0 ..< 3 { ids.append(try await sendFile("\(n).bin", bytes: 20_000, pair, picks)) }
        try await eventually("one waits") { await pair.ana.engine.placesForTest?.waiting.count == 1 }
        // A place is taken before its reserve is asked for.
        try await eventually("the other two are reserved") { await pair.server.resumableReserves == 2 }
        for id in ids.prefix(2) { await pair.ana.engine.deleteLocally(messageID: id, conversationID: pair.conversation) }
        await pair.server.release(Self.part)
        let third = ids[2]
        try await eventually("Ben has the last", seconds: 60) { MediaTests.file(await media.item(third, on: pair.ben, in: pair.conversation)) != nil }
        #expect(await pair.ana.engine.placesForTest?.held.isEmpty == true)
        await pair.stop()
    }

    // MARK: Texts

    /// What would go now goes between two parts, and one that never gets through holds a part only so
    /// long.
    @Test(.timeLimit(.minutes(2)), arguments: [true, false]) func aTextGoesBetweenTwoParts(getsThrough: Bool) async throws {
        let s = try await send(before: { await $0.hold(Self.part) }, configureAna: { $0.historyHoldLimit = getsThrough ? 60 : 0.3 })
        try await eventually("a part") { await s.server.waitingCount(Self.part) == 1 }
        await s.server.hold("POST /v1/bundles")
        let hi = try #require(await s.ana.messages(conversationID: s.pair.conversation, limit: 50).items.first { $0.text == "hi" }?.id)
        try await s.ana.react(emoji: "👍", messageID: hi, conversationID: s.pair.conversation)
        try await eventually("the reaction is on its way") { await s.server.waitingCount("POST /v1/bundles") == 1 }
        let before = await s.server.partsBesideBundles
        await s.server.release(Self.part)
        if getsThrough {
            try await eventually("the part is stored") { await s.server.partLog.count == 1 }
            // Long enough for several parts: none may leave while the reaction is on its way.
            try await Task.sleep(for: .milliseconds(300))
            #expect(await s.server.partsBesideBundles == before)
        } else {
            try await eventually("all parts went beside it") {
                await s.server.partLog.reduce(0) { $0 + $1.range.count } == AttachmentCipher.sealedLength(plaintextLength: 100_000)
            }
        }
        await s.server.release("POST /v1/bundles")
        try await arrives(s)
        await s.pair.stop()
    }

    /// The parts, their questions and their finalize have a session of their own, and nothing else is in it.
    @Test(.timeLimit(.minutes(2))) func aTextInAnotherChatPassesARunningPart() async throws {
        let s = try await send {
            await $0.loseAnswer(Self.part, times: 1)
            await $0.hold(Self.ask)
        }
        let cora = await TestDevice.make(transport: s.server, baseURL: Pair.base, secret: "x", sleep: s.pair.sleep, now: { [clock = s.pair.clock] in clock.now })
        try await cora.signUp(name: "cora", handle: "cora")
        await cora.engine.setActive(true)
        let other = try await s.ana.openConversation(withAccount: s.ana.lookUp(handle: "cora").id)
        try await eventually("the question") { await s.server.waitingCount(Self.ask) == 1 }
        await s.server.hold(Self.part)
        await s.server.release(Self.ask)
        try await eventually("a part is on its way") { await s.server.waitingCount(Self.part) == 1 }
        _ = await s.pair.ana.send("passes", in: other)
        try await eventually("the text is there") { await cora.texts(in: other) == ["passes"] }
        #expect(await s.server.waitingCount(Self.part) == 1)
        await s.server.release(Self.part)
        try await arrives(s)
        let upload = try #require(await s.uploads().first).uuidString
        let own = await s.server.requests.filter { $0.contains(upload) && ($0.hasSuffix("/parts") || $0.hasSuffix("/finalize")) }
        #expect(own.contains { $0.hasPrefix("GET") } && own.contains { $0.hasPrefix("PUT") } && own.contains { $0.hasPrefix("POST") })
        #expect(await s.server.partSession == own)
        await cora.engine.setActive(false)
        await s.pair.stop()
    }

    // MARK: What else is going on

    /// A background wake is for the queue: no upload in parts starts there or goes on, and no try is
    /// counted.
    @Test(.timeLimit(.minutes(2)), arguments: ["PUT /bucket/", Self.part]) func aBackgroundWakeSendsNoPart(during path: String) async throws {
        let s = try await send { await $0.hold(path) }
        try await eventually("on its way") { await s.server.waitingCount(path) == 1 }
        let attempts = "SELECT attempts FROM attachment WHERE direction = 1", before = try await s.int(attempts)
        await s.ana.setActive(false)
        await s.ana.backgroundRefresh()
        await s.server.release(path)
        let stored = path == Self.part ? 1 : 0
        try await eventually("it ended") { await s.ana.uploadTasks.isEmpty }
        // Nothing happens: the next part would be on its way by now.
        try await Task.sleep(for: .milliseconds(300))
        #expect(await s.server.partLog.count == stored)
        #expect(await s.server.resumableReserves == stored)
        #expect(try await s.int(attempts) == before)
        await s.ana.setActive(true)
        try await arrives(s)
        await checkParts(s)
        await s.pair.stop()
    }

    /// The same once all parts are there, and for the one whose turn comes then.
    @Test(.timeLimit(.minutes(2))) func aBackgroundWakeEndsNoUploadAndGivesNoTurn() async throws {
        let pair = try await Pair.make(), picks = MediaTests.Picks(), server = pair.server, engine = pair.ana.engine
        try await media.introduce(pair)
        try await allInParts(pair)
        await server.hold(Self.part)
        let ids = [try await sendFile("one.bin", bytes: 1000, pair, picks), try await sendFile("two.bin", bytes: 2000, pair, picks)]
        try await eventually("one part, and the other waits") {
            let waits = await engine.partTurn.waitingForTest
            return await server.waitingCount(Self.part) == 1 && waits == 1
        }
        await engine.setActive(false)
        await engine.backgroundRefresh()
        await server.release(Self.part)
        try await eventually("they ended") { await engine.uploadTasks.isEmpty }
        #expect(await server.partLog.count == 1)
        #expect(await !server.requests.contains { $0.hasSuffix("/finalize") || $0.hasPrefix(Self.ask) })
        await engine.setActive(true)
        for id in ids { try await eventually("Ben has it") { MediaTests.file(await media.item(id, on: pair.ben, in: pair.conversation)) != nil } }
        #expect(await server.partLog.count == 2)
        await pair.stop()
    }

    enum TryWait: CaseIterable { case reserve, question, conflict, wholeQuestion, partRead }

    /// A wake can begin at any wait of a try: before the reserve, while the server says what it has,
    /// after a refused part, while it says whether the whole object is there, and while a part is read.
    /// Nothing is asked after that. Opened again in the same wait, the try goes on.
    @Test(.timeLimit(.minutes(2)), arguments: TryWait.allCases, [false, true])
    func aBackgroundWakeCanBeginAtAnyWait(_ moment: TryWait, opensAgain: Bool) async throws {
        let pair = try await Pair.make(), picks = MediaTests.Picks(), server = pair.server, engine = pair.ana.engine
        try await media.introduce(pair)
        if moment == .wholeQuestion { await server.setTakesParts(true) } else { try await allInParts(pair) }
        let isOpen = Flag(), waits = Flag()
        let hook: @Sendable () async -> Void = {
            waits.set()
            try? await eventually("let go") { isOpen.isSet }
        }
        let held: String? = switch moment {
        case .reserve, .partRead: nil
        case .question: Self.ask
        case .conflict: Self.part
        case .wholeQuestion: "/finalize"
        }
        switch moment {
        case .reserve: await engine.setUploadSealedForTest(hook)
        case .partRead: await engine.setPartReadForTest(hook)
        case .question:
            await server.loseAnswer(Self.part, times: 1)
        case .conflict:
            await server.refuse(Self.part, times: 1, status: 409, code: "part_conflict")
        case .wholeQuestion:
            await server.fail("PUT /bucket/", times: 1)
        }
        if let held { await server.hold(held) }
        let id = try await sendFile("a.bin", bytes: 1000, pair, picks)
        try await eventually("it waits") {
            guard let held else { return waits.isSet }
            return await server.waitingCount(held) == 1
        }
        let store = try #require(await engine.store)
        let attempts = { @Sendable in try await store.read { try $0.int("SELECT attempts FROM attachment WHERE direction = 1") } }
        let before = try await attempts()
        await engine.setActive(false)
        await engine.backgroundRefresh()
        if opensAgain { await engine.setActive(true) }
        let asked = await server.requests.filter { $0.contains("/v1/attachments") }.count
        if let held { await server.release(held) }
        isOpen.set()
        if !opensAgain {
            try await eventually("it ended") { await engine.uploadTasks.isEmpty }
            #expect(await server.requests.filter { $0.contains("/v1/attachments") }.count == asked)
            #expect(try await attempts() == before)
            await engine.setUploadSealedForTest(nil)
            await engine.setPartReadForTest(nil)
            await engine.setActive(true)
        }
        try await eventually("Ben has it") { MediaTests.file(await media.item(id, on: pair.ben, in: pair.conversation)) != nil }
        if opensAgain {
            // The same try: no step of the ladder, and only a refused part is followed by a question.
            #expect(try await attempts() == before)
            #expect(await server.requests.filter { $0.hasPrefix(Self.ask) && $0.hasSuffix("/parts") }.count == ([.question, .conflict].contains(moment) ? 1 : 0))
        }
        #expect(await server.resumableReserves == 1)
        #expect(await server.partLog.count == 1)
        #expect(await engine.placesForTest?.held.isEmpty == true)
        await pair.stop()
    }

    /// The same for the next photo of a message whose first one was on its way whole.
    @Test(.timeLimit(.minutes(2))) func aBackgroundWakeStartsNoUploadInParts() async throws {
        let pair = try await Pair.make(), picks = MediaTests.Picks(), server = pair.server, engine = pair.ana.engine
        try await media.introduce(pair)
        try await allInParts(pair, from: 1)
        await server.hold("PUT /bucket/")
        let photos = (0 ..< 2).map { _ in OutgoingAttachment(kind: .photo, file: picks.photo()) }
        let id = await media.send(photos, from: pair.ana, in: pair.conversation)
        try await eventually("the first is on its way") { await server.waitingCount("PUT /bucket/") == 1 }
        await engine.setActive(false)
        await engine.backgroundRefresh()
        await server.release("PUT /bucket/")
        try await eventually("it ended") { await engine.uploadTasks.isEmpty }
        #expect(await server.resumableReserves == 0)
        await engine.setActive(true)
        try await eventually("sent") { await media.item(id, on: pair.ana, in: pair.conversation)?.delivery ?? .sending >= .sent }
        #expect(await server.resumableReserves == 1)
        await pair.stop()
    }

    /// The uploads of a store that is gone keep nothing from those of the next one.
    @Test(.timeLimit(.minutes(2))) func aStoreThatIsMadeAgainStartsWithoutUploads() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "upload-reset-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let pair = try await Pair.make(folder: folder)
        let picks = MediaTests.Picks(), engine = pair.ana.engine
        try await media.introduce(pair)
        try await allInParts(pair)
        await pair.server.hold(Self.part)
        for n in 0 ..< 2 { _ = try await sendFile("\(n).bin", bytes: 20_000, pair, picks) }
        try await eventually("both have a place") { await engine.placesForTest?.held.count == 2 }
        try await eventually("a part") { await pair.server.waitingCount(Self.part) == 1 }
        let kept = try #require(await engine.sendingFolder())
        // A place is taken before its reserve is asked for.
        try await eventually("both are kept") { (try? FileManager.default.contentsOfDirectory(atPath: kept.path).count) == 2 }

        try await engine.closeForTest()
        _ = await engine.store?.wipeLog()
        await engine.closeStore()
        try StoreRecoveryTests.damage(folder.appending(path: "ana/messages.sqlite"), .noise)
        await engine.setStoreResetStopsAfter(3)
        await engine.setActive(true)
        #expect(await engine.placesForTest?.held.isEmpty == true)
        #expect(await engine.placesForTest?.isReady == false)
        await engine.setActive(false)
        await engine.setStoreResetStopsAfter(nil)
        await pair.server.release(Self.part)
        await engine.setActive(true)
        try await eventually("a new device", seconds: 30) { await pair.ana.probe.account.isReady }
        #expect(!FileManager.default.fileExists(atPath: kept.path))

        try await allInParts(pair)
        let id = try await sendFile("new.bin", bytes: 20_000, pair, picks)
        try await eventually("Ben has it", seconds: 60) { MediaTests.file(await media.item(id, on: pair.ben, in: pair.conversation)) != nil }
        #expect(await pair.server.resumableReserves == 3)
        #expect(await engine.placesForTest?.held.isEmpty == true)
        await pair.stop()
    }

    // MARK: The end

    /// Counted from the last part by the server's rule, and as the server names it when it is asked,
    /// also when that is earlier.
    @Test(.timeLimit(.minutes(2)), arguments: ["few parts", "an eighth", "named"]) func anUploadEndsWhenTheServerEndsIt(how: String) async throws {
        let s = try await send { await $0.hold(Self.part) }
        for _ in 0 ..< (how == "few parts" ? 1 : 4) {
            let count = await s.server.partLog.count
            try await eventually("a part") { await s.server.waitingCount(Self.part) == 1 }
            await s.server.releaseOne(Self.part)
            try await eventually("it is stored") { await s.server.partLog.count == count + 1 }
        }
        try await eventually("the next") { await s.server.waitingCount(Self.part) == 1 }
        let now = UInt64(Date().timeIntervalSince1970 * 1000)
        if how == "named" {
            await s.server.setUploadEnd(try #require(await s.uploads().first), now + 1_800_000)
            await s.server.refuse(Self.part, times: 100, status: 500, code: "internal")
        } else {
            await s.server.fail("/parts", times: 100)
        }
        await s.server.release(Self.part)
        try await eventually("Not Delivered", seconds: 60) { await isNotDelivered(s) }
        let ends = try #require(try await s.int("SELECT expires_at FROM attachment WHERE direction = 1 AND state = 10"))
        let hours = how == "few parts" ? 1 : how == "an eighth" ? 24 : 0.5
        #expect(abs(Double(ends) - Double(now) - hours * 3_600_000) < 600_000, "\((Double(ends) - Double(now)) / 3_600_000) h")
        await s.pair.stop()
    }
}
