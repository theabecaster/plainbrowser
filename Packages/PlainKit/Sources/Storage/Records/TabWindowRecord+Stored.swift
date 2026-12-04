import Foundation
import PlainSQLite

// Plain's own record conformance (docs/research/own-sqlite-design.md, section 6): a fixed column
// list in encoding order (the stored properties' declaration order, which GRDB's Codable encoding
// used), decoding by index and generated SQL. The encoding oracle (Tests/StorageTests/Oracle/)
// proves it writes and reads what GRDB's conformance did. Frozen at F: a change needs the lead.

extension TabWindowRecord: StoredRecord {
    package static let table = RecordTable(
        name: Schema.tabWindow,
        columns: ["id", "position", "panes", "focusedPane", "profileID", "splits"],
        primaryKey: ["id"],
        // Physical order (`PRAGMA table_xinfo`) minus the key; `RecordTableTests` checks it.
        updateColumns: ["position", "panes", "focusedPane", "profileID", "splits"]
    )

    package init(row: Row) throws {
        // Each stored property directly, as the synthesized `Decodable` init did (no init logic,
        // such as `Favicon` lowercasing its host, runs on a stored row).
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
