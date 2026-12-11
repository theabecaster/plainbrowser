#if canImport(UIKit)
import Foundation
import PerfSignposts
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
        do { try await provider()?.saveDownload(entry) } catch { WriteFailures.note("downloads.save", error) }
    }

    func remove(_ ids: [UUID]) async {
        do { try await provider()?.deleteDownloads(ids: ids) } catch { WriteFailures.note("downloads.remove", error) }
    }

    func removeAll() async {
        do { try await provider()?.clearDownloads() } catch { WriteFailures.note("downloads.clear", error) }
    }
}
#endif
