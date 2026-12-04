import BrowserCore
import Foundation
import PlainSQLite

// Plain's own record conformance (docs/research/own-sqlite-design.md, section 6): a fixed column
// list in encoding order (the stored properties' declaration order, which GRDB's Codable encoding
// used), decoding by index and generated SQL. The encoding oracle (Tests/StorageTests/Oracle/)
// proves it writes and reads what GRDB's conformance did. Frozen at F: a change needs the lead.

extension HistoryVisit: RowIDRecord {
    package static let table = RecordTable(
        name: Schema.historyVisit,
        columns: ["id", "url", "title", "visitedAt", "kind"],
        primaryKey: ["id"],
        // Physical order (`PRAGMA table_xinfo`) minus the key; `RecordTableTests` checks it.
        updateColumns: ["url", "title", "visitedAt", "kind"]
    )

    package init(row: Row) throws {
        // Each stored property directly, as the synthesized `Decodable` init did (no init logic,
        // such as `Favicon` lowercasing its host, runs on a stored row).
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
