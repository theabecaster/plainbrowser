import Foundation
import GRDB

// The encoding oracle (docs/research/grdb-removal.md, step 1): frozen, test-only copies of the 10
// records as GRDB stored them on 2026-12-04 (GRDB 7.12): the same stored properties in the same
// order (so the same Codable keys), the same table names, UUID strategies and `didInsert`. They
// never follow a change to the app's records: the oracle tests compare the hand-written
// `StoredRecord` conformances against these. Frozen: no lane edits this file. Step 3 deletes it
// with GRDB.

/// `VisitKind` as GRDB stored it: its `Int` raw value (`link` 0, `typed` 1).
enum OracleVisitKind: Int, Codable, DatabaseValueConvertible {
    case link = 0
    case typed = 1
}

struct OracleHistoryVisit: Codable, FetchableRecord, MutablePersistableRecord {
    static let databaseTableName = "historyVisit"
    var id: Int64?
    var url: URL
    var title: String?
    var visitedAt: Date
    var kind: OracleVisitKind

    mutating func didInsert(_ inserted: InsertionSuccess) {
        id = inserted.rowID
    }
}

struct OracleHistoryPlace: Codable, FetchableRecord, MutablePersistableRecord {
    static let databaseTableName = "historyPlace"
    var id: Int64?
    var url: URL
    var address: String
    var title: String?
    var visitCount: Int
    var lastVisitedAt: Date
    var frecency: Double

    mutating func didInsert(_ inserted: InsertionSuccess) {
        id = inserted.rowID
    }
}

struct OracleFavorite: Codable, FetchableRecord, MutablePersistableRecord {
    static let databaseTableName = "favorite"
    var id: Int64?
    var url: URL
    var title: String?
    var position: Int

    mutating func didInsert(_ inserted: InsertionSuccess) {
        id = inserted.rowID
    }
}

struct OracleReadingListItem: Codable, FetchableRecord, MutablePersistableRecord {
    static let databaseTableName = "readingListItem"
    var id: Int64?
    var url: URL
    var address: String
    var title: String?
    var siteName: String?
    var excerpt: String?
    var addedAt: Date
    var readAt: Date?
    var copyLength: Int?

    mutating func didInsert(_ inserted: InsertionSuccess) {
        id = inserted.rowID
    }
}

struct OracleClosedTabRecord: Codable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "closedTab"
    static func databaseUUIDEncodingStrategy(for column: String) -> DatabaseUUIDEncodingStrategy {
        .uppercaseString
    }

    var rowID: Int64?
    var batchID: UUID
    var tabPosition: Int
    var closedAt: Date
    var id: UUID
    var windowID: UUID
    var windowIndex: Int
    var previousTabID: UUID?
    var pane: Int?
    var wasFocused: Bool
    var splitID: UUID?
    var splitSide: Int?
    var splitFocused: Bool
    var url: URL?
    var title: String?
    var openerID: UUID?
    var isPinned: Bool
    var createdAt: Date
    var lastActiveAt: Date
    var thumbnailFile: String?
    var thumbnailRevision: Int?
    var profileID: UUID
}

struct OracleTabRecord: Codable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "tab"
    static func databaseUUIDEncodingStrategy(for column: String) -> DatabaseUUIDEncodingStrategy {
        .uppercaseString
    }

    var id: UUID
    var url: URL?
    var title: String?
    var position: Int
    var lastActiveAt: Date
    var isArchived: Bool
    var archivedAt: Date?
    var windowID: UUID?
    var openerID: UUID?
    var isPinned: Bool
    var createdAt: Date?
    var thumbnailFile: String?
    var thumbnailRevision: Int?
    var profileID: UUID
}

struct OracleProfileRecord: Codable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "profile"
    static func databaseUUIDEncodingStrategy(for column: String) -> DatabaseUUIDEncodingStrategy {
        .uppercaseString
    }

    var id: UUID
    var name: String
    var position: Int
}

struct OracleTabWindowRecord: Codable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "tabWindow"
    static func databaseUUIDEncodingStrategy(for column: String) -> DatabaseUUIDEncodingStrategy {
        .uppercaseString
    }

    var id: UUID
    var position: Int
    var panes: String
    var focusedPane: Int
    var profileID: UUID
    var splits: String
}

struct OracleFavicon: Codable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "favicon"
    var host: String
    var data: Data
    var updatedAt: Date
}

struct OracleDownloadEntry: Codable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "downloadEntry"
    static func databaseUUIDEncodingStrategy(for column: String) -> DatabaseUUIDEncodingStrategy {
        .uppercaseString
    }

    var id: UUID
    var fileName: String
    var sourceURL: URL?
    var bytes: Int64
    var finishedAt: Date
}
