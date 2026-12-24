import Foundation
import PlainSQLite

// Plain's own record conformance (docs/research/own-sqlite-design.md, section 6): a fixed column
// list in encoding order (the stored properties' declaration order, which GRDB's Codable encoding
// used, so files earlier builds wrote read the same), decoding by index and generated SQL. The
// step-0 goldens (Tests/StorageTests/Goldens/) pin what it writes. Frozen at F: a change needs the
// lead.

extension ClosedTabRecord: StoredRecord {
    package static let table = RecordTable(
        name: Schema.closedTab,
        columns: ["rowID", "batchID", "tabPosition", "closedAt", "id", "windowID", "windowIndex",
            "previousTabID", "pane", "wasFocused", "splitID", "splitSide", "splitFocused", "url", "title",
            "openerID", "isPinned", "createdAt", "lastActiveAt", "thumbnailFile", "thumbnailRevision",
            "profileID"],
        primaryKey: ["rowID"],
        // Physical order (`PRAGMA table_xinfo`) minus the key; `RecordTableTests` checks it.
        updateColumns: ["batchID", "tabPosition", "closedAt", "id", "windowID", "windowIndex", "previousTabID",
            "pane", "wasFocused", "url", "title", "openerID", "isPinned", "createdAt", "lastActiveAt",
            "thumbnailFile", "thumbnailRevision", "profileID", "splitID", "splitSide", "splitFocused"]
    )

    package init(row: Row) throws {
        // Each stored property directly, as the synthesized `Decodable` init did (no init logic,
        // such as `Favicon` lowercasing its host, runs on a stored row).
        rowID = try row.decodeIfPresent(Int64.self, at: 0)
        batchID = try row.decode(UUID.self, at: 1)
        tabPosition = try row.decode(Int.self, at: 2)
        closedAt = try row.decode(Date.self, at: 3)
        id = try row.decode(UUID.self, at: 4)
        windowID = try row.decode(UUID.self, at: 5)
        windowIndex = try row.decode(Int.self, at: 6)
        previousTabID = try row.decodeIfPresent(UUID.self, at: 7)
        pane = try row.decodeIfPresent(Int.self, at: 8)
        wasFocused = try row.decode(Bool.self, at: 9)
        splitID = try row.decodeIfPresent(UUID.self, at: 10)
        splitSide = try row.decodeIfPresent(Int.self, at: 11)
        splitFocused = try row.decode(Bool.self, at: 12)
        url = try row.decodeIfPresent(URL.self, at: 13)
        title = try row.decodeIfPresent(String.self, at: 14)
        openerID = try row.decodeIfPresent(UUID.self, at: 15)
        isPinned = try row.decode(Bool.self, at: 16)
        createdAt = try row.decode(Date.self, at: 17)
        lastActiveAt = try row.decode(Date.self, at: 18)
        thumbnailFile = try row.decodeIfPresent(String.self, at: 19)
        thumbnailRevision = try row.decodeIfPresent(Int.self, at: 20)
        profileID = try row.decode(UUID.self, at: 21)
    }

    package func encode(into values: inout ContiguousArray<DatabaseValue>) {
        values.append(rowID.databaseValue)
        values.append(.text(batchID.uuidString))
        values.append(tabPosition.databaseValue)
        values.append(closedAt.databaseValue)
        values.append(.text(id.uuidString))
        values.append(.text(windowID.uuidString))
        values.append(windowIndex.databaseValue)
        values.append(previousTabID.map { .text($0.uuidString) } ?? .null)
        values.append(pane.databaseValue)
        values.append(wasFocused.databaseValue)
        values.append(splitID.map { .text($0.uuidString) } ?? .null)
        values.append(splitSide.databaseValue)
        values.append(splitFocused.databaseValue)
        values.append(url.databaseValue)
        values.append(title.databaseValue)
        values.append(openerID.map { .text($0.uuidString) } ?? .null)
        values.append(isPinned.databaseValue)
        values.append(createdAt.databaseValue)
        values.append(lastActiveAt.databaseValue)
        values.append(thumbnailFile.databaseValue)
        values.append(thumbnailRevision.databaseValue)
        values.append(.text(profileID.uuidString))
    }
}
