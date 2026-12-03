import BrowserCore
import Foundation
import GRDB
import Synchronization

/// The app's one SQLite database. Owns the schema (migrations) and is the only place that talks to
/// GRDB. Every call is async and runs on GRDB's own queues, never on the main thread.
///
/// The API is split by feature in extensions: history (`History.swift`), favorites, tabs, favicons
/// and settings.
public final class AppDatabase: Sendable {
    let writer: any DatabaseWriter
    /// Tab `interactionState` blobs, stored as files next to the database.
    public let tabStates: TabStateStore
    /// The private tabs a relaunch brings back: one file among the tab states, with complete
    /// file protection (`PrivateTabsStore`).
    public let privateTabs: PrivateTabsStore
    /// The one writer of history: page loads record through it, and history deletes go through
    /// it so they are ordered with visits still buffered.
    public let historyRecorder: HistoryRecorder
    /// The one writer of tabs: `TabStore` sends its changes here (`TabPersistence`).
    public let tabSession: TabSessionWriter
    /// Compaction and daily maintenance (`Maintenance.swift`), one task at a time.
    let maintenance: DatabaseMaintenance
    /// Which history index the address bar reads (`HistorySearchIndex`).
    let historyIndex: HistoryIndexState
    /// Clear History and Data's deletes of the permission answers, counted (`sitePermissionClears`).
    let permissionClears = Mutex(0)

    /// Opens (or creates) the database at `url` and migrates it to the current schema. Tab state
    /// files live in a `TabState` folder next to it unless `tabStateDirectory` says otherwise.
    ///
    /// Opening and migrating touch the disk, so they run on the global executor, never on the
    /// caller's actor.
    @concurrent
    public static func open(at url: URL, tabStateDirectory: URL? = nil) async throws -> AppDatabase {
        let database = try await openWithoutBackgroundWork(at: url, tabStateDirectory: tabStateDirectory)
        database.scheduleHistoryIndexMove()
        return database
    }

    /// `open` without starting the background move into the frecency-ordered index
    /// (`HistorySearchIndex`). For tests that drive the move themselves.
    @concurrent
    static func openWithoutBackgroundWork(at url: URL, tabStateDirectory: URL? = nil) async throws -> AppDatabase {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        var configuration = Configuration()
        configuration.label = "Plain.AppDatabase"
        configuration.prepareDatabase { db in
            // WAL (DatabasePool's default) plus NORMAL sync is durable across app crashes and
            // skips an fsync per transaction. Only a power loss can drop the last transaction.
            try db.execute(sql: "PRAGMA synchronous = NORMAL")
        }
        let pool = try DatabasePool(path: url.path, configuration: configuration)
        let states = tabStateDirectory ?? url.deletingLastPathComponent().appending(path: "TabState", directoryHint: .isDirectory)
        return try AppDatabase(pool, tabStates: TabStateStore(directory: states))
    }

    /// An empty database in memory, for tests and previews. Tab state files go to a fresh
    /// temporary folder.
    public static func inMemory() throws -> AppDatabase {
        let states = FileManager.default.temporaryDirectory
            .appending(path: "PlainTabState-\(UUID().uuidString)", directoryHint: .isDirectory)
        return try AppDatabase(DatabaseQueue(), tabStates: TabStateStore(directory: states))
    }

    private init(_ writer: any DatabaseWriter, tabStates: TabStateStore) throws {
        self.writer = writer
        self.tabStates = tabStates
        // In the tab states' folder (pruning there only touches `.state` files), so an in-memory
        // database's temporary folder holds its own.
        privateTabs = PrivateTabsStore(fileURL: tabStates.directory.appending(path: "PrivateTabs.plist"))
        historyRecorder = HistoryRecorder(writer: writer)
        tabSession = TabSessionWriter(writer: writer, tabStates: tabStates)
        maintenance = DatabaseMaintenance(writer: writer, compactionDelay: FixedChoices.compactionDelay)
        try Self.migrator.migrate(writer)
        historyIndex = HistoryIndexState(moving: try writer.read { db in try HistorySearchIndex.isMoving(in: db) })
    }

    static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()
        Schema.register(in: &migrator)
        return migrator
    }
}
