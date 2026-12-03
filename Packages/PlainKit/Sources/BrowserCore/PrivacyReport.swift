import Foundation

// The Privacy Report's values (docs/decisions.md, "Privacy Report"). Plain counts a tracker only
// when its own rule lists blocked it for certain: a load the page tried whose address an
// unconditional rule blocks, seen failing in the page (`TrackerJudging`). A tracker is one rule
// domain ("doubleclick.net"), however many loads it made.

/// A subresource load that failed in a page, as the page's script saw it: the address WebKit
/// was asked for and the kind of load (WebKit's rule names: "image", "script", "style-sheet",
/// "media"), nil when it can't be told.
public struct BlockedLoad: Sendable, Hashable {
    public let url: String
    public let resourceType: String?

    public init(url: String, resourceType: String?) {
        self.url = url
        self.resourceType = resourceType
    }
}

/// A tracker Plain blocked: the rule domain that names it and the host the page asked.
public struct BlockedTracker: Sendable, Hashable {
    public let tracker: String
    public let host: String

    public init(tracker: String, host: String) {
        self.tracker = tracker
        self.host = host
    }
}

/// Decides which failed loads Plain's rules blocked for certain. Never more than WebKit blocked:
/// a load it can't judge for certain is left out.
public protocol TrackerJudging: Sendable {
    /// The trackers among `loads`, which the main document of `pageHost` made (`pageIsSecure`:
    /// it was loaded over HTTPS).
    func trackers(in loads: [BlockedLoad], pageHost: String, pageIsSecure: Bool) async -> [BlockedTracker]
}

/// The trackers blocked on the page a tab shows, kept in memory for that page only.
public struct PageTrackers: Sendable, Equatable {
    /// Each tracker's hosts the page asked.
    public private(set) var hosts: [String: Set<String>] = [:]

    public init() {}

    /// How many trackers: rule domains, not loads.
    public var count: Int { hosts.count }

    /// The trackers by name.
    public var sorted: [(tracker: String, hosts: [String])] {
        hosts.keys.sorted().map { ($0, hosts[$0, default: []].sorted()) }
    }

    /// Adds `blocked`; returns the trackers this page had not had before.
    @discardableResult
    public mutating func add(_ blocked: [BlockedTracker]) -> [String] {
        var new: [String] = []
        for item in blocked {
            if hosts[item.tracker] == nil { new.append(item.tracker) }
            hosts[item.tracker, default: []].insert(item.host)
        }
        return new
    }
}

/// The last `FixedChoices.privacyReportDays` days of one profile's report.
public struct PrivacyReportSummary: Sendable, Equatable {
    public struct Entry: Sendable, Equatable, Identifiable {
        public let name: String
        /// For a tracker, the sites it was blocked on; for a site, the trackers blocked there.
        public let count: Int
        public var id: String { name }

        public init(name: String, count: Int) {
            self.name = name
            self.count = count
        }
    }

    /// Distinct trackers blocked.
    public let trackerCount: Int
    /// Distinct sites they were blocked on.
    public let siteCount: Int
    /// Most sites first, then by name.
    public let trackers: [Entry]
    /// Most trackers first, then by name.
    public let sites: [Entry]

    public init(trackerCount: Int, siteCount: Int, trackers: [Entry], sites: [Entry]) {
        self.trackerCount = trackerCount
        self.siteCount = siteCount
        self.trackers = trackers
        self.sites = sites
    }

    public static let empty = PrivacyReportSummary(trackerCount: 0, siteCount: 0, trackers: [], sites: [])

    public var isEmpty: Bool { trackerCount == 0 }
}

/// The name the report gives a site: its host without "www.", as the pill shows it.
public enum PrivacyReportSite {
    public static func name(forHost host: String) -> String {
        let host = host.lowercased()
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }
}

/// The report's day number: whole days since 1970 in the user's calendar, so "30 days" means
/// calendar days where the user lives.
public enum PrivacyReportDay {
    public static func number(for date: Date, calendar: Calendar = .current) -> Int {
        let start = calendar.startOfDay(for: date)
        let components = calendar.dateComponents([.year, .month, .day], from: start)
        let utc = Calendar(identifier: .gregorian).date(from: DateComponents(
            timeZone: TimeZone(identifier: "UTC"), year: components.year, month: components.month, day: components.day
        )) ?? start
        return Int((utc.timeIntervalSince1970 / 86_400).rounded(.down))
    }

    /// The first day the report keeps on `date`: today and the `FixedChoices.privacyReportDays - 1`
    /// days before it.
    public static func firstKept(on date: Date, calendar: Calendar = .current) -> Int {
        number(for: date, calendar: calendar) - (FixedChoices.privacyReportDays - 1)
    }
}
