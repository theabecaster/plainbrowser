import Foundation
import PlainSQLite

// The columns follow the stored properties' declaration order, which existing files depend on. The
// goldens (Tests/StorageTests/Goldens/) pin what it writes.

extension DownloadEntry: StoredRecord {
    package static let table = RecordTable(
        name: Schema.downloadEntry,
        columns: ["id", "fileName", "sourceURL", "bytes", "finishedAt", "fileNumber"],
        primaryKey: ["id"],
        // Physical order (`PRAGMA table_xinfo`) minus the key; `RecordTableTests` checks it.
        updateColumns: ["fileName", "sourceURL", "bytes", "finishedAt", "fileNumber"]
    )

    package init(row: Row) throws {
        // Each stored property directly: no init logic runs on a stored row.
        id = try row.decode(UUID.self, at: 0)
        fileName = try row.decode(String.self, at: 1)
        sourceURL = try row.decodeIfPresent(URL.self, at: 2)
        bytes = try row.decode(Int64.self, at: 3)
        finishedAt = try row.decode(Date.self, at: 4)
        // A file number is stored as its 64 bits in SQLite's signed integer.
        fileNumber = try row.decodeIfPresent(Int64.self, at: 5).map { UInt64(bitPattern: $0) }
    }

    package func encode(into values: inout ContiguousArray<DatabaseValue>) {
        values.append(.text(id.uuidString))
        values.append(fileName.databaseValue)
        values.append(sourceURL.databaseValue)
        values.append(bytes.databaseValue)
        values.append(finishedAt.databaseValue)
        values.append(fileNumber.map { Int64(bitPattern: $0) }.databaseValue)
    }
}
