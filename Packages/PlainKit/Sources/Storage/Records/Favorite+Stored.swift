import Foundation
import PlainSQLite

// The columns follow the stored properties' declaration order, which existing files depend on. The goldens
// (Tests/StorageTests/Goldens/) pin what it writes.

extension Favorite: RowIDRecord {
    package static let table = RecordTable(
        name: Schema.favorite,
        columns: ["id", "url", "title", "position"],
        primaryKey: ["id"],
        // Physical order (`PRAGMA table_xinfo`) minus the key; `RecordTableTests` checks it.
        updateColumns: ["url", "title", "position"]
    )

    package init(row: Row) throws {
        // Each stored property directly: no init logic runs on a stored row.
        id = try row.decodeIfPresent(Int64.self, at: 0)
        url = try row.decode(URL.self, at: 1)
        title = try row.decodeIfPresent(String.self, at: 2)
        position = try row.decode(Int.self, at: 3)
    }

    package func encode(into values: inout ContiguousArray<DatabaseValue>) {
        values.append(id.databaseValue)
        values.append(url.databaseValue)
        values.append(title.databaseValue)
        values.append(position.databaseValue)
    }

    package mutating func didInsert(rowID: Int64) {
        id = rowID
    }
}
