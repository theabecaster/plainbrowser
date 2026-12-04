import Foundation
import Synchronization
import Testing

/// Consumes an observation stream on its own task and lets a test wait, bounded, for a value.
/// A wait fails (instead of hanging) when the deadline passes, when the stream finishes first, or
/// when the test is cancelled. Each wait only sees values after the last match.
final class ObservedValues<Element: Sendable>: Sendable {
    private struct State {
        var values: [Element] = []
        var finished = false
        var cursor = 0
    }

    private final class Shared: Sendable {
        let state = Mutex(State())
    }

    private let shared = Shared()
    private let task: Task<Void, Never>

    init(_ stream: AsyncStream<Element>) {
        let shared = shared
        task = Task {
            for await value in stream { shared.state.withLock { $0.values.append(value) } }
            shared.state.withLock { $0.finished = true }
        }
    }

    deinit { task.cancel() }

    func cancel() { task.cancel() }

    enum Outcome: Equatable { case matched, timedOut, finished, cancelled }

    /// Waits up to `timeout` for a value after the cursor matching `predicate`; records an issue
    /// for every outcome but a match.
    @discardableResult
    func wait(
        _ what: String, timeout: Duration = .seconds(5), sourceLocation: SourceLocation = #_sourceLocation,
        until predicate: (Element) -> Bool
    ) async -> Element? {
        let (outcome, value) = await waitOutcome(timeout: timeout, until: predicate)
        if outcome != .matched {
            Issue.record("\(what): \(outcome)", sourceLocation: sourceLocation)
        }
        return value
    }

    func waitOutcome(timeout: Duration, until predicate: (Element) -> Bool) async -> (Outcome, Element?) {
        let deadline = ContinuousClock.now + timeout
        while true {
            let (match, finished): (Element?, Bool) = shared.state.withLock { state in
                while state.cursor < state.values.count {
                    let value = state.values[state.cursor]
                    state.cursor += 1
                    if predicate(value) { return (value, false) }
                }
                return (nil, state.finished)
            }
            if let match { return (.matched, match) }
            if finished { return (.finished, nil) }
            if ContinuousClock.now >= deadline { return (.timedOut, nil) }
            do { try await Task.sleep(for: .milliseconds(5)) } catch { return (.cancelled, nil) }
        }
    }
}
