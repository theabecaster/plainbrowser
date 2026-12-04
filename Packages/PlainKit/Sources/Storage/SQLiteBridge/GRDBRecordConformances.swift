import BrowserCore
import Foundation
import GRDB

// Step 1 only (docs/research/own-sqlite-design.md, section 9): the records' GRDB conformances,
// moved verbatim from their types' files, so code not yet ported keeps GRDB's records while the
// ported code uses the hand-written `StoredRecord` conformances in `Records/`. Both coexist: their
// methods take different `Database` types, and `didInsert` differs by label. Frozen: no lane edits
// this file. Close-out X deletes it.

extension HistoryVisit: FetchableRecord, MutablePersistableRecord {
    public static let databaseTableName = Schema.historyVisit

    public mutating func didInsert(_ inserted: InsertionSuccess) {
        id = inserted.rowID
    }
}

extension HistoryPlace: FetchableRecord, MutablePersistableRecord {
    static let databaseTableName = Schema.historyPlace

    mutating func didInsert(_ inserted: InsertionSuccess) {
        id = inserted.rowID
    }
}

/// Stored as its raw value in `historyVisit.kind`.
extension VisitKind: DatabaseValueConvertible {}

extension Favorite: FetchableRecord, MutablePersistableRecord {
    public static let databaseTableName = Schema.favorite

    public mutating func didInsert(_ inserted: InsertionSuccess) {
        id = inserted.rowID
    }
}

extension ReadingListItem: FetchableRecord, MutablePersistableRecord {
    public static let databaseTableName = Schema.readingListItem

    public mutating func didInsert(_ inserted: InsertionSuccess) {
        id = inserted.rowID
    }
}

extension TabRecord: FetchableRecord, PersistableRecord {
    public static let databaseTableName = Schema.tab
    /// Ids are text (`uuidString`), so SQL can name them. GRDB 7 only reads this function form; a
    /// `databaseUUIDEncodingStrategy` property is silently ignored and stores 16-byte blobs.
    public static func databaseUUIDEncodingStrategy(for column: String) -> DatabaseUUIDEncodingStrategy {
        .uppercaseString
    }
}

extension ProfileRecord: FetchableRecord, PersistableRecord {
    static let databaseTableName = Schema.profile
    static func databaseUUIDEncodingStrategy(for column: String) -> DatabaseUUIDEncodingStrategy {
        .uppercaseString
    }
}

extension TabWindowRecord: FetchableRecord, PersistableRecord {
    static let databaseTableName = Schema.tabWindow
    static func databaseUUIDEncodingStrategy(for column: String) -> DatabaseUUIDEncodingStrategy {
        .uppercaseString
    }
}

extension ClosedTabRecord: FetchableRecord, PersistableRecord {
    static let databaseTableName = Schema.closedTab
    static func databaseUUIDEncodingStrategy(for column: String) -> DatabaseUUIDEncodingStrategy {
        .uppercaseString
    }
}

extension Favicon: FetchableRecord, PersistableRecord {
    public static let databaseTableName = Schema.favicon
}

extension DownloadEntry: FetchableRecord, PersistableRecord {
    public static let databaseTableName = Schema.downloadEntry
    /// Ids are text, as the tabs' (`TabRecord`).
    public static func databaseUUIDEncodingStrategy(for column: String) -> DatabaseUUIDEncodingStrategy {
        .uppercaseString
    }
}
