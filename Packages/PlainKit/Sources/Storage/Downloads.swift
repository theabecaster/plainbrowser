import Foundation
import PlainSQLite

/// A finished download in the Downloads list, kept across launches (docs/decisions.md,
/// "Downloads list"). Private tabs' downloads are never written.
public struct DownloadEntry: Hashable, Sendable, Codable, Identifiable {
    public var id: UUID
    /// The file's name in the downloads folder.
    public var fileName: String
    public var sourceURL: URL?
    public var bytes: Int64
    public var finishedAt: Date

    public init(id: UUID, fileName: String, sourceURL: URL?, bytes: Int64, finishedAt: Date) {
        self.id = id
        self.fileName = fileName
        self.sourceURL = sourceURL
        self.bytes = bytes
        self.finishedAt = finishedAt
    }
}

extension AppDatabase {
    /// Every kept download, oldest first.
    public func downloadEntries() async throws -> [DownloadEntry] {
        try await writer.read { db in
            try DownloadEntry.fetchAll(
                db, sql: "SELECT \(DownloadEntry.table.projection) FROM \"\(Schema.downloadEntry)\" ORDER BY \"finishedAt\"")
        }
    }

    public func saveDownload(_ entry: DownloadEntry) async throws {
        try await writer.write { db in try entry.save(db) }
    }

    /// Rows whose file was deleted or is gone, or that Clear List removed. The files stay.
    public func deleteDownloads(ids: [UUID]) async throws {
        guard !ids.isEmpty else { return }
        let keys = ids.map(\.uuidString)
        try await writer.write { db in
            let (inKeys, arguments) = BuilderSQL.contains("id", keys, negated: false)
            try db.execute(sql: "DELETE FROM \"\(Schema.downloadEntry)\" WHERE \(inKeys)", arguments: arguments)
        }
    }

    /// Clear History and Data: every row goes, the files stay.
    public func clearDownloads() async throws {
        try await writer.write { db in try db.execute(sql: "DELETE FROM \"\(Schema.downloadEntry)\"") }
    }
}
