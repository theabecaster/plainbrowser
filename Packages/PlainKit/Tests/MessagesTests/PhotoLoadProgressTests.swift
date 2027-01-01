import BrowserCore
import Foundation
@testable import Messages
import MessagesCore
import PlainSQLite
import Synchronization
import Testing

/// What the chat hears of photos on their way: each its own share, soon enough to know that bytes
/// come, and kept while one waits for its next try.
@Suite(.serialized) struct PhotoLoadProgressTests {
    private let media = MediaTests()

    /// Holds the first step of the ladder while it is closed.
    private final class Gate: Sendable {
        private let state = Mutex<(isClosed: Bool, held: [CheckedContinuation<Void, Never>])>((false, []))
        var holds: Bool { state.withLock { !$0.held.isEmpty } }
        func close() { state.withLock { $0.isClosed = true } }
        func open() {
            let held = state.withLock { state in
                defer { state = (false, []) }
                return state.held
            }
            for one in held { one.resume() }
        }
        func pass(_ seconds: TimeInterval) async {
            guard (1.0...2.0).contains(seconds) else { return }
            await withCheckedContinuation { one in
                let isHeld = state.withLock { state in
                    if state.isClosed { state.held.append(one) }
                    return state.isClosed
                }
                if !isHeld { one.resume() }
            }
        }
    }

    private final class Told: Sendable {
        let all = Mutex<[(message: String, index: Int, fraction: Double?)]>([])
        var messages: Set<String> { all.withLock { Set($0.map(\.message)) } }
        func of(_ index: Int) -> [Double?] { all.withLock { $0.filter { $0.index == index }.map(\.fraction) } }
    }

    private func listen(to device: TestDevice) -> (told: Told, task: Task<Void, Never>) {
        let told = Told(), events = device.engine.events()
        return (told, Task {
            for await event in events {
                if case .load(let message, let index, let fraction) = event { told.all.withLock { $0.append((message, index, fraction)) } }
            }
        })
    }

    private func items(_ id: String, _ pair: Pair) async -> [MessageAttachment] {
        MediaTests.media(await media.item(id, on: pair.ben, in: pair.conversation))
    }

    @Test func aReportComesWithEachStepAndWhileBytesComeInTime() {
        let start = ContinuousClock.now
        var shown = LoadShown(message: "m", index: 0)
        func tells(_ fraction: Double, _ seconds: Double) -> Bool { shown.tells(fraction, at: start + .seconds(seconds)) }
        #expect(tells(0, 0))
        #expect(!tells(0.01, 1))
        #expect(tells(0.02, 2))
        // A large photo on one bar: 0.1% in 5 s.
        #expect(!tells(0.0205, 6))
        #expect(tells(0.021, 7))
        // Nothing came, or a try started over.
        #expect(!tells(0.021, 60) && !tells(0.01, 61))
        #expect(FixedChoices.messagesLoadReportEvery < .seconds(FixedChoices.messagesComingSilence))
    }

    /// Three photos cut at three lengths, held before they go on: each one's number is its own.
    @Test(.timeLimit(.minutes(2))) func eachPhotoOfAnAlbumHasItsOwn() async throws {
        let gate = Gate(), picks = MediaTests.Picks()
        defer { gate.open() }
        let pair = try await Pair.make(beforeSleep: { await gate.pass($0) })
        try await media.introduce(pair)
        let (told, task) = listen(to: pair.ben)
        defer { task.cancel() }
        gate.close()
        await pair.server.cutDownloads(after: [3000, 6000, 9000])
        let photos = (0..<3).map { _ in OutgoingAttachment(kind: .photo, file: picks.photo()) }
        let id = await media.send(photos, from: pair.ana, in: pair.conversation)
        try await eventually("each was cut once", seconds: 30) {
            let asked = await pair.server.ranges.count
            return asked == 3 && gate.holds
        }
        gate.open()
        try await eventually("the album is here", seconds: 30) {
            let items = await items(id, pair)
            return items.count == 3 && items.allSatisfy { $0.state == .ready }
        }
        var parts: Set<Double> = []
        for index in 0..<3 {
            try await eventually("the end of each is told") { told.of(index).last == .some(nil) }
            let way = told.of(index).dropLast()
            #expect(!way.contains(nil))
            let part = try #require(way.compactMap { $0 }.first { $0 > 0 }, "what was here of \(index)")
            #expect(part < 0.9)
            parts.insert(part)
        }
        #expect(parts.count == 3, "\(parts)")
        #expect(told.messages == [id])
        #expect(await pair.ben.engine.loadsShown.isEmpty)
        await pair.stop()
    }

    @Test(.timeLimit(.minutes(2))) func betweenTwoTriesAPhotoKeepsItsShare() async throws {
        let gate = Gate(), picks = MediaTests.Picks()
        defer { gate.open() }
        let pair = try await Pair.make(beforeSleep: { await gate.pass($0) })
        try await media.introduce(pair)
        let (told, task) = listen(to: pair.ben)
        defer { task.cancel() }
        let id = try await cutTwice([OutgoingAttachment(kind: .photo, file: picks.photo())], pair, gate, told)
        #expect(await items(id, pair).first?.state == .loading, "nobody has to tap")
        await pair.server.release("GET /bucket/")
        gate.open()
        try await eventually("it is here", seconds: 30) { await items(id, pair).first?.state == .ready }
        try await eventually("its end is told") { told.of(0).last == .some(nil) }
        let way = told.of(0).dropLast()
        #expect(!way.contains(nil), "never emptied while it is on its way")
        #expect(way.compactMap { $0 } == way.compactMap { $0 }.sorted())
        await pair.stop()
    }

    /// Sends it; Ben's second try tells what the first brought, is cut too, and the third is held.
    private func cutTwice(
        _ attachments: [OutgoingAttachment], _ pair: Pair, _ gate: Gate, _ told: Told, opensChat: Bool = false
    ) async throws -> String {
        let ben = pair.ben.engine
        // Past the step that is told: 5% of a large video, and a part of a photo.
        let cut = opensChat ? FixedChoices.messagesAutoLoadVideoBytes / 20 : 5000
        await pair.server.cutDownloads(after: [cut, cut])
        await pair.server.hold("GET /bucket/")
        let id = await media.send(attachments, from: pair.ana, in: pair.conversation)
        if opensChat {
            try await eventually("Ben has it, not loaded", seconds: 60) { await items(id, pair).first?.state == .remote }
            await ben.setNetworkIsFree(true)
            await ben.setVisible(true, conversationID: pair.conversation)
        }
        try await eventually("its first try", seconds: 30) { await pair.server.waitingCount("GET /bucket/") == 1 }
        await pair.server.releaseOne("GET /bucket/")
        try await eventually("its second", seconds: 30) {
            let asked = await pair.server.ranges.count, waits = await pair.server.waitingCount("GET /bucket/")
            return asked == 1 && waits == 1
        }
        try await eventually("what is here is told") { told.of(0).contains { ($0 ?? 0) > 0 } }
        gate.close()
        await pair.server.releaseOne("GET /bucket/")
        try await eventually("it waits for its third", seconds: 30) {
            let isEnded = await ben.loadTasks.isEmpty
            return gate.holds && isEnded
        }
        return id
    }

    @Test(.timeLimit(.minutes(2))) func pastItsLadderAPhotoWaitsForATap() async throws {
        let pair = try await Pair.make(), picks = MediaTests.Picks()
        try await media.introduce(pair)
        let (told, task) = listen(to: pair.ben)
        defer { task.cancel() }
        await pair.server.fail("GET /bucket/", times: FixedChoices.messagesTransferRetries.count + 1)
        let id = await media.send([OutgoingAttachment(kind: .photo, file: picks.photo())], from: pair.ana, in: pair.conversation)
        try await eventually("it says so", seconds: 30) { await items(id, pair).first?.state == .remote }
        try await eventually("no share is left") { told.of(0).last == .some(nil) }
        await pair.ben.engine.loadAttachment(messageID: id, index: 0, conversationID: pair.conversation)
        try await eventually("a tap brings it", seconds: 30) { await items(id, pair).first?.state == .ready }
        await pair.stop()
    }

    /// Between two tries a large video of the open chat needs no tap; with the chat left, it does, and
    /// nothing is kept of it.
    @Test(.timeLimit(.minutes(3))) func anOpenChatsVideoWaitsWithoutATap() async throws {
        let gate = Gate(), picks = MediaTests.Picks()
        defer { gate.open() }
        let pair = try await Pair.make(beforeSleep: { await gate.pass($0) })
        try await media.introduce(pair)
        let (told, task) = listen(to: pair.ben)
        defer { task.cancel() }
        let id = try await cutTwice([try MediaTests.largeVideo(picks)], pair, gate, told, opensChat: true)
        let ben = pair.ben.engine
        #expect(await items(id, pair).first?.state == .loading)
        #expect(await ben.galleryPage(.media, conversationID: pair.conversation, after: nil, includeHidden: true).items.allSatisfy {
            if case .media(let item) = $0.content { item.state == .loading } else { false }
        })
        await ben.setVisible(false, conversationID: pair.conversation)
        #expect(await items(id, pair).first?.state == .remote)
        #expect(await ben.loadsShown.isEmpty)
        try await eventually("its end is told") { told.of(0).last == .some(nil) }
        await ben.setVisible(true, conversationID: pair.conversation)
        #expect(await items(id, pair).first?.state == .loading, "back before its next try")
        await pair.server.release("GET /bucket/")
        gate.open()
        await pair.stop()
    }
}
