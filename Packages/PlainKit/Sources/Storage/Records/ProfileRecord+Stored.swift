import Foundation
import PlainSQLite

// Plain's own record conformance (docs/research/own-sqlite-design.md, section 6): a fixed column
// list in encoding order (the stored properties' declaration order, which GRDB's Codable encoding
// used), decoding by index and generated SQL. The encoding oracle (Tests/StorageTests/Oracle/)
// proves it writes and reads what GRDB's conformance did. Frozen at F: a change needs the lead.

extension ProfileRecord: StoredRecord {
    package static let table = RecordTable(
        name: Schema.profile,
        columns: ["id", "name", "position"],
        primaryKey: ["id"],
        // Physical order (`PRAGMA table_xinfo`) minus the key; `RecordTableTests` checks it.
        updateColumns: ["name", "position"]
    )

    package init(row: Row) throws {
        // Each stored property directly, as the synthesized `Decodable` init did (no init logic,
        // such as `Favicon` lowercasing its host, runs on a stored row).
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
