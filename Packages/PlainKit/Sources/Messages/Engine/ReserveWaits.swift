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
        /// The server failed (a 5xx). Nil for a limit, and in what an older Plain stored.
        var isFailure: Bool?
    }

    private(set) var waits: [Wait] = []

    mutating func add(until: UInt64, bytes: Int, now: UInt64, isFailure: Bool = false) {
        waits = running(at: now).filter { $0.until > until || $0.bytes < bytes }
        waits.append(Wait(until: until, bytes: bytes, isFailure: isFailure ? true : nil))
    }

    func until(bytes: Int, now: UInt64) -> UInt64? {
        running(at: now).filter { $0.bytes <= bytes }.map(\.until).max()
    }

    /// When the waits for a server that failed end.
    func failureEnds(now: UInt64) -> [UInt64] { running(at: now).filter { $0.isFailure == true }.map(\.until) }

    private func running(at now: UInt64) -> [Wait] {
        waits.filter { $0.until > now && $0.until <= Self.furthest(from: now) }
    }

    /// The furthest an upload can be asked to wait, by the server or by its ladder. A time past it was
    /// stored before this device's clock went back.
    static func furthest(from now: UInt64) -> UInt64 {
        now + UInt64((FixedChoices.messagesRetryAfterRange.upperBound + FixedChoices.messagesTransferServerSpread) * 1000)
    }
}
