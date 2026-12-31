import BrowserCore
import Foundation
@testable import Messages
import MessagesCore
import PlainSQLite
import Testing

/// Card, profile and group pictures on a slow link that keeps breaking.
@Suite(.serialized) struct SlowPictureTests {
    private let media = MediaTests()

    /// More cuts than a card picture has retries.
    @Test func aCardsPictureGoesOnAfterEachCut() async throws {
        let pair = try await Pair.make()
        try await media.introduce(pair)
        let cuts = FixedChoices.messagesCardPictureRetryDelays.count + 3, step = FixedChoices.messagesDownloadStep
        await pair.server.cutDownloads(after: Array(repeating: step, count: cuts))
        let picks = MediaTests.Picks()
        let jpeg = try Data(contentsOf: picks.photo(1600, 1200))
        #expect(jpeg.count > step * (cuts + 1))
        let card = MessageCard(url: URL(string: "https://example.com/trail")!, title: "The trail", imageAspect: 1.33)
        let id = Identifiers.makeClientID(nowMs: await pair.ana.engine.nowMs).uuidString
        #expect(await pair.ana.engine.send(OutgoingMessage(text: "this one", card: card, cardImage: jpeg), id: id, sentAt: Date(), conversationID: pair.conversation))
        try await eventually("Ben shows the picture") {
            guard case .card(let card, _)? = await media.item(id, on: pair.ben, in: pair.conversation)?.content else { return false }
            return card.imageFile != nil
        }
        #expect(await pair.server.ranges == [""] + (1...cuts).map { "bytes=\($0 * step)-" })
        #expect(await pair.server.count("GET /v1/attachments/") == 1)
        await pair.stop()
    }

    private func sendCard(_ pair: Pair) async throws -> String {
        let picks = MediaTests.Picks()
        let jpeg = try Data(contentsOf: picks.photo(1600, 1200))
        withExtendedLifetime(picks) {}
        let card = MessageCard(url: URL(string: "https://example.com/trail")!, title: "The trail", imageAspect: 1.33)
        let id = Identifiers.makeClientID(nowMs: await pair.ana.engine.nowMs).uuidString
        #expect(await pair.ana.engine.send(OutgoingMessage(text: "this one", card: card, cardImage: jpeg), id: id, sentAt: Date(), conversationID: pair.conversation))
        return id
    }

    private func isGone(_ pair: Pair) async -> Bool {
        let store = await pair.ben.engine.store
        return (try? await store?.read { db in try db.int("SELECT count(*) FROM attachment WHERE kind = 2 AND state = 0") }) == 0
    }

    private func parts(_ pair: Pair) async -> [String] {
        guard let folder = await pair.ben.engine.incomingFolder() else { return [] }
        return (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
    }

    /// Unsent while its picture waits to go on, or while the picture's address is asked for: it is not
    /// asked for any more, and nothing of it stays.
    @Test(arguments: [true, false]) func anUnsentCardsPictureStops(inTheWait: Bool) async throws {
        let wait = HeldWait(FixedChoices.messagesTransferRetries[0])
        let pair = try await Pair.make(beforeSleep: { await wait.pass($0) })
        try await media.introduce(pair)
        try await receiptIsIn(for: "hi", from: pair.ana, to: pair.ben, in: pair.conversation)
        await pair.server.cutDownloads(after: [FixedChoices.messagesDownloadStep])
        if inTheWait { await wait.hold() } else { await pair.server.hold("GET /v1/attachments/", of: "ben") }
        let id = try await sendCard(pair)
        if inTheWait {
            try await eventually("the picture was cut and waits") { await wait.isHeld }
            #expect(await parts(pair).count == 1)
        } else {
            try await eventually("its address is asked for") { await pair.server.waitingCount("GET /v1/attachments/") == 1 }
        }
        try await eventually("sent") { await media.item(id, on: pair.ana, in: pair.conversation)?.delivery ?? .sending >= .sent }
        try await pair.ana.engine.unsend(messageID: id, conversationID: pair.conversation)
        try await eventually("gone on Ben's phone") { await isGone(pair) }
        let asked = await pair.server.ranges.count
        await wait.release()
        await pair.server.release("GET /v1/attachments/")
        try await eventually("the fetch ended") { await pair.ben.engine.cardPicturesLoading == 0 }
        #expect(asked == (inTheWait ? 1 : 0))
        #expect(await pair.server.ranges.count == asked)
        #expect(await parts(pair).isEmpty)
        #expect(!triesAgain(pair))
        await pair.stop()
    }

    /// Unsent while its bytes come: the transfer ends at once, and no other try is planned.
    @Test func anUnsentCardsTransferIsCancelled() async throws {
        let pair = try await Pair.make()
        try await media.introduce(pair)
        try await receiptIsIn(for: "hi", from: pair.ana, to: pair.ben, in: pair.conversation)
        await pair.server.hold("GET /bucket/")
        let id = try await sendCard(pair)
        try await eventually("its bytes are asked for") { await pair.server.waitingCount("GET /bucket/") == 1 }
        #expect(await pair.ben.engine.pictureDownloadsCut == [false])
        try await eventually("sent") { await media.item(id, on: pair.ana, in: pair.conversation)?.delivery ?? .sending >= .sent }
        try await pair.ana.engine.unsend(messageID: id, conversationID: pair.conversation)
        try await eventually("cancelled") { await pair.ben.engine.pictureDownloadsCut == [true] }
        await pair.server.release("GET /bucket/")
        try await eventually("the fetch ended") { await pair.ben.engine.cardPicturesLoading == 0 }
        #expect(await parts(pair).isEmpty)
        #expect(!triesAgain(pair))
        await pair.stop()
    }

    /// A card picture's own retry wait has a jitter, so it is never exactly the ladder's.
    private func triesAgain(_ pair: Pair) -> Bool {
        let wait = FixedChoices.messagesCardPictureRetryDelays[0], jitter = FixedChoices.messagesCardPictureRetryJitter
        return pair.sleeps.all.contains { $0 != wait && $0 >= wait * (1 - jitter) && $0 <= wait * (1 + jitter) }
    }

    /// A picture that failed leaves its part, within the bounds.
    @Test func aFailedPictureKeepsTheBounds() async throws {
        let pair = try await Pair.make()
        try await media.introduce(pair)
        let folder = try #require(await pair.ben.engine.incomingFolder()), most = FixedChoices.messagesIncomingMaxFiles
        await pair.server.cutDownloads(after: [1000] + Array(repeating: 0, count: 20))
        await pair.server.hold("GET /bucket/")
        _ = try await sendCard(pair)
        try await eventually("its bytes are asked for") { await pair.server.waitingCount("GET /bucket/") == 1 }
        try await crowd(folder, of: pair.ben.engine, rows: 1000 ... 1000 + Int64(most) - 1)
        await pair.server.release("GET /bucket/")
        try await eventually("the first try failed") { triesAgain(pair) }
        #expect(await parts(pair).count == most)
        await pair.stop()
    }

    /// Its next check is hours away: a cut one goes on by itself.
    @Test func aFriendsPhotoGoesOnAfterACut() async throws {
        // A photo shows only from a store with a folder.
        let folder = FileManager.default.temporaryDirectory.appending(path: "plain-slow-picture-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let pair = try await Pair.make(folder: folder)
        try await media.introduce(pair)
        let step = FixedChoices.messagesDownloadStep
        await pair.server.cutDownloads(after: [step, step])
        let jpeg = try photo()
        #expect(jpeg.count > step * 2)
        try await pair.ana.engine.setProfile(MessagesProfile(name: "Ana", photoJPEG: jpeg))
        let ana = await pair.ana.accountID
        try await eventually("Ben has Ana's photo") { await pair.ben.probe.photos[ana] != nil }
        #expect(await pair.server.ranges == ["", "bytes=\(step)-", "bytes=\(step * 2)-"])
        await pair.stop()
    }

    /// 64 KB takes 71 s at 8 kbit/s.
    @Test func aPictureHasTheTimeASlowLinkNeeds() {
        let seconds = FixedChoices.messagesPictureUploadTimeout(bytes: MessagesRules.profilePhotoMaxBytes)
        #expect(seconds > 71 && seconds <= 120)
        #expect(FixedChoices.messagesPictureUploadTimeout(bytes: 1_000) == FixedChoices.messagesRequestTimeout)
    }

    /// Past its share a picture leaves the link to a text; before that they share it.
    @Test(arguments: [true, false]) func aTextEndsOnlyALongUpload(isLong: Bool) async throws {
        let pair = try await Pair.make(configureAna: { $0.pictureUploadShare = isLong ? .zero : .seconds(60) })
        try await media.introduce(pair)
        try await receiptIsIn(for: "hi", from: pair.ana, to: pair.ben, in: pair.conversation)
        await pair.server.hold("PUT /bucket/")
        try await pair.ana.engine.setProfile(MessagesProfile(name: "Ana", photoJPEG: photo()))
        try await eventually("the photo is on its way up") { await pair.server.waitingCount("PUT /bucket/") == 1 }
        #expect(await pair.ana.engine.pictureUploadsCut == [false])
        _ = await pair.ana.send("quick", in: pair.conversation)
        try await eventually("Ben has the text") { await pair.ben.texts(in: pair.conversation).contains("quick") }
        #expect(await pair.ana.engine.pictureUploadsCut == [isLong])
        await pair.server.release("PUT /bucket/")
        try await eventually("nothing is on its way up") { await pair.ana.engine.pictureUploadsCut.isEmpty }
        await pair.stop()
    }

    private func photo() throws -> Data {
        let picks = MediaTests.Picks()
        defer { withExtendedLifetime(picks) {} }
        return try Data(contentsOf: picks.photo(500, 500))
    }
}

/// Holds the engines' waits of one length.
private actor HeldWait {
    private let seconds: TimeInterval
    private var holds = false
    private var held: [CheckedContinuation<Void, Never>] = []
    init(_ seconds: TimeInterval) { self.seconds = seconds }
    var isHeld: Bool { !held.isEmpty }
    func hold() { holds = true }
    func pass(_ wait: TimeInterval) async {
        guard holds, wait == seconds else { return }
        await withCheckedContinuation { held.append($0) }
    }
    func release() {
        holds = false
        for c in held { c.resume() }
        held = []
    }
}

private extension MessagesEngine {
    var cardPicturesLoading: Int { scope?.cardImageLoads.count ?? 0 }
    /// Whether each picture on its way down was cut.
    var pictureDownloadsCut: [Bool] { scope?.pictureDownloads.values.map(\.task.isCancelled) ?? [] }
    /// Whether each picture on its way up was cut.
    var pictureUploadsCut: [Bool] { scope?.pictureUploads.values.map(\.task.isCancelled) ?? [] }
}
