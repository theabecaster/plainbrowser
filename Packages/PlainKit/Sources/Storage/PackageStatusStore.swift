import BrowserCore
import Foundation
import PlainSQLite

// A saved package's live status (docs/messages-api.md §16b): the server's last answer per key,
// the failures since and the forget owed. Browser data like the packages it belongs to, never
// synced: each device asks the server itself.

/// A failed ask, as the store keeps it: the failures in a row and the wait after them.
public struct PackageStatusFailure: Hashable, Sendable {
    public var key: String
    public var failures: Int
    public var retryAfter: Date

    public init(key: String, failures: Int, retryAfter: Date) {
        self.key = key
        self.failures = failures
        self.retryAfter = retryAfter
    }
}

extension AppDatabase {
    static let packageStatusColumns = #""key", "state", "carrierName", "eventText", "eventPlace", "eventAt", "estimateDate", "estimateFrom", "estimateTo", "updatedAt", "checkedAt", "refreshAfter", "failures", "retryAfter", "forget""#

    /// Every key's row, by key.
    public func packageStatuses() async throws -> [String: PackageStatusRecord] {
        try await writer.read { db in
            let rows = try Row.fetchAll(db, sql: "SELECT \(Self.packageStatusColumns) FROM \"\(Schema.packageStatus)\"")
            var records: [String: PackageStatusRecord] = [:]
            for row in rows {
                let record = try Self.packageStatusRecord(row)
                records[record.key] = record
            }
            return records
        }
    }

    /// Keeps the server's answers: the status replaces the last one and the failures start over.
    /// A key no longer saved (deleted while the ask was on its way) is not kept.
    public func savePackageStatuses(_ statuses: [PackageStatus]) async throws {
        guard !statuses.isEmpty else { return }
        try await writer.write { db in
            for status in statuses {
                let refreshAfter: Date? = status.isFinal || status.refreshAfter == .distantFuture ? nil : status.refreshAfter
                try db.execute(
                    sql: """
                    INSERT INTO "\(Schema.packageStatus)" ("key", "state", "carrierName", "eventText", "eventPlace", "eventAt", "estimateDate",
                      "estimateFrom", "estimateTo", "updatedAt", "checkedAt", "refreshAfter", "failures", "retryAfter")
                    SELECT ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 0, NULL WHERE EXISTS (SELECT 1 FROM "\(Schema.package)" WHERE "key" = ?)
                    ON CONFLICT("key") DO UPDATE SET "state" = excluded."state", "carrierName" = excluded."carrierName",
                      "eventText" = excluded."eventText", "eventPlace" = excluded."eventPlace", "eventAt" = excluded."eventAt",
                      "estimateDate" = excluded."estimateDate", "estimateFrom" = excluded."estimateFrom", "estimateTo" = excluded."estimateTo",
                      "updatedAt" = excluded."updatedAt", "checkedAt" = excluded."checkedAt", "refreshAfter" = excluded."refreshAfter",
                      "failures" = 0, "retryAfter" = NULL
                    """,
                    arguments: [
                        status.key, status.state.rawValue, status.carrierName, status.lastEvent?.text, status.lastEvent?.place, status.lastEvent?.at,
                        status.estimate?.date, status.estimate?.from, status.estimate?.to, status.updatedAt, status.checkedAt,
                        refreshAfter, status.key,
                    ]
                )
            }
        }
    }

    /// Keeps failed asks: the count and the wait (the last status stays). Keys no longer saved are
    /// not kept.
    public func recordPackageStatusFailures(_ failures: [PackageStatusFailure]) async throws {
        guard !failures.isEmpty else { return }
        try await writer.write { db in
            for failure in failures {
                try db.execute(
                    sql: """
                    INSERT INTO "\(Schema.packageStatus)" ("key", "failures", "retryAfter")
                    SELECT ?, ?, ? WHERE EXISTS (SELECT 1 FROM "\(Schema.package)" WHERE "key" = ?)
                    ON CONFLICT("key") DO UPDATE SET "failures" = excluded."failures", "retryAfter" = excluded."retryAfter"
                    """,
                    arguments: [failure.key, failure.failures, failure.retryAfter, failure.key]
                )
            }
        }
    }

    /// Removes `key`'s row (its status and any forget owed).
    public func deletePackageStatus(key: String) async throws {
        try await writer.write { db in
            try db.execute(sql: "DELETE FROM \"\(Schema.packageStatus)\" WHERE \"key\" = ?", arguments: [key])
        }
    }

    /// The keys the server is still owed a forget for (received, deleted or pruned packages whose
    /// forget hasn't gone yet).
    public func packageForgetsOwed() async throws -> [String] {
        try await writer.read { db in
            try String.fetchAll(db, sql: "SELECT \"key\" FROM \"\(Schema.packageStatus)\" WHERE \"forget\" = 1 ORDER BY \"key\"")
        }
    }

    /// The server took the forget for `keys`: a key still saved (received) keeps its last status
    /// for the list; a deleted one, or one never answered, has its row go.
    public func packageForgetsSent(_ keys: [String]) async throws {
        guard !keys.isEmpty else { return }
        try await writer.write { db in
            let table = "\"\(Schema.packageStatus)\""
            for key in keys {
                try db.execute(sql: "UPDATE \(table) SET \"forget\" = 0 WHERE \"key\" = ?", arguments: [key])
                try db.execute(
                    sql: """
                    DELETE FROM \(table) WHERE "key" = ? AND ("state" IS NULL OR NOT EXISTS (SELECT 1 FROM "\(Schema.package)" WHERE "key" = ?))
                    """,
                    arguments: [key, key]
                )
            }
        }
    }

    // MARK: In a transaction

    /// The server is owed a forget for each of `keys` (whether or not it was ever asked: another
    /// device may have asked).
    static func owePackageForget(_ keys: [String], in db: Database) throws {
        for key in keys {
            try db.execute(
                sql: """
                INSERT INTO "\(Schema.packageStatus)" ("key", "forget") VALUES (?, 1)
                ON CONFLICT("key") DO UPDATE SET "forget" = 1
                """,
                arguments: [key]
            )
        }
    }

    /// A package on its way again: no forget is owed, and it is asked about from now on.
    static func cancelPackageForget(_ key: String, in db: Database) throws {
        try db.execute(
            sql: "UPDATE \"\(Schema.packageStatus)\" SET \"forget\" = 0, \"failures\" = 0, \"retryAfter\" = NULL WHERE \"key\" = ?",
            arguments: [key]
        )
    }

    /// Rows of keys no longer saved (another device deleted the package; it sends the forget
    /// itself), unless this device still owes a forget for them.
    static func dropOrphanPackageStatuses(in db: Database) throws {
        try db.execute(
            sql: """
            DELETE FROM "\(Schema.packageStatus)" WHERE "forget" = 0 AND "key" NOT IN (SELECT "key" FROM "\(Schema.package)")
            """
        )
    }

    static func packageStatusRecord(_ row: Row) throws -> PackageStatusRecord {
        let key = try row.decode(String.self, at: 0)
        var status: PackageStatus?
        if let raw = try row.decodeIfPresent(String.self, at: 1) {
            let text = try row.decodeIfPresent(String.self, at: 3)
            let place = try row.decodeIfPresent(String.self, at: 4)
            let eventAt = try row.decodeIfPresent(Date.self, at: 5)
            let event = text != nil || place != nil || eventAt != nil ? PackageStatus.Event(text: text ?? "", place: place, at: eventAt) : nil
            let estimate = PackageStatus.Estimate(
                date: try row.decodeIfPresent(String.self, at: 6), from: try row.decodeIfPresent(Date.self, at: 7),
                to: try row.decodeIfPresent(Date.self, at: 8)
            )
            let state = PackageStatus.State(rawValue: raw) ?? .unknown
            status = PackageStatus(
                key: key, state: state, carrierName: try row.decodeIfPresent(String.self, at: 2), lastEvent: event,
                estimate: estimate.date == nil && estimate.from == nil && estimate.to == nil ? nil : estimate,
                updatedAt: try row.decodeIfPresent(Date.self, at: 9), checkedAt: try row.decodeIfPresent(Date.self, at: 10),
                refreshAfter: try row.decodeIfPresent(Date.self, at: 11) ?? .distantFuture
            )
        }
        return PackageStatusRecord(
            key: key, status: status, failures: try row.decode(Int.self, at: 12), retryAfter: try row.decodeIfPresent(Date.self, at: 13),
            forgetOwed: try row.decode(Int.self, at: 14) != 0
        )
    }
}
