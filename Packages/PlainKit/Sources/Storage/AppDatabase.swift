import BrowserCore
import Foundation
import GRDB
import PlainSQLite
import Synchronization

/// The app's one SQLite database. Owns the schema (migrations) and is the only place that talks to
/// GRDB. Every call is async and runs on GRDB's own queues, never on the main thread.
///
/// The API is split by feature in extensions: history (`History.swift`), favorites, tabs, favicons
/// and settings.
public final class AppDatabase: Sendable {
    /// Plain's own SQLite layer (docs/research/own-sqlite-design.md). Until close-out X it wraps
    /// `grdbWriter` (`makeWriter(wrapping:)`), so both see one connection set and one database;
    /// ported code uses this one.
    let writer: any PlainSQLite.DatabaseWriter
    /// The same database through GRDB, for code not yet ported. Close-out X deletes it.
    let grdbWriter: any GRDB.DatabaseWriter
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
    /// iCloud sync's two switches for this database's change tracking (`Sync.swift`).
    let syncFlags: SyncFlags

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
        let flags = SyncFlags()
        var configuration = GRDB.Configuration()
        configuration.label = "Plain.AppDatabase"
        configuration.prepareDatabase { db in
            // WAL (DatabasePool's default) plus NORMAL sync is durable across app crashes and
            // skips an fsync per transaction. Only a power loss can drop the last transaction.
            try db.execute(sql: "PRAGMA synchronous = NORMAL")
            flags.register(in: db)
        }
        let pool = try GRDB.DatabasePool(path: url.path, configuration: configuration)
        let states = tabStateDirectory ?? url.deletingLastPathComponent().appending(path: "TabState", directoryHint: .isDirectory)
        return try AppDatabase(
            writer: PlainSQLite.makeWriter(wrapping: pool), grdbWriter: pool, tabStates: TabStateStore(directory: states),
            syncFlags: flags
        )
    }

    /// An empty database in memory, for tests and previews. Tab state files go to a fresh
    /// temporary folder.
    public static func inMemory() throws -> AppDatabase {
        let states = FileManager.default.temporaryDirectory
            .appending(path: "PlainTabState-\(UUID().uuidString)", directoryHint: .isDirectory)
        let flags = SyncFlags()
        var configuration = GRDB.Configuration()
        configuration.prepareDatabase { db in flags.register(in: db) }
        let queue = try GRDB.DatabaseQueue(configuration: configuration)
        return try AppDatabase(
            writer: PlainSQLite.makeWriter(wrapping: queue), grdbWriter: queue, tabStates: TabStateStore(directory: states),
            syncFlags: flags
        )
    }

    /// `writer` and `grdbWriter` are one database: `writer` wraps `grdbWriter`.
    private init(
        writer: any PlainSQLite.DatabaseWriter, grdbWriter: any GRDB.DatabaseWriter, tabStates: TabStateStore,
        syncFlags: SyncFlags
    ) throws {
        self.writer = writer
        self.grdbWriter = grdbWriter
        self.syncFlags = syncFlags
        self.tabStates = tabStates
        // In the tab states' folder (pruning there only touches `.state` files), so an in-memory
        // database's temporary folder holds its own.
        privateTabs = PrivateTabsStore(fileURL: tabStates.directory.appending(path: "PrivateTabs.plist"))
        let writers = StorageWriters(plain: writer, grdb: grdbWriter)
        historyRecorder = HistoryRecorder(writers: writers)
        tabSession = TabSessionWriter(writers: writers, tabStates: tabStates)
        maintenance = DatabaseMaintenance(writers: writers, compactionDelay: FixedChoices.compactionDelay)
        // Plain's own migrator (`Schema.register`), on the same connections as `grdbWriter`.
        try Self.migrator.migrate(writer)
        historyIndex = HistoryIndexState(moving: try grdbWriter.read { db in try HistorySearchIndex.isMoving(in: db) })
        syncFlags.setTracking(try grdbWriter.read { db in try Self.readSyncTracking(db) })
    }

    /// Both handles on this database, for the helpers that own a writer.
    var writers: StorageWriters { StorageWriters(plain: writer, grdb: grdbWriter) }

    /// Frees what SQLite can, clears the statement and schema caches, and closes idle readers.
    /// Storage never sees UIKit, so the app calls this on a memory warning and on entering the
    /// background, for the main database and every open profile database.
    public func releaseMemory() async {
        await writer.releaseMemory()
    }
}

/// The two handles on one database during the port (docs/research/own-sqlite-design.md, section
/// 9, "F in detail"): `plain` wraps `grdb`, so both see the same connections. The helpers that own
/// a writer (`HistoryRecorder`, `TabSessionWriter`, `DatabaseMaintenance`) take this, so a lane
/// that ports one changes only the helper. Close-out X removes `grdb`.
struct StorageWriters: Sendable {
    let plain: any PlainSQLite.DatabaseWriter
    let grdb: any GRDB.DatabaseWriter
}
