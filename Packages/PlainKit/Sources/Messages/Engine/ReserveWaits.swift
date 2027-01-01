import BrowserCore
import Foundation

/// How long the server wants no reserve of a photo or file from this account (`Retry-After`). A
/// reconnect, a tap on Retry and a relaunch leave it as it is.
struct ReserveWaits: Codable, Equatable, Sendable {
    struct Wait: Codable, Equatable, Sendable {
        let until: UInt64
        /// The smallest object it holds. A full quota refuses by size, so a smaller one may still fit;
        /// 0 holds every request of an upload.
        let bytes: Int
    }

    private(set) var waits: [Wait] = []

    mutating func add(until: UInt64, bytes: Int, now: UInt64) {
        waits = running(at: now).filter { $0.until > until || $0.bytes < bytes }
        waits.append(Wait(until: until, bytes: bytes))
    }

    func until(bytes: Int, now: UInt64) -> UInt64? {
        running(at: now).filter { $0.bytes <= bytes }.map(\.until).max()
    }

    private func running(at now: UInt64) -> [Wait] {
        waits.filter { $0.until > now && $0.until <= Self.furthest(from: now) }
    }

    /// The furthest an upload can be asked to wait, by the server or by its ladder. A time past it was
    /// stored before this device's clock went back.
    static func furthest(from now: UInt64) -> UInt64 {
        now + UInt64(max(FixedChoices.messagesRetryAfterRange.upperBound, FixedChoices.messagesTransferRetries.max() ?? 0) * 1000)
    }
}
