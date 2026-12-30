import BrowserCore
import Foundation
import PlainSQLite

// The columns follow the stored properties' declaration order, which existing files depend on. The goldens
// (Tests/StorageTests/Goldens/) pin what it writes.

extension HistoryVisit: RowIDRecord {
    package static let table = RecordTable(
        name: Schema.historyVisit,
        columns: ["id", "url", "title", "visitedAt", "kind"],
        primaryKey: ["id"],
        // Physical order (`PRAGMA table_xinfo`) minus the key; `RecordTableTests` checks it.
        updateColumns: ["url", "title", "visitedAt", "kind"]
    )

    package init(row: Row) throws {
        // Each stored property directly: no init logic runs on a stored row.
        id = try row.decodeIfPresent(Int64.self, at: 0)
        url = try row.decode(URL.self, at: 1)
        title = try row.decodeIfPresent(String.self, at: 2)
        visitedAt = try row.decode(Date.self, at: 3)
        kind = try row.decode(VisitKind.self, at: 4)
    }

    package func encode(into values: inout ContiguousArray<DatabaseValue>) {
        values.append(id.databaseValue)
        values.append(url.databaseValue)
        values.append(title.databaseValue)
        values.append(visitedAt.databaseValue)
        values.append(kind.databaseValue)
    }

    package mutating func didInsert(rowID: Int64) {
        id = rowID
    }
}

/// Stored as its raw value in `historyVisit.kind`.
extension VisitKind: DatabaseValueConvertible {}
