import Foundation
import PlainSQLite

// The columns follow the stored properties' declaration order, which existing files depend on. The
// goldens (Tests/StorageTests/Goldens/) pin what it writes.

extension TabWindowRecord: StoredRecord {
    package static let table = RecordTable(
        name: Schema.tabWindow,
        columns: ["id", "position", "panes", "focusedPane", "profileID", "splits"],
        primaryKey: ["id"],
        // Physical order (`PRAGMA table_xinfo`) minus the key; `RecordTableTests` checks it.
        updateColumns: ["position", "panes", "focusedPane", "profileID", "splits"]
    )

    package init(row: Row) throws {
        // Each stored property directly: no init logic runs on a stored row.
        id = try row.decode(UUID.self, at: 0)
        position = try row.decode(Int.self, at: 1)
        panes = try row.decode(String.self, at: 2)
        focusedPane = try row.decode(Int.self, at: 3)
        profileID = try row.decode(UUID.self, at: 4)
        splits = try row.decode(String.self, at: 5)
    }

    package func encode(into values: inout ContiguousArray<DatabaseValue>) {
        values.append(.text(id.uuidString))
        values.append(position.databaseValue)
        values.append(panes.databaseValue)
        values.append(focusedPane.databaseValue)
        values.append(.text(profileID.uuidString))
        values.append(splits.databaseValue)
    }
}
