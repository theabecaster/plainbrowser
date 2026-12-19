import Foundation

// A saved package's live status (docs/messages-api.md §16b): what Plain's server says about a
// code, decoded here, pure and synchronous, so the engine, the stores and the tests share one
// reading of the wire. The server's `tracking_url` is never kept: tracking always opens Plain's
// own carrier table (`PackageCarrier.trackingURL`, owner 2026-12-18).

/// What the server knows about one code.
public struct PackageStatus: Hashable, Sendable {
    public enum State: String, Hashable, Sendable, CaseIterable {
        /// Known, no carrier scan yet (label created, or just registered).
        case pending
        case inTransit = "in_transit"
        case outForDelivery = "out_for_delivery"
        /// Delivered, or ready at a pickup point. The app marks the package received.
        case delivered
        /// Failed attempt, returned, held, damaged, lost, customs.
        case exception
        /// The carrier has no record of the code (yet).
        case notFound = "not_found"
        /// A status a later server sends that this build doesn't know: shown as no word.
        case unknown
    }

    /// The carrier's newest event, in the carrier's words and language.
    public struct Event: Hashable, Sendable {
        public var text: String
        /// "City, Region, CC", when the carrier says.
        public var place: String?
        public var at: Date?

        public init(text: String, place: String? = nil, at: Date? = nil) {
            self.text = text
            self.place = place
            self.at = at
        }
    }

    /// When it should come: a day (the carrier's local date), a window, or both.
    public struct Estimate: Hashable, Sendable {
        /// `YYYY-MM-DD`, as the carrier gives it.
        public var date: String?
        public var from: Date?
        public var to: Date?

        public init(date: String? = nil, from: Date? = nil, to: Date? = nil) {
            self.date = date
            self.from = from
            self.to = to
        }

        /// The day as calendar parts (year, month, day), for a date in the device's calendar.
        public var day: DateComponents? {
            guard let date else { return nil }
            let parts = date.split(separator: "-").compactMap { Int($0) }
            guard parts.count == 3, (1...12).contains(parts[1]), (1...31).contains(parts[2]) else { return nil }
            return DateComponents(year: parts[0], month: parts[1], day: parts[2])
        }

        /// The expected day at the device's noon (a day, never an hour), else the window's start.
        public func expectedDate(in calendar: Calendar = .current) -> Date? {
            if var day { day.hour = 12; if let date = calendar.date(from: day) { return date } }
            return from
        }
    }

    /// The package's key (`PackageCodes.key`).
    public var key: String
    public var state: State
    /// The carrier's display name from the server, when it gave one.
    public var carrierName: String?
    public var lastEvent: Event?
    public var estimate: Estimate?
    /// When the status last changed, as far as the server saw.
    public var updatedAt: Date?
    /// When the server last asked the carrier.
    public var checkedAt: Date?
    /// Not asked again before this; `distantFuture` for a final status (delivered).
    public var refreshAfter: Date

    public init(
        key: String, state: State, carrierName: String? = nil, lastEvent: Event? = nil, estimate: Estimate? = nil, updatedAt: Date? = nil,
        checkedAt: Date? = nil, refreshAfter: Date
    ) {
        self.key = key
        self.state = state
        self.carrierName = carrierName
        self.lastEvent = lastEvent
        self.estimate = estimate
        self.updatedAt = updatedAt
        self.checkedAt = checkedAt
        self.refreshAfter = refreshAfter
    }

    /// Final: never asked again.
    public var isFinal: Bool { state == .delivered }
}

/// One code asked: its key and Plain's carrier id as a hint.
public struct PackageStatusRequest: Hashable, Sendable {
    public var code: String
    public var carrier: String?

    public init(code: String, carrier: String?) {
        self.code = code
        self.carrier = carrier
    }
}

/// One entry of the server's answer: a status, or why there is none now.
public enum PackageStatusAnswer: Hashable, Sendable {
    public enum Failure: Hashable, Sendable {
        /// The service's daily budget of new codes is spent: wait the given time.
        case quota
        /// The tracking service didn't answer: back off, doubling.
        case unavailable
    }

    case status(PackageStatus)
    case failure(key: String, Failure, retryAfter: TimeInterval?)

    public var key: String {
        switch self {
        case .status(let status): status.key
        case .failure(let key, _, _): key
        }
    }
}

/// A key's row in the device's cache: the last status, the failures since, and whether the
/// server is still owed a forget (sent when the package is received, deleted or pruned).
public struct PackageStatusRecord: Hashable, Sendable {
    public var key: String
    public var status: PackageStatus?
    /// Failed asks in a row (`unavailable`, `quota`, 429), for the doubling back-off.
    public var failures: Int
    /// Not asked again before this, after a failure.
    public var retryAfter: Date?
    public var forgetOwed: Bool

    public init(key: String, status: PackageStatus? = nil, failures: Int = 0, retryAfter: Date? = nil, forgetOwed: Bool = false) {
        self.key = key
        self.status = status
        self.failures = failures
        self.retryAfter = retryAfter
        self.forgetOwed = forgetOwed
    }
}

/// Reads `POST /v1/packages/status`'s answer (§16b).
public enum PackageStatusDecoder {
    public struct Malformed: Error {}

    /// The entries in order. `now`: when the answer came, from which `refresh_after_s` counts.
    /// An entry without a code is skipped; a missing optional member is nil.
    public static func decode(_ data: Data, now: Date) throws -> [PackageStatusAnswer] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let entries = root["packages"] as? [Any] else {
            throw Malformed()
        }
        return entries.compactMap { ($0 as? [String: Any]).flatMap { entry(from: $0, now: now) } }
    }

    static func entry(from json: [String: Any], now: Date) -> PackageStatusAnswer? {
        guard let key = string(json["code"]), !key.isEmpty else { return nil }
        if let error = string(json["error"]) {
            let retry = number(json["retry_after_s"]).flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
            return .failure(key: key, error == "quota" ? .quota : .unavailable, retryAfter: retry)
        }
        let state = string(json["status"]).flatMap(PackageStatus.State.init(rawValue:)).flatMap { $0 == .unknown ? nil : $0 } ?? .unknown
        var event: PackageStatus.Event?
        if let raw = json["last_event"] as? [String: Any] {
            let text = string(raw["text"]) ?? ""
            let place = string(raw["place"]).flatMap { $0.isEmpty ? nil : $0 }
            let at = date(raw["at"])
            if !text.isEmpty || place != nil || at != nil { event = .init(text: text, place: place, at: at) }
        }
        var estimate: PackageStatus.Estimate?
        if let raw = json["estimated_delivery"] as? [String: Any] {
            let made = PackageStatus.Estimate(date: string(raw["date"]).flatMap { $0.isEmpty ? nil : $0 }, from: date(raw["from"]), to: date(raw["to"]))
            if made.date != nil || made.from != nil || made.to != nil { estimate = made }
        }
        // 0 means never again (delivered); a missing or broken value waits the shortest server time.
        let refresh = number(json["refresh_after_s"]).flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
        let refreshAfter: Date =
            if state == .delivered || refresh == 0 { .distantFuture }
            else { now.addingTimeInterval(refresh ?? FixedChoices.packageStatusDefaultRefresh) }
        return .status(
            PackageStatus(
                key: key, state: state, carrierName: string(json["carrier_name"]).flatMap { $0.isEmpty ? nil : $0 }, lastEvent: event,
                estimate: estimate, updatedAt: date(json["updated_at"]), checkedAt: date(json["checked_at"]), refreshAfter: refreshAfter
            ))
    }

    private static func string(_ value: Any?) -> String? { value as? String }

    private static func number(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        return number.doubleValue
    }

    /// Unix milliseconds.
    private static func date(_ value: Any?) -> Date? {
        guard let ms = number(value), ms.isFinite, ms > 0 else { return nil }
        return Date(timeIntervalSince1970: ms / 1000)
    }
}

/// The request bodies (§16b).
public enum PackageStatusBody {
    public static func status(_ requests: [PackageStatusRequest]) -> Data {
        let packages: [[String: String]] = requests.map { request in
            var entry = ["code": request.code]
            if let carrier = request.carrier, !carrier.isEmpty { entry["carrier"] = carrier }
            return entry
        }
        return (try? JSONSerialization.data(withJSONObject: ["packages": packages], options: [.sortedKeys])) ?? Data()
    }

    public static func forget(_ keys: [String]) -> Data {
        (try? JSONSerialization.data(withJSONObject: ["codes": keys], options: [.sortedKeys])) ?? Data()
    }
}
