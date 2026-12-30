import Foundation

/// The one switch for slow tests: long sweeps, stress runs, big seeds, benchmarks and wall-clock
/// budgets. A plain `swift test` leaves them out (or runs a fixed small sample). Turn them on with:
///     PLAIN_SLOW_TESTS=1 swift test
///     TEST_RUNNER_PLAIN_SLOW_TESTS=1 xcodebuild test -scheme PlainKit-Package ... (simulator)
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

/// CPU time of the calling thread: unlike wall time, it doesn't grow when a loaded test Mac
/// preempts the thread.
public enum ThreadCPU {
    public static func now() -> Duration {
        .nanoseconds(Int64(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)))
    }

    public static func measure(_ body: () throws -> Void) rethrows -> Duration {
        let start = now()
        try body()
        return now() - start
    }
}

/// The instructions the calling thread retired (`thread_selfcounts`; the simulator's processes run
/// on the Mac's kernel). For cost checks that must hold on a loaded Mac: CPU time of the same work
/// moves 2-3x there, the instruction count about 2% (docs/testing.md). Looked up at run time, not
/// linked: nil on a host without it.
public enum ThreadInstructions {
    private typealias SelfCounts = @convention(c) (Int32, UnsafeMutableRawPointer, Int) -> Int32
    nonisolated(unsafe) private static let selfCounts: SelfCounts? = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "thread_selfcounts")
        .map { unsafeBitCast($0, to: SelfCounts.self) }

    /// In millions; nil when the host does not count them.
    public static func now() -> Double? {
        guard let selfCounts else { return nil }
        var counts: (instructions: UInt64, cycles: UInt64) = (0, 0)
        let status = withUnsafeMutableBytes(of: &counts) { selfCounts(1, $0.baseAddress!, $0.count) }
        return status == 0 ? Double(counts.instructions) / 1e6 : nil
    }

    /// In millions; nil when the host does not count them.
    public static func measure<T>(_ body: () throws -> T) rethrows -> (value: T, instructions: Double?) {
        let start = now()
        let value = try body()
        guard let start, let end = now() else { return (value, nil) }
        return (value, end - start)
    }
}
