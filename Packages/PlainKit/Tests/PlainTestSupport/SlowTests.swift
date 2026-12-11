import Foundation

/// The one switch for slow tests: long sweeps, stress runs, big seeds, benchmarks and wall-clock
/// budgets. A plain `swift test` leaves them out (or runs a fixed small sample) so the agent loop
/// stays fast. Turn them on for a full run (the nightly and pre-release tiers are meant to; that
/// wiring belongs to the test scripts, not to this file):
///
///     PLAIN_SLOW_TESTS=1 swift test
///     TEST_RUNNER_PLAIN_SLOW_TESTS=1 xcodebuild test -scheme PlainKit-Package ...   (simulator)
///
/// Swift Testing: `@Test(.enabled(if: SlowTests.enabled, "slow; runs with PLAIN_SLOW_TESTS=1"))`.
/// XCTest: `try XCTSkipUnless(SlowTests.enabled, SlowTests.reason)`.
public enum SlowTests {
    public static let enabled = ProcessInfo.processInfo.environment["PLAIN_SLOW_TESTS"] == "1"
    public static let reason = "slow; runs with PLAIN_SLOW_TESTS=1"

    /// Every `n`th element by default, all of them when slow tests are on: a fixed, deterministic
    /// sample for sweeps whose full run is slow.
    public static func sample<T>(_ items: [T], every n: Int) -> [T] {
        guard !enabled, n > 1 else { return items }
        return items.enumerated().filter { $0.offset.isMultiple(of: n) }.map(\.element)
    }
}

/// CPU time of the calling thread. For budgets on synchronous work in the default run: unlike
/// wall time, it doesn't grow when a loaded test Mac preempts the thread.
public enum ThreadCPU {
    public static func now() -> Duration {
        .nanoseconds(Int64(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)))
    }

    /// The thread CPU time `body` took.
    public static func measure(_ body: () throws -> Void) rethrows -> Duration {
        let start = now()
        try body()
        return now() - start
    }
}
