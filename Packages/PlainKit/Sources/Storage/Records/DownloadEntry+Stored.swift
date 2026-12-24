import Foundation
import PlainSQLite

// Plain's own record conformance (docs/research/own-sqlite-design.md, section 6): a fixed column
// list in encoding order (the stored properties' declaration order, which GRDB's Codable encoding
// used, so files earlier builds wrote read the same), decoding by index and generated SQL. The
// step-0 goldens (Tests/StorageTests/Goldens/) pin what it writes. Frozen at F: a change needs the
// lead.

extension DownloadEntry: StoredRecord {
    package static let table = RecordTable(
        name: Schema.downloadEntry,
        columns: ["id", "fileName", "sourceURL", "bytes", "finishedAt", "fileNumber"],
        primaryKey: ["id"],
        // Physical order (`PRAGMA table_xinfo`) minus the key; `RecordTableTests` checks it.
        updateColumns: ["fileName", "sourceURL", "bytes", "finishedAt", "fileNumber"]
    )

    package init(row: Row) throws {
        // Each stored property directly, as the synthesized `Decodable` init did (no init logic,
        // such as `Favicon` lowercasing its host, runs on a stored row).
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
