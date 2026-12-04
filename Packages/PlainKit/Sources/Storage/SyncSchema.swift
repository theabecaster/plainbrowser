import BrowserCore
import Foundation
import GRDB
import Synchronization

// The sync tables, their triggers and the two switches the triggers read (lane M of
// docs/research/own-sqlite-design.md). Moved verbatim from Sync.swift.

/// The two switches of one database's change tracking, read by its triggers through SQL
/// functions registered on every connection. `tracking`: this database syncs (persisted in
/// `syncState`, read at open). `applying`: the write under way is sync applying another device's
/// change, which must not be sent back. Writes are serialized on the one writer connection, so a
/// flag set for the length of a write transaction holds for exactly that write.
final class SyncFlags: Sendable {
    private let tracking = Mutex(false)
    private let applying = Mutex(false)

    var isTracking: Bool { tracking.withLock { $0 } }

    func setTracking(_ on: Bool) { tracking.withLock { $0 = on } }

    /// Runs `body` with `applying` set; called only inside a write transaction.
    func whileApplying<T>(_ body: () throws -> T) rethrows -> T {
        applying.withLock { $0 = true }
        defer { applying.withLock { $0 = false } }
        return try body()
    }

    func register(in db: Database) {
        db.add(function: DatabaseFunction("plain_sync_tracking", argumentCount: 0, pure: false) { [self] _ in
            tracking.withLock { $0 } && !applying.withLock { $0 }
        })
    }
}

/// The sync tables and the triggers that fill the outbox.
enum SyncSchema {
    static let trackingKey = "tracking"
    static let deviceIDKey = "deviceID"
    /// With an account other than the last: history visits and tabs from before this date stay.
    static let eligibleSinceKey = "eligibleSince"
    /// The favorites' order last fetched or sent, kept to place favorites that arrive after it.
    static let favoritesOrderKey = "favoritesOrder"
    /// Every iCloud account this device synced with (main database), so a database that starts
    /// syncing late knows whether its data predates the current account.
    static let accountsSeenKey = "accountsSeen"
    /// What `stopSyncTracking` keeps: about this device and its data, not the account's state.
    static let keptKeys = [deviceIDKey, accountKey, eligibleSinceKey, accountsSeenKey]
    /// A fingerprint of the iCloud account last synced (kept across sign-outs), so a different
    /// account never receives this device's existing data.
    static let accountKey = "account"

    static func create(in db: Database) throws {
        try db.create(table: Schema.syncOutbox) { t in
            // AUTOINCREMENT: a replaced row gets a new, never reused revision.
            t.autoIncrementedPrimaryKey("revision")
            t.column("kind", .text).notNull()
            t.column("key", .text).notNull()
            t.column("changedAt", .datetime).notNull()
            t.uniqueKey(["kind", "key"], onConflict: .replace)
        }
        try db.create(table: Schema.syncRecord) { t in
            t.column("kind", .text).notNull()
            t.column("key", .text).notNull()
            t.column("recordName", .text).notNull().unique()
            // The server's last copy of the record's system fields (change tag), archived.
            t.column("systemFields", .blob)
            // The fingerprint of the value last sent or applied: an equal value is not sent again.
            t.column("lastHash", .text)
            // When the value it holds was written (here or on another device): last writer wins.
            t.column("modifiedAt", .datetime)
            t.primaryKey(["kind", "key"])
        }
        // A record merged into another (the same URL under two names): deleted in iCloud once the
        // record it merged into is saved, so its data is never lost on the way.
        try db.create(table: Schema.syncLoser) { t in
            t.primaryKey("recordName", .text)
            t.column("winnerName", .text).notNull().indexed()
        }
        try db.create(table: Schema.syncHistoryClear) { t in
            t.primaryKey("id", .text)
            t.column("url", .text)
            t.column("fromDate", .datetime)
            t.column("toDate", .datetime).notNull()
        }
        // Things this device had before it synced with the current iCloud account, when that
        // account is not the one it synced with before: they never go to it.
        try db.create(table: Schema.syncExcluded) { t in
            t.column("kind", .text).notNull()
            t.column("key", .text).notNull()
            t.primaryKey(["kind", "key"])
        }
        try db.create(table: Schema.syncDevice) { t in
            t.primaryKey("id", .text)
            t.column("name", .text).notNull()
            t.column("kind", .text).notNull()
            t.column("updatedAt", .datetime).notNull()
            t.column("tabs", .blob).notNull()
        }
        try db.create(table: Schema.syncState) { t in
            t.primaryKey("key", .text)
            t.column("value", .blob).notNull()
        }

        // Each trigger marks one thing dirty. `plain_sync_tracking()` is false while this database
        // does not sync and while sync applies a change it fetched.
        let now = "strftime('%Y-%m-%d %H:%M:%f', 'now')"
        func mark(_ kind: SyncKind, _ key: String) -> String {
            "INSERT OR REPLACE INTO \(Schema.syncOutbox) (kind, key, changedAt) VALUES ('\(kind.rawValue)', \(key), \(now));"
        }
        func trigger(_ name: String, _ event: String, on table: String, when extra: String = "", _ body: String) throws {
            let condition = extra.isEmpty ? "plain_sync_tracking()" : "plain_sync_tracking() AND (\(extra))"
            try db.execute(sql: "CREATE TRIGGER \(name) AFTER \(event) ON \(table) WHEN \(condition) BEGIN \(body) END")
        }
        let favorite = Schema.favorite, reading = Schema.readingListItem
        try trigger("sync_favorite_ai", "INSERT", on: favorite, mark(.favorite, "new.url") + mark(.favoritesOrder, "''"))
        try trigger("sync_favorite_ad", "DELETE", on: favorite, mark(.favorite, "old.url") + mark(.favoritesOrder, "''"))
        try trigger("sync_favorite_title", "UPDATE OF title", on: favorite, mark(.favorite, "new.url"))
        try trigger(
            "sync_favorite_position", "UPDATE OF position", on: favorite, when: "old.position IS NOT new.position",
            mark(.favoritesOrder, "''"))
        try trigger("sync_reading_ai", "INSERT", on: reading, mark(.readingItem, "new.url"))
        try trigger("sync_reading_ad", "DELETE", on: reading, mark(.readingItem, "old.url"))
        try trigger(
            "sync_reading_au", "UPDATE OF title, siteName, excerpt, addedAt, readAt", on: reading, mark(.readingItem, "new.url"))
        try trigger("sync_visit_ai", "INSERT", on: Schema.historyVisit, mark(.historyPage, "new.url"))
        try trigger("sync_visit_ad", "DELETE", on: Schema.historyVisit, mark(.historyPage, "old.url"))
        try trigger("sync_visit_title", "UPDATE OF title", on: Schema.historyVisit, mark(.historyPage, "new.url"))
        try trigger("sync_profile_ai", "INSERT", on: Schema.profile, mark(.profile, "new.id"))
        try trigger("sync_profile_ad", "DELETE", on: Schema.profile, mark(.profile, "old.id"))
        try trigger("sync_profile_au", "UPDATE OF name, position", on: Schema.profile, mark(.profile, "new.id"))
        // This device's open tabs: any change to an open (not archived) row, or a row leaving them.
        try trigger("sync_tab_ai", "INSERT", on: Schema.tab, when: "NOT new.isArchived", mark(.device, "''"))
        try trigger("sync_tab_ad", "DELETE", on: Schema.tab, when: "NOT old.isArchived", mark(.device, "''"))
        try trigger(
            "sync_tab_au", "UPDATE OF url, title, isArchived, lastActiveAt, profileID", on: Schema.tab,
            when: "NOT new.isArchived OR NOT old.isArchived", mark(.device, "''"))
    }
}

extension AppDatabase {
    static func readSyncTracking(_ db: Database) throws -> Bool {
        guard try db.tableExists(Schema.syncState) else { return false }
        return try Data.fetchOne(
            db, sql: "SELECT value FROM \(Schema.syncState) WHERE key = ?", arguments: [SyncSchema.trackingKey]
        ) != nil
    }
}
