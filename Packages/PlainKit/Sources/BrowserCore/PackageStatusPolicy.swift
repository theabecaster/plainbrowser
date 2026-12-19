import Foundation

/// When the app asks Plain's server about a saved package (docs/messages-api.md §16b, "The app's
/// refresh rule"): pure, so the rules are tested apart from the store and the network.
public enum PackageStatusPolicy {
    /// A saved package as the rules see it.
    public struct Package: Hashable, Sendable {
        public var key: String
        public var carrier: String?
        public var isReceived: Bool

        public init(key: String, carrier: String?, isReceived: Bool) {
            self.key = key
            self.carrier = carrier
            self.isReceived = isReceived
        }
    }

    /// A key the server takes: 6 to 40 uppercase ASCII letters and digits.
    public static func isAskable(_ key: String) -> Bool {
        (6...40).contains(key.utf8.count) && key.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) }
    }

    /// The saved packages to ask about now, in the list's order: open ones only (never received,
    /// never a final `delivered`), none whose last answer is younger than its `refresh_after_s`,
    /// none waiting out a failure, none owed a forget. Codes only in chats are never here: only
    /// saved packages are passed in.
    public static func due(_ packages: [Package], records: [String: PackageStatusRecord], now: Date) -> [Package] {
        var seen = Set<String>()
        return packages.filter { package in
            guard !package.isReceived, isAskable(package.key), seen.insert(package.key).inserted else { return false }
            guard let record = records[package.key] else { return true }
            if record.forgetOwed { return false }
            if let retry = record.retryAfter, retry > now { return false }
            if let status = record.status {
                if status.isFinal { return false }
                if status.refreshAfter > now { return false }
            }
            return true
        }
    }

    /// Requests of at most `FixedChoices.packageStatusBatch` codes, sent one after another.
    public static func batches<T>(_ items: [T], size: Int = FixedChoices.packageStatusBatch) -> [[T]] {
        guard size > 0 else { return [items] }
        return stride(from: 0, to: items.count, by: size).map { Array(items[$0..<min($0 + size, items.count)]) }
    }

    /// How long a key waits after its `failures`-th failure in a row (1 for the first).
    /// `unavailable`: the server's wait (at least `packageStatusFirstBackoff`), doubling with each
    /// failure, at most `packageStatusMaxBackoff`. `quota` and a 429: the server's wait as given
    /// (`quota` is the next UTC day, past the cap), the first back-off when it named none.
    public static func backoff(failures: Int, retryAfter: TimeInterval?, doubling: Bool) -> TimeInterval {
        let base = max(retryAfter ?? FixedChoices.packageStatusFirstBackoff, 0)
        guard doubling else { return base > 0 ? base : FixedChoices.packageStatusFirstBackoff }
        let first = max(base, FixedChoices.packageStatusFirstBackoff)
        let steps = min(max(failures - 1, 0), 30)
        return min(first * pow(2, Double(steps)), FixedChoices.packageStatusMaxBackoff)
    }
}

/// The dev server's made-up statuses (§16b, "Without an aggregator key"), computed on the device
/// for the Messages preview and the design fixtures: the status comes from the code's last
/// character: `0` pending; `1`, `2`, `3`, `9` in transit; `4` out for delivery; `5`, `6` delivered;
/// `7` exception; `8` not found; a letter counts as its place in the alphabet mod 10 (`A` = 1).
public enum PackageStatusFake {
    public static func state(for key: String) -> PackageStatus.State {
        guard let last = key.uppercased().unicodeScalars.last else { return .notFound }
        let digit: Int
        if (48...57).contains(last.value) {
            digit = Int(last.value - 48)
        } else if (65...90).contains(last.value) {
            digit = Int(last.value - 64) % 10
        } else {
            return .notFound
        }
        return switch digit {
        case 0: .pending
        case 4: .outForDelivery
        case 5, 6: .delivered
        case 7: .exception
        case 8: .notFound
        default: .inTransit
        }
    }

    /// A whole entry for `key` in `state` (the last-character rule's when nil), with an event, a
    /// place and an estimate that read like a carrier's.
    public static func status(for key: String, carrierName: String?, state: PackageStatus.State? = nil, now: Date) -> PackageStatus {
        let state = state ?? self.state(for: key)
        let hour: TimeInterval = 3600, day: TimeInterval = 86_400
        let event: PackageStatus.Event?
        var estimate: PackageStatus.Estimate?
        let refresh: TimeInterval
        func dayString(_ date: Date) -> String {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = TimeZone(identifier: "UTC") ?? .current
            let parts = calendar.dateComponents([.year, .month, .day], from: date)
            return String(format: "%04d-%02d-%02d", parts.year ?? 2026, parts.month ?? 1, parts.day ?? 1)
        }
        switch state {
        case .pending:
            event = .init(text: "Label created", place: nil, at: now.addingTimeInterval(-5 * hour))
            refresh = 1800
        case .inTransit:
            event = .init(text: "Departed facility", place: "Memphis, TN, US", at: now.addingTimeInterval(-3 * hour))
            estimate = .init(date: dayString(now.addingTimeInterval(2 * day)))
            refresh = 1800
        case .outForDelivery:
            event = .init(text: "Out for delivery", place: "Austin, TX, US", at: now.addingTimeInterval(-2 * hour))
            estimate = .init(date: dayString(now), from: now.addingTimeInterval(hour), to: now.addingTimeInterval(4 * hour))
            refresh = 600
        case .delivered:
            event = .init(text: "Delivered, front door", place: "Austin, TX, US", at: now.addingTimeInterval(-hour))
            refresh = 0
        case .exception:
            event = .init(text: "Delivery attempted: no access to the building", place: "Austin, TX, US", at: now.addingTimeInterval(-4 * hour))
            refresh = 3600
        case .notFound, .unknown:
            event = nil
            refresh = 1800
        }
        return PackageStatus(
            key: key, state: state, carrierName: state == .notFound ? nil : carrierName, lastEvent: event, estimate: estimate,
            updatedAt: event?.at, checkedAt: now, refreshAfter: refresh == 0 ? .distantFuture : now.addingTimeInterval(refresh)
        )
    }
}
