import BrowserCore
@testable import Chat
import Foundation
import Synchronization
import Testing

private func message(_ seq: Int, body: String = "hello") -> ChatLiveEvent {
    .message(ChatMessage(seq: seq, author: ChatAuthor(id: "u1", handle: "maya"), body: body, createdAt: Date(timeIntervalSince1970: 1_700_000_000)))
}

private func live(_ connector: FakeConnector, sleeper: FakeSleeper, bufferSize: Int = FixedChoices.chatLiveBufferSize) -> ChatLive {
    ChatLive(connector: connector, baseURL: testBase, sleeper: sleeper, bufferSize: bufferSize)
}

/// Nothing the subscription owned is still running: no waits, no socket calls, no connects.
private func expectNothingOutstanding(_ connector: FakeConnector, _ sleeper: FakeSleeper, sourceLocation: SourceLocation = #_sourceLocation) {
    #expect(sleeper.pending.isEmpty, "waits left: \(sleeper.pending)", sourceLocation: sourceLocation)
    #expect(connector.outstanding == 0, "socket calls or connects left", sourceLocation: sourceLocation)
    let open = connector.sockets.filter { !$0.isClosed }.count
    #expect(open == 0, "a socket left open", sourceLocation: sourceLocation)
}

@Suite(.timeLimit(.minutes(1))) struct ChatLiveTests {
    @Test func connectedThenLiveFrames() async throws {
        let socket = FakeSocket(frames: [#"{"type":"here","count":2}"#])
        let connector = FakeConnector([.open(socket)])
        let sleeper = FakeSleeper()
        let recorder = try await watch(live(connector, sleeper: sleeper)) { _, recorder in
            await until { recorder.events.count == 2 }
            #expect(recorder.events == [.connected, .here(count: 2)])
            socket.push(ChatJSON.messageFrame(seq: 5, body: "live"))
            socket.push(#"{"type":"deleted","seq":3}"#)
            socket.push(#"{"type":"hidden","seq":4,"hidden":true}"#)
            await until { recorder.events.count == 5 }
        }
        #expect(Array(recorder.events.dropFirst(2)) == [message(5, body: "live"), .deleted(seq: 3), .hidden(seq: 4, isHidden: true)])
        #expect(connector.urls.map(\.absoluteString) == ["wss://chat.test/v1/t/abcDEF0123/live"])
        #expect(recorder.outcome == .finished)
        expectNothingOutstanding(connector, sleeper)
    }

    @Test func unknownFramesAreSkippedAndBinaryFramesRead() async throws {
        let socket = FakeSocket(frames: [#"{"type":"typing","who":"maya"}"#])
        socket.push(.data(Data(ChatJSON.messageFrame(seq: 4).utf8)))
        let connector = FakeConnector([.open(socket)])
        let sleeper = FakeSleeper()
        let recorder = try await watch(live(connector, sleeper: sleeper)) { _, recorder in
            await until { recorder.events.count == 2 && socket.isWaiting }
        }
        #expect(recorder.events == [.connected, message(4)])
        expectNothingOutstanding(connector, sleeper)
    }

    // MARK: Scope (review round 2, item 5)

    @Test func returningEarlyStopsEverythingBeforeTheCallReturns() async throws {
        let socket = FakeSocket(pings: .hang)
        let connector = FakeConnector([.open(socket)])
        let sleeper = FakeSleeper()
        let first = try await live(connector, sleeper: sleeper).withSubscription(thread: "abcDEF0123") { subscription -> ChatLiveEvent? in
            for try await event in subscription.events { return event }
            return nil
        }
        #expect(first == .connected)
        // Checked at once, with no waiting: the call returned only after all of it had ended.
        expectNothingOutstanding(connector, sleeper)
    }

    @Test func aSubscriptionKeptPastItsScopeDeliversNothing() async throws {
        let socket = FakeSocket(frames: [#"{"type":"here","count":1}"#])
        let connector = FakeConnector([.open(socket)])
        let sleeper = FakeSleeper()
        // The temporary-expression trap: the subscription itself is returned out of its scope.
        let escaped = try await live(connector, sleeper: sleeper).withSubscription(thread: "abcDEF0123") { $0 }
        expectNothingOutstanding(connector, sleeper)
        for try await event in escaped.events { Issue.record("event after the scope: \(event)") }
    }

    @Test func throwingFromTheScopeStopsEverythingAndRethrows() async throws {
        struct Leaving: Error {}
        let socket = FakeSocket()
        let connector = FakeConnector([.open(socket)])
        let sleeper = FakeSleeper()
        await #expect(throws: Leaving.self) {
            try await live(connector, sleeper: sleeper).withSubscription(thread: "abcDEF0123") { _ in
                await until { socket.isWaiting }
                throw Leaving()
            }
        }
        expectNothingOutstanding(connector, sleeper)
    }

    @Test func cancellingTheCallersTaskStopsEverything() async throws {
        let socket = FakeSocket()
        let connector = FakeConnector([.open(socket)])
        let sleeper = FakeSleeper()
        let recorder = LiveRecorder()
        let screen = Task {
            try await live(connector, sleeper: sleeper).withSubscription(thread: "abcDEF0123") { await recorder.read($0.events) }
        }
        await until { recorder.events == [.connected] && socket.isWaiting && sleeper.pending == [.seconds(30)] }
        screen.cancel()
        try await screen.value
        #expect(recorder.outcome == .finished)
        expectNothingOutstanding(connector, sleeper)
    }

    /// Review round 2: cancellation clears what waits; nothing is delivered after it.
    @Test func endingWithBufferedEventsDeliversNoneOfThem() async throws {
        let socket = FakeSocket(frames: (1...5).map { ChatJSON.messageFrame(seq: $0) })
        let connector = FakeConnector([.open(socket)])
        let sleeper = FakeSleeper()
        let escaped = try await live(connector, sleeper: sleeper).withSubscription(thread: "abcDEF0123") { subscription in
            // Nobody reads; the client takes all five frames into its buffer.
            await until { socket.isWaiting }
            #expect(subscription.feed.buffer.waitingCount == 6)
            return subscription
        }
        expectNothingOutstanding(connector, sleeper)
        #expect(escaped.feed.buffer.waitingCount == 0)
        for try await event in escaped.events { Issue.record("event after the scope: \(event)") }
    }

    // MARK: Lifecycle gates (review round 2, item 4)

    @Test func cancelDuringConnectLeavesNothing() async throws {
        let connector = FakeConnector([.hold])
        let sleeper = FakeSleeper()
        let recorder = try await watch(live(connector, sleeper: sleeper)) { _, _ in
            await until { connector.heldWaiting == 1 }
        }
        #expect(connector.cancelledConnects == 1)
        #expect(recorder.events.isEmpty)
        expectNothingOutstanding(connector, sleeper)
    }

    @Test func cancelWhileAPingWaitsForItsPongLeavesNothing() async throws {
        let socket = FakeSocket(pings: .hang)
        let connector = FakeConnector([.open(socket)])
        let sleeper = FakeSleeper()
        _ = try await watch(live(connector, sleeper: sleeper)) { _, _ in
            await sleeper.waitForPending([.seconds(30)])
            sleeper.advance()
            await until { socket.hangingPings == 1 && sleeper.pending == [.seconds(10)] }
        }
        expectNothingOutstanding(connector, sleeper)
        #expect(socket.hangingPings == 0)
    }

    @Test func cancelDuringAReconnectWaitLeavesNothing() async throws {
        let connector = FakeConnector([.fail(.offline)])
        let sleeper = FakeSleeper()
        _ = try await watch(live(connector, sleeper: sleeper)) { _, _ in
            await sleeper.waitForPending([.seconds(1)])
        }
        #expect(connector.connectCount == 1)
        expectNothingOutstanding(connector, sleeper)
    }

    /// A ping cancelled before its continuation is registered must not wait for a pong.
    @Test func pingCancelledBeforeRegistrationEndsAtOnce() async throws {
        let pings = PendingPings()
        let sent = Mutex(false)
        let ping = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await pings.wait { _ in sent.withLock { $0 = true } }
        }
        await #expect(throws: CancellationError.self) { try await ping.value }
        let wasSent = sent.withLock { $0 }
        #expect(!wasSent, "a cancelled ping is never sent")
        #expect(pings.count == 0)
    }

    @Test func pongCloseAndCancelRacingResumeOnce() async throws {
        for _ in 0..<500 {
            let pings = PendingPings()
            let callback = Mutex<(@Sendable ((any Error)?) -> Void)?>(nil)
            let gate = Gate()
            let ping = Task {
                try await pings.wait { done in
                    callback.withLock { $0 = done }
                    gate.open()
                }
            }
            try await gate.wait()
            guard let done = callback.withLock(\.self) else {
                Issue.record("ping never sent")
                return
            }
            await withTaskGroup(of: Void.self) { group in
                group.addTask { done(nil) }
                group.addTask { pings.failAll() }
                group.addTask { ping.cancel() }
            }
            _ = try? await ping.value
            done(nil)                                    // a late pong is ignored
            #expect(pings.count == 0)
        }
    }

    @Test func pendingPingsResumeOnceAtPongOrClose() async throws {
        let pings = PendingPings()
        let callback = Mutex<(@Sendable ((any Error)?) -> Void)?>(nil)
        let gate = Gate()
        let answered = Task {
            try await pings.wait { done in
                callback.withLock { $0 = done }
                gate.open()
            }
        }
        try await gate.wait()
        callback.withLock(\.self)?(nil)
        callback.withLock(\.self)?(URLError(.badURL))
        try await answered.value

        let gate2 = Gate()
        let closed = Task { try await pings.wait { _ in gate2.open() } }
        try await gate2.wait()
        pings.failAll()
        await #expect(throws: URLError.self) { try await closed.value }
        await #expect(throws: URLError.self) { try await pings.wait { _ in } }
        #expect(pings.count == 0)
    }

    // MARK: Gaps and reloads

    @Test func framesBeforeCatchUpPassThroughUntouched() async throws {
        let socket = FakeSocket(frames: [ChatJSON.messageFrame(seq: 9), ChatJSON.messageFrame(seq: 3), ChatJSON.messageFrame(seq: 40)])
        let recorder = try await watch(live(FakeConnector([.open(socket)]), sleeper: FakeSleeper())) { _, recorder in
            await until { recorder.messageSeqs == [9, 3, 40] }
        }
        #expect(!recorder.events.contains(.resync))
    }

    @Test func afterCatchUpAGapAsksForAReload() async throws {
        let socket = FakeSocket()
        let recorder = try await watch(live(FakeConnector([.open(socket)]), sleeper: FakeSleeper())) { subscription, recorder in
            await until { recorder.events == [.connected] }
            subscription.caughtUp(through: 4)
            socket.push(ChatJSON.messageFrame(seq: 5))
            socket.push(ChatJSON.messageFrame(seq: 3, body: "edited"))
            socket.push(ChatJSON.messageFrame(seq: 7))
            await until { recorder.events.count == 5 }
            #expect(Array(recorder.events.dropFirst()) == [message(5), message(3, body: "edited"), .resync, message(7)])
            socket.push(ChatJSON.messageFrame(seq: 9))
            await until { recorder.messageSeqs.last == 9 }
            subscription.caughtUp(through: 9)
            socket.push(ChatJSON.messageFrame(seq: 10))
            await until { recorder.messageSeqs.last == 10 }
        }
        #expect(recorder.events.filter { $0 == .resync }.count == 1)
    }

    @Test func absurdSeqNeverMovesTheCursor() async throws {
        let socket = FakeSocket()
        let recorder = try await watch(live(FakeConnector([.open(socket)]), sleeper: FakeSleeper())) { subscription, recorder in
            await until { recorder.events == [.connected] }
            subscription.caughtUp(through: 4)
            socket.push(ChatJSON.messageFrame(seq: 9_007_199_254_740_991))
            socket.push(#"{"type":"message","message":{"seq":9223372036854775807,"body":"x","createdAt":1,"deleted":false,"hidden":false}}"#)
            await until { recorder.events.count == 4 }
            subscription.caughtUp(through: 5)
            socket.push(ChatJSON.messageFrame(seq: 6))
            await until { recorder.messageSeqs.last == 6 }
        }
        #expect(recorder.signals == [.connected, .resync, .resync])
    }

    @Test func malformedKnownFrameAsksForAReload() async throws {
        let socket = FakeSocket()
        let recorder = try await watch(live(FakeConnector([.open(socket)]), sleeper: FakeSleeper())) { subscription, recorder in
            await until { recorder.events == [.connected] }
            subscription.caughtUp(through: 4)
            socket.push(#"{"type":"message","message":{"seq":5}}"#)
            socket.push(ChatJSON.messageFrame(seq: 6))
            socket.push(#"{"type":"deleted"}"#)
            await until { recorder.events.count == 4 }
        }
        #expect(Array(recorder.events.dropFirst()) == [.resync, message(6), .resync])
    }

    @Test func holeLeftDuringTheReloadIsFoundAtCatchUp() async throws {
        let socket = FakeSocket(frames: [ChatJSON.messageFrame(seq: 11), ChatJSON.messageFrame(seq: 13)])
        let recorder = try await watch(live(FakeConnector([.open(socket)]), sleeper: FakeSleeper())) { subscription, recorder in
            await until { recorder.messageSeqs == [11, 13] }
            subscription.caughtUp(through: 10)
            await until { recorder.events.last == .resync }
            subscription.caughtUp(through: 13)
            socket.push(ChatJSON.messageFrame(seq: 14))
            await until { recorder.messageSeqs.last == 14 }
        }
        #expect(recorder.signals == [.connected, .resync])
    }

    @Test func serverResyncPassesThroughAndReconnectsAskForAReloadAgain() async throws {
        let socket = FakeSocket()
        let connector = FakeConnector([.open(socket)])
        let sleeper = FakeSleeper()
        let recorder = try await watch(live(connector, sleeper: sleeper)) { subscription, recorder in
            await until { recorder.events == [.connected] }
            subscription.caughtUp(through: 3)
            socket.push(#"{"type":"resync"}"#)
            socket.push(ChatJSON.messageFrame(seq: 250))
            await until { recorder.events.count == 3 }
            subscription.caughtUp(through: 250)
            socket.drop()
            await sleeper.waitForPending([.seconds(1)])
            sleeper.advance()
            await until { recorder.signals == [.connected, .resync, .reconnecting, .connected] && connector.sockets.count == 2 }
            subscription.caughtUp(through: 250)
            connector.sockets[1].push(ChatJSON.messageFrame(seq: 251))
            await until { recorder.messageSeqs.last == 251 }
        }
        #expect(recorder.signals.filter { $0 == .resync }.count == 1)
        #expect(connector.urls.allSatisfy { $0.query == nil })
        expectNothingOutstanding(connector, sleeper)
    }

    // MARK: Pings

    @Test func pingsEveryInterval() async throws {
        #expect(FixedChoices.chatPingInterval == .seconds(30))
        let socket = FakeSocket()
        let sleeper = FakeSleeper()
        let connector = FakeConnector([.open(socket)])
        _ = try await watch(live(connector, sleeper: sleeper)) { _, _ in
            await sleeper.waitForPending([.seconds(30)])
            #expect(socket.pings == 0)
            sleeper.advance()
            await until { socket.pings == 1 && sleeper.pending == [.seconds(30)] }
            sleeper.advance()
            await until { socket.pings == 2 && sleeper.pending == [.seconds(30)] }
            #expect(!socket.isClosed)
        }
        expectNothingOutstanding(connector, sleeper)
    }

    @Test func unansweredPingTimesOutAndCountsAsADrop() async throws {
        #expect(FixedChoices.chatPingTimeout == .seconds(10))
        let first = FakeSocket(pings: .hang)
        let connector = FakeConnector([.open(first)])
        let sleeper = FakeSleeper()
        _ = try await watch(live(connector, sleeper: sleeper)) { _, recorder in
            await sleeper.waitForPending([.seconds(30)])
            sleeper.advance()
            await sleeper.waitForPending([.seconds(10)])
            sleeper.advance()
            await sleeper.waitForPending([.seconds(1)])
            #expect(first.isClosed)
            await until { recorder.signals == [.connected, .reconnecting] }
        }
        #expect(first.hangingPings == 0)
        expectNothingOutstanding(connector, sleeper)
    }

    @Test func failedPingCountsAsADrop() async throws {
        let first = FakeSocket(pings: .fail)
        let connector = FakeConnector([.open(first)])
        let sleeper = FakeSleeper()
        _ = try await watch(live(connector, sleeper: sleeper)) { _, _ in
            await sleeper.waitForPending([.seconds(30)])
            sleeper.advance()
            await sleeper.waitForPending([.seconds(1)])
            #expect(first.isClosed)
            sleeper.advance()
            await until { connector.connectCount == 2 }
        }
        expectNothingOutstanding(connector, sleeper)
    }

    // MARK: Reconnecting

    @Test func everyBackoffStep() async throws {
        #expect(FixedChoices.chatReconnectBackoff == [.seconds(1), .seconds(2), .seconds(5), .seconds(15), .seconds(30)])
        let connector = FakeConnector(Array(repeating: .fail(.offline), count: 7))
        let sleeper = FakeSleeper()
        var waits: [Duration] = []
        let recorder = try await watch(live(connector, sleeper: sleeper)) { _, recorder in
            for expected in [1, 2, 5, 15, 30, 30, 30] {
                await sleeper.waitForPending([.seconds(expected)])
                waits += sleeper.pending
                sleeper.advance()
            }
            await until { connector.connectCount == 8 && recorder.events.count == 2 }
        }
        #expect(waits == [1, 2, 5, 15, 30, 30, 30].map { .seconds($0) })
        #expect(recorder.events == [.reconnecting, .connected])
        #expect(recorder.outcome == .finished)
        expectNothingOutstanding(connector, sleeper)
    }

    @Test func connectionThatAnsweredAPingStartsTheStepsOver() async throws {
        let sleeper = FakeSleeper()
        let connector = FakeConnector()
        _ = try await watch(live(connector, sleeper: sleeper)) { _, _ in
            await until { connector.sockets.count == 1 && sleeper.pending == [.seconds(30)] }
            connector.sockets[0].drop()
            await sleeper.waitForPending([.seconds(1)])
            sleeper.advance()
            await until { connector.sockets.count == 2 && sleeper.pending == [.seconds(30)] }
            connector.sockets[1].drop()
            await sleeper.waitForPending([.seconds(2)])
            sleeper.advance()
            await until { connector.sockets.count == 3 && sleeper.pending == [.seconds(30)] }
            sleeper.advance()
            await until { connector.sockets[2].pings == 1 && sleeper.pending == [.seconds(30)] }
            connector.sockets[2].drop()
            await sleeper.waitForPending([.seconds(1)])
        }
        expectNothingOutstanding(connector, sleeper)
    }

    @Test func serverFullEndsTheStreamWithItsRetryAfter() async throws {
        let connector = FakeConnector([.fail(.rateLimited(retryAfter: .seconds(45)))])
        let sleeper = FakeSleeper()
        let recorder = LiveRecorder()
        try await live(connector, sleeper: sleeper).withSubscription(thread: "abcDEF0123") { await recorder.read($0.events) }
        #expect(recorder.outcome == .failed(.rateLimited(retryAfter: .seconds(45))))
        #expect(connector.connectCount == 1)
        #expect(sleeper.requested.isEmpty)
        #expect(recorder.events.isEmpty)
    }

    @Test(arguments: [ChatError.notFound, .removed, .blockedSite, .ineligible, .badRequest, .unauthorized])
    func finalErrorsEndTheStream(error: ChatError) async throws {
        let connector = FakeConnector([.fail(error)])
        let sleeper = FakeSleeper()
        let recorder = LiveRecorder()
        try await live(connector, sleeper: sleeper).withSubscription(thread: "abcDEF0123") { await recorder.read($0.events) }
        #expect(recorder.outcome == .failed(error))
        #expect(connector.connectCount == 1)
        #expect(sleeper.requested.isEmpty)
    }

    @Test func removedThreadEndsCleanlyWithoutReconnecting() async throws {
        let socket = FakeSocket(frames: [ChatJSON.messageFrame(seq: 1), #"{"type":"state","state":"removed"}"#, ChatJSON.messageFrame(seq: 2)])
        let connector = FakeConnector([.open(socket)])
        let sleeper = FakeSleeper()
        let recorder = LiveRecorder()
        try await live(connector, sleeper: sleeper).withSubscription(thread: "abcDEF0123") { await recorder.read($0.events) }
        #expect(recorder.messageSeqs == [1])
        #expect(recorder.events.last == .state(.removed))
        #expect(recorder.outcome == .finished)
        #expect(connector.connectCount == 1)
        expectNothingOutstanding(connector, sleeper)
    }

    @Test func malformedThreadIDNeverConnects() async throws {
        let connector = FakeConnector()
        let recorder = LiveRecorder()
        try await live(connector, sleeper: FakeSleeper()).withSubscription(thread: "../../etc") { await recorder.read($0.events) }
        #expect(recorder.outcome == .failed(.notFound))
        #expect(connector.connectCount == 0)
    }

    @Test func backoffHoldsAtItsLastStep() {
        let live = ChatLive(connector: FakeConnector(), sleeper: FakeSleeper())
        #expect((0..<8).map(live.delay(afterFailures:)) == [1, 2, 5, 15, 30, 30, 30, 30].map { .seconds($0) })
        #expect(ChatLive(connector: FakeConnector(), sleeper: FakeSleeper(), backoff: []).delay(afterFailures: 3) == .seconds(30))
    }

    // MARK: Bounds

    @Test func aStalledReaderCostsBoundedMemoryAndIsToldToReload() async throws {
        let socket = FakeSocket(frames: (1...20).map { ChatJSON.messageFrame(seq: $0) })
        let connector = FakeConnector([.open(socket)])
        let sleeper = FakeSleeper()
        let events = try await live(connector, sleeper: sleeper, bufferSize: 4).withSubscription(thread: "abcDEF0123") { subscription in
            await until { socket.isWaiting }
            #expect(subscription.feed.buffer.waitingCount <= 4)
            subscription.caughtUp(through: 20)
            socket.push(ChatJSON.messageFrame(seq: 21))
            await until { socket.isWaiting }
            var events: [ChatLiveEvent] = []
            for try await event in subscription.events {
                events.append(event)
                if case .message(let message) = event, message.seq == 21 { break }
            }
            return events
        }
        #expect(events.first == .resync)
        #expect(events.count <= 5)
        expectNothingOutstanding(connector, sleeper)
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
        #expect(events == [.resync, .here(count: 5)])
    }

    @Test func bufferCancelDropsWhatWaits() async throws {
        let buffer = LiveBuffer(capacity: 3)
        buffer.push(.here(count: 1))
        buffer.push(.here(count: 2))
        buffer.cancel()
        #expect(buffer.push(.here(count: 3)) == .dropped)
        for try await event in buffer.stream { Issue.record("event after cancel: \(event)") }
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

// MARK: The consumption recipe (review round 2, item 6)

/// A thread's history as a test server keeps it: messages 1...count, some deleted, answered by
/// `before` and `limit` as the contract says.
final class ThreadServer: Sendable {
    private let state: Mutex<(count: Int, deleted: Set<Int>)>

    init(count: Int) {
        state = Mutex((count, []))
    }

    func delete(_ seq: Int) { state.withLock { _ = $0.deleted.insert(seq) } }

    var http: FakeHTTP {
        FakeHTTP { [self] request in
            let items = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let limit = items.first { $0.name == "limit" }.flatMap { Int($0.value ?? "") } ?? 50
            let (count, deleted) = state.withLock { ($0.count, $0.deleted) }
            let before = items.first { $0.name == "before" }.flatMap { Int($0.value ?? "") } ?? count + 1
            let top = min(before - 1, count)
            let first = max(1, top - limit + 1)
            let seqs = top >= 1 ? Array(first...top) : []
            let messages = seqs.map { ChatJSON.message(seq: $0, body: "m\($0)", deleted: deleted.contains($0)) }
            return try await FakeHTTP.answer(ChatJSON.page(messages: messages, hasMore: first > 1 && !seqs.isEmpty))(request)
        }
    }
}

/// A screen that follows `ChatService`'s recipe exactly: newest page first, live beside it,
/// replace retained history on every `.connected` and `.resync`, older pages on scroll.
final class ThreadScreen: Sendable {
    private struct State {
        var messages: [Int: ChatMessage] = [:]
        var reloads = 0
        var liveUnavailable: ChatError?
        var reconnecting = false
        var removed = false
    }

    let service: any ChatService
    let id: String
    private let state = Mutex(State())

    init(service: any ChatService, id: String) {
        self.service = service
        self.id = id
    }

    var messages: [Int: ChatMessage] { state.withLock(\.messages) }
    var seqs: [Int] { messages.keys.sorted() }
    var reloads: Int { state.withLock(\.reloads) }
    var liveUnavailable: ChatError? { state.withLock(\.liveUnavailable) }
    var reconnecting: Bool { state.withLock(\.reconnecting) }

    private func change(_ body: (inout State) -> Void) {
        state.withLock { body(&$0) }
        Changes.notify()
    }

    /// The screen's whole life: returns when the thread is removed or live updates end.
    func open() async {
        // 1. The newest page first, shown before anything live.
        guard let page = try? await service.thread(id: id) else { return }
        change { $0.messages = Dictionary(uniqueKeysWithValues: page.messages.map { ($0.seq, $0) }) }
        // 2. Live beside it.
        do {
            try await service.withSubscription(thread: id) { subscription in
                for try await event in subscription.events {
                    switch event {
                    case .connected, .resync:
                        // 3. Replace everything retained with the newest page.
                        guard let page = try? await service.thread(id: id) else { continue }
                        change { state in
                            state.messages = Dictionary(uniqueKeysWithValues: page.messages.map { ($0.seq, $0) })
                            state.reloads += 1
                            state.reconnecting = false
                        }
                        subscription.caughtUp(through: page.messages.last?.seq ?? 0)
                    case .message(let message):
                        change { $0.messages[message.seq] = message }
                    case .deleted(let seq):
                        change { state in
                            guard let old = state.messages[seq] else { return }
                            state.messages[seq] = ChatMessage(seq: seq, author: nil, body: nil, createdAt: old.createdAt, isDeleted: true)
                        }
                    case .hidden(let seq, let hidden):
                        change { $0.messages[seq]?.isHidden = hidden }
                    case .reconnecting:
                        change { $0.reconnecting = true }
                    case .state(.removed):
                        change { $0.removed = true }
                    case .here, .state:
                        break
                    }
                }
            }
        } catch let error as ChatError {
            // 6. Still readable; live updates unavailable.
            change { $0.liveUnavailable = error }
        } catch {}
    }

    /// Loads the page just older than what is retained, and keeps it.
    func scrollBack() async throws {
        guard let oldest = seqs.first, oldest > 1 else { return }
        let page = try await service.thread(id: id, before: oldest)
        change { state in for message in page.messages { state.messages[message.seq] = message } }
    }
}

@Suite(.timeLimit(.minutes(1))) struct ChatRecipeTests {
    /// Review round 2: a deletion made while disconnected, in a page older than the newest, never
    /// stays on screen: the reconnect drops older pages, and they come back as they are now.
    @Test func moderationOutsideTheNewestPageIsRepairedByTheReconnect() async throws {
        let server = ThreadServer(count: 120)
        let connector = FakeConnector()
        let sleeper = FakeSleeper()
        let service = LiveChatService(client: testClient(server.http), live: live(connector, sleeper: sleeper), allowsNetwork: true)
        let screen = ThreadScreen(service: service, id: "abcDEF0123")
        let open = Task { await screen.open() }

        await until { screen.reloads == 1 }
        #expect(screen.seqs == Array(71...120))
        try await screen.scrollBack()
        try await screen.scrollBack()
        #expect(screen.seqs == Array(1...120))
        #expect(screen.messages[3]?.body == "m3")

        // Away: message 3 is deleted with no frame for it.
        await until { connector.sockets.count == 1 }
        connector.sockets[0].drop()
        server.delete(3)
        await sleeper.waitForPending([.seconds(1)])
        #expect(screen.reconnecting)
        sleeper.advance()
        await until { screen.reloads == 2 }
        #expect(screen.seqs == Array(71...120), "older pages are dropped on a reconnect")
        #expect(screen.messages[3] == nil)
        try await screen.scrollBack()
        try await screen.scrollBack()
        #expect(screen.messages[3]?.isDeleted == true)
        #expect(screen.messages[3]?.body == nil)
        #expect(screen.messages[3]?.author == nil)

        open.cancel()
        await open.value
        expectNothingOutstanding(connector, sleeper)
    }

    /// Review round 2: a server full on first open leaves the thread readable.
    @Test func firstOpenRefusedByAFullServerStillShowsTheThread() async throws {
        let server = ThreadServer(count: 12)
        let connector = FakeConnector([.fail(.rateLimited(retryAfter: .seconds(30)))])
        let sleeper = FakeSleeper()
        let service = LiveChatService(client: testClient(server.http), live: live(connector, sleeper: sleeper), allowsNetwork: true)
        let screen = ThreadScreen(service: service, id: "abcDEF0123")
        #expect(screen.messages.isEmpty)
        await screen.open()
        #expect(screen.seqs == Array(1...12))
        #expect(screen.liveUnavailable == .rateLimited(retryAfter: .seconds(30)))
        #expect(screen.reloads == 0)
        #expect(connector.connectCount == 1)
        expectNothingOutstanding(connector, sleeper)
    }
}
