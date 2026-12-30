import Foundation
import Synchronization

/// Collects an async sequence's values on its own task. Every wait is bounded.
public final class StreamCollector<Element: Sendable>: Sendable {
    private final class State: Sendable {
        let values = Mutex<[Element]>([])
        let failure = Mutex<(any Error)?>(nil)
        let finished = Mutex(false)
    }

    private let state = State()
    private let task: Task<Void, Never>

    public init<S: AsyncSequence & Sendable>(_ sequence: S) where S.Element == Element {
        let state = state
        task = Task {
            do {
                for try await value in sequence { state.values.withLock { $0.append(value) } }
            } catch {
                state.failure.withLock { $0 = error }
            }
            state.finished.withLock { $0 = true }
        }
    }

    deinit { task.cancel() }

    public var snapshot: [Element] { state.values.withLock { $0 } }
    public var all: [Element] { snapshot }
    public var error: (any Error)? { state.failure.withLock { $0 } }
    public var isFinished: Bool { state.finished.withLock { $0 } }

    public func cancel() { task.cancel() }

    /// Waits up to `timeout` seconds. Returns the values.
    @discardableResult
    public func wait(timeout: Double = 5, until condition: ([Element]) -> Bool) async throws -> [Element] {
        let deadline = ContinuousClock.now + .milliseconds(Int(timeout * 1_000))
        while !condition(snapshot), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        return snapshot
    }

    public func has(_ count: Int, timeout: Duration = .seconds(5)) async -> Bool {
        await poll(timeout) { self.snapshot.count >= count }
    }

    public func ended(timeout: Duration = .seconds(5)) async -> Bool {
        await poll(timeout) { self.isFinished }
    }

    private func poll(_ timeout: Duration, _ done: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while !done() {
            if ContinuousClock.now >= deadline { return false }
            // A cancelled waiter stops at once instead of polling out its deadline.
            do { try await Task.sleep(for: .milliseconds(5)) } catch { return done() }
        }
        return true
    }
}
