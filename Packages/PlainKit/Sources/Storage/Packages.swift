import BrowserCore
import Foundation
import PlainSQLite

/// A package the user saved (docs/research/tracking-codes.md §8.1): browser data, per profile like
/// the reading list, synced through iCloud. Where it was mentioned in Messages is never stored
/// here: each device finds that in its own messages.
public struct SavedPackage: Hashable, Sendable, Identifiable {
    public var id: Int64
    /// Uppercase, no spaces or dashes (`PackageCodes.key`): one package wherever it is written.
    public var key: String
    /// As first seen, for display.
    public var code: String
    public var carrier: PackageCarrier
    public var name: String
    public var savedAt: Date
    /// Marked received (by the user or by a delivered status); nil while on its way.
    public var receivedAt: Date?
    /// The page it was saved from, if any.
    public var sourceURL: URL?
    public var sourceTitle: String?

    public var isReceived: Bool { receivedAt != nil }

    public init(
        id: Int64, key: String, code: String, carrier: PackageCarrier, name: String, savedAt: Date, receivedAt: Date? = nil,
        sourceURL: URL? = nil, sourceTitle: String? = nil
    ) {
        self.id = id
        self.key = key
        self.code = code
        self.carrier = carrier
        self.name = name
        self.savedAt = savedAt
        self.receivedAt = receivedAt
        self.sourceURL = sourceURL
        self.sourceTitle = sourceTitle
    }

    static let columns = #""id", "key", "code", "carrier", "name", "savedAt", "receivedAt", "sourceURL", "sourceTitle""#

    init(row: Row) throws {
        id = try row.decode(Int64.self, at: 0)
        key = try row.decode(String.self, at: 1)
        code = try row.decode(String.self, at: 2)
        carrier = PackageCarrier(rawValue: try row.decode(String.self, at: 3))
        name = try row.decode(String.self, at: 4)
        savedAt = try row.decode(Date.self, at: 5)
        receivedAt = try row.decodeIfPresent(Date.self, at: 6)
        sourceURL = try row.decodeIfPresent(String.self, at: 7).flatMap(URL.init(string:))
        sourceTitle = try row.decodeIfPresent(String.self, at: 8)
    }
}

extension AppDatabase {
    /// Saves the package with `key`, or renames it when it is saved already (its other fields stay).
    @discardableResult
    public func savePackage(
        key: String, code: String, carrier: PackageCarrier, name: String, sourceURL: URL? = nil, sourceTitle: String? = nil, at date: Date = Date()
    ) async throws -> SavedPackage {
        try await writer.write { db in
            let table = "\"\(Schema.package)\""
            let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
            if let existing = try Self.package(key: key, in: db) {
                if !name.isEmpty, name != existing.name {
                    try db.execute(sql: "UPDATE \(table) SET \"name\" = ? WHERE \"id\" = ?", arguments: [name, existing.id])
                }
                return try Self.package(key: key, in: db) ?? existing
            }
            try db.execute(
                sql: "INSERT INTO \(table) (\"key\", \"code\", \"carrier\", \"name\", \"savedAt\", \"sourceURL\", \"sourceTitle\") VALUES (?, ?, ?, ?, ?, ?, ?)",
                arguments: [key, code, carrier.rawValue, name.isEmpty ? carrier.name : name, date, sourceURL?.absoluteString, sourceTitle]
            )
            guard let saved = try Self.package(key: key, in: db) else { throw DatabaseError(message: "package not saved") }
            return saved
        }
    }

    /// Every saved package: on their way first, newest saved first; then received ones, newest
    /// received first.
    public func packages(limit: Int = FixedChoices.packagesLimit) async throws -> [SavedPackage] {
        try await writer.read { db in
            try Row.fetchAll(
                db,
                sql: """
                SELECT \(SavedPackage.columns) FROM \(Schema.package)
                ORDER BY receivedAt IS NOT NULL, receivedAt DESC, savedAt DESC
                LIMIT ?
                """,
                arguments: [limit]
            ).map(SavedPackage.init(row:))
        }
    }

    public func renamePackage(id: Int64, name: String) async throws {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        try await writer.write { db in
            try db.execute(sql: "UPDATE \"\(Schema.package)\" SET \"name\" = ? WHERE \"id\" = ?", arguments: [name, id])
        }
    }

    /// Marks it received (`at` a date) or on its way again (nil). Received, the server is owed a
    /// forget for its code (docs/messages-api.md §16b); on its way again, it no longer is.
    public func setPackageReceived(id: Int64, at date: Date?) async throws {
        try await writer.write { db in
            let table = "\"\(Schema.package)\""
            let key = try String.fetchOne(db, sql: "SELECT \"key\" FROM \(table) WHERE \"id\" = ?", arguments: [id])
            if let date {
                try db.execute(sql: "UPDATE \(table) SET \"receivedAt\" = ? WHERE \"id\" = ?", arguments: [date, id])
                if let key { try Self.owePackageForget([key], in: db) }
            } else {
                try db.execute(sql: "UPDATE \(table) SET \"receivedAt\" = NULL WHERE \"id\" = ?", arguments: [id])
                if let key { try Self.cancelPackageForget(key, in: db) }
            }
        }
    }

    /// Removes it; the server is owed a forget for its code.
    public func removePackage(id: Int64) async throws {
        try await writer.write { db in
            let key = try String.fetchOne(db, sql: "SELECT \"key\" FROM \"\(Schema.package)\" WHERE \"id\" = ?", arguments: [id])
            try db.execute(sql: "DELETE FROM \"\(Schema.package)\" WHERE \"id\" = ?", arguments: [id])
            if let key { try Self.owePackageForget([key], in: db) }
        }
    }

    /// Removes packages received before `date` (`FixedChoices.packageReceivedKeep` ago) and
    /// returns their keys; the server is owed a forget for each. Status rows left by a package
    /// another device deleted (sync) go too.
    @discardableResult
    public func pruneReceivedPackages(before date: Date) async throws -> [String] {
        try await writer.write { db in
            let keys = try String.fetchAll(
                db, sql: "SELECT \"key\" FROM \"\(Schema.package)\" WHERE \"receivedAt\" IS NOT NULL AND \"receivedAt\" < ?", arguments: [date])
            try Self.dropOrphanPackageStatuses(in: db)
            guard !keys.isEmpty else { return [] }
            try db.execute(
                sql: "DELETE FROM \"\(Schema.package)\" WHERE \"receivedAt\" IS NOT NULL AND \"receivedAt\" < ?", arguments: [date])
            try Self.owePackageForget(keys, in: db)
            return keys
        }
    }

    static func package(key: String, in db: Database) throws -> SavedPackage? {
        try Row.fetchOne(
            db, sql: "SELECT \(SavedPackage.columns) FROM \"\(Schema.package)\" WHERE \"key\" = ?", arguments: [key]
        ).map(SavedPackage.init(row:))
    }
}
