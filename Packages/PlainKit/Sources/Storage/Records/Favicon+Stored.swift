import Foundation
import PlainSQLite

// The columns follow the stored properties' declaration order, which existing files depend on. The
// goldens (Tests/StorageTests/Goldens/) pin what it writes.

extension Favicon: StoredRecord {
    package static let table = RecordTable(
        name: Schema.favicon,
        columns: ["host", "data", "updatedAt"],
        primaryKey: ["host"],
        // Physical order (`PRAGMA table_xinfo`) minus the key; `RecordTableTests` checks it.
        updateColumns: ["data", "updatedAt"]
    )

    package init(row: Row) throws {
        // Each stored property directly: no init logic (lowercasing the host) runs on a stored row.
        host = try row.decode(String.self, at: 0)
        data = try row.decode(Data.self, at: 1)
        updatedAt = try row.decode(Date.self, at: 2)
    }

    package func encode(into values: inout ContiguousArray<DatabaseValue>) {
        values.append(host.databaseValue)
        values.append(data.databaseValue)
        values.append(updatedAt.databaseValue)
    }
}
