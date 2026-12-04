import Foundation
import PlainSQLite

// Plain's own record conformance (docs/research/own-sqlite-design.md, section 6): a fixed column
// list in encoding order (the stored properties' declaration order, which GRDB's Codable encoding
// used, so files earlier builds wrote read the same), decoding by index and generated SQL. The
// step-0 goldens (Tests/StorageTests/Goldens/) pin what it writes. Frozen at F: a change needs the
// lead.

extension ReadingListItem: RowIDRecord {
    package static let table = RecordTable(
        name: Schema.readingListItem,
        columns: ["id", "url", "address", "title", "siteName", "excerpt", "addedAt", "readAt", "copyLength"],
        primaryKey: ["id"],
        // Physical order (`PRAGMA table_xinfo`) minus the key; `RecordTableTests` checks it.
        updateColumns: ["url", "address", "title", "siteName", "excerpt", "addedAt", "readAt", "copyLength"]
    )

    package init(row: Row) throws {
        // Each stored property directly, as the synthesized `Decodable` init did (no init logic,
        // such as `Favicon` lowercasing its host, runs on a stored row).
        id = try row.decodeIfPresent(Int64.self, at: 0)
        url = try row.decode(URL.self, at: 1)
        address = try row.decode(String.self, at: 2)
        title = try row.decodeIfPresent(String.self, at: 3)
        siteName = try row.decodeIfPresent(String.self, at: 4)
        excerpt = try row.decodeIfPresent(String.self, at: 5)
        addedAt = try row.decode(Date.self, at: 6)
        readAt = try row.decodeIfPresent(Date.self, at: 7)
        copyLength = try row.decodeIfPresent(Int.self, at: 8)
    }

    package func encode(into values: inout ContiguousArray<DatabaseValue>) {
        values.append(id.databaseValue)
        values.append(url.databaseValue)
        values.append(address.databaseValue)
        values.append(title.databaseValue)
        values.append(siteName.databaseValue)
        values.append(excerpt.databaseValue)
        values.append(addedAt.databaseValue)
        values.append(readAt.databaseValue)
        values.append(copyLength.databaseValue)
    }

    package mutating func didInsert(rowID: Int64) {
        id = rowID
    }
}
