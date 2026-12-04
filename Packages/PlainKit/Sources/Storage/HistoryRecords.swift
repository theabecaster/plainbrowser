import BrowserCore
import Foundation
import PlainSQLite

// The history records and the visit recording that migration v2 runs (lane M of
// docs/research/own-sqlite-design.md). Moved verbatim from History.swift.

/// One page load the user saw.
public struct HistoryVisit: Hashable, Sendable, Codable {
    public var id: Int64?
    public var url: URL
    public var title: String?
    public var visitedAt: Date
    /// How the user reached the page; typed visits weigh more in frecency.
    public var kind: VisitKind

    public init(url: URL, title: String?, visitedAt: Date, kind: VisitKind = .link) {
        self.url = url
        self.title = title
        self.visitedAt = visitedAt
        self.kind = kind
    }
}

/// One row per address: the aggregate the address bar ranks and searches.
struct HistoryPlace: Codable {
    var id: Int64?
    var url: URL
    var address: String
    var title: String?
    var visitCount: Int
    var lastVisitedAt: Date
    var frecency: Double

    /// The place for one URL. The explicit columns read the same on every era's table (migration
    /// v2 runs `recordVisit` before v12 adds `searchOrder`).
    static let placeByURL = "SELECT \(table.projection) FROM \(table.name.quotedDatabaseIdentifier) WHERE \"url\" = ?"

    /// Adds one visit to the place for `url`, creating it on first visit. `weight` is the
    /// visit's `VisitKind.weight`.
    static func recordVisit(url: URL, title: String?, at date: Date, weight: Double = 1, in db: Database) throws {
        let title = title.flatMap { $0.isEmpty ? nil : $0 }
        if var place = try HistoryPlace.fetchOne(db, sql: placeByURL, arguments: [url]) {
            place.visitCount += 1
            place.lastVisitedAt = max(place.lastVisitedAt, date)
            place.frecency = Frecency.adding(visitAt: date, weight: weight, to: place.frecency)
            if let title { place.title = title }
            try place.update(db)
        } else {
            var place = HistoryPlace(
                url: url, address: searchableAddress(url), title: title, visitCount: 1,
                lastVisitedAt: date, frecency: Frecency.adding(visitAt: date, weight: weight, to: nil)
            )
            try place.insert(db)
        }
    }
}
