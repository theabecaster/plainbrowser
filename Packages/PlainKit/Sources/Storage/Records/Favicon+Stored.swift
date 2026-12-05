import Foundation
import PlainSQLite

// Plain's own record conformance (docs/research/own-sqlite-design.md, section 6): a fixed column
// list in encoding order (the stored properties' declaration order, which GRDB's Codable encoding
// used, so files earlier builds wrote read the same), decoding by index and generated SQL. The
// step-0 goldens (Tests/StorageTests/Goldens/) pin what it writes. Frozen at F: a change needs the
// lead.

extension Favicon: StoredRecord {
    package static let table = RecordTable(
        name: Schema.favicon,
        columns: ["host", "data", "updatedAt"],
        primaryKey: ["host"],
        // Physical order (`PRAGMA table_xinfo`) minus the key; `RecordTableTests` checks it.
        updateColumns: ["data", "updatedAt"]
    )

    package init(row: Row) throws {
        // Each stored property directly, as the synthesized `Decodable` init did (no init logic,
        // such as `Favicon` lowercasing its host, runs on a stored row).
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
