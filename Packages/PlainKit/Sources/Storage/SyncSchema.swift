import BrowserCore
import Foundation
import PlainSQLite
import Synchronization

// The sync tables, their triggers and the two switches the triggers read (lane M of
// docs/research/own-sqlite-design.md).

/// The in-memory sync state of one database: its two change-tracking switches (read by triggers
/// through SQL functions registered on every connection), whether `otherDevices` is held until
/// the signed-in account is confirmed, and an optional provider of this phone's kept install id.
/// `tracking`: this database syncs (persisted in `syncState`, read at open). `applying`: the
/// write under way is sync applying another device's change, which must not be sent back. Writes
/// are serialized on the one writer connection, so a flag set for the length of a write
/// transaction holds for exactly that write.
final class SyncFlags: Sendable {
    private struct InstallIDProvider: Sendable {
        var read: @Sendable () -> String? = { nil }
    }

    private let tracking = Mutex(false)
    private let applying = Mutex(false)
    private let otherDevicesHeld = Mutex(false)
    private let installIDProvider = Mutex(InstallIDProvider())

    var isTracking: Bool { tracking.withLock { $0 } }

    func setTracking(_ on: Bool) { tracking.withLock { $0 = on } }

    var isOtherDevicesHeld: Bool { otherDevicesHeld.withLock { $0 } }

    func setOtherDevicesHeld(_ held: Bool) { otherDevicesHeld.withLock { $0 = held } }

    func setInstallIDProvider(_ provider: @escaping @Sendable () -> String?) {
        installIDProvider.withLock { $0.read = provider }
    }

    func currentInstallID() -> String? {
        let read = installIDProvider.withLock { $0.read }
        return read()
    }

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
    /// Set once `deviceIDKey` is written to this phone's Keychain, so a database restored onto
    /// another phone (empty Keychain) takes a new id without deleting the original phone's record.
    static let deviceIDBoundKey = "deviceIDBound"
    /// The server time of this device's last saved Device record, kept across launches so a phone
    /// whose local clock runs fast never hides or prunes other devices early.
    static let serverTimeKey = "serverTime"
    /// With an account other than the last: history visits and tabs from before this date stay.
    static let eligibleSinceKey = "eligibleSince"
    /// The newest visit then, and what was here but dated after it (`AppDatabase.DatedAhead`): stays too.
    static let datedAheadKey = "datedAhead"
    /// Which visits came while which account synced (`AppDatabase.VisitSpan`, JSON).
    static let visitSpansKey = "visitSpans"
    /// The favorites' order last fetched or sent, kept to place favorites that arrive after it.
    static let favoritesOrderKey = "favoritesOrder"
    /// Every iCloud account this device synced with (main database), so a database that starts
    /// syncing late knows whether its data predates the current account.
    static let accountsSeenKey = "accountsSeen"
    /// This phone's own earlier Device record names waiting to be deleted in iCloud.
    static let retiredDeviceIDsKey = "retiredDeviceIDs"
    /// Set when the user deleted Plain's iCloud data; the daily refresh sends nothing until a tab
    /// change sends this device's record again.
    static let devicePurgedKey = "devicePurged"
    /// History deletes made here and not yet sent when sync stopped, by the account they were made
    /// for (JSON), so they go when that account comes back and iCloud's copy of the cleared
    /// visits never returns to this device.
    static let heldHistoryClearsKey = "heldHistoryClears"
    /// What `stopSyncTracking` keeps: about this device and its data, not the account's state.
    static let keptKeys = [
        deviceIDKey, deviceIDBoundKey, accountKey, eligibleSinceKey, datedAheadKey, visitSpansKey, accountsSeenKey, heldHistoryClearsKey,
    ]
    /// A fingerprint of the iCloud account last synced (kept across sign-outs), so a different
    /// account never receives this device's existing data.
    static let accountKey = "account"

    static func create(in db: Database) throws {
        // The tables as GRDB 7.12 generated them when this shipped (`Goldens/migrations`).
        // `syncOutbox`: AUTOINCREMENT, so a replaced row gets a new, never reused revision.
        try db.execute(sql: #"CREATE TABLE "syncOutbox" ("revision" INTEGER PRIMARY KEY AUTOINCREMENT, "kind" TEXT NOT NULL, "key" TEXT NOT NULL, "changedAt" DATETIME NOT NULL, UNIQUE ("kind", "key") ON CONFLICT REPLACE)"#)
        // `syncRecord.systemFields`: the server's last copy of the record's system fields (change
        // tag), archived. `lastHash`: the fingerprint of the value last sent or applied, so an
        // equal value is not sent again. `modifiedAt`: when the value it holds was written (here or
        // on another device): last writer wins.
        try db.execute(sql: #"CREATE TABLE "syncRecord" ("kind" TEXT NOT NULL, "key" TEXT NOT NULL, "recordName" TEXT NOT NULL UNIQUE, "systemFields" BLOB, "lastHash" TEXT, "modifiedAt" DATETIME, PRIMARY KEY ("kind", "key"))"#)
        // A record merged into another (the same URL under two names): deleted in iCloud once the
        // record it merged into is saved, so its data is never lost on the way.
        try db.execute(sql: #"CREATE TABLE "syncLoser" ("recordName" TEXT PRIMARY KEY NOT NULL, "winnerName" TEXT NOT NULL); CREATE INDEX "syncLoser_on_winnerName" ON "syncLoser"("winnerName")"#)
        try db.execute(sql: #"CREATE TABLE "syncHistoryClear" ("id" TEXT PRIMARY KEY NOT NULL, "url" TEXT, "fromDate" DATETIME, "toDate" DATETIME NOT NULL)"#)
        // Things this device had before it synced with the current iCloud account, when that
        // account is not the one it synced with before: they never go to it.
        try db.execute(sql: #"CREATE TABLE "syncExcluded" ("kind" TEXT NOT NULL, "key" TEXT NOT NULL, PRIMARY KEY ("kind", "key"))"#)
        try db.execute(sql: #"CREATE TABLE "syncDevice" ("id" TEXT PRIMARY KEY NOT NULL, "name" TEXT NOT NULL, "kind" TEXT NOT NULL, "updatedAt" DATETIME NOT NULL, "tabs" BLOB NOT NULL)"#)
        try db.execute(sql: #"CREATE TABLE "syncState" ("key" TEXT PRIMARY KEY NOT NULL, "value" BLOB NOT NULL)"#)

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

    /// Saved packages' triggers (migration "v17.packagesSync"): like the reading list's, keyed by
    /// the package's code (`key`).
    static func createPackages(in db: Database) throws {
        let now = "strftime('%Y-%m-%d %H:%M:%f', 'now')"
        func mark(_ key: String) -> String {
            "INSERT OR REPLACE INTO \(Schema.syncOutbox) (kind, key, changedAt) VALUES ('\(SyncKind.package.rawValue)', \(key), \(now));"
        }
        let package = Schema.package.quotedDatabaseIdentifier
        try db.execute(sql: "CREATE TRIGGER sync_package_ai AFTER INSERT ON \(package) WHEN plain_sync_tracking() BEGIN \(mark("new.key")) END")
        try db.execute(sql: "CREATE TRIGGER sync_package_ad AFTER DELETE ON \(package) WHEN plain_sync_tracking() BEGIN \(mark("old.key")) END")
        try db.execute(sql: """
            CREATE TRIGGER sync_package_au AFTER UPDATE OF code, carrier, name, savedAt, receivedAt, sourceURL, sourceTitle \
            ON \(package) WHEN plain_sync_tracking() BEGIN \(mark("new.key")) END
            """)
    }
}

extension SyncSchema {
    /// A favorite, reading list page or saved package deleted here stops being excluded from the
    /// current account (migration "v18.syncExcludedRelease"): added again later, it is a new
    /// thing and syncs. Whether or not this database syncs at the time of the delete.
    static func createExcludedRelease(in db: Database) throws {
        for (name, table, kind, column) in [
            ("sync_excluded_favorite_ad", Schema.favorite, SyncKind.favorite, "url"),
            ("sync_excluded_reading_ad", Schema.readingListItem, .readingItem, "url"),
            ("sync_excluded_package_ad", Schema.package, .package, "key"),
        ] {
            try db.execute(sql: """
                CREATE TRIGGER \(name) AFTER DELETE ON \(table.quotedDatabaseIdentifier) BEGIN \
                DELETE FROM \(Schema.syncExcluded) WHERE kind = '\(kind.rawValue)' AND key = old.\(column); END
                """)
        }
    }
}

extension SyncSchema {
    /// Marks every saved package iCloud never acknowledged (migration "v20.requeuePackages").
    /// Before Production's schema had the `Package` type, iCloud refused each one for good and its
    /// outbox entry went, so nothing sent it again until it changed.
    ///
    /// Only those without the server's system fields: a package iCloud has needs no send, and a
    /// mark would keep it here (and send it back) when another device had deleted it. Stamped with
    /// its own latest date (saved or received), never later than its real last change: a newer
    /// version from another device wins, and of two refused copies the later one does (at the
    /// epoch they would tie, and an older one could win). A change already waiting keeps its date.
    /// Nothing while this database does not sync: signing in marks everything.
    static func requeuePackages(in db: Database) throws {
        let kind = SyncKind.package.rawValue
        try db.execute(
            sql: """
            INSERT OR IGNORE INTO \(Schema.syncOutbox) (kind, key, changedAt)
            SELECT ?, p.key, max(p.savedAt, coalesce(p.receivedAt, p.savedAt)) FROM \(Schema.package.quotedDatabaseIdentifier) p
            WHERE EXISTS (SELECT 1 FROM \(Schema.syncState) WHERE key = ?)
            AND NOT EXISTS (
                SELECT 1 FROM \(Schema.syncRecord) r WHERE r.kind = ? AND r.key = p.key AND r.systemFields IS NOT NULL)
            AND NOT EXISTS (SELECT 1 FROM \(Schema.syncExcluded) x WHERE x.kind = ? AND x.key = p.key)
            ORDER BY p.id
            """,
            arguments: [kind, trackingKey, kind, kind])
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
