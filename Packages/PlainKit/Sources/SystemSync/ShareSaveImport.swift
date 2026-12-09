import BrowserCore
import Foundation
import PlainShared
import Storage

/// Puts the Share extension's saves (`ShareSaveInbox`) in the real stores: Read Later in the
/// reading list, Add to Favorites in the favorites. Each record is deleted only once the database
/// has it, so a crash between the two imports it again, which changes nothing: saving a page that
/// is already in the reading list moves it to the top as unread (as Read Later does in the app), and
/// a favorite that exists stays as it is. The writes are ordinary ones, so iCloud sync sends them
/// as it sends any other change.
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
            (try? await database.saveForLater(SavedPage(url: save.url, title: save.title), at: save.savedAt)) != nil
        case .favorites:
            (try? await database.addFavorite(url: save.url, title: save.title)) != nil
        }
    }
}
