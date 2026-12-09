import BrowserCore
import Foundation
import PlainShared
import Storage

/// Puts the Share extension's saves (`ShareSaveInbox`) in the real stores: Read Later in the
/// reading list, Add to Favorites in the favorites. Each record is deleted only once the database
/// has it, so a crash between the two imports it again, which changes nothing: a reading list
/// item added at or after the save's time is that save (or a later one) and is left as it is, read
/// or not; an older one is saved again and moves to the top as unread, as Read Later does in the
/// app; a favorite that exists stays as it is. The writes are ordinary ones, so iCloud sync sends
/// them as it sends any other change.
///
/// Callers pass one database, always the same (the default profile's): a call while an import
/// runs only makes that import look again.
///
/// One import at a time: a call while one runs makes it look again when it ends, so a record
/// written meanwhile is never left until the next launch. Runs off the main thread.
public actor ShareSaveImport {
    public let inbox: ShareSaveInbox
    private var running = false
    private var again = false

    public init(inbox: ShareSaveInbox) {
        self.inbox = inbox
    }

    /// The App Group's inbox, or nil in a process without it.
    public static var live: ShareSaveImport? { ShareSaveInbox.shared.map(ShareSaveImport.init(inbox:)) }

    /// Imports every save waiting into `database`. Returns how many it stored (0 when another
    /// import was already under way: that one looks again before it ends).
    @discardableResult
    public func run(into database: AppDatabase, now: @Sendable () -> Date = { Date() }) async -> Int {
        guard !running else {
            again = true
            return 0
        }
        running = true
        defer { running = false }
        var stored = 0
        repeat {
            again = false
            for pending in inbox.pending(now: now()) where await store(pending.save, in: database) {
                inbox.remove(pending)
                stored += 1
            }
        } while again
        return stored
    }

    /// True once the database has it.
    private func store(_ save: ShareSave, in database: AppDatabase) async -> Bool {
        switch save.place {
        case .readingList:
            let existing: ReadingListItem?
            do { existing = try await database.readingListItem(for: save.url) } catch { return false }
            // Already in from this save (a replay) or a later one: nothing to change.
            if let existing, existing.addedAt.timeIntervalSince(save.savedAt) > -0.001 { return true }
            let page = SavedPage(url: save.url, title: save.title, excerpt: save.note)
            return (try? await database.saveForLater(page, at: save.savedAt)) != nil
        case .favorites:
            return (try? await database.addFavorite(url: save.url, title: save.title)) != nil
        }
    }
}
