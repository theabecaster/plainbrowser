import BrowserCore
import Foundation
import PlainSQLite

/// A cached site icon, keyed by host.
public struct Favicon: Hashable, Sendable, Codable {
    /// Lowercased host, for example `www.apple.com`.
    public var host: String
    /// Encoded image bytes as fetched. Decoding happens off-main in the UI layer.
    public var data: Data
    public var updatedAt: Date

    public init(host: String, data: Data, updatedAt: Date) {
        self.host = host.lowercased()
        self.data = data
        self.updatedAt = updatedAt
    }
}

/// Lightweight fingerprint of a cached icon without loading its PNG bytes.
public struct FaviconMetadata: Hashable, Sendable {
    public var updatedAt: Date
    public var byteCount: Int

    public init(updatedAt: Date, byteCount: Int) {
        self.updatedAt = updatedAt
        self.byteCount = byteCount
    }
}

extension AppDatabase {
    public func favicon(forHost host: String) async throws -> Favicon? {
        let key = host.lowercased()
        return try await writer.read { db in
            try Favicon.fetchOne(db, key: key)
        }
    }

    /// Cached icons for `hosts`, keyed by lowercased host. Missing hosts are omitted.
    public func favicons(forHosts hosts: some Collection<String>) async throws -> [String: Favicon] {
        let keys = Array(Set(hosts.map { $0.lowercased() }))
        guard !keys.isEmpty else { return [:] }
        return try await writer.read { db in
            var result: [String: Favicon] = [:]
            result.reserveCapacity(keys.count)
            let chunkSize = FixedChoices.faviconHostQueryChunkSize
            var start = 0
            while start < keys.count {
                let end = min(start + chunkSize, keys.count)
                let slice = keys[start..<end]
                let marks = Array(repeating: "?", count: slice.count).joined(separator: ",")
                let rows = try Favicon.fetchAll(
                    db,
                    sql: "SELECT \(Favicon.table.projection) FROM \"\(Schema.favicon)\" WHERE \"host\" IN (\(marks))",
                    arguments: StatementArguments(slice)
                )
                for favicon in rows { result[favicon.host] = favicon }
                start = end
            }
            return result
        }
    }

    /// Lowercased hosts from `hosts` that already have a cached icon (reads the primary-key index
    /// only, without loading image blobs).
    public func cachedFaviconHosts(in hosts: some Collection<String>) async throws -> Set<String> {
        let keys = Array(Set(hosts.map { $0.lowercased() }))
        guard !keys.isEmpty else { return [] }
        return try await writer.read { db in
            var found: Set<String> = []
            let chunkSize = FixedChoices.faviconHostQueryChunkSize
            var start = 0
            while start < keys.count {
                let end = min(start + chunkSize, keys.count)
                let slice = keys[start..<end]
                let marks = Array(repeating: "?", count: slice.count).joined(separator: ",")
                let rows = try String.fetchAll(
                    db,
                    sql: "SELECT \"host\" FROM \"\(Schema.favicon)\" WHERE \"host\" IN (\(marks))",
                    arguments: StatementArguments(slice)
                )
                found.formUnion(rows)
                start = end
            }
            return found
        }
    }

    /// Metadata for cached icons matching `hosts`, keyed by lowercased host, without loading blobs.
    public func faviconMetadata(forHosts hosts: some Collection<String>) async throws -> [String: FaviconMetadata] {
        let keys = Array(Set(hosts.map { $0.lowercased() }))
        guard !keys.isEmpty else { return [:] }
        return try await writer.read { db in
            var result: [String: FaviconMetadata] = [:]
            result.reserveCapacity(keys.count)
            let chunkSize = FixedChoices.faviconHostQueryChunkSize
            var start = 0
            while start < keys.count {
                let end = min(start + chunkSize, keys.count)
                let slice = keys[start..<end]
                let marks = Array(repeating: "?", count: slice.count).joined(separator: ",")
                let cursor = try Row.fetchCursor(
                    db,
                    sql: "SELECT \"host\", \"updatedAt\", length(\"data\") FROM \"\(Schema.favicon)\" WHERE \"host\" IN (\(marks))",
                    arguments: StatementArguments(slice)
                )
                while let row = try cursor.next() {
                    let host: String = try row.decode(String.self, at: 0)
                    let updatedAt: Date = try row.decode(Date.self, at: 1)
                    let byteCount: Int = try row.decode(Int.self, at: 2)
                    result[host] = FaviconMetadata(updatedAt: updatedAt, byteCount: byteCount)
                }
                start = end
            }
            return result
        }
    }

    public func saveFavicon(_ favicon: Favicon) async throws {
        try await writer.write { db in
            try favicon.upsert(db)
        }
    }

    /// Inserts each icon whose host has none yet, in one transaction, so an icon stored meanwhile
    /// by a page visit always wins. Returns stored metadata for each host actually inserted.
    public func insertMissingFavicons(_ favicons: [Favicon]) async throws -> [String: FaviconMetadata] {
        guard !favicons.isEmpty else { return [:] }
        return try await writer.write { db in
            let statement = try db.cachedStatement(
                sql: "INSERT OR IGNORE INTO \"\(Schema.favicon)\" (\"host\", \"data\", \"updatedAt\") VALUES (?, ?, ?)"
            )
            var inserted: [String: FaviconMetadata] = [:]
            inserted.reserveCapacity(favicons.count)
            for favicon in favicons {
                let storedDateValue = favicon.updatedAt.databaseValue
                try statement.execute(arguments: [favicon.host, favicon.data, storedDateValue])
                if db.changesCount > 0 {
                    let storedDate = Date.fromDatabaseValue(storedDateValue) ?? favicon.updatedAt
                    inserted[favicon.host] = FaviconMetadata(updatedAt: storedDate, byteCount: favicon.data.count)
                }
            }
            return inserted
        }
    }

    /// Inserts each icon whose host has none yet, in one transaction, so an icon stored meanwhile
    /// by a page visit always wins. Returns whether any icon was inserted.
    @discardableResult
    public func saveFaviconsIfMissing(_ favicons: [Favicon]) async throws -> Bool {
        try await !insertMissingFavicons(favicons).isEmpty
    }

    public func removeFavicon(forHost host: String) async throws {
        let key = host.lowercased()
        try await writer.write { db in
            _ = try Favicon.deleteOne(db, key: key)
        }
    }

    /// Drops icons not refreshed since `date`.
    public func removeFavicons(updatedBefore date: Date) async throws {
        try await writer.write { db in
            try db.execute(sql: "DELETE FROM \"\(Schema.favicon)\" WHERE \"updatedAt\" < ?", arguments: [date])
        }
    }

    /// Removes every icon, then compacts the database soon after (once, together with a history
    /// clear made at the same time).
    public func clearFavicons() async throws {
        try await writer.write { db in
            try db.execute(sql: "DELETE FROM \"\(Schema.favicon)\"")
        }
        await maintenance.scheduleCompaction()
    }
}
