import Darwin
import Foundation
import MessagesCore

/// Server time on this phone, for countdowns (docs/research/chat-timer-plan.md §14 G2): every
/// response's `Date` header is a sample on the continuous clock (`ServerClock`). One per process;
/// the app, the NSE and the Share extension each learn their own.
///
/// L2 effects (lead ruling 2026-12-13 #4) read `sampledNowMs(wallMs:)` and
/// `serverMinusWallMs(wallMs:)`, which return `nil` before the first server sample in the current
/// boot session (no wall-clock fallback), enforce a monotonic high-water mark within one boot
/// session, and reset automatically when the boot session changes.
public final class ServerTime: @unchecked Sendable {
    private struct SampleState {
        var serverMs: UInt64
        var continuousNs: UInt64
        var boot: Int64
    }

    public static let shared = ServerTime()

    private let lock = NSLock()
    private let continuousSource: @Sendable () -> UInt64
    private let bootSource: @Sendable () -> Int64
    private var clock = ServerClock()
    private var sample: SampleState?
    private var highWaterMarkMs: UInt64 = 0
    private var highWaterBoot: Int64?
    private var onSampleHandler: (@Sendable () -> Void)?
    private var sampleObservers: [UUID: @Sendable () -> Void] = [:]

    /// The continuous clock, ns: it runs through sleep and never jumps with the wall clock.
    public static var continuousNs: UInt64 { clock_gettime_nsec_np(CLOCK_MONOTONIC) }

    /// Kernel boot time in whole seconds (`sysctl kern.boottime`), constant across process crashes
    /// within one OS boot and changing on reboot.
    public static let kernelBootSession: Int64 = {
        var tv = timeval()
        var size = MemoryLayout<timeval>.size
        var mib: [Int32] = [CTL_KERN, KERN_BOOTTIME]
        guard sysctl(&mib, 2, &tv, &size, nil, 0) == 0 else { return 0 }
        return Int64(max(0, tv.tv_sec))
    }()

    /// Legacy boot session helper as unsigned seconds.
    static let boot: UInt64 = UInt64(max(0, kernelBootSession))

    public init(
        continuousNs: @escaping @Sendable () -> UInt64 = { ServerTime.continuousNs },
        bootSession: @escaping @Sendable () -> Int64 = { ServerTime.kernelBootSession }
    ) {
        self.continuousSource = continuousNs
        self.bootSource = bootSession
    }

    /// Current OS boot session identifier (whole seconds from `kern.boottime`, or test source).
    public var bootSession: Int64 { bootSource() }

    /// Invoked outside the internal lock whenever a valid server time sample is observed.
    /// Register off the main thread (e.g. via `CountdownEffectsRunner.observeServerTime(_:)`)
    /// so the main actor never acquires `ServerTime`'s lock.
    public var onSample: (@Sendable () -> Void)? {
        get { lock.withLock { onSampleHandler } }
        set { lock.withLock { onSampleHandler = newValue } }
    }

    /// Registers an additional sample observer invoked outside `ServerTime`'s lock whenever a
    /// valid server time sample is observed. Register off the main thread so the main actor never
    /// acquires `ServerTime`'s lock.
    @discardableResult
    public func addSampleObserver(_ handler: @escaping @Sendable () -> Void) -> UUID {
        let id = UUID()
        lock.withLock { sampleObservers[id] = handler }
        return id
    }

    /// Removes a sample observer previously registered via `addSampleObserver(_:)`.
    public func removeSampleObserver(_ id: UUID) {
        lock.withLock { _ = sampleObservers.removeValue(forKey: id) }
    }

    /// Takes the server's `Date` header of a response, if it has one.
    public func observe(_ response: HTTPURLResponse) {
        guard let value = response.value(forHTTPHeaderField: "Date"),
              let ms = ServerClock.parseDateHeader(value)
        else { return }
        observe(serverMs: ms)
    }

    /// Records a server timestamp sample in milliseconds against the current continuous clock and
    /// boot session.
    public func observe(serverMs: UInt64) {
        let nowNs = continuousSource()
        let boot = bootSource()
        let (callback, observers): ((@Sendable () -> Void)?, [@Sendable () -> Void]) = lock.withLock {
            clock.observe(ServerClock.Sample(serverMs: serverMs, continuousNs: nowNs, boot: UInt64(max(0, boot))))
            if highWaterBoot != boot {
                sample = nil
                highWaterMarkMs = 0
                highWaterBoot = boot
            }
            if let existing = sample, existing.boot == boot {
                if nowNs >= existing.continuousNs {
                    sample = SampleState(serverMs: serverMs, continuousNs: nowNs, boot: boot)
                }
            } else {
                sample = SampleState(serverMs: serverMs, continuousNs: nowNs, boot: boot)
            }
            if serverMs > highWaterMarkMs {
                highWaterMarkMs = serverMs
            }
            return (onSampleHandler, Array(sampleObservers.values))
        }
        callback?()
        for observer in observers {
            observer()
        }
    }

    /// Monotonic server time in milliseconds for the current boot session, or `nil` before the
    /// first server sample in this boot session (lead ruling 2026-12-13 #4: no wall-clock fallback).
    /// Resets when `bootSession` changes.
    public func sampledNowMs(wallMs: UInt64 = 0) -> UInt64? {
        _ = wallMs
        let nowNs = continuousSource()
        let boot = bootSource()
        return lock.withLock {
            if highWaterBoot != boot {
                sample = nil
                highWaterMarkMs = 0
                highWaterBoot = boot
                return nil
            }
            guard let sample, sample.boot == boot else { return nil }
            let deltaMs = nowNs >= sample.continuousNs ? (nowNs - sample.continuousNs) / 1_000_000 : 0
            let (sum, overflow) = sample.serverMs.addingReportingOverflow(deltaMs)
            let candidate = overflow ? UInt64.max : sum
            if candidate > highWaterMarkMs {
                highWaterMarkMs = candidate
            }
            return highWaterMarkMs
        }
    }

    /// `sampledNowMs(wallMs:) - wallMs` in milliseconds, or `nil` before the first server sample
    /// in this boot session.
    public func serverMinusWallMs(wallMs: UInt64) -> Int64? {
        guard let serverNow = sampledNowMs(wallMs: wallMs) else { return nil }
        return Int64(clamping: serverNow) &- Int64(clamping: wallMs)
    }

    /// Legacy server now, ms; falls back to `wallMs` until a sample from this boot came (removed
    /// with the old planner in D2).
    public func now(wallMs: UInt64) -> UInt64 {
        let nowNs = continuousSource()
        let boot = UInt64(max(0, bootSource()))
        let c = lock.withLock { clock }
        return c.now(continuousNs: nowNs, boot: boot, wallMs: wallMs)
    }

    /// Legacy server instant conversion onto this phone's wall clock (removed with old planner in D2).
    public func wallTime(ofServer serverMs: UInt64, wallMs: UInt64) -> UInt64 {
        let nowNs = continuousSource()
        let boot = UInt64(max(0, bootSource()))
        let c = lock.withLock { clock }
        return c.wallTime(ofServer: serverMs, continuousNs: nowNs, boot: boot, wallMs: wallMs)
    }

    /// Tests: forget every sample and high-water mark.
    func reset() {
        lock.withLock {
            clock = ServerClock()
            sample = nil
            highWaterMarkMs = 0
            highWaterBoot = nil
            onSampleHandler = nil
        }
    }
}

/// Production `CountdownClockLike` adapter over `ServerTime` (§14 G2, lead ruling 2026-12-13 #4).
public final class SystemCountdownClock: CountdownClockLike, Sendable {
    private let serverTime: ServerTime
    private let wallNow: @Sendable () -> UInt64

    public init(
        serverTime: ServerTime = .shared,
        wallNow: @escaping @Sendable () -> UInt64 = {
            UInt64(max(0, (Date().timeIntervalSince1970 * 1_000.0).rounded()))
        }
    ) {
        self.serverTime = serverTime
        self.wallNow = wallNow
    }

    public var bootSession: Int64 { serverTime.bootSession }

    public func wallNowMs() -> UInt64 { wallNow() }

    public func sampledServerNowMs() -> UInt64? {
        serverTime.sampledNowMs(wallMs: wallNow())
    }

    public func serverMinusWallMs() -> Int64? {
        serverTime.serverMinusWallMs(wallMs: wallNow())
    }
}
