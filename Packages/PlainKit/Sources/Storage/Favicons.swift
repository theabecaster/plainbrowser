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

    public func saveFavicon(_ favicon: Favicon) async throws {
        try await writer.write { db in
            try favicon.upsert(db)
        }
    }

    /// Inserts each icon whose host has none yet, in one transaction, so an icon stored meanwhile
    /// by a page visit always wins. Returns whether any icon was inserted.
    @discardableResult
    public func saveFaviconsIfMissing(_ favicons: [Favicon]) async throws -> Bool {
        guard !favicons.isEmpty else { return false }
        return try await writer.write { db in
            let statement = try db.cachedStatement(
                sql: "INSERT OR IGNORE INTO \"\(Schema.favicon)\" (\"host\", \"data\", \"updatedAt\") VALUES (?, ?, ?)"
            )
            var saved = false
            for favicon in favicons {
                try statement.execute(arguments: [favicon.host, favicon.data, favicon.updatedAt])
                if db.changesCount > 0 { saved = true }
            }
            return saved
        }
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
