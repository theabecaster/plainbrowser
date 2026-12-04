import Foundation
import GRDB

/// A finished download in the Downloads list, kept across launches (docs/decisions.md,
/// "Downloads list"). Private tabs' downloads are never written.
public struct DownloadEntry: Hashable, Sendable, Codable, Identifiable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = Schema.downloadEntry
    /// Ids are text, as the tabs' (`TabRecord`).
    public static func databaseUUIDEncodingStrategy(for column: String) -> DatabaseUUIDEncodingStrategy {
        .uppercaseString
    }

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
        try await grdbWriter.read { db in
            try DownloadEntry.order(Column("finishedAt")).fetchAll(db)
        }
    }

    public func saveDownload(_ entry: DownloadEntry) async throws {
        try await grdbWriter.write { db in try entry.save(db) }
    }

    /// Rows whose file was deleted or is gone, or that Clear List removed. The files stay.
    public func deleteDownloads(ids: [UUID]) async throws {
        guard !ids.isEmpty else { return }
        let keys = ids.map(\.uuidString)
        try await grdbWriter.write { db in
            _ = try DownloadEntry.filter(keys.contains(Column("id"))).deleteAll(db)
        }
    }

    /// Clear History and Data: every row goes, the files stay.
    public func clearDownloads() async throws {
        try await grdbWriter.write { db in _ = try DownloadEntry.deleteAll(db) }
    }
}
