import BrowserCore
import Foundation
import PlainSQLite
import Synchronization

// iCloud sync's side of the database (docs/decisions.md, "iCloud sync"). Storage knows nothing
// of CloudKit: it marks what changed (triggers into `syncOutbox`), describes each synced thing as a
// plain value (`SyncPayload`), keeps each thing's record name and the server's last system fields
// (`syncRecord`), and applies what other devices sent. The CloudSync module maps these to records.

/// The kinds of things that sync. Raw values are stored: never rename one.
public enum SyncKind: String, Sendable, Hashable, CaseIterable {
    /// A favorite, keyed by its URL.
    case favorite
    /// The favorites' order, one per profile (key "").
    case favoritesOrder
    /// A reading list page, keyed by its URL.
    case readingItem
    /// A page's recent visits, keyed by its URL.
    case historyPage
    /// A history delete every device applies, keyed by its id.
    case historyClear
    /// A profile, keyed by its id (main database only).
    case profile
    /// This device's open tabs (main database only, key "").
    case device
    /// A saved package, keyed by its code (`SavedPackage.key`). Where it was mentioned in Messages
    /// never syncs.
    case package
}

/// One synced thing.
public struct SyncEntity: Hashable, Sendable {
    public var kind: SyncKind
    public var key: String

    public init(_ kind: SyncKind, _ key: String) {
        self.kind = kind
        self.key = key
    }
}

/// A thing changed here and waiting to be sent, with when it last changed (last writer wins).
public struct SyncChange: Hashable, Sendable {
    public var entity: SyncEntity
    public var changedAt: Date
    /// The change's revision: grows with every change, never reused, so a send acknowledges
    /// exactly the change it carried.
    public var revision: Int64
}

/// One visit as it syncs: when, and how it was reached (`VisitKind`, for frecency).
public struct SyncedVisit: Hashable, Sendable, Codable {
    public var date: Date
    public var kind: VisitKind

    public init(date: Date, kind: VisitKind) {
        self.date = date
        self.kind = kind
    }

    enum CodingKeys: String, CodingKey {
        case date = "t"
        case kind = "k"
    }
}

/// A reading list page as it syncs (its offline copy stays on the device that saved it).
public struct SyncedReadingItem: Hashable, Sendable {
    public var url: URL
    public var title: String?
    public var siteName: String?
    public var excerpt: String?
    public var addedAt: Date
    public var readAt: Date?

    public init(url: URL, title: String?, siteName: String?, excerpt: String?, addedAt: Date, readAt: Date?) {
        self.url = url
        self.title = title
        self.siteName = siteName
        self.excerpt = excerpt
        self.addedAt = addedAt
        self.readAt = readAt
    }
}

/// A saved package as it syncs, keyed by `key` (the code normalized, `PackageCodes.key`).
public struct SyncedPackage: Hashable, Sendable {
    public var key: String
    public var code: String
    public var carrier: PackageCarrier
    public var name: String
    public var savedAt: Date
    public var receivedAt: Date?
    public var sourceURL: URL?
    public var sourceTitle: String?

    public init(
        key: String, code: String, carrier: PackageCarrier, name: String, savedAt: Date, receivedAt: Date?,
        sourceURL: URL?, sourceTitle: String?
    ) {
        self.key = key
        self.code = code
        self.carrier = carrier
        self.name = name
        self.savedAt = savedAt
        self.receivedAt = receivedAt
        self.sourceURL = sourceURL
        self.sourceTitle = sourceTitle
    }
}

/// A history delete: every visit (to `url`, or to any page) made between `from` (or ever) and
/// `to`. Delete an entry or a site, and Clear History of any range, each make one.
public struct SyncedHistoryClear: Hashable, Sendable {
    public var id: String
    public var url: URL?
    public var from: Date?
    public var to: Date

    public init(id: String, url: URL?, from: Date?, to: Date) {
        self.id = id
        self.url = url
        self.from = from
        self.to = to
    }

    func covers(url other: String, at date: Date) -> Bool {
        (url == nil || url?.absoluteString == other) && date <= to && (from.map { date >= $0 } ?? true)
    }
}

/// One open tab another device shows.
public struct DeviceTab: Hashable, Sendable, Codable {
    public var url: URL
    public var title: String?
    public var profileID: ProfileID
    public var lastActiveAt: Date

    public init(url: URL, title: String?, profileID: ProfileID, lastActiveAt: Date) {
        self.url = url
        self.title = title
        self.profileID = profileID
        self.lastActiveAt = lastActiveAt
    }

    enum CodingKeys: String, CodingKey {
        case url = "u"
        case title = "t"
        case profileID = "p"
        case lastActiveAt = "a"
    }
}

/// Another device and its open tabs, as it last sent them.
public struct OtherDevice: Hashable, Sendable, Identifiable {
    public enum Kind: String, Sendable {
        case phone
        case pad
        case mac
    }

    public var id: String
    public var name: String
    public var kind: Kind
    public var updatedAt: Date
    /// Most recently active first.
    public var tabs: [DeviceTab]
    /// Sent by a build from before each install kept its record across reinstalls: nothing
    /// refreshes it, and it may be a deleted install's (`FixedChoices.legacyOtherDeviceLifetime`).
    public var isLegacy: Bool

    public init(id: String, name: String, kind: Kind, updatedAt: Date, tabs: [DeviceTab], isLegacy: Bool = false) {
        self.id = id
        self.name = name
        self.kind = kind
        self.updatedAt = updatedAt
        self.tabs = tabs
        self.isLegacy = isLegacy
    }

    /// Whether a Device record name came from a build before each install kept its record across
    /// reinstalls. Shipped builds made device ids with `UUID().uuidString` (uppercase); new
    /// installs make lowercase UUIDs. The case of the record name is the marker because adding a
    /// field would need a CloudKit Production schema deployment, and a TestFlight build must never
    /// depend on a console step.
    public static func isPreFixDeviceRecordName(_ name: String) -> Bool {
        !(UUID(uuidString: name) != nil && name == name.lowercased())
    }

    /// How long after its last send the device still counts: never past this, it is a device
    /// no longer used or an install deleted from its phone.
    public var lifetime: TimeInterval {
        isLegacy ? FixedChoices.legacyOtherDeviceLifetime : FixedChoices.otherDeviceLifetime
    }
}

/// One synced thing as a send reads it, in one database snapshot.
public struct SyncSnapshot: Sendable {
    public enum Value: Sendable {
        case value(SyncPayload)
        /// Gone here: its record is deleted.
        case gone
        /// This device had it before the current account: never sent, never deleted there.
        case excluded
    }

    public var value: Value
    public var pending: SyncChange?
    public var systemFields: Data?
    public var lastHash: String?
    /// Whether this device record is held back after a purge until a tab change queues a new send.
    public let devicePurgeHeld: Bool

    public init(
        value: Value, pending: SyncChange?, systemFields: Data?, lastHash: String?,
        devicePurgeHeld: Bool = false
    ) {
        self.value = value
        self.pending = pending
        self.systemFields = systemFields
        self.lastHash = lastHash
        self.devicePurgeHeld = devicePurgeHeld
    }
}

/// What a synced thing holds now, read when its record is sent. Nil from `syncPayload` means it
/// is gone here: its record is deleted.
public enum SyncPayload: Hashable, Sendable {
    case favorite(url: URL, title: String?)
    case favoritesOrder([URL])
    case readingItem(SyncedReadingItem)
    case historyPage(url: URL, title: String?, visits: [SyncedVisit])
    case historyClear(SyncedHistoryClear)
    case profile(id: ProfileID, name: String, position: Int)
    case device(tabs: [DeviceTab])
    case package(SyncedPackage)
}

/// One record fetched from iCloud, applied as part of a batched write.
public struct SyncIncomingRecord: Sendable {
    public var recordName: String
    public var payload: SyncPayload
    public var modifiedAt: Date
    public var systemFields: Data?

    public init(recordName: String, payload: SyncPayload, modifiedAt: Date, systemFields: Data?) {
        self.recordName = recordName
        self.payload = payload
        self.modifiedAt = modifiedAt
        self.systemFields = systemFields
    }
}

/// A fetched profile record whose remote value won over local state during `applySyncRecords`.
public struct SyncAppliedProfile: Sendable, Hashable {
    public var id: ProfileID
    public var name: String
    public var position: Int

    public init(id: ProfileID, name: String, position: Int) {
        self.id = id
        self.name = name
        self.position = position
    }
}

/// One outbox item read in a single batched push snapshot.
public struct SyncOutboxSnapshot: Sendable {
    public var change: SyncChange
    public var recordName: String?
    public var value: SyncSnapshot.Value
    public var systemFields: Data?
    public var lastHash: String?

    public init(
        change: SyncChange, recordName: String?, value: SyncSnapshot.Value,
        systemFields: Data?, lastHash: String?
    ) {
        self.change = change
        self.recordName = recordName
        self.value = value
        self.systemFields = systemFields
        self.lastHash = lastHash
    }
}

/// One record iCloud acknowledged saving, applied in a batched write.
public struct SyncSavedRecord: Sendable {
    public var recordName: String
    public var systemFields: Data
    public var hash: String?
    public var modifiedAt: Date?
    public var revision: Int64?

    public init(recordName: String, systemFields: Data, hash: String?, modifiedAt: Date?, revision: Int64?) {
        self.recordName = recordName
        self.systemFields = systemFields
        self.hash = hash
        self.modifiedAt = modifiedAt
        self.revision = revision
    }
}

/// Outcome of applying a batch of acknowledged saves.
public struct SyncSavedBatchResult: Sendable {
    /// Loser record names to delete in iCloud, keyed by their winning record name.
    public var losers: [String: [String]]
    /// Record names whose entity was `.device` (main database).
    public var savedDeviceRecordNames: [String]
    /// Whether a saved record's thing changed again while it was on its way (a newer change
    /// waits in the outbox): it needs another push.
    public var changedSince = false
}

/// One record whose deletion iCloud acknowledged (or reported missing), applied in a batched write.
public struct SyncDeletedRecord: Sendable {
    public var recordName: String
    public var revision: Int64?
    public var isPlainZone: Bool

    public init(recordName: String, revision: Int64?, isPlainZone: Bool) {
        self.recordName = recordName
        self.revision = revision
        self.isPlainZone = isPlainZone
    }
}

extension SyncSchema {
    /// Records a history delete for every device, in the delete's own transaction. Only while
    /// this database syncs; the visits it removes mark their pages through the triggers. Recorded
    /// before the visits go. One that names a page the current account cannot hold (only visits
    /// from before the switch to it) stays here, excluded, until the account proves to hold the
    /// page (`AppDatabase.releaseHistoryClears`); a range names none and always goes.
    static func recordHistoryClear(url: String?, from: Date?, to: Date, in db: Database) throws {
        guard try Bool.fetchOne(db, sql: "SELECT plain_sync_tracking()") == true else { return }
        let id = UUID().uuidString
        try db.execute(
            sql: "INSERT INTO \(Schema.syncHistoryClear) (id, url, fromDate, toDate) VALUES (?, ?, ?, ?)",
            arguments: [id, url, from, to]
        )
        if let url, try !AppDatabase.accountCanHold(page: url, in: db) {
            try db.execute(
                sql: "INSERT INTO \(Schema.syncExcluded) (kind, key) VALUES (?, ?)", arguments: [SyncKind.historyClear.rawValue, id])
            return
        }
        try db.execute(
            sql: "INSERT OR REPLACE INTO \(Schema.syncOutbox) (kind, key, changedAt) VALUES (?, ?, ?)",
            arguments: [SyncKind.historyClear.rawValue, id, to]
        )
    }
}

extension AppDatabase {
    /// The `syncState` key of the fingerprint of the iCloud account this database last started
    /// syncing with (each database has its own: one that opens late starts on its own).
    public static let syncAccountKey = SyncSchema.accountKey
    /// The `syncState` key of every account this device synced with (main database, JSON list).
    public static let syncAccountsSeenKey = SyncSchema.accountsSeenKey
    /// The `syncState` key set when the user deleted Plain's iCloud data; the daily refresh sends
    /// nothing until a tab change sends this device's record again.
    public static let syncDevicePurgedKey = SyncSchema.devicePurgedKey

    /// History from before the switch to the current account (another account's): kept here, and
    /// never sent to or cleared by this one. Nil when there was no switch.
    static func eligibleSince(in db: Database) throws -> Date? {
        try Data.fetchOne(
            db, sql: "SELECT value FROM \(Schema.syncState) WHERE key = ?", arguments: [SyncSchema.eligibleSinceKey]
        ).flatMap { String(data: $0, encoding: .utf8) }.flatMap(Double.init).map(Date.init(timeIntervalSince1970:))
    }

    /// The visits and open tabs that were here at a switch of account with a date after it (a
    /// clock that was ahead, here or on another device, or is behind at the switch).
    /// `eligibleSince` alone would take them for new.
    struct DatedAhead: Codable {
        /// The newest visit row at the switch (row ids are never reused: a later one came after),
        /// and the latest visit date, as stored, when it is after the switch: a row up to both was
        /// here then.
        var visitID: Int64
        var visitedAt: String?
        /// Each such open tab's `lastActiveAt`: it stays until it is used again.
        var tabs: [String: Double]

        /// Leaves the visits that were here out of a query on `historyVisit`.
        var visitCondition: String? { visitedAt == nil ? nil : "NOT (id <= ? AND visitedAt <= ?)" }
        var visitArguments: StatementArguments { visitedAt.map { [visitID, $0] } ?? [] }

        func holds(tab id: String, lastActiveAt: Date) -> Bool {
            tabs[id].map { abs($0 - lastActiveAt.timeIntervalSince1970) < 0.002 } ?? false
        }
    }

    static func datedAhead(in db: Database) throws -> DatedAhead? {
        try Data.fetchOne(
            db, sql: "SELECT value FROM \(Schema.syncState) WHERE key = ?", arguments: [SyncSchema.datedAheadKey]
        ).map { try JSONDecoder().decode(DatedAhead.self, from: $0) }
    }

    /// The visits an account synced with: rows after `after`, up to `upTo`. Kept across switches,
    /// so back on that account a delete of a page it held still reaches it.
    struct VisitSpan: Codable {
        var account: String
        var after: Int64
        var upTo: Int64
    }

    private static func visitSpans(in db: Database) throws -> [VisitSpan] {
        try Data.fetchOne(
            db, sql: "SELECT value FROM \(Schema.syncState) WHERE key = ?", arguments: [SyncSchema.visitSpansKey]
        ).map { try JSONDecoder().decode([VisitSpan].self, from: $0) } ?? []
    }

    /// Sync stops for the current account: notes the visits it synced with, or, after a purge
    /// (`emptied`), that it holds none.
    private static func closeVisitSpan(emptied: Bool, in db: Database) throws {
        guard let account = try storedAccount(in: db) else { return }
        var spans = try visitSpans(in: db)
        if emptied {
            // Only removes: a purge's reset must work where a new row can't be written.
            guard spans.contains(where: { $0.account == account }) else { return }
            spans.removeAll { $0.account == account }
            guard !spans.isEmpty else {
                try db.execute(sql: "DELETE FROM \(Schema.syncState) WHERE key = ?", arguments: [SyncSchema.visitSpansKey])
                return
            }
            try db.execute(
                sql: "UPDATE \(Schema.syncState) SET value = ? WHERE key = ?",
                arguments: [try JSONEncoder().encode(spans), SyncSchema.visitSpansKey])
            return
        }
        // Already stopped: visits made since are no account's. A switch made by a build without
        // `datedAhead` left no row to start from.
        guard try readSyncTracking(db) else { return }
        let ahead = try datedAhead(in: db)
        let switched = try eligibleSince(in: db) != nil
        guard ahead != nil || !switched else { return }
        let after = ahead?.visitID ?? 0
        let upTo = try Int64.fetchOne(db, sql: "SELECT MAX(id) FROM \(Schema.historyVisit)") ?? 0
        guard upTo > after else { return }
        spans.removeAll { $0.account == account && $0.after == after }
        spans.append(VisitSpan(account: account, after: after, upTo: upTo))
        try db.execute(
            sql: "INSERT OR REPLACE INTO \(Schema.syncState) (key, value) VALUES (?, ?)",
            arguments: [SyncSchema.visitSpansKey, try JSONEncoder().encode(spans)])
    }

    /// Whether the current account can hold the page at `url`: there was no switch, it has a
    /// record for it, or a visit here came after the switch (made here or fetched, whatever its
    /// date) or while this account synced before.
    static func accountCanHold(page url: String, in db: Database) throws -> Bool {
        guard let since = try eligibleSince(in: db) else { return true }
        if try Bool.fetchOne(
            db, sql: "SELECT EXISTS (SELECT 1 FROM \(Schema.syncRecord) WHERE kind = ? AND key = ?)",
            arguments: [SyncKind.historyPage.rawValue, url]) == true { return true }
        var condition = "visitedAt >= ?"
        var arguments: StatementArguments = [url, since]
        if let ahead = try datedAhead(in: db) {
            if let notHere = ahead.visitCondition {
                condition += " AND \(notHere)"
                arguments += ahead.visitArguments
            }
            condition = "(\(condition)) OR id > ?"
            arguments += [ahead.visitID]
        }
        if let account = try storedAccount(in: db) {
            for span in try visitSpans(in: db) where span.account == account {
                condition += " OR (id > ? AND id <= ?)"
                arguments += [span.after, span.upTo]
            }
        }
        return try Bool.fetchOne(
            db, sql: "SELECT EXISTS (SELECT 1 FROM \(Schema.historyVisit) WHERE url = ? AND (\(condition)))",
            arguments: arguments) ?? false
    }

    /// The account holds the page at `url`: the deletes of it that stayed here go to it too.
    private static func releaseHistoryClears(of url: URL, in db: Database) throws {
        let kind = SyncKind.historyClear.rawValue
        let rows = try Row.fetchAll(
            db,
            sql: """
            SELECT c.id, c.toDate FROM \(Schema.syncExcluded) x JOIN \(Schema.syncHistoryClear) c ON c.id = x.key
            WHERE x.kind = ? AND c.url = ?
            """,
            arguments: [kind, url.absoluteString])
        for row in rows {
            let id: String = row[0]
            let to: Date = row[1]
            try db.execute(sql: "DELETE FROM \(Schema.syncExcluded) WHERE kind = ? AND key = ?", arguments: [kind, id])
            try db.execute(
                sql: "INSERT OR REPLACE INTO \(Schema.syncOutbox) (kind, key, changedAt) VALUES (?, ?, ?)", arguments: [kind, id, to])
        }
    }

    /// Notes the newest visit at the switch at `now`, and what is dated after it (usually nothing).
    private static func noteDatedAhead(of now: Date, in db: Database) throws {
        let visitedAt = try String.fetchOne(
            db, sql: "SELECT visitedAt FROM \(Schema.historyVisit) WHERE visitedAt >= ? ORDER BY visitedAt DESC LIMIT 1",
            arguments: [now])
        var tabs: [String: Double] = [:]
        for row in try Row.fetchAll(
            db, sql: "SELECT id, lastActiveAt FROM \(Schema.tab) WHERE lastActiveAt >= ?", arguments: [now]) {
            let lastActiveAt: Date = row[1]
            tabs[row[0] as String] = lastActiveAt.timeIntervalSince1970
        }
        let ahead = DatedAhead(
            visitID: try Int64.fetchOne(db, sql: "SELECT MAX(id) FROM \(Schema.historyVisit)") ?? 0, visitedAt: visitedAt, tabs: tabs)
        try db.execute(
            sql: "INSERT OR REPLACE INTO \(Schema.syncState) (key, value) VALUES (?, ?)",
            arguments: [SyncSchema.datedAheadKey, try JSONEncoder().encode(ahead)])
    }

    /// Whether this database's changes are being tracked for iCloud.
    public var isSyncTracking: Bool { syncFlags.isTracking }

    // MARK: Starting and stopping

    /// Starts tracking changes (a first sync for this account) and marks every synced thing this
    /// database holds, so the first send uploads them all: favorites, their order, the reading
    /// list, the pages visited in `FixedChoices.historySyncWindow`, profiles and this device's tabs.
    /// Returns how many were marked.
    /// With `markingExisting` false (an iCloud account other than the one this device synced
    /// with before), only changes from now on are sent.
    @discardableResult
    /// `account` is recorded in the same transaction, so the database counts as started for that
    /// account only once its exclusions (or marks) are in.
    /// With `resetting` (the database last started for another account), everything it kept for
    /// that account goes first, in the same transaction: its outbox, record names, history deletes
    /// and other devices' tabs never reach the new one.
    public func startSyncTracking(
        account: String? = nil, markingExisting: Bool = true, resetting: Bool = false, now: Date = Date()
    ) async throws -> Int {
        let flags = syncFlags
        return try await writer.write { db in
            if resetting { try Self.forgetAccountState(in: db) }
            try db.execute(
                sql: "INSERT OR REPLACE INTO \(Schema.syncState) (key, value) VALUES (?, ?)",
                arguments: [SyncSchema.trackingKey, Data([1])]
            )
            if let account {
                try db.execute(
                    sql: "INSERT OR REPLACE INTO \(Schema.syncState) (key, value) VALUES (?, ?)",
                    arguments: [SyncSchema.accountKey, Data(account.utf8)])
                try Self.replayHeldHistoryClears(for: account, in: db)
            }
            flags.setTracking(true)
            guard markingExisting else {
                // Another account: what is here now stays here.
                for (kind, table, column) in [
                    (SyncKind.favorite, Schema.favorite, "url"), (.readingItem, Schema.readingListItem, "url"),
                    (.profile, Schema.profile, "id"), (.package, Schema.package, "key"),
                ] {
                    try db.execute(
                        sql: "INSERT OR IGNORE INTO \(Schema.syncExcluded) (kind, key) SELECT ?, \(column) FROM \(table)",
                        arguments: [kind.rawValue])
                }
                try db.execute(
                    sql: "INSERT OR REPLACE INTO \(Schema.syncState) (key, value) VALUES (?, ?)",
                    arguments: [SyncSchema.eligibleSinceKey, Data(String(now.timeIntervalSince1970).utf8)])
                try Self.noteDatedAhead(of: now, in: db)
                return 0
            }
            return try Self.markEverything(now: now, in: db)
        }
    }

    /// Marks every synced thing again (iCloud lost the data: a zone deleted, encryption keys reset).
    /// Record names are forgotten, so each is saved as a new record. `kinds`: only the things kept
    /// in the zone iCloud lost (nil: all). The other zone's record names stay, so a delete waiting
    /// there still goes (this device's own record name always stays: `.unknownItem` renews it).
    @discardableResult
    public func markEverythingForSync(now: Date = Date(), kinds: Set<SyncKind>? = nil) async throws -> Int {
        try await writer.write { db in
            guard let kinds else {
                try db.execute(sql: "DELETE FROM \(Schema.syncRecord) WHERE kind != ?", arguments: [SyncKind.device.rawValue])
                try db.execute(sql: "DELETE FROM \(Schema.syncLoser)")
                return try Self.markEverything(now: now, in: db)
            }
            let forgotten = kinds.subtracting([.device]).map(\.rawValue).sorted()
            if !forgotten.isEmpty {
                let list = forgotten.map { _ in "?" }.joined(separator: ",")
                try db.execute(
                    sql: """
                    DELETE FROM \(Schema.syncLoser) WHERE winnerName IN
                    (SELECT recordName FROM \(Schema.syncRecord) WHERE kind IN (\(list)))
                    """,
                    arguments: StatementArguments(forgotten))
                try db.execute(
                    sql: "DELETE FROM \(Schema.syncRecord) WHERE kind IN (\(list))", arguments: StatementArguments(forgotten))
            }
            return try Self.markEverything(now: now, kinds: kinds, in: db)
        }
    }

    private static func markEverything(now: Date, kinds: Set<SyncKind>? = nil, in db: Database) throws -> Int {
        let outbox = Schema.syncOutbox
        // Existing data is stamped at the epoch: any real edit on another device wins over it.
        let stamp = Date(timeIntervalSince1970: 0)
        var count = 0
        func run(_ kind: SyncKind, _ sql: String, _ arguments: StatementArguments) throws {
            guard kinds?.contains(kind) ?? true else { return }
            try db.execute(sql: sql, arguments: arguments)
            count += db.changesCount
        }
        func wanted(_ kind: SyncKind) -> Bool { kinds?.contains(kind) ?? true }
        try run(
            .favorite, "INSERT OR IGNORE INTO \(outbox) (kind, key, changedAt) SELECT ?, url, ? FROM \(Schema.favorite)",
            [SyncKind.favorite.rawValue, stamp])
        if wanted(.favoritesOrder), try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM \"\(Schema.favorite)\"") ?? 0 > 0 {
            try run(
                .favoritesOrder, "INSERT OR IGNORE INTO \(outbox) (kind, key, changedAt) VALUES (?, '', ?)",
                [SyncKind.favoritesOrder.rawValue, stamp])
        }
        try run(
            .readingItem, "INSERT OR IGNORE INTO \(outbox) (kind, key, changedAt) SELECT ?, url, ? FROM \(Schema.readingListItem)",
            [SyncKind.readingItem.rawValue, stamp])
        try run(
            .package, "INSERT OR IGNORE INTO \(outbox) (kind, key, changedAt) SELECT ?, key, ? FROM \"\(Schema.package)\"",
            [SyncKind.package.rawValue, stamp])
        try run(
            .historyPage,
            """
            INSERT OR IGNORE INTO \(outbox) (kind, key, changedAt)
            SELECT ?, url, ? FROM \(Schema.historyPlace) WHERE lastVisitedAt >= ?
            """,
            [SyncKind.historyPage.rawValue, stamp, now.addingTimeInterval(-FixedChoices.historySyncWindow)])
        try run(
            .profile, "INSERT OR IGNORE INTO \(outbox) (kind, key, changedAt) SELECT ?, id, ? FROM \(Schema.profile)",
            [SyncKind.profile.rawValue, stamp])
        try run(
            .historyClear, "INSERT OR IGNORE INTO \(outbox) (kind, key, changedAt) SELECT ?, id, ? FROM \(Schema.syncHistoryClear)",
            [SyncKind.historyClear.rawValue, stamp])
        if wanted(.device), try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM \"\(Schema.tab)\" WHERE NOT \"isArchived\"") ?? 0 > 0 {
            try run(.device, "INSERT OR IGNORE INTO \(outbox) (kind, key, changedAt) VALUES (?, '', ?)", [SyncKind.device.rawValue, stamp])
        }
        return count
    }

    /// Stops tracking and forgets everything sync kept (the iCloud account signed out or
    /// changed): the outbox, the record names, the history deletes, other devices' tabs and the
    /// engine's state. The data itself (favorites, history, reading list) stays: it is the user's.
    /// This device's id stays too. History deletes not sent yet are held for the account
    /// (`holdingClears`); after a purge (false) they, and any held before, are dropped.
    public func stopSyncTracking(holdingClears: Bool = true) async throws {
        let flags = syncFlags
        try await writer.write { db in
            try Self.stopTracking(flags: flags, markDevicePurged: false, holdingClears: holdingClears, in: db)
        }
    }

    /// Stops tracking and forgets everything sync kept after the user deleted Plain's iCloud data,
    /// recording the purge marker in the same transaction so the daily refresh sends nothing until
    /// a tab change saves this device's record again.
    public func stopSyncTrackingAfterPurge() async throws {
        let flags = syncFlags
        try await writer.write { db in
            try Self.stopTracking(flags: flags, markDevicePurged: true, holdingClears: false, in: db)
        }
    }

    /// Records the purge marker and deletes any pending device outbox entry in one write, so
    /// neither a pre-purge outbox entry nor the daily refresh sends it until a later tab change.
    public func recordDevicePurge() async throws {
        let device = SyncEntity(.device, "")
        try await writer.write { db in
            try db.execute(
                sql: "INSERT OR REPLACE INTO \(Schema.syncState) (key, value) VALUES (?, ?)",
                arguments: [SyncSchema.devicePurgedKey, Data([1])])
            try db.execute(
                sql: "DELETE FROM \(Schema.syncOutbox) WHERE kind = ? AND key = ?",
                arguments: [device.kind.rawValue, device.key])
            // The account's iCloud data is gone: nothing a held history delete would clear.
            try Self.dropHeldHistoryClears(in: db)
        }
    }

    /// Forgets the history deletes held for the account this database last synced with (the user
    /// deleted Plain's iCloud data while sync was not running).
    public func dropHeldHistoryClears() async throws {
        try await writer.write { db in try Self.dropHeldHistoryClears(in: db) }
    }

    private static func stopTracking(flags: SyncFlags, markDevicePurged: Bool, holdingClears: Bool, in db: Database) throws {
        try Self.forgetAccountState(holdingClears: holdingClears, in: db)
        if markDevicePurged {
            try db.execute(
                sql: "INSERT OR REPLACE INTO \(Schema.syncState) (key, value) VALUES (?, ?)",
                arguments: [SyncSchema.devicePurgedKey, Data([1])])
        }
        flags.setTracking(false)
    }

    /// What sync kept for one account: the outbox, record names, merges, history deletes, other
    /// devices' tabs and the engine's state. Never the data, this device's id or which accounts it
    /// synced with. History deletes not sent yet are held for that account (`holdingClears`):
    /// forgotten, iCloud's copy of the visits they removed would come back with the next fetch.
    private static func forgetAccountState(holdingClears: Bool = true, in db: Database) throws {
        if holdingClears { try holdUnsentHistoryClears(in: db) } else { try dropHeldHistoryClears(in: db) }
        try closeVisitSpan(emptied: !holdingClears, in: db)
        for table in [Schema.syncOutbox, Schema.syncRecord, Schema.syncLoser, Schema.syncHistoryClear, Schema.syncDevice] {
            try db.execute(sql: "DELETE FROM \(table)")
        }
        let kept = SyncSchema.keptKeys
        try db.execute(
            sql: "DELETE FROM \(Schema.syncState) WHERE key NOT IN (\(kept.map { _ in "?" }.joined(separator: ",")))",
            arguments: StatementArguments(kept))
    }

    /// One held history delete (`SyncSchema.heldHistoryClearsKey`), dates as seconds since 1970.
    private struct HeldHistoryClear: Codable {
        var id: String
        var url: String?
        var from: Double?
        var to: Double
    }

    private static func heldHistoryClears(in db: Database) throws -> [String: [HeldHistoryClear]] {
        guard let data = try Data.fetchOne(
            db, sql: "SELECT value FROM \(Schema.syncState) WHERE key = ?", arguments: [SyncSchema.heldHistoryClearsKey])
        else { return [:] }
        return (try? JSONDecoder().decode([String: [HeldHistoryClear]].self, from: data)) ?? [:]
    }

    private static func storeHeldHistoryClears(_ held: [String: [HeldHistoryClear]], in db: Database) throws {
        let kept = held.filter { !$0.value.isEmpty }
        if kept.isEmpty {
            try db.execute(sql: "DELETE FROM \(Schema.syncState) WHERE key = ?", arguments: [SyncSchema.heldHistoryClearsKey])
        } else {
            try db.execute(
                sql: "INSERT OR REPLACE INTO \(Schema.syncState) (key, value) VALUES (?, ?)",
                arguments: [SyncSchema.heldHistoryClearsKey, try JSONEncoder().encode(kept)])
        }
    }

    private static func storedAccount(in db: Database) throws -> String? {
        try Data.fetchOne(
            db, sql: "SELECT value FROM \(Schema.syncState) WHERE key = ?", arguments: [SyncSchema.accountKey]
        ).flatMap { String(data: $0, encoding: .utf8) }
    }

    /// Forgets the history deletes held for the account this database last synced with.
    private static func dropHeldHistoryClears(in db: Database) throws {
        guard let account = try storedAccount(in: db) else { return }
        var held = try heldHistoryClears(in: db)
        guard held.removeValue(forKey: account) != nil else { return }
        try storeHeldHistoryClears(held, in: db)
    }

    /// Keeps the history deletes still waiting in the outbox under the account they were made for.
    private static func holdUnsentHistoryClears(in db: Database) throws {
        guard let account = try storedAccount(in: db) else { return }
        let rows = try Row.fetchAll(
            db,
            sql: """
            SELECT c.id, c.url, c.fromDate, c.toDate FROM \(Schema.syncHistoryClear) c
            WHERE EXISTS (SELECT 1 FROM \(Schema.syncOutbox) o WHERE o.kind = ? AND o.key = c.id)
            OR EXISTS (SELECT 1 FROM \(Schema.syncExcluded) x WHERE x.kind = ? AND x.key = c.id)
            """,
            arguments: [SyncKind.historyClear.rawValue, SyncKind.historyClear.rawValue])
        guard !rows.isEmpty else { return }
        var held = try heldHistoryClears(in: db)
        var clears = held[account] ?? []
        let known = Set(clears.map(\.id))
        for row in rows {
            // By index: id, url, fromDate, toDate.
            let id: String = row[0]
            guard !known.contains(id) else { continue }
            let from: Date? = row[2]
            let to: Date = row[3]
            clears.append(HeldHistoryClear(id: id, url: row[1], from: from?.timeIntervalSince1970, to: to.timeIntervalSince1970))
        }
        held[account] = clears
        try storeHeldHistoryClears(held, in: db)
    }

    /// The history deletes held for `account` go back into the outbox, and into the deletes every
    /// fetched visit is checked against, before anything is fetched for it.
    private static func replayHeldHistoryClears(for account: String, in db: Database) throws {
        var held = try heldHistoryClears(in: db)
        guard let clears = held.removeValue(forKey: account) else { return }
        for clear in clears {
            let to = Date(timeIntervalSince1970: clear.to)
            try db.execute(
                sql: "INSERT OR IGNORE INTO \(Schema.syncHistoryClear) (id, url, fromDate, toDate) VALUES (?, ?, ?, ?)",
                arguments: [clear.id, clear.url, clear.from.map(Date.init(timeIntervalSince1970:)), to])
            try db.execute(
                sql: "INSERT OR IGNORE INTO \(Schema.syncOutbox) (kind, key, changedAt) VALUES (?, ?, ?)",
                arguments: [SyncKind.historyClear.rawValue, clear.id, to])
        }
        try storeHeldHistoryClears(held, in: db)
    }

    // MARK: State

    /// A value sync keeps (the engine's state, this device's id).
    public func syncState(_ key: String) async throws -> Data? {
        try await writer.read { db in
            try Data.fetchOne(db, sql: "SELECT value FROM \(Schema.syncState) WHERE key = ?", arguments: [key])
        }
    }

    public func setSyncState(_ key: String, _ value: Data?) async throws {
        try await writer.write { db in
            if let value {
                try db.execute(
                    sql: "INSERT OR REPLACE INTO \(Schema.syncState) (key, value) VALUES (?, ?)", arguments: [key, value])
            } else {
                try db.execute(sql: "DELETE FROM \(Schema.syncState) WHERE key = ?", arguments: [key])
            }
        }
    }

    /// This install's device id, made once and kept across sign-outs.
    public func syncDeviceID() async throws -> String {
        try await syncDeviceID(kept: nil).id
    }

    /// This install's device id. `kept`: the id this phone keeps outside the app (the Keychain,
    /// which outlives a deletion of Plain), so a reinstall takes over its earlier record instead
    /// of adding a device. Only lowercase UUIDs (`!OtherDevice.isPreFixDeviceRecordName`) are
    /// kept; an uppercase id from a pre-fix build is replaced once with a lowercase one, and its
    /// old record (`replaced`) is forgotten here and deleted from iCloud.
    ///
    /// When `keychainAvailable` is true and a lowercase stored id carries the bound marker
    /// (`SyncSchema.deviceIDBoundKey`), a database whose Keychain is empty (`kept == nil`) or holds
    /// a different lowercase id was restored onto another phone (or its Keychain was wiped): the
    /// phone uses its own kept id or makes a new lowercase one, and forgets the local device record
    /// row without returning the old name as `replaced`, because the original phone still owns that
    /// record in iCloud. Neither branch queues a device outbox entry while the purge marker
    /// (`SyncSchema.devicePurgedKey`) is set.
    public func syncDeviceID(kept: String?, keychainAvailable: Bool = false) async throws -> (id: String, replaced: String?) {
        try await writer.write { db in
            let stored = try Data.fetchOne(
                db, sql: "SELECT value FROM \(Schema.syncState) WHERE key = ?", arguments: [SyncSchema.deviceIDKey]
            ).flatMap { String(data: $0, encoding: .utf8) }
            let isBound = try Data.fetchOne(
                db, sql: "SELECT value FROM \(Schema.syncState) WHERE key = ?", arguments: [SyncSchema.deviceIDBoundKey]
            ) != nil
            let validKept = kept.flatMap { OtherDevice.isPreFixDeviceRecordName($0) ? nil : $0 }
            let validStored = stored.flatMap { OtherDevice.isPreFixDeviceRecordName($0) ? nil : $0 }
            let restored = keychainAvailable && isBound && validStored != nil
                && (kept == nil || (validKept != nil && validStored != validKept))
            let id: String
            if let validKept {
                id = validKept
            } else if let validStored, !restored {
                id = validStored
            } else {
                id = UUID().uuidString.lowercased()
            }
            if id != stored {
                try db.execute(
                    sql: "INSERT OR REPLACE INTO \(Schema.syncState) (key, value) VALUES (?, ?)",
                    arguments: [SyncSchema.deviceIDKey, Data(id.utf8)])
            }
            if validKept != nil {
                try db.execute(
                    sql: "INSERT OR REPLACE INTO \(Schema.syncState) (key, value) VALUES (?, ?)",
                    arguments: [SyncSchema.deviceIDBoundKey, Data([1])])
            } else if restored || validStored == nil {
                // This id is not confirmed in the Keychain yet: `markSyncDeviceIDBound` sets the
                // marker once the Keychain write lands.
                try db.execute(
                    sql: "DELETE FROM \(Schema.syncState) WHERE key = ?", arguments: [SyncSchema.deviceIDBoundKey])
            }
            let isPurged = try Data.fetchOne(
                db, sql: "SELECT value FROM \(Schema.syncState) WHERE key = ?", arguments: [SyncSchema.devicePurgedKey]
            ) != nil
            let device = SyncEntity(.device, "")
            let replaced: String?
            if restored {
                // Another phone still owns the restored database's device record: forget it here
                // and send a fresh record under `id`, never deleting the old one from iCloud.
                try db.execute(
                    sql: "DELETE FROM \(Schema.syncRecord) WHERE kind = ? AND key = ?",
                    arguments: [device.kind.rawValue, device.key])
                if !isPurged {
                    try db.execute(
                        sql: "INSERT OR IGNORE INTO \(Schema.syncOutbox) (kind, key, changedAt) VALUES (?, ?, ?)",
                        arguments: [device.kind.rawValue, device.key, Date()])
                }
                replaced = nil
            } else {
                replaced = try String.fetchOne(
                    db, sql: "SELECT recordName FROM \(Schema.syncRecord) WHERE kind = ? AND key = ? AND recordName != ?",
                    arguments: [device.kind.rawValue, device.key, id])
                if let replaced {
                    try db.execute(sql: "DELETE FROM \(Schema.syncRecord) WHERE recordName = ?", arguments: [replaced])
                    if !isPurged {
                        try db.execute(
                            sql: "INSERT OR IGNORE INTO \(Schema.syncOutbox) (kind, key, changedAt) VALUES (?, ?, ?)",
                            arguments: [device.kind.rawValue, device.key, Date()])
                    }
                    try Self.addSyncStateNames([replaced], to: SyncSchema.retiredDeviceIDsKey, in: db)
                }
            }
            // Its own record is never another device here, nor pending deletion.
            try db.execute(sql: "DELETE FROM \(Schema.syncDevice) WHERE id = ?", arguments: [id])
            try Self.removeSyncStateName(id, from: SyncSchema.retiredDeviceIDsKey, in: db)
            return (id, replaced)
        }
    }

    /// Marks the stored device id as written to this phone's Keychain, so a later launch with an
    /// empty Keychain knows this database was restored onto another phone.
    public func markSyncDeviceIDBound() async throws {
        try await setSyncState(SyncSchema.deviceIDBoundKey, Data([1]))
    }

    /// The server time of this device's last saved Device record, kept across launches so a fast
    /// local clock never hides or prunes other devices early; nil when none has been recorded.
    public func syncServerTime() async throws -> Date? {
        try await syncState(SyncSchema.serverTimeKey)
            .flatMap { String(data: $0, encoding: .utf8) }
            .flatMap(Double.init)
            .map(Date.init(timeIntervalSince1970:))
    }

    /// Records the server time of this device's last saved Device record, keeping the newest time
    /// observed.
    public func recordSyncServerTime(_ date: Date) async throws {
        try await writer.write { db in
            let stored = try Data.fetchOne(
                db, sql: "SELECT value FROM \(Schema.syncState) WHERE key = ?", arguments: [SyncSchema.serverTimeKey]
            ).flatMap { String(data: $0, encoding: .utf8) }.flatMap(Double.init).map(Date.init(timeIntervalSince1970:))
            if let stored, stored >= date { return }
            try db.execute(
                sql: "INSERT OR REPLACE INTO \(Schema.syncState) (key, value) VALUES (?, ?)",
                arguments: [SyncSchema.serverTimeKey, Data(String(date.timeIntervalSince1970).utf8)])
        }
    }

    /// When this device's tabs last reached iCloud (its record's last save); nil: never.
    public func syncDeviceSentAt() async throws -> Date? {
        try await writer.read { db in
            try Date.fetchOne(
                db, sql: "SELECT modifiedAt FROM \(Schema.syncRecord) WHERE kind = ? AND key = '' AND systemFields IS NOT NULL",
                arguments: [SyncKind.device.rawValue])
        }
    }

    /// This phone's own earlier Device record names whose delete in iCloud has not been
    /// acknowledged yet.
    public func retiredDeviceIDs() async throws -> [String] {
        try await writer.read { db in
            try Self.syncStateNames(SyncSchema.retiredDeviceIDsKey, in: db)
        }
    }

    /// Records that a retired own Device record delete was acknowledged by iCloud, clearing `name`
    /// from the pending delete set.
    public func deviceDeleteDone(_ name: String) async throws {
        try await writer.write { db in
            try Self.removeSyncStateName(name, from: SyncSchema.retiredDeviceIDsKey, in: db)
        }
    }

    private static func syncStateNames(_ key: String, in db: Database) throws -> [String] {
        guard let data = try Data.fetchOne(
            db, sql: "SELECT value FROM \(Schema.syncState) WHERE key = ?", arguments: [key])
        else { return [] }
        return (try? JSONDecoder().decode([String].self, from: data)) ?? []
    }

    private static func addSyncStateNames(_ names: [String], to key: String, in db: Database) throws {
        guard !names.isEmpty else { return }
        let updated = Set(try syncStateNames(key, in: db)).union(names).sorted()
        try db.execute(
            sql: "INSERT OR REPLACE INTO \(Schema.syncState) (key, value) VALUES (?, ?)",
            arguments: [key, try JSONEncoder().encode(updated)])
    }

    private static func removeSyncStateName(_ name: String, from key: String, in db: Database) throws {
        try removeSyncStateNames([name], from: key, in: db)
    }

    private static func removeSyncStateNames(_ removed: Set<String>, from key: String, in db: Database) throws {
        guard !removed.isEmpty else { return }
        var names = try syncStateNames(key, in: db)
        let before = names.count
        names.removeAll { removed.contains($0) }
        guard names.count != before else { return }
        if names.isEmpty {
            try db.execute(sql: "DELETE FROM \(Schema.syncState) WHERE key = ?", arguments: [key])
        } else {
            try db.execute(
                sql: "INSERT OR REPLACE INTO \(Schema.syncState) (key, value) VALUES (?, ?)",
                arguments: [key, try JSONEncoder().encode(names)])
        }
    }

    // MARK: Outbox

    /// Things changed here and not sent yet, oldest change first.
    public func syncOutbox(limit: Int = 10_000) async throws -> [SyncChange] {
        try await writer.read { db in
            try Row.fetchAll(
                db, sql: "SELECT revision, kind, key, changedAt FROM \(Schema.syncOutbox) ORDER BY revision LIMIT ?", arguments: [limit]
            ).compactMap(Self.change)
        }
    }

    /// The outbox's size now and after every change to it, from any writer: sync sends soon after.
    /// Ends when the consuming task is cancelled.
    public func syncOutboxChanges() -> AsyncStream<Int> {
        // Every commit that touched the outbox reports its size, equal to the last one or not
        // (no duplicate removal): a change that keeps the count is still a change to send.
        let observation = writer.observe(tracking: [Schema.syncOutbox], removeDuplicates: false) { db in
            try Int.fetchOne(db, sql: "SELECT count(*) FROM \(Schema.syncOutbox)") ?? 0
        }
        return AsyncStream { continuation in
            let task = Task {
                do {
                    for try await count in observation where count > 0 {
                        continuation.yield(count)
                    }
                } catch {}
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private static func change(_ row: Row) -> SyncChange? {
        // By index: revision, kind, key, changedAt (every caller selects them in this order).
        guard let kind = SyncKind(rawValue: row[1] as String) else { return nil }
        return SyncChange(entity: SyncEntity(kind, row[2] as String), changedAt: row[3] as Date, revision: row[0] as Int64)
    }

    /// `entity`'s change waiting to be sent, if any.
    public func pendingSyncChange(_ entity: SyncEntity) async throws -> SyncChange? {
        try await writer.read { db in
            try Row.fetchOne(
                db, sql: "SELECT revision, kind, key, changedAt FROM \(Schema.syncOutbox) WHERE kind = ? AND key = ?",
                arguments: [entity.kind.rawValue, entity.key]
            ).flatMap(Self.change)
        }
    }

    static func pendingChange(_ entity: SyncEntity, in db: Database) throws -> Date? {
        try Date.fetchOne(
            db, sql: "SELECT changedAt FROM \(Schema.syncOutbox) WHERE kind = ? AND key = ?",
            arguments: [entity.kind.rawValue, entity.key]
        )
    }

    /// `entity`'s change of `revision` was sent: its outbox entry goes, unless it changed again
    /// since (a newer revision). Nil drops it whatever it holds (refused for good).
    public func markSyncSent(_ entity: SyncEntity, revision: Int64?) async throws {
        try await writer.write { db in
            if let revision {
                try db.execute(
                    sql: "DELETE FROM \(Schema.syncOutbox) WHERE kind = ? AND key = ? AND revision = ?",
                    arguments: [entity.kind.rawValue, entity.key, revision]
                )
            } else {
                try db.execute(
                    sql: "DELETE FROM \(Schema.syncOutbox) WHERE kind = ? AND key = ?", arguments: [entity.kind.rawValue, entity.key])
            }
        }
    }

    /// Marks `entity` to be sent again (a conflict: ours goes again over the server's).
    public func markForSync(_ entity: SyncEntity, at date: Date = Date()) async throws {
        try await writer.write { db in
            try db.execute(
                sql: "INSERT OR IGNORE INTO \(Schema.syncOutbox) (kind, key, changedAt) VALUES (?, ?, ?)",
                arguments: [entity.kind.rawValue, entity.key, date]
            )
        }
    }

    // MARK: Records

    /// `entity`'s record name: the one it has, or a new one (`proposed`, else a random UUID) when
    /// `creating`.
    public func syncRecordName(for entity: SyncEntity, creating: Bool = true, proposed: String? = nil) async throws -> String? {
        if !creating {
            return try await writer.read { db in
                try String.fetchOne(
                    db, sql: "SELECT recordName FROM \(Schema.syncRecord) WHERE kind = ? AND key = ?",
                    arguments: [entity.kind.rawValue, entity.key])
            }
        }
        return try await writer.write { db in
            if let name = try String.fetchOne(
                db, sql: "SELECT recordName FROM \(Schema.syncRecord) WHERE kind = ? AND key = ?",
                arguments: [entity.kind.rawValue, entity.key]) {
                return name
            }
            let name = proposed ?? UUID().uuidString
            try db.execute(
                sql: "INSERT INTO \(Schema.syncRecord) (kind, key, recordName) VALUES (?, ?, ?)",
                arguments: [entity.kind.rawValue, entity.key, name]
            )
            return name
        }
    }

    /// Reads snapshots for `changes` in a single read transaction, avoiding per-item transactions
    /// during `pushOutbox`.
    public func syncOutboxSnapshots(for changes: [SyncChange], now: Date = Date()) async throws -> [SyncOutboxSnapshot] {
        guard !changes.isEmpty else { return [] }
        return try await writer.read { db in
            let since = try Self.eligibleSince(in: db)
            let recordStatement = try db.cachedStatement(
                sql: "SELECT recordName, systemFields, lastHash FROM \(Schema.syncRecord) WHERE kind = ? AND key = ?"
            )
            let excludedStatement = try db.cachedStatement(
                sql: "SELECT EXISTS (SELECT 1 FROM \(Schema.syncExcluded) WHERE kind = ? AND key = ?)"
            )
            var snapshots: [SyncOutboxSnapshot] = []
            snapshots.reserveCapacity(changes.count)
            for change in changes {
                let entity = change.entity
                do {
                    var recordName: String?
                    var systemFields: Data?
                    var lastHash: String?
                    if let recordRow = try Row.fetchCursor(
                        recordStatement, arguments: [entity.kind.rawValue, entity.key]).next() {
                        recordName = recordRow[0]
                        systemFields = recordRow[1]
                        lastHash = recordRow[2]
                    }
                    let excluded = try Bool.fetchOne(excludedStatement, arguments: [entity.kind.rawValue, entity.key]) ?? false
                    let value: SyncSnapshot.Value = excluded
                        ? .excluded
                        : try Self.payload(for: entity, now: now, checkExcluded: false, eligibleSince: .some(since), in: db)
                            .map { .value($0) } ?? Self.absent(entity, in: db)
                    snapshots.append(SyncOutboxSnapshot(
                        change: change, recordName: recordName, value: value,
                        systemFields: systemFields, lastHash: lastHash))
                } catch {
                    // A read that failed is not a deletion: skip only this item so one
                    // undecodable row never stalls unrelated outbox items.
                    continue
                }
            }
            return snapshots
        }
    }

    /// Commits a batched `pushOutbox` pass in one write transaction: marks already-settled outbox
    /// items sent, creates record names for new items, and takes losers for echoed winners.
    public func commitSyncPush(
        markSent: [(entity: SyncEntity, revision: Int64)],
        createRecordNames: [(entity: SyncEntity, proposed: String?)],
        takeLosersFor winners: [String]
    ) async throws -> (createdNames: [SyncEntity: String], losers: [String: [String]]) {
        guard !markSent.isEmpty || !createRecordNames.isEmpty || !winners.isEmpty else {
            return ([:], [:])
        }
        return try await writer.write { db in
            if !markSent.isEmpty {
                let deleteOutbox = try db.cachedStatement(
                    sql: "DELETE FROM \(Schema.syncOutbox) WHERE kind = ? AND key = ? AND revision = ?"
                )
                for item in markSent {
                    try deleteOutbox.execute(arguments: [item.entity.kind.rawValue, item.entity.key, item.revision])
                }
            }
            var createdNames: [SyncEntity: String] = [:]
            if !createRecordNames.isEmpty {
                createdNames.reserveCapacity(createRecordNames.count)
                let selectName = try db.cachedStatement(
                    sql: "SELECT recordName FROM \(Schema.syncRecord) WHERE kind = ? AND key = ?"
                )
                let insertName = try db.cachedStatement(
                    sql: "INSERT INTO \(Schema.syncRecord) (kind, key, recordName) VALUES (?, ?, ?)"
                )
                for item in createRecordNames {
                    if let existing = try String.fetchOne(
                        selectName, arguments: [item.entity.kind.rawValue, item.entity.key]) {
                        createdNames[item.entity] = existing
                    } else {
                        let name = item.proposed ?? UUID().uuidString
                        try insertName.execute(arguments: [item.entity.kind.rawValue, item.entity.key, name])
                        createdNames[item.entity] = name
                    }
                }
            }
            var losersByWinner: [String: [String]] = [:]
            if !winners.isEmpty {
                let selectLosers = try db.cachedStatement(
                    sql: "SELECT recordName FROM \(Schema.syncLoser) WHERE winnerName = ?"
                )
                let deleteLosers = try db.cachedStatement(
                    sql: "DELETE FROM \(Schema.syncLoser) WHERE winnerName = ?"
                )
                for winner in winners {
                    let losers = try String.fetchAll(selectLosers, arguments: [winner])
                    if !losers.isEmpty {
                        try deleteLosers.execute(arguments: [winner])
                        losersByWinner[winner] = losers
                    }
                }
            }
            return (createdNames, losersByWinner)
        }
    }

    /// Applies a batch of acknowledged saves in one write transaction: updates system fields,
    /// clears outbox revisions, collects merged losers, updates stored favorites order if saved,
    /// and clears the device purge marker if this device's record was saved.
    public func recordSyncSaves(_ saves: [SyncSavedRecord]) async throws -> SyncSavedBatchResult {
        guard !saves.isEmpty else { return SyncSavedBatchResult(losers: [:], savedDeviceRecordNames: []) }
        return try await writer.write { db in
            let updateRecord = try db.cachedStatement(
                sql: """
                UPDATE \(Schema.syncRecord) SET systemFields = ?, lastHash = COALESCE(?, lastHash),
                    modifiedAt = COALESCE(?, modifiedAt)
                WHERE recordName = ?
                """
            )
            let selectEntity = try db.cachedStatement(
                sql: "SELECT kind, key FROM \(Schema.syncRecord) WHERE recordName = ?"
            )
            let selectLosers = try db.cachedStatement(
                sql: "SELECT recordName FROM \(Schema.syncLoser) WHERE winnerName = ?"
            )
            let deleteLosers = try db.cachedStatement(
                sql: "DELETE FROM \(Schema.syncLoser) WHERE winnerName = ?"
            )
            let deleteOutbox = try db.cachedStatement(
                sql: "DELETE FROM \(Schema.syncOutbox) WHERE kind = ? AND key = ? AND revision = ?"
            )
            var losersByWinner: [String: [String]] = [:]
            var savedDeviceRecordNames: [String] = []
            var savedFavoritesOrder = false
            var changedSince = false
            let pendingStatement = try db.cachedStatement(
                sql: "SELECT EXISTS (SELECT 1 FROM \(Schema.syncOutbox) WHERE kind = ? AND key = ?)")
            for save in saves {
                try updateRecord.execute(arguments: [save.systemFields, save.hash, save.modifiedAt, save.recordName])
                let entity: SyncEntity?
                if let row = try Row.fetchCursor(selectEntity, arguments: [save.recordName]).next(),
                   let kind = SyncKind(rawValue: row[0] as String) {
                    entity = SyncEntity(kind, row[1] as String)
                } else {
                    entity = nil
                }
                if save.hash != nil, entity?.kind == .favoritesOrder {
                    savedFavoritesOrder = true
                }
                let losers = try String.fetchAll(selectLosers, arguments: [save.recordName])
                if !losers.isEmpty {
                    try deleteLosers.execute(arguments: [save.recordName])
                    losersByWinner[save.recordName] = losers
                }
                if let entity {
                    if let revision = save.revision {
                        try deleteOutbox.execute(arguments: [entity.kind.rawValue, entity.key, revision])
                        if try Bool.fetchOne(pendingStatement, arguments: [entity.kind.rawValue, entity.key]) == true {
                            changedSince = true
                        }
                    }
                    if entity.kind == .device {
                        savedDeviceRecordNames.append(save.recordName)
                    }
                }
            }
            if savedFavoritesOrder {
                try Self.storeFavoritesOrder(try Self.favoritesInOrder(db).map(\.url.absoluteString), in: db)
            }
            if !savedDeviceRecordNames.isEmpty {
                try db.execute(
                    sql: "DELETE FROM \(Schema.syncState) WHERE key = ?",
                    arguments: [SyncSchema.devicePurgedKey])
            }
            return SyncSavedBatchResult(
                losers: losersByWinner, savedDeviceRecordNames: savedDeviceRecordNames, changedSince: changedSince)
        }
    }

    /// Forgets a batch of deleted (or already-missing) records in one write transaction. Returns
    /// whether a deleted thing changed again meanwhile (added back: it needs another push).
    @discardableResult
    public func forgetSyncDeleted(_ deletions: [SyncDeletedRecord]) async throws -> Bool {
        guard !deletions.isEmpty else { return false }
        return try await writer.write { db in
            let selectEntity = try db.cachedStatement(
                sql: "SELECT kind, key FROM \(Schema.syncRecord) WHERE recordName = ?"
            )
            let deleteRecord = try db.cachedStatement(
                sql: "DELETE FROM \(Schema.syncRecord) WHERE recordName = ?"
            )
            let deleteOutbox = try db.cachedStatement(
                sql: "DELETE FROM \(Schema.syncOutbox) WHERE kind = ? AND key = ? AND revision = ?"
            )
            var plainNames: Set<String> = []
            var changedSince = false
            let pendingStatement = try db.cachedStatement(
                sql: "SELECT EXISTS (SELECT 1 FROM \(Schema.syncOutbox) WHERE kind = ? AND key = ?)")
            for item in deletions {
                let found: (SyncKind, String)?
                if let row = try Row.fetchCursor(selectEntity, arguments: [item.recordName]).next(),
                   let kind = SyncKind(rawValue: row[0] as String) {
                    found = (kind, row[1] as String)
                } else {
                    found = nil
                }
                if let (kind, key) = found {
                    try deleteRecord.execute(arguments: [item.recordName])
                    if let revision = item.revision {
                        try deleteOutbox.execute(arguments: [kind.rawValue, key, revision])
                        if try Bool.fetchOne(pendingStatement, arguments: [kind.rawValue, key]) == true { changedSince = true }
                    }
                }
                if item.isPlainZone {
                    plainNames.insert(item.recordName)
                }
            }
            if !plainNames.isEmpty {
                try Self.removeSyncStateNames(plainNames, from: SyncSchema.retiredDeviceIDsKey, in: db)
            }
            return changedSince
        }
    }

    /// The thing a record name stands for here.
    public func syncEntity(forRecordName name: String) async throws -> SyncEntity? {
        try await writer.read { db in try Self.entity(forRecordName: name, in: db) }
    }

    static func entity(forRecordName name: String, in db: Database) throws -> SyncEntity? {
        guard let row = try Row.fetchOne(
            db, sql: "SELECT kind, key FROM \(Schema.syncRecord) WHERE recordName = ?", arguments: [name]),
            let kind = SyncKind(rawValue: row["kind"])
        else { return nil }
        return SyncEntity(kind, row["key"])
    }

    /// The server's last system fields for the record, to save over it without a conflict.
    public func syncSystemFields(recordName: String) async throws -> Data? {
        try await writer.read { db in
            try Data.fetchOne(db, sql: "SELECT systemFields FROM \(Schema.syncRecord) WHERE recordName = ?", arguments: [recordName])
        }
    }

    /// The server saved the record: keep its system fields and the fingerprint of the value sent
    /// (nil keeps the one there). Returns the records merged into it, now safe to delete in iCloud.
    @discardableResult
    public func saveSyncSystemFields(
        _ data: Data, recordName: String, hash: String? = nil, modifiedAt: Date? = nil
    ) async throws -> [String] {
        try await writer.write { db in
            try db.execute(
                sql: """
                UPDATE \(Schema.syncRecord) SET systemFields = ?, lastHash = COALESCE(?, lastHash),
                    modifiedAt = COALESCE(?, modifiedAt)
                WHERE recordName = ?
                """,
                arguments: [data, hash, modifiedAt, recordName])
            // The order iCloud holds now is ours: later favorites are placed by it.
            if hash != nil, try Self.entity(forRecordName: recordName, in: db)?.kind == .favoritesOrder {
                try Self.storeFavoritesOrder(try Self.favoritesInOrder(db).map(\.url.absoluteString), in: db)
            }
            let losers = try String.fetchAll(
                db, sql: "SELECT recordName FROM \(Schema.syncLoser) WHERE winnerName = ?", arguments: [recordName])
            try db.execute(sql: "DELETE FROM \(Schema.syncLoser) WHERE winnerName = ?", arguments: [recordName])
            return losers
        }
    }

    /// Records merged into `winner`, now safe to delete in iCloud (the winner is there with the
    /// merged value).
    public func takeSyncLosers(winner: String) async throws -> [String] {
        try await writer.write { db in
            let losers = try String.fetchAll(
                db, sql: "SELECT recordName FROM \(Schema.syncLoser) WHERE winnerName = ?", arguments: [winner])
            try db.execute(sql: "DELETE FROM \(Schema.syncLoser) WHERE winnerName = ?", arguments: [winner])
            return losers
        }
    }

    /// The fingerprint of the value last sent or applied for the record.
    public func syncLastHash(recordName: String) async throws -> String? {
        try await writer.read { db in
            try String.fetchOne(db, sql: "SELECT lastHash FROM \(Schema.syncRecord) WHERE recordName = ?", arguments: [recordName])
        }
    }

    /// The record is gone from iCloud (deleted there, or by us): forget its name.
    public func forgetSyncRecord(_ name: String) async throws {
        try await writer.write { db in
            try db.execute(sql: "DELETE FROM \(Schema.syncRecord) WHERE recordName = ?", arguments: [name])
        }
    }

    /// Forgets this device's deleted record and queues a resend in one transaction unless the purge marker is set, returning whether a resend was queued.
    @discardableResult
    public func resendOwnDevice(recordName: String, at date: Date = Date()) async throws -> Bool {
        try await writer.write { db in
            try Self.resendOwnDevice(recordName: recordName, at: date, in: db)
        }
    }

    private static func resendOwnDevice(recordName: String, at date: Date, in db: Database) throws -> Bool {
        try db.execute(sql: "DELETE FROM \(Schema.syncRecord) WHERE recordName = ?", arguments: [recordName])
        let isPurged = try Data.fetchOne(
            db, sql: "SELECT value FROM \(Schema.syncState) WHERE key = ?", arguments: [SyncSchema.devicePurgedKey]
        ) != nil
        guard !isPurged else { return false }
        try db.execute(
            sql: "INSERT OR IGNORE INTO \(Schema.syncOutbox) (kind, key, changedAt) VALUES (?, ?, ?)",
            arguments: [SyncKind.device.rawValue, "", date]
        )
        return true
    }

    /// Record names of history deletes older than `FixedChoices.historyMaxAge`: no visit they
    /// cover is still kept on any device, so they go here and in iCloud. Pages whose record outlived
    /// the sync window are marked, so their record is deleted in iCloud (never on another device).
    public func expireSyncHistory(now: Date = Date()) async throws -> [String] {
        let cutoff = now.addingTimeInterval(-FixedChoices.historySyncWindow)
        let clearCutoff = now.addingTimeInterval(-FixedChoices.historyMaxAge)
        return try await writer.write { db in
            let ids = try String.fetchAll(
                db, sql: "SELECT id FROM \(Schema.syncHistoryClear) WHERE toDate < ?", arguments: [clearCutoff])
            var names: [String] = []
            for id in ids {
                try db.execute(sql: "DELETE FROM \(Schema.syncHistoryClear) WHERE id = ?", arguments: [id])
                try db.execute(
                    sql: "DELETE FROM \(Schema.syncExcluded) WHERE kind = ? AND key = ?", arguments: [SyncKind.historyClear.rawValue, id])
                if let name = try String.fetchOne(
                    db, sql: "SELECT recordName FROM \(Schema.syncRecord) WHERE kind = ? AND key = ?",
                    arguments: [SyncKind.historyClear.rawValue, id]) {
                    names.append(name)
                    try db.execute(sql: "DELETE FROM \(Schema.syncRecord) WHERE recordName = ?", arguments: [name])
                }
                try db.execute(
                    sql: "DELETE FROM \(Schema.syncOutbox) WHERE kind = ? AND key = ?", arguments: [SyncKind.historyClear.rawValue, id])
            }
            try db.execute(
                sql: """
                INSERT OR IGNORE INTO \(Schema.syncOutbox) (kind, key, changedAt)
                SELECT r.kind, r.key, ? FROM \(Schema.syncRecord) r
                LEFT JOIN \(Schema.historyPlace) p ON p.url = r.key
                WHERE r.kind = ? AND (p.url IS NULL OR p.lastVisitedAt < ?)
                """,
                arguments: [now, SyncKind.historyPage.rawValue, cutoff]
            )
            return names
        }
    }

    // MARK: Payloads

    /// What `entity` holds now, or nil when it is gone here (its record is deleted). A history
    /// page holds its visits in the sync window; with none it is gone.
    public func syncPayload(for entity: SyncEntity, now: Date = Date()) async throws -> SyncPayload? {
        try await writer.read { db in try Self.payload(for: entity, now: now, in: db) }
    }

    /// Everything a send of `entity` carries, read in one snapshot: the value (or that it is gone,
    /// or never to be sent), the change waiting here, and the server's system fields.
    public func syncSnapshot(for entity: SyncEntity, recordName: String?, now: Date = Date()) async throws -> SyncSnapshot {
        try await writer.read { db in
            let excluded = try Bool.fetchOne(
                db, sql: "SELECT EXISTS (SELECT 1 FROM \(Schema.syncExcluded) WHERE kind = ? AND key = ?)",
                arguments: [entity.kind.rawValue, entity.key]) ?? false
            let pending = try Row.fetchOne(
                db, sql: "SELECT revision, kind, key, changedAt FROM \(Schema.syncOutbox) WHERE kind = ? AND key = ?",
                arguments: [entity.kind.rawValue, entity.key]
            ).flatMap(Self.change)
            let row = try recordName.flatMap {
                try Row.fetchOne(db, sql: "SELECT systemFields, lastHash FROM \(Schema.syncRecord) WHERE recordName = ?", arguments: [$0])
            }
            let value: SyncSnapshot.Value = excluded
                ? .excluded : try Self.payload(for: entity, now: now, checkExcluded: false, in: db).map { .value($0) } ?? Self.absent(entity, in: db)
            var devicePurgeHeld = false
            if entity.kind == .device, pending == nil {
                devicePurgeHeld = try Data.fetchOne(
                    db, sql: "SELECT value FROM \(Schema.syncState) WHERE key = ?", arguments: [SyncSchema.devicePurgedKey]
                ) != nil
            }
            return SyncSnapshot(
                value: value, pending: pending, systemFields: row?["systemFields"], lastHash: row?["lastHash"],
                devicePurgeHeld: devicePurgeHeld)
        }
    }

    /// What a send reads for a thing with nothing to send: gone, or a page whose visits here are
    /// kept ones (`DatedAhead`), left alone in iCloud.
    private static func absent(_ entity: SyncEntity, in db: Database) throws -> SyncSnapshot.Value {
        guard entity.kind == .historyPage, let ahead = try datedAhead(in: db), let visitedAt = ahead.visitedAt,
              let since = try eligibleSince(in: db)
        else { return .gone }
        let kept = try Bool.fetchOne(
            db,
            sql: """
            SELECT EXISTS (SELECT 1 FROM \(Schema.historyVisit)
            WHERE url = ? AND visitedAt >= ? AND id <= ? AND visitedAt <= ?)
            """,
            arguments: [entity.key, since, ahead.visitID, visitedAt])
        return kept == true ? .excluded : .gone
    }

    private static func isExcluded(_ entity: SyncEntity, in db: Database) throws -> Bool {
        try Bool.fetchOne(
            db, sql: "SELECT EXISTS (SELECT 1 FROM \(Schema.syncExcluded) WHERE kind = ? AND key = ?)",
            arguments: [entity.kind.rawValue, entity.key]) ?? false
    }

    static func payload(
        for entity: SyncEntity, now: Date, checkExcluded: Bool = true, eligibleSince cachedSince: Date?? = nil, in db: Database
    ) throws -> SyncPayload? {
        // What this device had before another account: never sent to it. Only `favoritesOrder`
        // needs the full set of excluded favorites; every other kind checks its own key directly
        // (and `syncSnapshot` / `syncOutboxSnapshots` already checked it).
        if checkExcluded, entity.kind != .favoritesOrder {
            let excluded = try Bool.fetchOne(
                db, sql: "SELECT EXISTS (SELECT 1 FROM \(Schema.syncExcluded) WHERE kind = ? AND key = ?)",
                arguments: [entity.kind.rawValue, entity.key]) ?? false
            if excluded { return nil }
        }
        let since = try cachedSince ?? eligibleSince(in: db)
        switch entity.kind {
        case .favorite:
            guard let favorite = try Self.favorite(url: entity.key, in: db) else { return nil }
            return .favorite(url: favorite.url, title: favorite.title)
        case .favoritesOrder:
            // One the account holds too (it has a record) keeps its place in the account's order.
            let excluded = try Set(String.fetchAll(
                db,
                sql: """
                SELECT key FROM \(Schema.syncExcluded) WHERE kind = ?
                AND key NOT IN (SELECT key FROM \(Schema.syncRecord) WHERE kind = ?)
                """,
                arguments: [SyncKind.favorite.rawValue, SyncKind.favorite.rawValue]))
            let urls = try Self.favoritesInOrder(db).map(\.url)
                .filter { $0.absoluteString.count <= SyncLimits.url && !excluded.contains($0.absoluteString) }
                .prefix(SyncLimits.orderedFavorites)
            return urls.isEmpty ? nil : .favoritesOrder(Array(urls))
        case .readingItem:
            guard let item = try Self.readingListItem(url: entity.key, in: db) else { return nil }
            return .readingItem(SyncedReadingItem(
                url: item.url, title: item.title.map(SyncLimits.text), siteName: item.siteName.map(SyncLimits.text),
                excerpt: item.excerpt.map { String($0.prefix(SyncLimits.excerpt)) },
                addedAt: item.addedAt, readAt: item.readAt))
        case .package:
            guard let package = try Self.package(key: entity.key, in: db) else { return nil }
            return .package(SyncedPackage(
                key: package.key, code: package.code, carrier: package.carrier, name: SyncLimits.text(package.name),
                savedAt: package.savedAt, receivedAt: package.receivedAt,
                sourceURL: package.sourceURL.flatMap { $0.absoluteString.count <= SyncLimits.url ? $0 : nil },
                sourceTitle: package.sourceTitle.map(SyncLimits.text)))
        case .historyPage:
            guard let url = URL(string: entity.key) else { return nil }
            // Only after a switch of account that found visits dated after it.
            let ahead = since == nil ? nil : try datedAhead(in: db)
            let notHere = ahead?.visitCondition.map { " AND \($0)" } ?? ""
            let from = max(now.addingTimeInterval(-FixedChoices.historySyncWindow), since ?? .distantPast)
            var eligible: StatementArguments = [entity.key, from]
            if let ahead { eligible += ahead.visitArguments }
            var limited = eligible
            limited += [FixedChoices.historySyncVisitsPerPage]
            let rows = try Row.fetchAll(
                db,
                sql: """
                SELECT visitedAt, kind FROM \(Schema.historyVisit)
                WHERE url = ? AND visitedAt >= ?\(notHere) ORDER BY visitedAt DESC LIMIT ?
                """,
                arguments: limited
            )
            guard !rows.isEmpty else { return nil }
            let visits = rows.map { SyncedVisit(date: $0["visitedAt"], kind: VisitKind(rawValue: $0["kind"]) ?? .link) }.reversed()
            // The title of a visit that syncs, never the page's aggregate (it may hold a title seen
            // only before a switch to this account): none until such a visit has one.
            let title = try String.fetchOne(
                db,
                sql: """
                SELECT title FROM \(Schema.historyVisit)
                WHERE url = ? AND visitedAt >= ?\(notHere) AND title IS NOT NULL AND title != ''
                ORDER BY visitedAt DESC LIMIT 1
                """,
                arguments: eligible)
            return .historyPage(url: url, title: title.map(SyncLimits.text), visits: Array(visits))
        case .historyClear:
            guard let row = try Row.fetchOne(
                db, sql: "SELECT url, fromDate, toDate FROM \(Schema.syncHistoryClear) WHERE id = ?", arguments: [entity.key])
            else { return nil }
            let url: String? = row["url"]
            return .historyClear(SyncedHistoryClear(
                id: entity.key, url: url.flatMap(URL.init(string:)), from: row["fromDate"], to: row["toDate"]))
        case .profile:
            guard let row = try Row.fetchOne(
                db, sql: "SELECT id, name, position FROM \(Schema.profile) WHERE id = ?", arguments: [entity.key]),
                let id = UUID(uuidString: row["id"])
            else { return nil }
            return .profile(id: id, name: row["name"], position: row["position"])
        case .device:
            let ahead = since == nil ? nil : try datedAhead(in: db)
            let keptTabs = ahead?.tabs ?? [:]
            let rows = try Row.fetchAll(
                db,
                sql: """
                SELECT url, title, profileID, lastActiveAt\(keptTabs.isEmpty ? "" : ", id") FROM \(Schema.tab)
                WHERE NOT isArchived AND url IS NOT NULL AND lastActiveAt >= ? ORDER BY lastActiveAt DESC LIMIT ?
                """,
                arguments: [since ?? .distantPast, FixedChoices.deviceTabsLimit + keptTabs.count]
            ).filter { row in
                guard let ahead, !keptTabs.isEmpty else { return true }
                return !ahead.holds(tab: row["id"], lastActiveAt: row["lastActiveAt"])
            }.prefix(FixedChoices.deviceTabsLimit)
            let tabs = rows.compactMap { row -> DeviceTab? in
                let address: String = row["url"]
                guard address.count <= SyncLimits.url, let url = URL(string: address),
                      let profile = UUID(uuidString: row["profileID"])
                else { return nil }
                let title: String? = row["title"]
                return DeviceTab(url: url, title: title.map(SyncLimits.text), profileID: profile, lastActiveAt: row["lastActiveAt"])
            }
            return .device(tabs: tabs)
        }
    }

    // MARK: Applying other devices' changes

    /// Whether this database's value of `entity` wins over a fetched one (`localWins`).
    public func syncLocalWins(_ entity: SyncEntity, over payload: SyncPayload, modifiedAt: Date, now: Date = Date()) async throws -> Bool {
        try await writer.read { db in try Self.localWins(entity, over: payload, modifiedAt: modifiedAt, now: now, in: db) }
    }

    /// Applies a record fetched from iCloud. When the record holds a URL this database knows
    /// under another record, the smaller name stays on every device and the other goes once the
    /// merged winner is saved (two devices that saved one page converge on one record). A thing
    /// changed here after the record was written keeps the local version (it is sent next).
    public func applySyncRecord(
        recordName: String, payload: SyncPayload, modifiedAt: Date, systemFields: Data?, now: Date = Date()
    ) async throws {
        let flags = syncFlags
        let apply: @Sendable (any DatabaseWriter) async throws -> Void = { writer in
            try await writer.write { db in
                try flags.whileApplying {
                    _ = try Self.apply(
                        recordName: recordName, payload: payload, modifiedAt: modifiedAt, systemFields: systemFields,
                        now: now, deferFavoritesOrder: false, in: db)
                }
            }
        }
        switch payload {
        case .historyPage, .historyClear:
            // In the history writer's chain, after the visits it holds, so a cleared range is never
            // refilled by a late batch.
            let clearing = if case .historyClear = payload { true } else { false }
            try await historyRecorder.afterBufferedWrites(clearing: clearing, apply)
        default:
            try await apply(writer)
        }
    }

    /// Applies a batch of non-history records fetched from iCloud in a single write transaction,
    /// deferring `orderFavorites` to run at most once at the end of the batch. Returns any remote
    /// profiles that won over local state.
    @discardableResult
    public func applySyncRecords(
        _ records: [SyncIncomingRecord], now: Date = Date()
    ) async throws -> [SyncAppliedProfile] {
        guard !records.isEmpty else { return [] }
        let flags = syncFlags
        let hasHistory = records.contains { record in
            switch record.payload {
            case .historyPage, .historyClear: true
            default: false
            }
        }
        let run: @Sendable (any DatabaseWriter) async throws -> [SyncAppliedProfile] = { writer in
            try await writer.write { db in
                try flags.whileApplying {
                    try Self.applyBatch(records, now: now, in: db)
                }
            }
        }
        if hasHistory {
            let applied = Mutex<[SyncAppliedProfile]>([])
            try await historyRecorder.afterBufferedWrites(clearing: Self.holdsHistoryClear(records)) { writer in
                let result = try await run(writer)
                applied.withLock { $0 = result }
            }
            return applied.withLock { $0 }
        }
        return try await run(writer)
    }

    /// Applies a batch of history records (`.historyPage`, `.historyClear`) fetched from iCloud in
    /// one write transaction serialized after `historyRecorder`'s buffered local writes.
    public func applySyncHistoryRecords(_ records: [SyncIncomingRecord], now: Date = Date()) async throws {
        guard !records.isEmpty else { return }
        let flags = syncFlags
        try await historyRecorder.afterBufferedWrites(clearing: Self.holdsHistoryClear(records)) { writer in
            try await writer.write { db in
                try flags.whileApplying {
                    _ = try Self.applyBatch(records, now: now, in: db)
                }
            }
        }
    }

    /// Whether a fetched batch holds a history delete: an import under way stops, as for one
    /// made here (`HistoryRecorder.generation`).
    private static func holdsHistoryClear(_ records: [SyncIncomingRecord]) -> Bool {
        records.contains { if case .historyClear = $0.payload { true } else { false } }
    }

    private struct ApplyOutcome {
        var localIsNewer: Bool
        var insertedFavorite = false
        var appliedFavoritesOrder: [String]?
    }

    private static func applyBatch(
        _ records: [SyncIncomingRecord], now: Date, in db: Database
    ) throws -> [SyncAppliedProfile] {
        var appliedProfiles: [SyncAppliedProfile] = []
        var needsReorderFromStored = false
        var appliedFavoritesOrder: [String]?
        func flushPendingFavoritesOrder() throws {
            if let order = appliedFavoritesOrder {
                try Self.orderFavorites(by: order, in: db)
                appliedFavoritesOrder = nil
                needsReorderFromStored = false
            } else if needsReorderFromStored {
                if try Self.pendingChange(SyncEntity(.favoritesOrder, ""), in: db) == nil,
                   let data = try Data.fetchOne(
                       db, sql: "SELECT value FROM \(Schema.syncState) WHERE key = ?", arguments: [SyncSchema.favoritesOrderKey]),
                   let order = try? JSONDecoder().decode([String].self, from: data) {
                    try Self.orderFavorites(by: order, in: db)
                }
                needsReorderFromStored = false
            }
        }
        for record in records {
            // Materialize any deferred order before evaluating `localWins` for another
            // `.favoritesOrder`, so equal-timestamp conflict resolution fingerprints the exact
            // positions sequential processing would see.
            if case .favoritesOrder = record.payload, appliedFavoritesOrder != nil || needsReorderFromStored {
                try flushPendingFavoritesOrder()
            }
            let outcome = try Self.apply(
                recordName: record.recordName, payload: record.payload, modifiedAt: record.modifiedAt,
                systemFields: record.systemFields, now: now, deferFavoritesOrder: true, in: db)
            if case .profile(let id, let name, let position) = record.payload, !outcome.localIsNewer {
                appliedProfiles.append(SyncAppliedProfile(id: id, name: name, position: position))
            }
            if outcome.insertedFavorite { needsReorderFromStored = true }
            if let order = outcome.appliedFavoritesOrder { appliedFavoritesOrder = order }
        }
        try flushPendingFavoritesOrder()
        return appliedProfiles
    }

    private static func entity(of payload: SyncPayload) -> SyncEntity {
        switch payload {
        case .favorite(let url, _): SyncEntity(.favorite, url.absoluteString)
        case .favoritesOrder: SyncEntity(.favoritesOrder, "")
        case .readingItem(let item): SyncEntity(.readingItem, item.url.absoluteString)
        case .historyPage(let url, _, _): SyncEntity(.historyPage, url.absoluteString)
        case .historyClear(let clear): SyncEntity(.historyClear, clear.id)
        case .profile(let id, _, _): SyncEntity(.profile, id.uuidString)
        case .device: SyncEntity(.device, "")
        case .package(let package): SyncEntity(.package, package.key)
        }
    }

    /// Maps `recordName` to `entity`. When this database knows the entity under another name,
    /// the smaller name wins on every device: the other is queued for deletion once the winner is
    /// saved (`syncLoser`), and the entity is marked so the winner is sent with the merged value.
    private static func adopt(
        _ recordName: String, for entity: SyncEntity, systemFields: Data?, hash: String, modifiedAt: Date, in db: Database
    ) throws {
        // The name may stand for something else here (never expected; keys are immutable).
        if let other = try Self.entity(forRecordName: recordName, in: db), other != entity {
            try db.execute(sql: "DELETE FROM \(Schema.syncRecord) WHERE recordName = ?", arguments: [recordName])
        }
        let local = try String.fetchOne(
            db, sql: "SELECT recordName FROM \(Schema.syncRecord) WHERE kind = ? AND key = ?",
            arguments: [entity.kind.rawValue, entity.key])
        let winner: String
        if let local, local != recordName {
            winner = min(local, recordName)
            let loser = max(local, recordName)
            try db.execute(
                sql: "INSERT OR REPLACE INTO \(Schema.syncLoser) (recordName, winnerName) VALUES (?, ?)", arguments: [loser, winner])
            // The winner goes again with what both held.
            try db.execute(
                sql: "INSERT OR IGNORE INTO \(Schema.syncOutbox) (kind, key, changedAt) VALUES (?, ?, ?)",
                arguments: [entity.kind.rawValue, entity.key, modifiedAt]
            )
            guard winner == recordName else { return }
        } else {
            winner = recordName
        }
        // The stamp of the value held here stays: the caller compared it already.
        let stamp = try Date.fetchOne(
            db, sql: "SELECT modifiedAt FROM \(Schema.syncRecord) WHERE kind = ? AND key = ?",
            arguments: [entity.kind.rawValue, entity.key])
        try db.execute(
            sql: """
            INSERT OR REPLACE INTO \(Schema.syncRecord) (kind, key, recordName, systemFields, lastHash, modifiedAt)
            VALUES (?, ?, ?, ?, ?, ?)
            """,
            arguments: [entity.kind.rawValue, entity.key, winner, systemFields, hash, stamp]
        )
    }

    /// Whether this database's value of `entity` is newer than `incoming`, written at
    /// `modifiedAt`: by when each was written (a change waiting here, or the last value sent or
    /// applied), and for a tie by fingerprint, so every device picks the same one.
    static func localWins(_ entity: SyncEntity, over incoming: SyncPayload, modifiedAt: Date, now: Date, in db: Database) throws -> Bool {
        let pending = try pendingChange(entity, in: db)
        let stored = try Date.fetchOne(
            db, sql: "SELECT modifiedAt FROM \(Schema.syncRecord) WHERE kind = ? AND key = ?",
            arguments: [entity.kind.rawValue, entity.key])
        guard let local = [pending, stored].compactMap({ $0 }).max() else { return false }
        if local != modifiedAt { return local > modifiedAt }
        guard let mine = try payload(for: entity, now: now, in: db) else { return false }
        return mine.fingerprint > incoming.fingerprint
    }

    static func storeFavoritesOrder(_ urls: [String], in db: Database) throws {
        try db.execute(
            sql: "INSERT OR REPLACE INTO \(Schema.syncState) (key, value) VALUES (?, ?)",
            arguments: [SyncSchema.favoritesOrderKey, try JSONEncoder().encode(urls)])
    }

    /// Sorts the favorites by `urls`; favorites it doesn't name keep their order after them.
    static func orderFavorites(by urls: [String], in db: Database) throws {
        let rank = Dictionary(urls.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        let rows = try Row.fetchAll(db, sql: "SELECT id, url FROM \(Schema.favorite) ORDER BY position")
        let ordered = rows.enumerated().sorted { a, b in
            (rank[a.element[1] as String] ?? (urls.count + a.offset)) < (rank[b.element[1] as String] ?? (urls.count + b.offset))
        }
        let statement = try db.cachedStatement(sql: "UPDATE \(Schema.favorite) SET position = ? WHERE id = ?")
        for (position, row) in ordered.enumerated() {
            try statement.execute(arguments: [position, row.element[0] as Int64])
        }
    }

    @discardableResult
    private static func apply(
        recordName: String, payload: SyncPayload, modifiedAt: Date, systemFields: Data?, now: Date,
        deferFavoritesOrder: Bool = false, in db: Database
    ) throws -> ApplyOutcome {
        let entity = Self.entity(of: payload)
        // Changed here after the other device wrote it: ours wins and goes next. History merges
        // instead (union of visits), so it always applies. Compared before the record's
        // bookkeeping changes.
        let localIsNewer = try localWins(entity, over: payload, modifiedAt: modifiedAt, now: now, in: db)
        try adopt(recordName, for: entity, systemFields: systemFields, hash: payload.fingerprint, modifiedAt: modifiedAt, in: db)
        if !localIsNewer {
            try db.execute(
                sql: "UPDATE \(Schema.syncRecord) SET modifiedAt = ? WHERE kind = ? AND key = ?",
                arguments: [modifiedAt, entity.kind.rawValue, entity.key])
        }
        var outcome = ApplyOutcome(localIsNewer: localIsNewer)
        switch payload {
        case .favorite(let url, let title):
            guard !localIsNewer else { break }
            let favorite = "\"\(Schema.favorite)\""
            if try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM \(favorite) WHERE \"url\" = ?", arguments: [url]) ?? 0 > 0 {
                if let title {
                    try db.execute(sql: "UPDATE \(favorite) SET \"title\" = ? WHERE \"url\" = ?", arguments: [title, url])
                }
            } else {
                let next = try Int.fetchOne(db, sql: "SELECT COALESCE(MAX(position) + 1, 0) FROM \(Schema.favorite)") ?? 0
                var favorite = Favorite(id: nil, url: url, title: title, position: next)
                try favorite.insert(db)
                outcome.insertedFavorite = true
                // Its place in the order fetched before it, unless the order changed here since.
                if !deferFavoritesOrder,
                   try pendingChange(SyncEntity(.favoritesOrder, ""), in: db) == nil,
                   let data = try Data.fetchOne(
                       db, sql: "SELECT value FROM \(Schema.syncState) WHERE key = ?", arguments: [SyncSchema.favoritesOrderKey]),
                   let order = try? JSONDecoder().decode([String].self, from: data) {
                    try orderFavorites(by: order, in: db)
                }
            }
        case .favoritesOrder(let urls):
            guard !localIsNewer else { break }
            // Kept, so favorites that arrive after it take their place too; an older order
            // waiting here lost.
            let order = urls.map(\.absoluteString)
            try storeFavoritesOrder(order, in: db)
            try db.execute(sql: "DELETE FROM \(Schema.syncOutbox) WHERE kind = ?", arguments: [SyncKind.favoritesOrder.rawValue])
            if deferFavoritesOrder {
                outcome.appliedFavoritesOrder = order
            } else {
                try orderFavorites(by: order, in: db)
            }
        case .readingItem(let synced):
            guard !localIsNewer else { break }
            if var item = try Self.readingListItem(url: synced.url, in: db) {
                item.title = synced.title ?? item.title
                item.siteName = synced.siteName ?? item.siteName
                // Notes go cut to `SyncLimits.excerpt`: a cut copy of the longer note kept here
                // never replaces it.
                if let incoming = synced.excerpt, let local = item.excerpt, incoming.count == SyncLimits.excerpt,
                   local.count > incoming.count, local.hasPrefix(incoming) {
                    // Kept.
                } else {
                    item.excerpt = synced.excerpt ?? item.excerpt
                }
                item.addedAt = synced.addedAt
                item.readAt = synced.readAt
                try item.update(db)
            } else {
                var item = ReadingListItem(
                    id: nil, url: synced.url, address: HistoryPlace.searchableAddress(synced.url), title: synced.title,
                    siteName: synced.siteName, excerpt: synced.excerpt, addedAt: synced.addedAt, readAt: synced.readAt,
                    copyLength: nil)
                try item.insert(db)
            }
        case .package(let synced):
            guard !localIsNewer else { break }
            let table = "\"\(Schema.package)\""
            if let package = try Self.package(key: synced.key, in: db) {
                try db.execute(
                    sql: """
                    UPDATE \(table) SET "code" = ?, "carrier" = ?, "name" = ?, "savedAt" = ?, "receivedAt" = ?,
                    "sourceURL" = ?, "sourceTitle" = ? WHERE "id" = ?
                    """,
                    arguments: [
                        synced.code, synced.carrier.rawValue, synced.name, synced.savedAt, synced.receivedAt,
                        // The winning record's source as it is, none included: a source never
                        // outlives the change that removed it, nor crosses accounts.
                        synced.sourceURL?.absoluteString, synced.sourceTitle, package.id,
                    ])
            } else {
                try db.execute(
                    sql: """
                    INSERT INTO \(table) ("key", "code", "carrier", "name", "savedAt", "receivedAt", "sourceURL", "sourceTitle")
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                    arguments: [
                        synced.key, synced.code, synced.carrier.rawValue, synced.name, synced.savedAt, synced.receivedAt,
                        synced.sourceURL?.absoluteString, synced.sourceTitle,
                    ])
            }
        case .historyPage(let url, let title, let visits):
            try mergeVisits(url: url, title: title, visits: visits, in: db)
            try releaseHistoryClears(of: url, in: db)
        case .historyClear(let clear):
            let known = try Bool.fetchOne(
                db, sql: "SELECT EXISTS (SELECT 1 FROM \(Schema.syncHistoryClear) WHERE id = ?)", arguments: [clear.id]) ?? false
            guard !known else { break }
            try db.execute(
                sql: "INSERT INTO \(Schema.syncHistoryClear) (id, url, fromDate, toDate) VALUES (?, ?, ?, ?)",
                arguments: [clear.id, clear.url?.absoluteString, clear.from, clear.to]
            )
            try removeVisits(clear, in: db)
        case .profile:
            // The profile list belongs to `TabStore`: the shell applies it there, and its writer
            // stores it. Only the record's name and fields are kept here.
            break
        case .device:
            break
        }
        try releaseExcluded(entity, holding: payload, localIsNewer: localIsNewer, now: now, in: db)
        return outcome
    }

    /// The current account holds `entity` as it is here now: it is no longer this device's alone,
    /// and later edits sync. While this device still holds more or other than the fetched
    /// `payload` (a note or title the account's copy lacks, an edit made before the fetch), that
    /// part was here before the switch, so the thing stays excluded.
    private static func releaseExcluded(
        _ entity: SyncEntity, holding payload: SyncPayload, localIsNewer: Bool, now: Date, in db: Database
    ) throws {
        guard try isExcluded(entity, in: db) else { return }
        if entity.kind == .profile {
            // A profile's fetched name is written by the shell, after this.
            guard !localIsNewer else { return }
        } else {
            let here = try Self.payload(for: entity, now: now, checkExcluded: false, in: db)
            guard here?.fingerprint == payload.fingerprint else { return }
        }
        try db.execute(
            sql: "DELETE FROM \(Schema.syncExcluded) WHERE kind = ? AND key = ?", arguments: [entity.kind.rawValue, entity.key])
    }

    /// Adds the visits this database does not have (dates within `HistoryChange.visitDateTolerance`
    /// are one visit), skipping any a history delete covers. The page's title follows the newest
    /// visit.
    private static func mergeVisits(url: URL, title: String?, visits: [SyncedVisit], in db: Database) throws {
        let key = url.absoluteString
        let clears = try historyClears(in: db).filter { $0.url == nil || $0.url == url }
        let local = try Date.fetchAll(db, sql: "SELECT visitedAt FROM \(Schema.historyVisit) WHERE url = ?", arguments: [key])
        let tolerance = HistoryChange.visitDateTolerance
        let newestLocal = local.max()
        let fresh = visits.sorted { $0.date < $1.date }.filter { visit in
            !local.contains { abs($0.timeIntervalSince(visit.date)) <= tolerance }
                && !clears.contains { $0.covers(url: key, at: visit.date) }
        }
        // The record's title is its newest visit's: only that visit, kept here, takes it.
        let newestIncoming = visits.map(\.date).max()
        guard let newest = fresh.last else {
            // No new visit, but the page's title came later (it loaded after the visit was sent).
            // Only for a visit kept here (never one a history delete took) that is the page's newest.
            if let cleanTitle = title.flatMap({ $0.isEmpty ? nil : $0 }), let incoming = visits.map(\.date).max(),
               let newestLocal, abs(incoming.timeIntervalSince(newestLocal)) <= tolerance {
                try db.execute(
                    sql: "UPDATE \"\(Schema.historyPlace)\" SET \"title\" = ? WHERE \"url\" = ?", arguments: [cleanTitle, url])
                try db.execute(
                    sql: "UPDATE \(Schema.historyVisit) SET title = ? WHERE url = ? AND visitedAt BETWEEN ? AND ?",
                    arguments: [cleanTitle, key, incoming.addingTimeInterval(-tolerance), incoming.addingTimeInterval(tolerance)])
            }
            return
        }
        let titleWins = newest.date == newestIncoming && (newestLocal.map { newest.date > $0 } ?? true)
        let cleanTitle = title.flatMap { $0.isEmpty ? nil : $0 }
        for visit in fresh {
            let named = visit == newest && titleWins ? cleanTitle : nil
            var row = HistoryVisit(url: url, title: named, visitedAt: visit.date, kind: visit.kind)
            try row.insert(db)
            try HistoryPlace.recordVisit(url: url, title: named, at: visit.date, weight: visit.kind.weight, in: db)
        }
    }

    static func historyClears(in db: Database) throws -> [SyncedHistoryClear] {
        try Row.fetchAll(db, sql: "SELECT id, url, fromDate, toDate FROM \(Schema.syncHistoryClear)").map { row in
            // By index: id, url, fromDate, toDate.
            let url: String? = row[1]
            let from: Date? = row[2]
            return SyncedHistoryClear(id: row[0] as String, url: url.flatMap(URL.init(string:)), from: from, to: row[3] as Date)
        }
    }

    /// Removes the visits `clear` covers, rebuilding each touched page as `clearHistory` does.
    private static func removeVisits(_ clear: SyncedHistoryClear, in db: Database) throws {
        // History from before a switch to this account is the other account's: the current one's
        // deletes never reach it (nor the address bar picks of that time).
        let since = try eligibleSince(in: db)
        var conditions = ["visitedAt <= ?"]
        var arguments: StatementArguments = [clear.to]
        if let since {
            conditions.append("visitedAt >= ?")
            arguments += [since]
            if let ahead = try datedAhead(in: db), let condition = ahead.visitCondition {
                conditions.append(condition)
                arguments += ahead.visitArguments
            }
        }
        if let url = clear.url {
            conditions.append("url = ?")
            arguments += [url.absoluteString]
        }
        if let from = clear.from {
            conditions.append("visitedAt >= ?")
            arguments += [from]
        }
        let filter = conditions.joined(separator: " AND ")
        let urls = try String.fetchAll(db, sql: "SELECT DISTINCT url FROM \(Schema.historyVisit) WHERE \(filter)", arguments: arguments)
        try db.execute(sql: "DELETE FROM \(Schema.historyVisit) WHERE \(filter)", arguments: arguments)
        // Picks made in the cleared time (of the page, or of any) go with it; a pick made here
        // after the delete stays.
        let earliest = max(clear.from ?? .distantPast, since ?? .distantPast)
        try db.execute(
            sql: "DELETE FROM \(Schema.inputHistory) WHERE lastUsedAt <= ? AND lastUsedAt >= ? AND (? IS NULL OR url = ?)",
            arguments: [clear.to, earliest, clear.url?.absoluteString, clear.url?.absoluteString]
        )
        try rebuildPlaces(urls, in: db)
    }

    /// Applies a record deletion fetched from iCloud. A favorite, reading list page or saved
    /// package deleted on another device goes here too, unless it changed here since (then it is
    /// saved again, as a new record). A history page record's deletion only means it aged out of the window or its
    /// visits went by a history delete (which arrives on its own): local visits stay.
    public func applySyncDeletion(recordName: String) async throws {
        try await applySyncDeletions(recordNames: [recordName])
    }

    /// Applies a batch of record deletions fetched from iCloud in one write transaction,
    /// renumbering favorites at most once at the end of the batch.
    public func applySyncDeletions(recordNames: [String]) async throws {
        guard !recordNames.isEmpty else { return }
        let flags = syncFlags
        try await writer.write { db in
            try flags.whileApplying {
                var deletedFavorite = false
                for recordName in recordNames {
                    guard let entity = try Self.entity(forRecordName: recordName, in: db) else { continue }
                    try db.execute(sql: "DELETE FROM \(Schema.syncRecord) WHERE recordName = ?", arguments: [recordName])
                    guard try Self.pendingChange(entity, in: db) == nil else { continue }
                    // Kept from before a switch of account: the account's copy goes, this one stays.
                    guard try !Self.isExcluded(entity, in: db) else { continue }
                    switch entity.kind {
                    case .favorite:
                        try db.execute(sql: "DELETE FROM \"\(Schema.favorite)\" WHERE \"url\" = ?", arguments: [entity.key])
                        deletedFavorite = true
                    case .readingItem:
                        try db.execute(sql: "DELETE FROM \"\(Schema.readingListItem)\" WHERE \"url\" = ?", arguments: [entity.key])
                    case .package:
                        try db.execute(sql: "DELETE FROM \"\(Schema.package)\" WHERE \"key\" = ?", arguments: [entity.key])
                    case .historyClear:
                        try db.execute(sql: "DELETE FROM \(Schema.syncHistoryClear) WHERE id = ?", arguments: [entity.key])
                    case .historyPage, .favoritesOrder, .profile, .device:
                        break
                    }
                }
                if deletedFavorite {
                    let ids = try Int64.fetchAll(db, sql: "SELECT id FROM \(Schema.favorite) ORDER BY position")
                    let statement = try db.cachedStatement(sql: "UPDATE \(Schema.favorite) SET position = ? WHERE id = ?")
                    for (position, id) in ids.enumerated() { try statement.execute(arguments: [position, id]) }
                }
            }
        }
    }

    /// The profiles the tab list on disk names (to check a profile change was written).
    public func savedProfiles() async throws -> [ProfileID: String] {
        try await writer.read { db in
            var profiles: [ProfileID: String] = [:]
            for row in try Row.fetchAll(db, sql: "SELECT id, name FROM \(Schema.profile)") {
                if let id = UUID(uuidString: row["id"]) { profiles[id] = row["name"] }
            }
            return profiles
        }
    }

    // MARK: Other devices

    /// Hides cached `otherDevices` rows until sync confirms the signed-in iCloud account, so
    /// another account's devices never show before sync starts or after sign-out.
    public func holdOtherDevices() {
        syncFlags.setOtherDevicesHeld(true)
    }

    /// Allows `otherDevices` to read cached rows once sync has confirmed the signed-in account.
    public func releaseOtherDevices() {
        syncFlags.setOtherDevicesHeld(false)
    }

    /// Supplies this phone's kept install id off the main thread so `otherDevices` skips this
    /// phone's own entry even before sync starts.
    public func setInstallIDProvider(_ provider: @escaping @Sendable () -> String?) {
        syncFlags.setInstallIDProvider(provider)
    }

    private static func storedDeviceID(in db: Database) throws -> String? {
        try Data.fetchOne(
            db, sql: "SELECT value FROM \(Schema.syncState) WHERE key = ?", arguments: [SyncSchema.deviceIDKey]
        ).flatMap { String(data: $0, encoding: .utf8) }
    }

    private static func isOwnDeviceName(_ id: String, in db: Database) throws -> Bool {
        if try storedDeviceID(in: db) == id { return true }
        return try syncStateNames(SyncSchema.retiredDeviceIDsKey, in: db).contains(id)
    }

    /// Stores another device's tabs as it sent them.
    public func saveOtherDevice(_ device: OtherDevice) async throws {
        try await saveOtherDevices([device])
    }

    /// Stores a batch of other devices' tabs in one write transaction. `account`: the account they
    /// were fetched for; nothing is stored once this database holds another.
    public func saveOtherDevices(_ devices: [OtherDevice], account: String? = nil) async throws {
        guard !devices.isEmpty else { return }
        let encoder = JSONEncoder()
        let encoded = try devices.map { (device: $0, tabs: try encoder.encode($0.tabs)) }
        try await writer.write { db in
            if let account, try Self.storedAccount(in: db) != account { return }
            let ownID = try Self.storedDeviceID(in: db)
            let retired = Set(try Self.syncStateNames(SyncSchema.retiredDeviceIDsKey, in: db))
            let statement = try db.cachedStatement(
                sql: "INSERT OR REPLACE INTO \(Schema.syncDevice) (id, name, kind, updatedAt, tabs) VALUES (?, ?, ?, ?, ?)"
            )
            for (device, tabs) in encoded {
                // A fetch retried after this phone learned its own id must never list it.
                if device.id == ownID || retired.contains(device.id) { continue }
                try statement.execute(arguments: [device.id, device.name, device.kind.rawValue, device.updatedAt, tabs])
            }
        }
    }

    public func removeOtherDevice(id: String) async throws {
        try await writer.write { db in
            try db.execute(sql: "DELETE FROM \(Schema.syncDevice) WHERE id = ?", arguments: [id])
        }
    }

    /// Whether any other device's row is stored, shown or not.
    public func holdsOtherDevices() async throws -> Bool {
        try await writer.read { db in
            try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM \(Schema.syncDevice))") ?? false
        }
    }

    /// Removes every cached `syncDevice` row in one write (an iCloud account change).
    public func forgetOtherDevices() async throws {
        try await writer.write { db in
            try db.execute(sql: "DELETE FROM \(Schema.syncDevice)")
        }
    }

    /// Applies a fetched Device record deletion, queuing an own-device resend unless the purge marker is set and returning whether one was queued.
    public func removeFetchedDevice(id: String, at date: Date = Date()) async throws -> Bool {
        try await writer.write { db in
            if try Self.storedDeviceID(in: db) == id {
                return try Self.resendOwnDevice(recordName: id, at: date, in: db)
            }
            try db.execute(sql: "DELETE FROM \(Schema.syncDevice) WHERE id = ?", arguments: [id])
            return false
        }
    }

    private static func storedServerTime(in db: Database) throws -> Date? {
        try Data.fetchOne(
            db, sql: "SELECT value FROM \(Schema.syncState) WHERE key = ?", arguments: [SyncSchema.serverTimeKey]
        ).flatMap { String(data: $0, encoding: .utf8) }.flatMap(Double.init).map(Date.init(timeIntervalSince1970:))
    }

    /// The reference time used to hide other devices: capped `FixedChoices.otherDeviceClockMargin`
    /// past the stored server time (or, before one is recorded, past the newest cached `syncDevice`
    /// row) so a phone whose local clock runs fast never hides what it cannot prove old. Returns
    /// `.distantPast` when neither a server time nor a cached row exists.
    private static func otherDevicesReference(now: Date, in db: Database) throws -> Date {
        let margin = FixedChoices.otherDeviceClockMargin
        if let serverTime = try storedServerTime(in: db) {
            return min(now, serverTime.addingTimeInterval(margin))
        }
        if let newest = try Date.fetchOne(
            db, sql: "SELECT updatedAt FROM \(Schema.syncDevice) ORDER BY updatedAt DESC LIMIT 1") {
            return min(now, newest.addingTimeInterval(margin))
        }
        return .distantPast
    }

    /// Deletes local `syncDevice` rows older than `FixedChoices.otherDeviceLifetime` before the
    /// last confirmed server time, or dated more than `FixedChoices.otherDeviceClockMargin` past
    /// the later of that server time and this phone's clock, so dead or misdated entries stop
    /// taking space locally. Cached rows from shipped builds carry the sender's own clock, so a
    /// row dated past the later of the confirmed server time and this phone's clock, plus the
    /// margin, cannot be a server time; a live device re-sends within a day
    /// (`FixedChoices.otherDeviceRefreshInterval`) and returns with a server date. Local only:
    /// never touches iCloud, and prunes nothing before a server time is recorded.
    @discardableResult
    public func pruneOtherDevices(now: Date = Date()) async throws -> Int {
        try await writer.write { db in
            guard let serverTime = try Self.storedServerTime(in: db) else { return 0 }
            let oldest = serverTime.addingTimeInterval(-FixedChoices.otherDeviceLifetime)
            let newest = max(serverTime, now).addingTimeInterval(FixedChoices.otherDeviceClockMargin)
            try db.execute(
                sql: "DELETE FROM \(Schema.syncDevice) WHERE updatedAt < ? OR updatedAt > ?",
                arguments: [oldest, newest]
            )
            return db.changesCount
        }
    }

    /// Other devices within their lifetime (`OtherDevice.lifetime`), most recently updated
    /// first, each with its tabs of `profile` (all profiles when nil) that has any. Returns an
    /// empty list while held pending account confirmation, and drops this phone's own id (from
    /// the install-id provider or stored `syncState`) and its retired ids.
    public func otherDevices(profile: ProfileID? = nil, now: Date = Date()) async throws -> [OtherDevice] {
        let flags = syncFlags
        guard !flags.isOtherDevicesHeld else { return [] }
        return try await writer.read { db in
            guard !flags.isOtherDevicesHeld else { return [] }
            let reference = try Self.otherDevicesReference(now: now, in: db)
            let cutoff = reference == .distantPast ? Date.distantPast : reference.addingTimeInterval(-FixedChoices.otherDeviceLifetime)
            let rows = try Row.fetchAll(
                db, sql: "SELECT * FROM \(Schema.syncDevice) WHERE updatedAt >= ? ORDER BY updatedAt DESC",
                arguments: [cutoff]
            )
            guard !rows.isEmpty else { return [] }
            let keptID = flags.currentInstallID()
            let decoder = JSONDecoder()
            let devices = try rows.compactMap { row -> OtherDevice? in
                let id: String = row["id"]
                if id == keptID { return nil }
                if try Self.isOwnDeviceName(id, in: db) { return nil }
                var tabs = (try? decoder.decode([DeviceTab].self, from: row["tabs"] as Data)) ?? []
                if let profile { tabs.removeAll { $0.profileID != profile } }
                guard !tabs.isEmpty else { return nil }
                let device = OtherDevice(
                    id: id, name: row["name"], kind: OtherDevice.Kind(rawValue: row["kind"]) ?? .phone,
                    updatedAt: row["updatedAt"], tabs: tabs.sorted { $0.lastActiveAt > $1.lastActiveAt },
                    isLegacy: OtherDevice.isPreFixDeviceRecordName(id))
                let deviceCutoff = reference == .distantPast ? Date.distantPast : reference.addingTimeInterval(-device.lifetime)
                return device.updatedAt >= deviceCutoff ? device : nil
            }
            guard !flags.isOtherDevicesHeld else { return [] }
            return devices
        }
    }

}

/// Size bounds that keep every record far under CloudKit's 1 MB: 100 tabs at the longest URL and
/// title are about 230 KB.
enum SyncLimits {
    /// Longer addresses (data and tracking blobs) stay on the device.
    static let url = 2_048
    static let title = 200
    static let excerpt = 1_000
    static let orderedFavorites = 1_000

    static func text(_ value: String) -> String { String(value.prefix(title)) }
}

extension SyncPayload {
    /// A stable fingerprint of the value (FNV-1a over a canonical form), equal across launches
    /// and devices, so an unchanged value is never sent again.
    public var fingerprint: String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in canonical.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        return String(hash, radix: 16)
    }

    private var canonical: String {
        func ms(_ date: Date?) -> String { date.map { String(Int64(($0.timeIntervalSince1970 * 1000).rounded())) } ?? "-" }
        let separator = "\u{1F}"
        switch self {
        case .favorite(let url, let title):
            return ["f", url.absoluteString, title ?? "-"].joined(separator: separator)
        case .favoritesOrder(let urls):
            return (["o"] + urls.map(\.absoluteString)).joined(separator: separator)
        case .readingItem(let item):
            return [
                "r", item.url.absoluteString, item.title ?? "-", item.siteName ?? "-", item.excerpt ?? "-",
                ms(item.addedAt), ms(item.readAt),
            ].joined(separator: separator)
        case .package(let package):
            return [
                "k", package.key, package.code, package.carrier.rawValue, package.name, ms(package.savedAt), ms(package.receivedAt),
                package.sourceURL?.absoluteString ?? "-", package.sourceTitle ?? "-",
            ].joined(separator: separator)
        case .historyPage(let url, let title, let visits):
            return (["h", url.absoluteString, title ?? "-"] + visits.map { "\(ms($0.date)):\($0.kind.rawValue)" })
                .joined(separator: separator)
        case .historyClear(let clear):
            return ["c", clear.id, clear.url?.absoluteString ?? "-", ms(clear.from), ms(clear.to)].joined(separator: separator)
        case .profile(let id, let name, let position):
            return ["p", id.uuidString, name, String(position)].joined(separator: separator)
        case .device(let tabs):
            return (["d"] + tabs.map {
                [$0.url.absoluteString, $0.title ?? "-", $0.profileID.uuidString, ms($0.lastActiveAt)].joined(separator: "\u{1E}")
            }).joined(separator: separator)
        }
    }
}
