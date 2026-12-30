import Foundation
import PlainSQLite

// The columns follow the stored properties' declaration order, which existing files depend on. The
// goldens (Tests/StorageTests/Goldens/) pin what it writes.

extension ReadingListItem: RowIDRecord {
    package static let table = RecordTable(
        name: Schema.readingListItem,
        columns: ["id", "url", "address", "title", "siteName", "excerpt", "addedAt", "readAt", "copyLength"],
        primaryKey: ["id"],
        // Physical order (`PRAGMA table_xinfo`) minus the key; `RecordTableTests` checks it.
        updateColumns: ["url", "address", "title", "siteName", "excerpt", "addedAt", "readAt", "copyLength"]
    )

    package init(row: Row) throws {
        // Each stored property directly: no init logic runs on a stored row.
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
