import BrowserCore
@testable import Chat
import Foundation
import Synchronization
import Testing

@Suite(.timeLimit(.minutes(1))) struct ChatLiveTests {
    private func live(_ connector: FakeConnector, sleeper: FakeSleeper, bufferSize: Int = FixedChoices.chatLiveBufferSize) -> ChatLive {
        ChatLive(connector: connector, baseURL: testBase, sleeper: sleeper, bufferSize: bufferSize)
    }

    private func message(_ seq: Int, body: String = "hello") -> ChatLiveEvent {
        .message(ChatMessage(seq: seq, author: ChatAuthor(id: "u1", handle: "maya"), body: body, createdAt: Date(timeIntervalSince1970: 1_700_000_000)))
    }

    @Test func connectedThenLiveFrames() async throws {
        let socket = FakeSocket(frames: [#"{"type":"here","count":2}"#])
        let connector = FakeConnector([.open(socket)])
        let recorder = LiveRecorder()
        let subscription = live(connector, sleeper: FakeSleeper()).subscribe(thread: "abcDEF0123")
        let reading = recorder.consume(subscription.events)

        await eventually { recorder.events.count == 2 }
        #expect(recorder.events == [.connected, .here(count: 2)])
        #expect(connector.urls.map(\.absoluteString) == ["wss://chat.test/v1/t/abcDEF0123/live"])
        socket.push(ChatJSON.messageFrame(seq: 5, body: "live"))
        socket.push(#"{"type":"deleted","seq":3}"#)
        socket.push(#"{"type":"hidden","seq":4,"hidden":true}"#)
        await eventually { recorder.events.count == 5 }
        #expect(Array(recorder.events.dropFirst(2)) == [message(5, body: "live"), .deleted(seq: 3), .hidden(seq: 4, isHidden: true)])
        await subscription.cancel()
        await reading.value
    }

    @Test func unknownFramesAreSkippedAndBinaryFramesRead() async throws {
        let socket = FakeSocket(frames: [#"{"type":"typing","who":"maya"}"#])
        socket.push(.data(Data(ChatJSON.messageFrame(seq: 4).utf8)))
        let recorder = LiveRecorder()
        let subscription = live(FakeConnector([.open(socket)]), sleeper: FakeSleeper()).subscribe(thread: "abcDEF0123")
        let reading = recorder.consume(subscription.events)
        await eventually { recorder.events.count == 2 && socket.isWaiting }
        #expect(recorder.events == [.connected, message(4)])
        await subscription.cancel()
        await reading.value
    }

    // MARK: Gaps and reloads (review findings 6, 7 and 8)

    @Test func framesBeforeCatchUpPassThroughUntouched() async throws {
        // Between .connected and caughtUp the screen is loading: everything passes, in any gap.
        let socket = FakeSocket(frames: [ChatJSON.messageFrame(seq: 9), ChatJSON.messageFrame(seq: 3), ChatJSON.messageFrame(seq: 40)])
        let recorder = LiveRecorder()
        let subscription = live(FakeConnector([.open(socket)]), sleeper: FakeSleeper()).subscribe(thread: "abcDEF0123")
        let reading = recorder.consume(subscription.events)
        await eventually { recorder.messageSeqs == [9, 3, 40] && socket.isWaiting }
        #expect(!recorder.events.contains(.resync))
        await subscription.cancel()
        await reading.value
    }

    @Test func afterCatchUpAGapAsksForAReload() async throws {
        let socket = FakeSocket()
        let recorder = LiveRecorder()
        let subscription = live(FakeConnector([.open(socket)]), sleeper: FakeSleeper()).subscribe(thread: "abcDEF0123")
        let reading = recorder.consume(subscription.events)
        await eventually { recorder.events == [.connected] }
        subscription.caughtUp(through: 4)

        socket.push(ChatJSON.messageFrame(seq: 5))       // next: fine
        socket.push(ChatJSON.messageFrame(seq: 3, body: "edited"))  // at or below: a replacement, fine
        socket.push(ChatJSON.messageFrame(seq: 7))       // 6 is missing: reload, and 7 still shown
        await eventually { recorder.events.count == 5 }
        #expect(Array(recorder.events.dropFirst()) == [message(5), message(3, body: "edited"), .resync, message(7)])

        // Until the screen has reloaded, frames pass again without more reload requests.
        socket.push(ChatJSON.messageFrame(seq: 9))
        await eventually { recorder.messageSeqs.last == 9 }
        #expect(recorder.events.filter { $0 == .resync }.count == 1)

        // Reloaded through 9: 10 follows on.
        subscription.caughtUp(through: 9)
        socket.push(ChatJSON.messageFrame(seq: 10))
        await eventually { recorder.messageSeqs.last == 10 }
        #expect(recorder.events.filter { $0 == .resync }.count == 1)
        await subscription.cancel()
        await reading.value
    }

    @Test func absurdSeqNeverMovesTheCursor() async throws {
        let socket = FakeSocket()
        let recorder = LiveRecorder()
        let subscription = live(FakeConnector([.open(socket)]), sleeper: FakeSleeper()).subscribe(thread: "abcDEF0123")
        let reading = recorder.consume(subscription.events)
        await eventually { recorder.events == [.connected] }
        subscription.caughtUp(through: 4)
        socket.push(ChatJSON.messageFrame(seq: 9_007_199_254_740_991))   // largest accepted: a gap
        socket.push(#"{"type":"message","message":{"seq":9223372036854775807,"body":"x","createdAt":1,"deleted":false,"hidden":false}}"#)
        await eventually { recorder.events.count == 4 }
        #expect(recorder.signals == [.connected, .resync, .resync])
        // Reloaded through 5: 6 follows on, nothing was swallowed by the huge seqs.
        subscription.caughtUp(through: 5)
        socket.push(ChatJSON.messageFrame(seq: 6))
        await eventually { recorder.messageSeqs.last == 6 }
        #expect(recorder.signals.filter { $0 == .resync }.count == 2)
        await subscription.cancel()
        await reading.value
    }

    @Test func malformedKnownFrameAsksForAReload() async throws {
        // Message 5 can't be read, 6 can: the screen must not take 6 as following 4.
        let socket = FakeSocket()
        let recorder = LiveRecorder()
        let subscription = live(FakeConnector([.open(socket)]), sleeper: FakeSleeper()).subscribe(thread: "abcDEF0123")
        let reading = recorder.consume(subscription.events)
        await eventually { recorder.events == [.connected] }
        subscription.caughtUp(through: 4)
        socket.push(#"{"type":"message","message":{"seq":5}}"#)
        socket.push(ChatJSON.messageFrame(seq: 6))
        socket.push(#"{"type":"deleted"}"#)
        await eventually { recorder.events.count == 4 }
        #expect(Array(recorder.events.dropFirst()) == [.resync, message(6), .resync])
        await subscription.cancel()
        await reading.value
    }

    @Test func holeLeftDuringTheReloadIsFoundAtCatchUp() async throws {
        let socket = FakeSocket(frames: [ChatJSON.messageFrame(seq: 11), ChatJSON.messageFrame(seq: 13)])
        let recorder = LiveRecorder()
        let subscription = live(FakeConnector([.open(socket)]), sleeper: FakeSleeper()).subscribe(thread: "abcDEF0123")
        let reading = recorder.consume(subscription.events)
        await eventually { recorder.messageSeqs == [11, 13] }
        // The page came back through 10: 11 follows on, 12 is missing.
        subscription.caughtUp(through: 10)
        await eventually { recorder.events.last == .resync }
        // Reloaded through 13 this time: 14 follows on.
        subscription.caughtUp(through: 13)
        socket.push(ChatJSON.messageFrame(seq: 14))
        await eventually { recorder.messageSeqs.last == 14 }
        #expect(recorder.signals == [.connected, .resync])
        await subscription.cancel()
        await reading.value
    }

    @Test func framesDuringTheReloadThatFollowOnAreKept() async throws {
        let socket = FakeSocket(frames: [ChatJSON.messageFrame(seq: 11), ChatJSON.messageFrame(seq: 12)])
        let recorder = LiveRecorder()
        let subscription = live(FakeConnector([.open(socket)]), sleeper: FakeSleeper()).subscribe(thread: "abcDEF0123")
        let reading = recorder.consume(subscription.events)
        await eventually { recorder.messageSeqs == [11, 12] }
        subscription.caughtUp(through: 10)
        socket.push(ChatJSON.messageFrame(seq: 13))
        await eventually { recorder.messageSeqs.last == 13 }
        #expect(recorder.signals == [.connected])
        await subscription.cancel()
        await reading.value
    }

    @Test func serverResyncPassesThroughAndRestartsTheGapCheck() async throws {
        let socket = FakeSocket()
        let connector = FakeConnector([.open(socket)])
        let sleeper = FakeSleeper()
        let recorder = LiveRecorder()
        let subscription = live(connector, sleeper: sleeper).subscribe(thread: "abcDEF0123")
        let reading = recorder.consume(subscription.events)
        await eventually { recorder.events == [.connected] }
        subscription.caughtUp(through: 3)
        socket.push(#"{"type":"resync"}"#)
        socket.push(ChatJSON.messageFrame(seq: 250))     // passes: the reload is due
        await eventually { recorder.events.count == 3 }
        #expect(recorder.signals == [.connected, .resync])

        // Reload → 250, then a quiet drop: the reconnect is announced, the screen reloads again,
        // and the gap check counts from the new page, not the old 3.
        subscription.caughtUp(through: 250)
        socket.drop()
        await sleeper.waitForPending(equal: [.seconds(1)])
        sleeper.advance()
        await eventually { recorder.signals == [.connected, .resync, .reconnecting, .connected] }
        #expect(connector.urls.allSatisfy { $0.query == nil })
        subscription.caughtUp(through: 250)
        try #require(connector.sockets.count == 2)
        connector.sockets[1].push(ChatJSON.messageFrame(seq: 251))
        await eventually { recorder.messageSeqs.last == 251 }
        #expect(recorder.signals.filter { $0 == .resync }.count == 1)
        await subscription.cancel()
        await reading.value
    }

    /// Review finding 7: a deletion made while disconnected reaches the screen, through the
    /// reload every `.connected` asks for (`ThreadScreen` follows the contract).
    @Test func changesMadeWhileAwayArriveThroughTheReload() async throws {
        let deleted = Mutex(false)
        let http = FakeHTTP { request in
            let messages = (1...10).map { seq in
                ChatJSON.message(seq: seq, body: "m\(seq)", deleted: seq == 3 && deleted.withLock(\.self))
            }
            return try await FakeHTTP.answer(ChatJSON.page(messages: messages))(request)
        }
        let connector = FakeConnector()
        let sleeper = FakeSleeper()
        let service = LiveChatService(
            client: ChatClient(http: http, baseURL: testBase),
            live: live(connector, sleeper: sleeper),
            allowsNetwork: true
        )
        let screen = ThreadScreen(service: service, id: "abcDEF0123")
        let watching = Task { await screen.watch() }
        await eventually { screen.messages.count == 10 && screen.caughtUpTimes == 1 }
        #expect(screen.messages[3]?.body == "m3")

        await eventually { connector.sockets.count == 1 }
        connector.sockets[0].drop()
        deleted.withLock { $0 = true }                    // while away, no frame for it
        await sleeper.waitForPending(equal: [.seconds(1)])
        sleeper.advance()
        await eventually { screen.caughtUpTimes == 2 }
        #expect(screen.messages[3]?.isDeleted == true)
        #expect(screen.messages[3]?.body == nil)
        #expect(screen.messages[3]?.author == nil)
        #expect(screen.sawReconnecting)
        await screen.stop()
        await watching.value
    }

    // MARK: Lifetime (review finding 4)

    @Test func breakingOutWhileKeepingTheSubscriptionLeavesItOpenUntilCancelled() async throws {
        let socket = FakeSocket(frames: [#"{"type":"here","count":1}"#])
        let connector = FakeConnector([.open(socket)])
        let sleeper = FakeSleeper()
        let subscription = live(connector, sleeper: sleeper).subscribe(thread: "abcDEF0123")
        for try await event in subscription.events where event == .here(count: 1) { break }
        #expect(!socket.isClosed, "breaking alone does not stop it: that is what cancel() is for")
        await subscription.cancel()
        #expect(socket.isClosed)
        #expect(sleeper.pending.isEmpty)
        #expect(connector.connectCount == 1)
        // Reading after cancel ends at once.
        for try await _ in subscription.events { Issue.record("event after cancel") }
        await subscription.cancel()                       // a second cancel is fine
    }

    @Test func droppingTheSubscriptionStopsIt() async throws {
        let socket = FakeSocket()
        let connector = FakeConnector([.open(socket)])
        let sleeper = FakeSleeper()
        var subscription: ChatSubscription? = live(connector, sleeper: sleeper).subscribe(thread: "abcDEF0123")
        await eventually { socket.isWaiting }
        #expect(subscription != nil)
        subscription = nil
        await eventually { socket.isClosed && sleeper.pending.isEmpty }
        #expect(connector.connectCount == 1)
    }

    @Test func cancellingTheReadingTaskStopsIt() async throws {
        let socket = FakeSocket()
        let connector = FakeConnector([.open(socket)])
        let sleeper = FakeSleeper()
        let subscription = live(connector, sleeper: sleeper).subscribe(thread: "abcDEF0123")
        let recorder = LiveRecorder()
        let reading = recorder.consume(subscription.events)
        await eventually { recorder.events == [.connected] && socket.isWaiting }
        reading.cancel()
        await reading.value
        await eventually { socket.isClosed && sleeper.pending.isEmpty }
        #expect(recorder.error == nil)
    }

    @Test func cancelDuringABackoffWaitEndsIt() async throws {
        let connector = FakeConnector([.fail(.offline)])
        let sleeper = FakeSleeper()
        let subscription = live(connector, sleeper: sleeper).subscribe(thread: "abcDEF0123")
        await sleeper.waitForPending(equal: [.seconds(1)])
        await subscription.cancel()
        #expect(sleeper.pending.isEmpty)
        #expect(connector.connectCount == 1)
    }

    // MARK: Pings (review finding 5)

    @Test func pingsEveryInterval() async throws {
        #expect(FixedChoices.chatPingInterval == .seconds(30))
        let socket = FakeSocket()
        let sleeper = FakeSleeper()
        let subscription = live(FakeConnector([.open(socket)]), sleeper: sleeper).subscribe(thread: "abcDEF0123")

        await sleeper.waitForPending(equal: [.seconds(30)])
        #expect(socket.pings == 0)
        sleeper.advance()
        await sleeper.waitForPending(equal: [.seconds(30)])
        #expect(socket.pings == 1)
        sleeper.advance()
        await eventually { socket.pings == 2 }
        await sleeper.waitForPending(equal: [.seconds(30)])
        #expect(!socket.isClosed)
        await subscription.cancel()
    }

    @Test func unansweredPingTimesOutAndCountsAsADrop() async throws {
        #expect(FixedChoices.chatPingTimeout == .seconds(10))
        let first = FakeSocket(pings: .hang)
        let connector = FakeConnector([.open(first)])
        let sleeper = FakeSleeper()
        let recorder = LiveRecorder()
        let subscription = live(connector, sleeper: sleeper).subscribe(thread: "abcDEF0123")
        let reading = recorder.consume(subscription.events)
        await sleeper.waitForPending(equal: [.seconds(30)])
        sleeper.advance()                                   // ping goes out, no pong
        await sleeper.waitForPending(equal: [.seconds(10)]) // its deadline
        sleeper.advance()
        await sleeper.waitForPending(equal: [.seconds(1)])  // dropped: reconnect wait
        #expect(first.isClosed)
        await eventually { recorder.signals == [.connected, .reconnecting] }
        await subscription.cancel()
        await reading.value
    }

    @Test func aPingStuckForeverCannotHoldCancelOrReconnect() async throws {
        // A socket whose ping ignores close and cancellation entirely.
        let first = FakeSocket(pings: .stuck)
        let connector = FakeConnector([.open(first)])
        let sleeper = FakeSleeper()
        let subscription = live(connector, sleeper: sleeper).subscribe(thread: "abcDEF0123")
        await sleeper.waitForPending(equal: [.seconds(30)])
        sleeper.advance()
        await eventually { first.pings == 1 }
        await sleeper.waitForPending(equal: [.seconds(10)])
        // Connection loss while the ping is stuck: reconnecting is not held up.
        first.drop()
        await sleeper.waitForPending(equal: [.seconds(1)])
        sleeper.advance()
        await eventually { connector.connectCount == 2 }
        // And cancel returns while it is still stuck.
        await subscription.cancel()
        #expect(sleeper.pending.isEmpty)
        first.releaseStuckPings()
    }

    @Test func pendingPingsResumeOnceAtPongCloseOrCancel() async throws {
        let pings = PendingPings()
        let callback = Mutex<(@Sendable ((any Error)?) -> Void)?>(nil)
        // The pong comes: resumes; a second callback is ignored.
        let answered = Task { try await pings.wait { done in callback.withLock { $0 = done } } }
        await eventually { callback.withLock { $0 != nil } }
        callback.withLock(\.self)?(nil)
        callback.withLock(\.self)?(URLError(.badURL))
        try await answered.value

        // Never answered, then closed: released with an error.
        let closed = Task { try await pings.wait { _ in } }
        await eventually { pings.count == 1 }
        pings.failAll()
        await #expect(throws: URLError.self) { try await closed.value }

        // After close, a new ping fails at once.
        await #expect(throws: URLError.self) { try await pings.wait { _ in } }

        // Never answered, then its task cancelled: released.
        let other = PendingPings()
        let cancelled = Task { try await other.wait { _ in } }
        await eventually { other.count == 1 }
        cancelled.cancel()
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        #expect(other.count == 0)
    }

    @Test func failedPingCountsAsADrop() async throws {
        let first = FakeSocket(pings: .fail)
        let connector = FakeConnector([.open(first)])
        let sleeper = FakeSleeper()
        let subscription = live(connector, sleeper: sleeper).subscribe(thread: "abcDEF0123")
        await sleeper.waitForPending(equal: [.seconds(30)])
        sleeper.advance()
        await sleeper.waitForPending(equal: [.seconds(1)])
        #expect(first.isClosed)
        sleeper.advance()
        await eventually { connector.connectCount == 2 }
        await subscription.cancel()
    }

    // MARK: Reconnecting

    @Test func everyBackoffStep() async throws {
        #expect(FixedChoices.chatReconnectBackoff == [.seconds(1), .seconds(2), .seconds(5), .seconds(15), .seconds(30)])
        let connector = FakeConnector(Array(repeating: .fail(.offline), count: 7))
        let sleeper = FakeSleeper()
        let recorder = LiveRecorder()
        let subscription = live(connector, sleeper: sleeper).subscribe(thread: "abcDEF0123")
        let reading = recorder.consume(subscription.events)

        var waits: [Duration] = []
        for _ in 0..<7 {
            await eventually { sleeper.pending.count == 1 }
            waits += sleeper.pending
            sleeper.advance()
        }
        #expect(waits == [.seconds(1), .seconds(2), .seconds(5), .seconds(15), .seconds(30), .seconds(30), .seconds(30)])
        await eventually { connector.connectCount == 8 && recorder.events.count == 2 }
        // One note while it keeps trying, then .connected once it gets through.
        #expect(recorder.events == [.reconnecting, .connected])
        #expect(!recorder.ended, "transient failures never end the stream")
        await subscription.cancel()
        await reading.value
        #expect(recorder.ended)
        #expect(recorder.error == nil)
    }

    @Test func connectionThatAnsweredAPingStartsTheStepsOver() async throws {
        let sleeper = FakeSleeper()
        let connector = FakeConnector()
        let subscription = live(connector, sleeper: sleeper).subscribe(thread: "abcDEF0123")

        await eventually { connector.sockets.count == 1 }
        await sleeper.waitForPending(equal: [.seconds(30)])
        connector.sockets[0].drop()
        #expect(await sleeper.waitForPending(equal: [.seconds(1)]))
        sleeper.advance()
        await eventually { connector.sockets.count == 2 }
        try #require(connector.sockets.count == 2)
        await sleeper.waitForPending(equal: [.seconds(30)])
        connector.sockets[1].drop()
        #expect(await sleeper.waitForPending(equal: [.seconds(2)]))
        sleeper.advance()

        await eventually { connector.sockets.count == 3 }
        try #require(connector.sockets.count == 3)
        await sleeper.waitForPending(equal: [.seconds(30)])
        sleeper.advance()
        await eventually { connector.sockets[2].pings == 1 }
        await sleeper.waitForPending(equal: [.seconds(30)])
        connector.sockets[2].drop()
        #expect(await sleeper.waitForPending(equal: [.seconds(1)]))
        await subscription.cancel()
    }

    /// Review finding 1: a full server is shown as "no live updates", not retried behind the
    /// screen's back.
    @Test func serverFullEndsTheStreamWithItsRetryAfter() async throws {
        let connector = FakeConnector([.fail(.rateLimited(retryAfter: .seconds(45)))])
        let sleeper = FakeSleeper()
        let recorder = LiveRecorder()
        let subscription = live(connector, sleeper: sleeper).subscribe(thread: "abcDEF0123")
        await recorder.consume(subscription.events).value
        #expect(recorder.error == .rateLimited(retryAfter: .seconds(45)))
        #expect(connector.connectCount == 1)
        #expect(sleeper.requested.isEmpty)
        #expect(recorder.events.isEmpty)
    }

    @Test(arguments: [ChatError.notFound, .removed, .blockedSite, .ineligible, .badRequest, .unauthorized])
    func finalErrorsEndTheStream(error: ChatError) async throws {
        let connector = FakeConnector([.fail(error)])
        let sleeper = FakeSleeper()
        let recorder = LiveRecorder()
        let subscription = live(connector, sleeper: sleeper).subscribe(thread: "abcDEF0123")
        await recorder.consume(subscription.events).value
        #expect(recorder.error == error)
        #expect(connector.connectCount == 1)
        #expect(sleeper.requested.isEmpty)
    }

    @Test func removedThreadEndsCleanlyWithoutReconnecting() async throws {
        let socket = FakeSocket(frames: [ChatJSON.messageFrame(seq: 1), #"{"type":"state","state":"removed"}"#, ChatJSON.messageFrame(seq: 2)])
        let connector = FakeConnector([.open(socket)])
        let recorder = LiveRecorder()
        let subscription = live(connector, sleeper: FakeSleeper()).subscribe(thread: "abcDEF0123")
        await recorder.consume(subscription.events).value
        #expect(recorder.messageSeqs == [1])
        #expect(recorder.events.last == .state(.removed))
        #expect(recorder.error == nil)
        #expect(socket.isClosed)
        #expect(connector.connectCount == 1)
    }

    @Test func lockedThreadStaysConnected() async throws {
        let socket = FakeSocket(frames: [#"{"type":"state","state":"locked"}"#])
        let recorder = LiveRecorder()
        let subscription = live(FakeConnector([.open(socket)]), sleeper: FakeSleeper()).subscribe(thread: "abcDEF0123")
        let reading = recorder.consume(subscription.events)
        await eventually { recorder.events == [.connected, .state(.locked)] && socket.isWaiting }
        #expect(!socket.isClosed)
        await subscription.cancel()
        await reading.value
    }

    @Test func malformedThreadIDNeverConnects() async throws {
        let connector = FakeConnector()
        let recorder = LiveRecorder()
        let subscription = live(connector, sleeper: FakeSleeper()).subscribe(thread: "../../etc")
        await recorder.consume(subscription.events).value
        #expect(recorder.error == .notFound)
        #expect(connector.connectCount == 0)
    }

    @Test func backoffHoldsAtItsLastStep() {
        let live = ChatLive(connector: FakeConnector(), sleeper: FakeSleeper())
        #expect((0..<8).map(live.delay(afterFailures:)) == [1, 2, 5, 15, 30, 30, 30, 30].map { .seconds($0) })
        #expect(ChatLive(connector: FakeConnector(), sleeper: FakeSleeper(), backoff: []).delay(afterFailures: 3) == .seconds(30))
    }

    // MARK: Bounds (review findings 3 and 9)

    @Test func aStalledReaderCostsBoundedMemoryAndIsToldToReload() async throws {
        // Nobody reads while 20 frames arrive; the buffer holds 4.
        let socket = FakeSocket(frames: (1...20).map { ChatJSON.messageFrame(seq: $0) })
        let subscription = live(FakeConnector([.open(socket)]), sleeper: FakeSleeper(), bufferSize: 4).subscribe(thread: "abcDEF0123")
        await eventually { socket.queuedCount == 0 && socket.isWaiting }
        subscription.caughtUp(through: 20)
        socket.push(ChatJSON.messageFrame(seq: 21))
        await eventually { socket.isWaiting && socket.queuedCount == 0 }

        let recorder = LiveRecorder()
        let reading = recorder.consume(subscription.events)
        // What overflowed is gone, one reload request stands in for it, and what came after the
        // screen's catch-up follows.
        await eventually { recorder.messageSeqs.last == 21 }
        #expect(recorder.events.first == .resync)
        #expect(recorder.events.count <= 4 + 1)
        #expect(recorder.messageSeqs.suffix(2) == [20, 21])
        await subscription.cancel()
        await reading.value
    }

    @Test func bufferNeverHoldsMoreThanItsCapacity() async throws {
        let buffer = LiveBuffer(capacity: 3)
        #expect(buffer.push(.here(count: 1)) == .queued)
        #expect(buffer.push(.here(count: 2)) == .queued)
        #expect(buffer.push(.here(count: 3)) == .queued)
        #expect(buffer.push(.here(count: 4)) == .dropped)
        #expect(buffer.push(.here(count: 5)) == .queued)
        buffer.finish()
        var events: [ChatLiveEvent] = []
        for try await event in buffer.stream { events.append(event) }
        // The reload request first, then what came after the overflow.
        #expect(events == [.resync, .here(count: 5)])
    }

    @Test func socketFramesAreCappedInBytes() {
        #expect(FixedChoices.chatMaxFrameBytes == 65_536)
        let sockets = URLSessionChatSockets(session: ChatClient.makeSession())
        let task = sockets.makeTask(for: ChatEndpoint.live("abcDEF0123", base: testBase)!)
        #expect(task.maximumMessageSize == 65_536)
        #expect(task.originalRequest?.httpShouldHandleCookies == false)
        task.cancel()
    }
}

/// A screen that follows the consumption contract (`ChatService`), for tests: it subscribes,
/// reloads the newest page on `.connected` and `.resync`, merges by `seq`, and applies frames.
final class ThreadScreen: Sendable {
    private struct State {
        var messages: [Int: ChatMessage] = [:]
        var caughtUpTimes = 0
        var sawReconnecting = false
    }

    let service: any ChatService
    let id: String
    private let state = Mutex(State())
    private let subscription: ChatSubscription

    init(service: any ChatService, id: String) {
        self.service = service
        self.id = id
        subscription = service.subscribe(thread: id)
    }

    var messages: [Int: ChatMessage] { state.withLock(\.messages) }
    var caughtUpTimes: Int { state.withLock(\.caughtUpTimes) }
    var sawReconnecting: Bool { state.withLock(\.sawReconnecting) }

    func watch() async {
        do {
            for try await event in subscription.events {
                switch event {
                case .connected, .resync:
                    guard let page = try? await service.thread(id: id) else { continue }
                    state.withLock { state in
                        for message in page.messages { state.messages[message.seq] = message }
                        state.caughtUpTimes += 1
                    }
                    subscription.caughtUp(through: page.messages.last?.seq ?? 0)
                case .message(let message):
                    state.withLock { $0.messages[message.seq] = message }
                case .deleted(let seq):
                    state.withLock { state in
                        guard let old = state.messages[seq] else { return }
                        state.messages[seq] = ChatMessage(seq: seq, author: nil, body: nil, createdAt: old.createdAt, isDeleted: true)
                    }
                case .hidden(let seq, let hidden):
                    state.withLock { $0.messages[seq]?.isHidden = hidden }
                case .reconnecting:
                    state.withLock { $0.sawReconnecting = true }
                case .here, .state:
                    break
                }
            }
        } catch {}
    }

    func stop() async {
        await subscription.cancel()
    }
}
