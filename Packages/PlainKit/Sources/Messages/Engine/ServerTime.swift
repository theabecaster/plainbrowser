import Darwin
import Foundation
import MessagesCore

/// Server time on this phone, for countdowns (docs/research/chat-timer-plan.md §14 G2): every
/// response's `Date` header is a sample on the continuous clock (`ServerClock`). One per process;
/// the app, the NSE and the Share extension each learn their own.
public final class ServerTime: @unchecked Sendable {
    public static let shared = ServerTime()

    private let lock = NSLock()
    private var clock = ServerClock()

    /// The continuous clock, ns: it runs through sleep and never jumps with the wall clock.
    static var continuousNs: UInt64 { clock_gettime_nsec_np(CLOCK_MONOTONIC) }

    /// This boot session: the kernel's boot time, seconds.
    static let boot: UInt64 = {
        var tv = timeval()
        var size = MemoryLayout<timeval>.size
        var mib: [Int32] = [CTL_KERN, KERN_BOOTTIME]
        guard sysctl(&mib, 2, &tv, &size, nil, 0) == 0 else { return 0 }
        return UInt64(max(0, tv.tv_sec))
    }()

    /// Takes the server's `Date` header of a response, if it has one.
    public func observe(_ response: HTTPURLResponse) {
        guard let value = response.value(forHTTPHeaderField: "Date"), let ms = ServerClock.parseDateHeader(value) else { return }
        let sample = ServerClock.Sample(serverMs: ms, continuousNs: Self.continuousNs, boot: Self.boot)
        lock.withLock { clock.observe(sample) }
    }

    /// Server now, ms; the wall clock `wallMs` until a sample from this boot came.
    public func now(wallMs: UInt64) -> UInt64 {
        let c = lock.withLock { clock }
        return c.now(continuousNs: Self.continuousNs, boot: Self.boot, wallMs: wallMs)
    }

    /// A server instant on this phone's wall clock.
    public func wallTime(ofServer serverMs: UInt64, wallMs: UInt64) -> UInt64 {
        let c = lock.withLock { clock }
        return c.wallTime(ofServer: serverMs, continuousNs: Self.continuousNs, boot: Self.boot, wallMs: wallMs)
    }

    /// Tests: forget every sample.
    func reset() { lock.withLock { clock = ServerClock() } }
}
