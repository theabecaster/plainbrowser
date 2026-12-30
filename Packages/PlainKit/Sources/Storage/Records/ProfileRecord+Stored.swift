import Foundation
import PlainSQLite

// The columns follow the stored properties' declaration order, which existing files depend on. The
// goldens (Tests/StorageTests/Goldens/) pin what it writes.

extension ProfileRecord: StoredRecord {
    package static let table = RecordTable(
        name: Schema.profile,
        columns: ["id", "name", "position"],
        primaryKey: ["id"],
        // Physical order (`PRAGMA table_xinfo`) minus the key; `RecordTableTests` checks it.
        updateColumns: ["name", "position"]
    )

    package init(row: Row) throws {
        // Each stored property directly: no init logic runs on a stored row.
        id = try row.decode(UUID.self, at: 0)
        name = try row.decode(String.self, at: 1)
        position = try row.decode(Int.self, at: 2)
    }

    package func encode(into values: inout ContiguousArray<DatabaseValue>) {
        values.append(.text(id.uuidString))
        values.append(name.databaseValue)
        values.append(position.databaseValue)
    }
}
