import BrowserCore
import Foundation
import Synchronization

/// One screen's watch on one thread's live events, for the length of a
/// `ChatService.withSubscription` call. See `ChatService` for the consumption contract.
///
/// - `events`: read it from one task. It ends when the thread is removed, throws a `ChatError`
///   that trying again can't fix (`.rateLimited` among them), and ends empty once the scope is
///   over: nothing is delivered after that, whatever was waiting.
/// - `caughtUp(through:)`: after each reload of the newest page, tell the subscription the newest
///   `seq` the screen now holds. Gaps are counted from it (`LiveCursor`); it is never sent to the
///   server.
///
/// There is nothing to cancel by hand: the scope owns the socket, its pings, deadlines and
/// reconnect waits as child tasks, and returns only once they have all ended.
public final class ChatSubscription: Sendable {
    public let events: AsyncThrowingStream<ChatLiveEvent, any Error>
    let feed: LiveFeed

    init(feed: LiveFeed) {
        self.feed = feed
        events = feed.buffer.stream
    }

    public func caughtUp(through seq: Int) {
        feed.caughtUp(through: seq)
    }

    /// Ends delivery: whatever is waiting is dropped and a reader waiting gets the end.
    func end() {
        feed.buffer.cancel()
    }

    deinit {
        feed.buffer.cancel()
    }
}

/// Runs `body` with a subscription fed by `producer`, a child task of this call. When `body`
/// returns or throws (or the caller is cancelled), delivery ends, the producer is cancelled, and
/// this returns only after it has ended: no work outlives the scope.
func withLiveSubscription<R>(
    feed: LiveFeed,
    producer: @escaping @Sendable () async -> Void,
    isolation: isolated (any Actor)?,
    _ body: (ChatSubscription) async throws -> R
) async throws -> R {
    let subscription = ChatSubscription(feed: feed)
    return try await withThrowingTaskGroup(of: Void.self, returning: R.self, isolation: isolation) { group in
        group.addTask { await producer() }
        do {
            let result = try await body(subscription)
            subscription.end()
            group.cancelAll()
            return result
        } catch {
            subscription.end()
            group.cancelAll()
            throw error
        }
    }
}

/// A scope whose subscription has already failed with `error`; nothing runs beside it.
func withFailedSubscription<R>(
    _ error: ChatError, isolation: isolated (any Actor)?, _ body: (ChatSubscription) async throws -> R
) async throws -> R {
    let feed = LiveFeed(buffer: LiveBuffer(capacity: 1), cursor: LiveCursor())
    feed.buffer.finish(throwing: error)
    return try await withLiveSubscription(feed: feed, producer: {}, isolation: isolation, body)
}

/// Live events waiting for the screen, at most `capacity` of them.
///
/// When the screen falls further behind, the waiting events and the one that didn't fit are
/// dropped, and one `.resync` is delivered in their place as soon as it reads again, ahead of
/// anything queued since: it reloads, so nothing is lost silently, and memory stays bounded
/// however slowly it reads. `push` says when that happened, so the producer stops counting on
/// content the screen never got.
final class LiveBuffer: Sendable {
    private struct State {
        var queue: [ChatLiveEvent] = []
        var overflowed = false
        var waiter: CheckedContinuation<ChatLiveEvent?, any Error>?
        var end: Result<Void, any Error>?
        var cancelled = false
    }

    let capacity: Int
    private let state = Mutex(State())

    init(capacity: Int) {
        self.capacity = max(1, capacity)
    }

    var stream: AsyncThrowingStream<ChatLiveEvent, any Error> {
        AsyncThrowingStream { [self] in try await next() }
    }

    enum Push { case queued, dropped }

    /// Queues `event`, or drops it and everything waiting when the queue is full.
    @discardableResult
    func push(_ event: ChatLiveEvent) -> Push {
        let (waiter, outcome) = state.withLock { state -> (CheckedContinuation<ChatLiveEvent?, any Error>?, Push) in
            guard state.end == nil, !state.cancelled else { return (nil, .dropped) }
            if let waiter = state.waiter {
                state.waiter = nil
                return (waiter, .queued)
            }
            guard state.queue.count < capacity else {
                state.queue = []
                state.overflowed = true
                return (nil, .dropped)
            }
            state.queue.append(event)
            return (nil, .queued)
        }
        waiter?.resume(returning: event)
        return outcome
    }

    /// Ends delivery now: what is waiting is dropped, later pushes are dropped, and the reader
    /// (waiting or not) gets the end.
    func cancel() {
        let waiter = state.withLock { state in
            state.cancelled = true
            state.queue = []
            state.overflowed = false
            defer { state.waiter = nil }
            return state.waiter
        }
        waiter?.resume(returning: nil)
    }

    /// How many events wait, for tests.
    var waitingCount: Int { state.withLock(\.queue.count) }

    /// Ends the stream after what is waiting: cleanly, or with `error`.
    func finish(throwing error: (any Error)? = nil) {
        let waiter = state.withLock { state -> CheckedContinuation<ChatLiveEvent?, any Error>? in
            guard state.end == nil, !state.cancelled else { return nil }
            state.end = error.map { .failure($0) } ?? .success(())
            guard state.queue.isEmpty, !state.overflowed else { return nil }
            defer { state.waiter = nil }
            return state.waiter
        }
        if let waiter {
            if let error { waiter.resume(throwing: error) } else { waiter.resume(returning: nil) }
        }
    }

    private func next() async throws -> ChatLiveEvent? {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<ChatLiveEvent?, any Error>) in
                let ready = state.withLock { state -> Result<ChatLiveEvent?, any Error>? in
                    if state.cancelled { return .success(nil) }
                    if state.overflowed {
                        state.overflowed = false
                        return .success(.resync)
                    }
                    if !state.queue.isEmpty { return .success(state.queue.removeFirst()) }
                    switch state.end {
                    case .success: return .success(nil)
                    case .failure(let error):
                        state.end = .success(())
                        return .failure(error)
                    case nil:
                        state.waiter = continuation
                        return nil
                    }
                }
                if let ready { continuation.resume(with: ready) }
            }
        } onCancel: {
            let waiter = state.withLock { state in
                state.cancelled = true
                defer { state.waiter = nil }
                return state.waiter
            }
            waiter?.resume(returning: nil)
        }
    }
}

/// Gap detection for one subscription (contract: "subscribe, then fetch"). Never sent to the
/// server, which replays nothing.
///
/// From each `.connected` (or reload request) until the screen's `caughtUp(through:)`, message
/// frames pass through untouched and their `seq`s are noted; the screen merges them over the page
/// it loads. `caughtUp(through: n)` then checks that the noted frames above `n` follow on from it
/// without a hole, and sets the cursor to the last of them. After that, a message one above the
/// cursor moves it on, one at or below it replaces a message the screen has, and one further
/// above is a gap: the screen is asked to reload, and frames pass through again until it has.
final class LiveCursor: Sendable {
    private struct State {
        /// Nil while a reload is due: frames pass through.
        var caught: Int?
        var noted: [Int] = []
        var notedOverflow = false
    }

    private let noteCapacity: Int
    private let state = Mutex(State())

    init(noteCapacity: Int = FixedChoices.chatLiveBufferSize) {
        self.noteCapacity = max(1, noteCapacity)
    }

    var caught: Int? { state.withLock(\.caught) }

    enum Decision: Equatable {
        case deliver
        /// Deliver the message, after asking the screen to reload: something before it is missing.
        case gap
    }

    /// The socket (re)connected, or something may be missing: a reload is due.
    func reloadDue() {
        state.withLock { $0 = State() }
    }

    func accept(_ seq: Int) -> Decision {
        state.withLock { state in
            guard let caught = state.caught else {
                if state.noted.count < noteCapacity { state.noted.append(seq) } else { state.notedOverflow = true }
                return .deliver
            }
            if seq <= caught + 1 {
                state.caught = max(caught, seq)
                return .deliver
            }
            state = State(caught: nil, noted: [seq])
            return .gap
        }
    }

    /// The screen holds every message through `seq`. False when the frames that passed through
    /// meanwhile leave a hole above it: the screen must reload again.
    func caughtUp(through seq: Int) -> Bool {
        state.withLock { state in
            var cursor = max(min(max(0, seq), ChatWire.maxSeq), state.caught ?? 0)
            if state.notedOverflow {
                state = State()
                return false
            }
            for noted in state.noted where noted > cursor {
                guard noted == cursor + 1 else {
                    state = State()
                    return false
                }
                cursor = noted
            }
            state = State(caught: cursor)
            return true
        }
    }
}
