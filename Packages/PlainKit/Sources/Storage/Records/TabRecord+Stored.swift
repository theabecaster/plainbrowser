import Foundation
import PlainSQLite

// The columns follow the stored properties' declaration order, which existing files depend on. The goldens
// (Tests/StorageTests/Goldens/) pin what it writes.

extension TabRecord: StoredRecord {
    package static let table = RecordTable(
        name: Schema.tab,
        columns: ["id", "url", "title", "position", "lastActiveAt", "isArchived", "archivedAt", "windowID",
            "openerID", "isPinned", "createdAt", "thumbnailFile", "thumbnailRevision", "profileID"],
        primaryKey: ["id"],
        // Physical order (`PRAGMA table_xinfo`) minus the key; `RecordTableTests` checks it.
        updateColumns: ["url", "title", "position", "lastActiveAt", "isArchived", "archivedAt", "windowID",
            "openerID", "isPinned", "createdAt", "thumbnailFile", "thumbnailRevision", "profileID"]
    )

    package init(row: Row) throws {
        // Each stored property directly: no init logic runs on a stored row.
        id = try row.decode(UUID.self, at: 0)
        url = try row.decodeIfPresent(URL.self, at: 1)
        title = try row.decodeIfPresent(String.self, at: 2)
        position = try row.decode(Int.self, at: 3)
        lastActiveAt = try row.decode(Date.self, at: 4)
        isArchived = try row.decode(Bool.self, at: 5)
        archivedAt = try row.decodeIfPresent(Date.self, at: 6)
        windowID = try row.decodeIfPresent(UUID.self, at: 7)
        openerID = try row.decodeIfPresent(UUID.self, at: 8)
        isPinned = try row.decode(Bool.self, at: 9)
        createdAt = try row.decodeIfPresent(Date.self, at: 10)
        thumbnailFile = try row.decodeIfPresent(String.self, at: 11)
        thumbnailRevision = try row.decodeIfPresent(Int.self, at: 12)
        profileID = try row.decode(UUID.self, at: 13)
    }

    package func encode(into values: inout ContiguousArray<DatabaseValue>) {
        values.append(.text(id.uuidString))
        values.append(url.databaseValue)
        values.append(title.databaseValue)
        values.append(position.databaseValue)
        values.append(lastActiveAt.databaseValue)
        values.append(isArchived.databaseValue)
        values.append(archivedAt.databaseValue)
        values.append(windowID.map { .text($0.uuidString) } ?? .null)
        values.append(openerID.map { .text($0.uuidString) } ?? .null)
        values.append(isPinned.databaseValue)
        values.append(createdAt.databaseValue)
        values.append(thumbnailFile.databaseValue)
        values.append(thumbnailRevision.databaseValue)
        values.append(.text(profileID.uuidString))
    }
}
