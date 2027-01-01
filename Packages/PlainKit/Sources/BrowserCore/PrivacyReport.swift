import Foundation

// The Privacy Report's values (docs/decisions.md, "Privacy Report"). A tracker is one rule domain
// ("doubleclick.net"), however many loads it made, counted only when an unconditional rule of
// Plain's lists blocked a load for certain (`TrackerJudging`).

/// A subresource load that failed in a page, as the page's script saw it: the address and the kind
/// of load (WebKit's rule names: "image", "script", "style-sheet", "media"), nil when it can't be
/// told.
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

/// Decides which failed loads Plain's rules blocked. A load it can't judge for certain is left out.
public protocol TrackerJudging: Sendable {
    /// `pageIsSecure`: the main document of `pageHost` was loaded over HTTPS.
    func trackers(in loads: [BlockedLoad], pageHost: String, pageIsSecure: Bool) async -> [BlockedTracker]
}

/// The trackers blocked on the page a tab shows, kept in memory for that page only.
public struct PageTrackers: Sendable, Equatable {
    /// The page's, as it reported them: the tab's address may already be the next page's. Nil with
    /// no trackers.
    public private(set) var pageHost: String?
    /// Each tracker's hosts the page asked.
    public private(set) var hosts: [String: Set<String>] = [:]

    public init() {}

    /// Rule domains, not loads.
    public var count: Int { hosts.count }

    public var sorted: [(tracker: String, hosts: [String])] {
        hosts.keys.sorted().map { ($0, hosts[$0, default: []].sorted()) }
    }

    /// Adds `blocked`; returns the trackers this page had not had before.
    @discardableResult
    public mutating func add(_ blocked: [BlockedTracker], onPageHost host: String) -> [String] {
        if !blocked.isEmpty { pageHost = host }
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

    public let trackerCount: Int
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

/// The report's day number: whole days since 1970 in the user's time zone, whatever calendar they
/// read dates in.
public enum PrivacyReportDay {
    public static func number(for date: Date, timeZone: TimeZone = .current) -> Int {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let epoch = calendar.date(from: DateComponents(year: 1970, month: 1, day: 1)) ?? Date(timeIntervalSince1970: 0)
        return calendar.dateComponents([.day], from: epoch, to: calendar.startOfDay(for: date)).day ?? 0
    }

    /// Today and the `FixedChoices.privacyReportDays - 1` days before it are kept.
    public static func firstKept(on date: Date, timeZone: TimeZone = .current) -> Int {
        number(for: date, timeZone: timeZone) - (FixedChoices.privacyReportDays - 1)
    }
}
