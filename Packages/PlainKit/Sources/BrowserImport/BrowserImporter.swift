import BrowserCore
import Foundation
import PerfSignposts
import Storage

/// Writes `ImportContents` into one profile's database: favorites, then the reading list, then
/// history (the long part, in batches). Never into private tabs: they have no database.
public nonisolated enum BrowserImporter {
    /// - Parameters:
    ///   - historySource: which history file to import (`ImportContents.defaultHistorySource`).
    ///   - progress: the share done, 0 to 1, after each batch.
    /// - Returns: what was added. Cancelling, or history being deleted meanwhile, ends it early
    ///   with what was written so far (`ImportResult.stopped`); a database failure throws.
    @concurrent
    public static func run(
        _ contents: ImportContents, historySource: HistorySource.ID?, into database: AppDatabase,
        progress: @escaping @Sendable (Double) -> Void = { _ in }
    ) async throws -> ImportResult {
        let signposter = Signposts.signposter
        let interval = signposter.beginInterval(Signposts.importWrite)
        defer { signposter.endInterval(Signposts.importWrite, interval) }
        let history = contents.history(historySource)
        var result = ImportResult()
        result.offered = contents.favorites.count + contents.readingList.count + history.count
        let total = Double(max(1, result.offered))
        do {
            try Task.checkCancellation()
            result.favorites = try await database.importFavorites(contents.favorites)
            progress(Double(contents.favorites.count) / total)
            try Task.checkCancellation()
            result.readingList = try await database.importReadingList(contents.readingList)
            let before = contents.favorites.count + contents.readingList.count
            progress(Double(before) / total)
            result.historyPages = try await database.importHistory(history) { done in
                progress(Double(before + done) / total)
            }
        } catch is CancellationError {
            result.stopped = true
        } catch is HistoryImportStopped {
            result.stopped = true
            result.historyCleared = true
        }
        signposter.emitEvent(Signposts.importDone, "added \(result.added) of \(result.offered)")
        return result
    }
}
