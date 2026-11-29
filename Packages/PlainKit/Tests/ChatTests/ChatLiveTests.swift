import BrowserCore
@testable import Chat
import Foundation
import Synchronization
import Testing

/// What a test's consumer has seen of a live stream so far, and how it ended.
final class LiveRecorder: Sendable {
    private struct State {
        var events: [ChatLiveEvent] = []
        var ended = false
        var error: (any Error)?
    }

    private let state = Mutex(State())

    var events: [ChatLiveEvent] { state.withLock(\.events) }
    var ended: Bool { state.withLock(\.ended) }
    var error: ChatError? { state.withLock { $0.error as? ChatError } }
    var messageSeqs: [Int] {
        events.compactMap { event in
            if case .message(let message) = event { return message.seq }
            return nil
        }
    }

    /// Reads `stream` in a task until it ends; cancel the task to stop.
    func consume(_ stream: AsyncThrowingStream<ChatLiveEvent, any Error>) -> Task<Void, Never> {
        Task {
            do {
                for try await event in stream {
                    state.withLock { $0.events.append(event) }
                }
            } catch {
                state.withLock { $0.error = error }
            }
            state.withLock { $0.ended = true }
        }
    }
}

@Suite(.timeLimit(.minutes(1))) struct ChatLiveTests {
    private func live(_ connector: FakeConnector, sleeper: FakeSleeper) -> ChatLive {
        ChatLive(connector: connector, baseURL: testBase, sleeper: sleeper)
    }

    @Test func catchUpThenLive() async throws {
        let socket = FakeSocket(frames: [
            #"{"type":"here","count":2}"#, ChatJSON.messageFrame(seq: 3), ChatJSON.messageFrame(seq: 4),
        ])
        let connector = FakeConnector([.open(socket)])
        let recorder = LiveRecorder()
        let task = recorder.consume(live(connector, sleeper: FakeSleeper()).events(thread: "abcDEF0123", after: 2))

        await eventually { recorder.events.count == 3 }
        #expect(connector.urls.map(\.absoluteString) == ["wss://chat.test/v1/t/abcDEF0123/live?after=2"])
        socket.push(ChatJSON.messageFrame(seq: 5, body: "live"))
        socket.push(#"{"type":"deleted","seq":3}"#)
        socket.push(#"{"type":"hidden","seq":4,"hidden":true}"#)
        await eventually { recorder.events.count == 6 }
        #expect(recorder.messageSeqs == [3, 4, 5])
        try #require(recorder.events.count == 6)
        #expect(recorder.events[0] == .here(count: 2))
        #expect(recorder.events[4] == .deleted(seq: 3))
        #expect(recorder.events[5] == .hidden(seq: 4, isHidden: true))
        task.cancel()
        await task.value
    }

    @Test func repeatsUnknownFramesAndJunkAreSkipped() async throws {
        let socket = FakeSocket(frames: [
            ChatJSON.messageFrame(seq: 2),                 // not after `after`
            #"{"type":"typing","who":"maya"}"#,
            "not json",
            ChatJSON.messageFrame(seq: 3),
            ChatJSON.messageFrame(seq: 3),                 // repeat
        ])
        socket.push(.data(Data(ChatJSON.messageFrame(seq: 4).utf8)))   // a binary frame is read too
        let connector = FakeConnector([.open(socket)])
        let recorder = LiveRecorder()
        let task = recorder.consume(live(connector, sleeper: FakeSleeper()).events(thread: "abcDEF0123", after: 2))
        await eventually { recorder.messageSeqs == [3, 4] && socket.isWaiting }
        #expect(recorder.events.count == 2)
        task.cancel()
        await task.value
    }

    @Test func pingsEveryInterval() async throws {
        #expect(FixedChoices.chatPingInterval == .seconds(30))
        let socket = FakeSocket()
        let sleeper = FakeSleeper()
        let recorder = LiveRecorder()
        let task = recorder.consume(live(FakeConnector([.open(socket)]), sleeper: sleeper).events(thread: "abcDEF0123", after: 0))

        #expect(await sleeper.waitForPending(1) == [.seconds(30)])
        #expect(socket.pings == 0)
        sleeper.advance()
        #expect(await sleeper.waitForPending(1) == [.seconds(30)])
        #expect(socket.pings == 1)
        sleeper.advance()
        await sleeper.waitForPending(1)
        #expect(socket.pings == 2)
        #expect(!socket.isClosed)
        task.cancel()
        await task.value
    }

    @Test func failedPingCountsAsADrop() async throws {
        let first = FakeSocket()
        first.failPings()
        let connector = FakeConnector([.open(first)])
        let sleeper = FakeSleeper()
        let recorder = LiveRecorder()
        let task = recorder.consume(live(connector, sleeper: sleeper).events(thread: "abcDEF0123", after: 0))
        await sleeper.waitForPending(1)
        sleeper.advance()                                   // ping time: the ping fails
        #expect(await sleeper.waitForPending(equal: [.seconds(1)]))
        #expect(first.isClosed)
        sleeper.advance()
        await eventually { connector.connectCount == 2 }
        task.cancel()
        await task.value
    }

    @Test func everyBackoffStep() async throws {
        #expect(FixedChoices.chatReconnectBackoff == [.seconds(1), .seconds(2), .seconds(5), .seconds(15), .seconds(30)])
        let connector = FakeConnector(Array(repeating: .fail(.offline), count: 7))
        let sleeper = FakeSleeper()
        let recorder = LiveRecorder()
        let task = recorder.consume(live(connector, sleeper: sleeper).events(thread: "abcDEF0123", after: 0))

        var waits: [Duration] = []
        for _ in 0..<7 {
            waits += await sleeper.waitForPending(1)
            sleeper.advance()
        }
        #expect(waits == [.seconds(1), .seconds(2), .seconds(5), .seconds(15), .seconds(30), .seconds(30), .seconds(30)])
        await eventually { connector.connectCount == 8 }
        #expect(recorder.events.isEmpty)
        #expect(!recorder.ended, "transient failures never end the stream")
        task.cancel()
        await task.value
        #expect(recorder.ended)
        #expect(recorder.error == nil)
    }

    @Test func reconnectResumesFromTheLastSeq() async throws {
        let first = FakeSocket(frames: [ChatJSON.messageFrame(seq: 5), ChatJSON.messageFrame(seq: 6)])
        let second = FakeSocket(frames: [ChatJSON.messageFrame(seq: 7)])
        let connector = FakeConnector([.open(first), .open(second)])
        let sleeper = FakeSleeper()
        let recorder = LiveRecorder()
        let task = recorder.consume(live(connector, sleeper: sleeper).events(thread: "abcDEF0123", after: 4))

        await eventually { recorder.messageSeqs == [5, 6] }
        first.drop()
        #expect(await sleeper.waitForPending(equal: [.seconds(1)]))
        sleeper.advance()
        await eventually { recorder.messageSeqs == [5, 6, 7] }
        #expect(connector.afters == [4, 6])
        task.cancel()
        await task.value
    }

    @Test func connectionThatAnsweredAPingStartsTheStepsOver() async throws {
        let sleeper = FakeSleeper()
        let connector = FakeConnector()
        let recorder = LiveRecorder()
        let task = recorder.consume(live(connector, sleeper: sleeper).events(thread: "abcDEF0123", after: 0))

        // Drops right after opening: the steps go on growing.
        await eventually { connector.sockets.count == 1 }
        await sleeper.waitForPending(1)                     // its ping wait
        try #require(connector.sockets.count == 1)
        connector.sockets[0].drop()
        #expect(await sleeper.waitForPending(equal: [.seconds(1)]))
        sleeper.advance()
        await eventually { connector.sockets.count == 2 }
        await sleeper.waitForPending(1)
        try #require(connector.sockets.count == 2)
        connector.sockets[1].drop()
        #expect(await sleeper.waitForPending(equal: [.seconds(2)]))
        sleeper.advance()

        // This one stays up and answers a ping, then drops: back to the first step.
        await eventually { connector.sockets.count == 3 }
        try #require(connector.sockets.count == 3)
        await sleeper.waitForPending(1)
        sleeper.advance()
        await eventually { connector.sockets[2].pings == 1 }
        await sleeper.waitForPending(1)
        connector.sockets[2].drop()
        #expect(await sleeper.waitForPending(equal: [.seconds(1)]))
        task.cancel()
        await task.value
    }

    @Test func serverRetryAfterIsHonouredWhenLonger() async throws {
        let connector = FakeConnector([.fail(.rateLimited(retryAfter: .seconds(45))), .fail(.rateLimited(retryAfter: .seconds(1)))])
        let sleeper = FakeSleeper()
        let recorder = LiveRecorder()
        let task = recorder.consume(live(connector, sleeper: sleeper).events(thread: "abcDEF0123", after: 0))
        #expect(await sleeper.waitForPending(1) == [.seconds(45)])
        sleeper.advance()
        #expect(await sleeper.waitForPending(1) == [.seconds(2)])
        task.cancel()
        await task.value
    }

    @Test(arguments: [ChatError.notFound, .removed, .blockedSite, .ineligible, .badRequest, .unauthorized])
    func finalErrorsEndTheStream(error: ChatError) async throws {
        let connector = FakeConnector([.fail(error)])
        let sleeper = FakeSleeper()
        let recorder = LiveRecorder()
        let task = recorder.consume(live(connector, sleeper: sleeper).events(thread: "abcDEF0123", after: 0))
        await task.value
        #expect(recorder.error == error)
        #expect(connector.connectCount == 1)
        #expect(sleeper.requested.isEmpty)
    }

    @Test func removedThreadEndsCleanlyWithoutReconnecting() async throws {
        let socket = FakeSocket(frames: [ChatJSON.messageFrame(seq: 1), #"{"type":"state","state":"removed"}"#, ChatJSON.messageFrame(seq: 2)])
        let connector = FakeConnector([.open(socket)])
        let recorder = LiveRecorder()
        let task = recorder.consume(live(connector, sleeper: FakeSleeper()).events(thread: "abcDEF0123", after: 0))
        await task.value
        #expect(recorder.messageSeqs == [1])
        #expect(recorder.events.last == .state(.removed))
        #expect(recorder.error == nil)
        #expect(socket.isClosed)
        #expect(connector.connectCount == 1)
    }

    @Test func resyncPassesThroughAndLiveFramesFollow() async throws {
        // Too far behind: the server sends resync instead of the replay, then live frames.
        let socket = FakeSocket(frames: [#"{"type":"resync"}"#, ChatJSON.messageFrame(seq: 250)])
        let connector = FakeConnector([.open(socket)])
        let recorder = LiveRecorder()
        let task = recorder.consume(live(connector, sleeper: FakeSleeper()).events(thread: "abcDEF0123", after: 3))
        await eventually { recorder.events.count == 2 && socket.isWaiting }
        #expect(recorder.events.first == .resync)
        #expect(recorder.messageSeqs == [250])
        #expect(!socket.isClosed)
        #expect(connector.connectCount == 1)
        task.cancel()
        await task.value
    }

    @Test func lockedThreadStaysConnected() async throws {
        let socket = FakeSocket(frames: [#"{"type":"state","state":"locked"}"#])
        let recorder = LiveRecorder()
        let task = recorder.consume(live(FakeConnector([.open(socket)]), sleeper: FakeSleeper()).events(thread: "abcDEF0123", after: 0))
        await eventually { recorder.events == [.state(.locked)] && socket.isWaiting }
        #expect(!socket.isClosed)
        task.cancel()
        await task.value
    }

    @Test func cancellingTheConsumerClosesTheSocket() async throws {
        let socket = FakeSocket()
        let connector = FakeConnector([.open(socket)])
        let sleeper = FakeSleeper()
        let recorder = LiveRecorder()
        let task = recorder.consume(live(connector, sleeper: sleeper).events(thread: "abcDEF0123", after: 0))
        await eventually { socket.isWaiting }
        await sleeper.waitForPending(1)
        task.cancel()
        await task.value
        await eventually { socket.isClosed && sleeper.pending.isEmpty }
        #expect(recorder.error == nil)
        #expect(connector.connectCount == 1)
    }

    @Test func droppingTheStreamClosesTheSocket() async throws {
        let socket = FakeSocket(frames: [ChatJSON.messageFrame(seq: 1)])
        let connector = FakeConnector([.open(socket)])
        let sleeper = FakeSleeper()
        do {
            let stream = live(connector, sleeper: sleeper).events(thread: "abcDEF0123", after: 0)
            // Read one event, then leave: the iterator and the stream go away.
            for try await _ in stream { break }
        }
        await eventually { socket.isClosed && sleeper.pending.isEmpty }
        #expect(connector.connectCount == 1)
    }

    @Test func stoppingDuringABackoffWaitEndsIt() async throws {
        let connector = FakeConnector([.fail(.offline)])
        let sleeper = FakeSleeper()
        let recorder = LiveRecorder()
        let task = recorder.consume(live(connector, sleeper: sleeper).events(thread: "abcDEF0123", after: 0))
        await sleeper.waitForPending(1)
        task.cancel()
        await task.value
        await eventually { sleeper.pending.isEmpty }
        #expect(connector.connectCount == 1)
    }

    @Test func malformedThreadIDNeverConnects() async throws {
        let connector = FakeConnector()
        let recorder = LiveRecorder()
        let task = recorder.consume(live(connector, sleeper: FakeSleeper()).events(thread: "../../etc", after: 0))
        await task.value
        #expect(recorder.error == .notFound)
        #expect(connector.connectCount == 0)
    }

    @Test func backoffHoldsAtItsLastStep() {
        let live = ChatLive(connector: FakeConnector(), sleeper: FakeSleeper())
        #expect((0..<8).map(live.delay(afterFailures:)) == [1, 2, 5, 15, 30, 30, 30, 30].map { .seconds($0) })
        #expect(ChatLive(connector: FakeConnector(), sleeper: FakeSleeper(), backoff: []).delay(afterFailures: 3) == .seconds(30))
    }
}
