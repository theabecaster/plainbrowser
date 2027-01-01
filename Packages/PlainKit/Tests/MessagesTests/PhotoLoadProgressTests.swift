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
        let all = Mutex<[(index: Int, fraction: Double?)]>([])
        func of(_ index: Int) -> [Double?] { all.withLock { $0.filter { $0.index == index }.map(\.fraction) } }
    }

    private func listen(to device: TestDevice) -> (told: Told, task: Task<Void, Never>) {
        let told = Told(), events = device.engine.events()
        return (told, Task {
            for await event in events {
                if case .load(_, let index, let fraction) = event { told.all.withLock { $0.append((index, fraction)) } }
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

    @Test(.timeLimit(.minutes(2))) func eachPhotoOfAnAlbumHasItsOwn() async throws {
        let pair = try await Pair.make(), picks = MediaTests.Picks()
        try await media.introduce(pair)
        let (told, task) = listen(to: pair.ben)
        defer { task.cancel() }
        let photos = (0..<3).map { _ in OutgoingAttachment(kind: .photo, file: picks.photo()) }
        let id = await media.send(photos, from: pair.ana, in: pair.conversation)
        try await eventually("the album is here", seconds: 30) {
            let items = await items(id, pair)
            return items.count == 3 && items.allSatisfy { $0.state == .ready }
        }
        for index in 0..<3 {
            try await eventually("the end of each is told") { told.of(index).last == .some(nil) }
            let way = told.of(index).dropLast()
            #expect(!way.isEmpty && !way.contains(nil))
        }
        #expect(await pair.ben.engine.loadsShown.isEmpty)
        await pair.stop()
    }

    @Test(.timeLimit(.minutes(2))) func betweenTwoTriesAPhotoKeepsItsShare() async throws {
        let gate = Gate(), picks = MediaTests.Picks()
        let pair = try await Pair.make(beforeSleep: { await gate.pass($0) })
        try await media.introduce(pair)
        let (told, task) = listen(to: pair.ben)
        defer { task.cancel() }
        await pair.server.cutDownloads(after: [5000, 5000])
        await pair.server.hold("GET /bucket/")
        let id = await media.send([OutgoingAttachment(kind: .photo, file: picks.photo())], from: pair.ana, in: pair.conversation)
        try await eventually("its first try", seconds: 30) { await pair.server.waitingCount("GET /bucket/") == 1 }
        await pair.server.releaseOne("GET /bucket/")
        try await eventually("its second", seconds: 30) {
            let asked = await pair.server.ranges.count, waits = await pair.server.waitingCount("GET /bucket/")
            return asked == 1 && waits == 1
        }
        gate.close()
        await pair.server.releaseOne("GET /bucket/")
        let ben = pair.ben.engine
        try await eventually("it waits for its third", seconds: 30) {
            let isEnded = await ben.loadTasks.isEmpty
            return gate.holds && isEnded
        }
        #expect(await items(id, pair).first?.state == .loading, "nobody has to tap")
        let kept = try #require(told.of(0).last ?? nil)
        #expect(kept > 0)
        await pair.server.release("GET /bucket/")
        gate.open()
        try await eventually("it is here", seconds: 30) { await items(id, pair).first?.state == .ready }
        try await eventually("its end is told") { told.of(0).last == .some(nil) }
        let way = told.of(0).dropLast()
        #expect(!way.contains(nil), "never emptied while it is on its way")
        #expect(way.compactMap { $0 } == way.compactMap { $0 }.sorted())
        await pair.stop()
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

    /// Between two tries a large video of the open chat needs no tap; with the chat left, it does.
    @Test(.timeLimit(.minutes(3))) func anOpenChatsVideoWaitsWithoutATap() async throws {
        let gate = Gate(), picks = MediaTests.Picks()
        let pair = try await Pair.make(beforeSleep: { await gate.pass($0) })
        try await media.introduce(pair)
        let id = await media.send([try MediaTests.largeVideo(picks)], from: pair.ana, in: pair.conversation)
        try await eventually("Ben has it, not loaded", seconds: 60) { await items(id, pair).first?.state == .remote }
        let ben = pair.ben.engine
        await pair.server.fail("GET /bucket/", times: 1)
        gate.close()
        await ben.setNetworkIsFree(true)
        await ben.setVisible(true, conversationID: pair.conversation)
        try await eventually("it waits for its next try", seconds: 30) {
            let isEnded = await ben.loadTasks.isEmpty
            return gate.holds && isEnded
        }
        #expect(await items(id, pair).first?.state == .loading)
        await ben.setVisible(false, conversationID: pair.conversation)
        #expect(await items(id, pair).first?.state == .remote)
        gate.open()
        await pair.stop()
    }
}
