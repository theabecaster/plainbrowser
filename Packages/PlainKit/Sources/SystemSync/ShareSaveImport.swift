import BrowserCore
import Foundation
import PlainShared
import Storage

/// Puts the Share extension's saves (`ShareSaveInbox`) in the real stores: Read Later in the
/// reading list, Add to Favorites in the favorites. Each record is deleted only once the database
/// has it on disk for good (`AppDatabase.makeDurable`, after the pass stores it: the database's
/// `synchronous=NORMAL` commits can be lost to a power cut). Until then the file stays, and this
/// process's later passes only retry that step: they never store it again, so a page removed
/// meanwhile does not come back. A crash or power cut before the delete imports it again at the
/// next launch, which changes nothing
/// (`AppDatabase.keepShared`: a reading list item added at or after the save's time is left as
/// it is, read or not; an older one is saved again and moves to the top as unread, as Read Later
/// does in the app); a favorite that exists stays as it is. The writes are ordinary ones, so iCloud sync sends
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
    /// Stored by this process, not yet known to be on disk for good: kept until `durable` says so.
    private var waiting: [URL: ShareSaveInbox.Pending] = [:]
    /// The barrier before a delete; true once every commit so far is on disk for good.
    private let durable: @Sendable (AppDatabase) async -> Bool

    public init(
        inbox: ShareSaveInbox,
        durable: @escaping @Sendable (AppDatabase) async -> Bool = { (try? await $0.makeDurable()) != nil }
    ) {
        self.inbox = inbox
        self.durable = durable
    }

    /// The App Group's inbox, or nil in a process without it.
    public static var live: ShareSaveImport? { ShareSaveInbox.shared.map { ShareSaveImport(inbox: $0) } }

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
            for batch in Self.batches(inbox.pending(now: now())) {
                // Stored by an earlier pass: only its delete is left.
                if batch.allSatisfy({ waiting[$0.file] != nil }) { continue }
                guard await store(batch, in: database) else { continue }
                for pending in batch where waiting.updateValue(pending, forKey: pending.file) == nil {
                    stored += 1
                }
            }
            if !waiting.isEmpty, await durable(database) {
                waiting.values.forEach(inbox.remove)
                waiting.removeAll()
            }
        } while again
        return stored
    }

    /// The saves in the order they were made, one batch each; a page's reading list saves are one
    /// batch, at its last, so its notes go in together and in time order (several shipped Save
    /// for Later notes for one page).
    static func batches(_ pending: [ShareSaveInbox.Pending]) -> [[ShareSaveInbox.Pending]] {
        var batches: [[ShareSaveInbox.Pending]] = []
        var page: [URL: Int] = [:]
        for item in pending {
            guard item.save.place == .readingList else {
                batches.append([item])
                continue
            }
            if let index = page[item.save.url] {
                batches[index].append(item)
            } else {
                page[item.save.url] = batches.count
                batches.append([item])
            }
        }
        return batches
    }

    /// True once the database has the batch (oldest first, all one page's when more than one).
    private func store(_ batch: [ShareSaveInbox.Pending], in database: AppDatabase) async -> Bool {
        guard let last = batch.last?.save else { return true }
        switch last.place {
        case .readingList:
            // The check and the save in one write (`keepShared`): a replay changes nothing.
            let title = batch.reversed().lazy.compactMap { $0.save.title?.isEmpty == false ? $0.save.title : nil }.first
            let notes = batch.compactMap(\.save.note)
            return (try? await database.keepShared(url: last.url, title: title, notes: notes, at: last.savedAt)) != nil
        case .favorites:
            return (try? await database.addFavorite(url: last.url, title: last.title)) != nil
        }
    }
}
