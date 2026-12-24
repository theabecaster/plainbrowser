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
        // From the start: a clear while favorites or the reading list are written stops the
        // history too.
        let generation = await database.importGeneration()
        func stop(_ reason: ImportWrite.Stop?) -> Bool {
            guard let reason else { return false }
            result.stopped = true
            result.historyCleared = reason == .historyCleared
            return true
        }
        do {
            try Task.checkCancellation()
            let favorites = try await database.importFavorites(contents.favorites)
            result.favorites = favorites.added
            result.overLimit = favorites.overLimit
            progress(Double(contents.favorites.count) / total)
            let readingList = try await database.importReadingList(contents.readingList)
            result.readingList = readingList.added
            if !stop(readingList.stop) {
                let before = contents.favorites.count + contents.readingList.count
                progress(Double(before) / total)
                let pages = try await database.importHistory(history, generation: generation) { done in
                    progress(Double(before + done) / total)
                }
                result.historyPages = pages.added
                _ = stop(pages.stop)
            }
        } catch is CancellationError {
            // The database refuses a write once the task is cancelled; what was written is counted.
            _ = stop(.cancelled)
        }
        signposter.emitEvent(Signposts.importDone, "added \(result.added) of \(result.offered)")
        return result
    }
}
