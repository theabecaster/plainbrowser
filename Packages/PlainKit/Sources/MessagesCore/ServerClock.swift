import Foundation

/// Server time on this phone (docs/research/chat-timer-plan.md §14 G2): one sample of the server's
/// clock, taken from a response's `Date` header, anchored to the continuous clock (which runs
/// through sleep and never jumps when someone changes the time). Server now is the sample plus the
/// continuous time since. A sample from another boot session means nothing (the continuous clock
/// starts again at boot): until a new one comes, the wall clock.
public struct ServerClock: Equatable, Sendable {
    public struct Sample: Equatable, Sendable {
        /// The server's time, ms.
        public let serverMs: UInt64
        /// The continuous clock when the sample was taken, ns.
        public let continuousNs: UInt64
        /// The boot session it belongs to.
        public let boot: UInt64

        public init(serverMs: UInt64, continuousNs: UInt64, boot: UInt64) {
            self.serverMs = serverMs
            self.continuousNs = continuousNs
            self.boot = boot
        }
    }

    public private(set) var sample: Sample?

    public init(sample: Sample? = nil) { self.sample = sample }

    /// Keeps `new` if it is the first, from a newer boot, or taken later on the continuous clock
    /// (a slow response that started earlier never replaces a fresher sample).
    public mutating func observe(_ new: Sample) {
        guard let old = sample, old.boot == new.boot else {
            sample = new
            return
        }
        if new.continuousNs > old.continuousNs { sample = new }
    }

    /// Server now, ms.
    public func now(continuousNs: UInt64, boot: UInt64, wallMs: UInt64) -> UInt64 {
        guard let sample, sample.boot == boot, continuousNs >= sample.continuousNs else { return wallMs }
        return sample.serverMs + (continuousNs - sample.continuousNs) / 1_000_000
    }

    /// The server's instant `serverMs` on this phone's wall clock (for a Live Activity's end, which
    /// the system counts against the wall clock).
    public func wallTime(ofServer serverMs: UInt64, continuousNs: UInt64, boot: UInt64, wallMs: UInt64) -> UInt64 {
        let server = now(continuousNs: continuousNs, boot: boot, wallMs: wallMs)
        return serverMs >= server ? wallMs + (serverMs - server) : wallMs - min(wallMs, server - serverMs)
    }

    @available(iOS 26, macOS 26, *)
    private static let httpDateFormat = Date.HTTPFormatStyle()

    /// A `Date` header (RFC 9110 §5.6.7 IMF-fixdate, "Wed, 09 Dec 2026 21:43:37 GMT"), ms.
    public static func parseDateHeader(_ value: String) -> UInt64? {
        if #available(iOS 26, macOS 26, *) {
            guard let date = try? Self.httpDateFormat.parse(value) else { return nil }
            let seconds = date.timeIntervalSince1970
            guard seconds > 0 else { return nil }
            return UInt64(seconds * 1_000)
        } else {
            // macOS before 26 only (never on iOS): a nil sample only skips countdown server time.
            return nil
        }
    }
}
