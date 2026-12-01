#if canImport(UIKit)
import Foundation
import Storage
import WebEngine

/// The Downloads list across launches, in the app's database (`DownloadEntry`). Without a
/// database (it could not open) the list lives in memory only.
nonisolated final class StorageDownloadStore: DownloadListStore {
    private let provider: DatabaseProvider

    init(database: @escaping DatabaseProvider) {
        provider = database
    }

    func entries() async -> [DownloadEntry] {
        guard let database = await provider() else { return [] }
        return (try? await database.downloadEntries()) ?? []
    }

    func save(_ entry: DownloadEntry) async {
        try? await provider()?.saveDownload(entry)
    }

    func remove(_ ids: [UUID]) async {
        try? await provider()?.deleteDownloads(ids: ids)
    }

    func removeAll() async {
        try? await provider()?.clearDownloads()
    }
}
#endif
