import BrowserCore
import Foundation
import PlainSQLite

/// Table names and migrations. Migrations are append-only: never edit one that has shipped,
/// add a new one instead.
enum Schema {
    static let historyVisit = "historyVisit"
    static let historyPlace = "historyPlace"
    static let historySearch = "historySearch"
    static let historyRanked = "historyRanked"
    static let historyRankedContent = "historyRankedContent"
    static let historyLead = "historyLead"
    static let favorite = "favorite"
    static let tab = "tab"
    static let favicon = "favicon"
    static let setting = "setting"
    static let inputHistory = "inputHistory"
    static let tabWindow = "tabWindow"
    static let closedTab = "closedTab"
    static let tabSearch = "tabSearch"
    static let sitePermission = "sitePermission"
    static let siteContentMode = "siteContentMode"
    static let blockingAllowList = "blockingAllowList"
    static let sitePageZoom = "sitePageZoom"
    static let darkPagesOff = "darkPagesOff"
    static let sitePageAppearance = "sitePageAppearance"
    static let cookieBannersOff = "cookieBannersOff"
    static let siteHiddenItems = "siteHiddenItems"
    static let readingListItem = "readingListItem"
    static let readingListCopy = "readingListCopy"
    static let readingListSearch = "readingListSearch"
    static let profile = "profile"
    static let downloadEntry = "downloadEntry"
    static let trackerBlock = "trackerBlock"
    static let syncOutbox = "syncOutbox"
    static let syncRecord = "syncRecord"
    static let syncLoser = "syncLoser"
    static let syncExcluded = "syncExcluded"
    static let syncHistoryClear = "syncHistoryClear"
    static let syncDevice = "syncDevice"
    static let syncState = "syncState"
    static let package = "package"
}

extension AppDatabase {
    /// Every migration, in the order they shipped. Applied ones are recorded in `grdb_migrations`,
    /// the table GRDB kept them in, so a database any earlier build migrated opens as is.
    static let migrator: Migrator = {
        var migrator = Migrator()
        Schema.register(in: &migrator)
        return migrator
    }()
}

extension Schema {
    /// The migrations. Their SQL is the exact text GRDB 7.12 generated for them when they shipped
    /// (`Goldens/migrations`, `Goldens/schema.json`), spacing and statement splits included:
    /// `sqlite_master` keeps it, and a database migrated before has it.
    ///
    /// Migrations are append-only: never edit one that has shipped, add a new one instead.
    static func register(in migrator: inout Migrator) {
        migrator.registerMigration("v1.history") { db in
            try db.execute(sql: #"CREATE TABLE "historyVisit" ("id" INTEGER PRIMARY KEY AUTOINCREMENT, "url" TEXT NOT NULL, "title" TEXT, "visitedAt" DATETIME NOT NULL); CREATE INDEX "historyVisit_on_visitedAt" ON "historyVisit"("visitedAt")"#)
        }

        // One row per address with its visit count and frecency, plus the full-text index the
        // address bar searches. Visits stay in `historyVisit` for the History screen.
        migrator.registerMigration("v2.historyPlaces") { db in
            try db.execute(sql: #"CREATE INDEX "historyVisit_on_url" ON "historyVisit"("url")"#)
            // `address`: the URL without scheme and `www.`, what people type and what the index holds.
            try db.execute(sql: #"CREATE TABLE "historyPlace" ("id" INTEGER PRIMARY KEY AUTOINCREMENT, "url" TEXT NOT NULL UNIQUE, "address" TEXT NOT NULL, "title" TEXT, "visitCount" INTEGER NOT NULL, "lastVisitedAt" DATETIME NOT NULL, "frecency" DOUBLE NOT NULL); CREATE INDEX "historyPlace_on_frecency" ON "historyPlace"("frecency")"#)
            // Diacritics removed so "cafe" finds "Café". Prefix indexes make the one- and
            // two-letter queries of the first keystrokes fast.
            try createSynchronizedFTS5(
                historySearch, content: historyPlace, rowID: "id", columns: ["title", "address"], prefix: "1 2", in: db)

            // Carry over visits recorded before this migration.
            let rows = try Row.fetchAll(db, sql: "SELECT url, title, visitedAt FROM \(historyVisit) ORDER BY visitedAt")
            for row in rows {
                guard let url = URL(string: row[0] as String) else { continue }
                try HistoryPlace.recordVisit(url: url, title: row[1] as String?, at: row[2] as Date, in: db)
            }
        }

        migrator.registerMigration("v2.favorites") { db in
            try db.execute(sql: #"CREATE TABLE "favorite" ("id" INTEGER PRIMARY KEY AUTOINCREMENT, "url" TEXT NOT NULL UNIQUE, "title" TEXT, "position" INTEGER NOT NULL); CREATE INDEX "favorite_on_position" ON "favorite"("position")"#)
        }

        migrator.registerMigration("v2.tabs") { db in
            try db.execute(sql: #"CREATE TABLE "tab" ("id" TEXT PRIMARY KEY NOT NULL, "url" TEXT, "title" TEXT, "position" INTEGER NOT NULL, "lastActiveAt" DATETIME NOT NULL, "isArchived" BOOLEAN NOT NULL DEFAULT 0, "archivedAt" DATETIME)"#)
            try db.execute(sql: #"CREATE INDEX "tab_on_isArchived_position" ON "tab"("isArchived", "position")"#)
        }

        migrator.registerMigration("v2.favicons") { db in
            try db.execute(sql: #"CREATE TABLE "favicon" ("host" TEXT PRIMARY KEY NOT NULL, "data" BLOB NOT NULL, "updatedAt" DATETIME NOT NULL); CREATE INDEX "favicon_on_updatedAt" ON "favicon"("updatedAt")"#)
        }

        migrator.registerMigration("v2.settings") { db in
            try db.execute(sql: #"CREATE TABLE "setting" ("key" TEXT PRIMARY KEY NOT NULL, "value" TEXT NOT NULL)"#)
        }

        // How each visit was reached (`VisitKind`): typed visits weigh more in frecency. Visits
        // recorded before this were not told apart and stay links (0, `VisitKind.link`), so stored
        // frecency is unchanged.
        migrator.registerMigration("v3.visitKind") { db in
            try db.execute(sql: #"ALTER TABLE "historyVisit" ADD COLUMN "kind" INTEGER NOT NULL DEFAULT 0"#)
        }

        // Adaptive history, like Firefox's `moz_inputhistory`: the page picked from the address
        // bar for a typed input, with a use count that grows with each pick and decays daily.
        // `input` is normalized as `HistoryQuery` shapes typed text: lowercased, no scheme or `www.`.
        migrator.registerMigration("v3.inputHistory") { db in
            try db.execute(sql: #"CREATE TABLE "inputHistory" ("input" TEXT NOT NULL, "url" TEXT NOT NULL, "useCount" DOUBLE NOT NULL, "lastUsedAt" DATETIME NOT NULL, PRIMARY KEY ("input", "url")); CREATE INDEX "inputHistory_on_url" ON "inputHistory"("url")"#)
        }

        // Root pages (`github.com`, no path or query) by address, for the address bar's
        // site-level top hit. Partial, so it holds only the few root pages, not every page.
        migrator.registerMigration("v3.siteIndex") { db in
            try db.execute(sql: """
                CREATE INDEX historyPlace_sites ON \(historyPlace)(address)
                WHERE instr(address, '/') = 0 AND instr(address, '?') = 0
                """)
        }

        // The tab model (`TabStore`): windows with their pane selection, each tab's window,
        // opener, pin and thumbnail, the recently closed stack, and full-text search over the
        // archive. `tabWindow.panes`: the tab id each pane shows, comma separated; an empty item
        // is the start page. `closedTab`: batches are only appended and removed whole, so `rowID`
        // order is stack order; `tabPosition` is the tab's position in its batch; `pane` the pane
        // it was shown in, if any, and `wasFocused` whether that pane had focus.
        migrator.registerMigration("v4.tabSession") { db in
            try db.execute(sql: #"ALTER TABLE "tab" ADD COLUMN "windowID" TEXT; ALTER TABLE "tab" ADD COLUMN "openerID" TEXT; ALTER TABLE "tab" ADD COLUMN "isPinned" BOOLEAN NOT NULL DEFAULT 0; ALTER TABLE "tab" ADD COLUMN "createdAt" DATETIME; ALTER TABLE "tab" ADD COLUMN "thumbnailFile" TEXT; ALTER TABLE "tab" ADD COLUMN "thumbnailRevision" INTEGER"#)
            try db.execute(sql: #"CREATE INDEX "tab_on_isArchived_archivedAt" ON "tab"("isArchived", "archivedAt")"#)
            try db.execute(sql: #"CREATE TABLE "tabWindow" ("id" TEXT PRIMARY KEY NOT NULL, "position" INTEGER NOT NULL, "panes" TEXT NOT NULL, "focusedPane" INTEGER NOT NULL)"#)
            try db.execute(sql: #"CREATE TABLE "closedTab" ("rowID" INTEGER PRIMARY KEY AUTOINCREMENT, "batchID" TEXT NOT NULL, "tabPosition" INTEGER NOT NULL, "closedAt" DATETIME NOT NULL, "id" TEXT NOT NULL, "windowID" TEXT NOT NULL, "windowIndex" INTEGER NOT NULL, "previousTabID" TEXT, "pane" INTEGER, "wasFocused" BOOLEAN NOT NULL, "url" TEXT, "title" TEXT, "openerID" TEXT, "isPinned" BOOLEAN NOT NULL, "createdAt" DATETIME NOT NULL, "lastActiveAt" DATETIME NOT NULL, "thumbnailFile" TEXT, "thumbnailRevision" INTEGER); CREATE INDEX "closedTab_on_batchID" ON "closedTab"("batchID")"#)
            // `tab`'s key is text, so the index follows its rowid.
            try createSynchronizedFTS5(tabSearch, content: tab, rowID: nil, columns: ["title", "url"], prefix: "2", in: db)
        }

        // Per-site choices remembered automatically (docs/plan.md, section 4b): permission
        // answers, desktop or mobile site, and the sites where blocking is off.
        migrator.registerMigration("v5.siteSettings") { db in
            try db.execute(sql: #"CREATE TABLE "sitePermission" ("site" TEXT NOT NULL, "permission" TEXT NOT NULL, "allowed" BOOLEAN NOT NULL, PRIMARY KEY ("site", "permission"))"#)
            try db.execute(sql: #"CREATE TABLE "siteContentMode" ("site" TEXT PRIMARY KEY NOT NULL, "mode" TEXT NOT NULL)"#)
            try db.execute(sql: #"CREATE TABLE "blockingAllowList" ("site" TEXT PRIMARY KEY NOT NULL)"#)
        }

        // Page zoom remembered per site (docs/plan.md, section 4b), set from the page menu.
        migrator.registerMigration("v6.sitePageZoom") { db in
            try db.execute(sql: #"CREATE TABLE "sitePageZoom" ("site" TEXT PRIMARY KEY NOT NULL, "zoom" DOUBLE NOT NULL)"#)
        }

        // The sites where the user turned off dark pages from the page menu.
        migrator.registerMigration("v7.darkPagesOff") { db in
            try db.execute(sql: #"CREATE TABLE "darkPagesOff" ("site" TEXT PRIMARY KEY NOT NULL)"#)
        }

        // The sites where the user turned off cookie banner handling from the page menu.
        migrator.registerMigration("v8.cookieBannersOff") { db in
            try db.execute(sql: #"CREATE TABLE "cookieBannersOff" ("site" TEXT PRIMARY KEY NOT NULL)"#)
        }

        // Profiles (docs/decisions.md, "Profiles, no tab groups"): the list, and each tab's,
        // closed tab's and window's profile. Every row written before belongs to Personal, the
        // fixed first profile (`Profile.defaultID`). A profile's history and favorites live in a
        // database of their own (`ProfileDataLocation`); Personal's stay in this one.
        migrator.registerMigration("v9.profiles") { db in
            try db.execute(sql: #"CREATE TABLE "profile" ("id" TEXT PRIMARY KEY NOT NULL, "name" TEXT NOT NULL, "position" INTEGER NOT NULL)"#)
            for table in [tab, closedTab, tabWindow] {
                try db.execute(sql: #"ALTER TABLE "\#(table)" ADD COLUMN "profileID" TEXT NOT NULL DEFAULT '00000000-0000-0000-0000-000000000001'"#)
            }
        }

        // The reading list (docs/research/bookmarks.md): pages saved to read later, unread until
        // opened from the list, each with its reader copy for offline reading in a table of its
        // own, so the list and the address bar never read the copies. Full-text search over title
        // and address, like history. After profiles, which shipped first on dev. `address` is as
        // `historyPlace.address`; `copyLength` is the saved copy's text length, for the reading
        // time, nil without a copy; `readingListCopy.data` is the article as JSON, LZFSE-compressed.
        migrator.registerMigration("v10.readingList") { db in
            try db.execute(sql: #"CREATE TABLE "readingListItem" ("id" INTEGER PRIMARY KEY AUTOINCREMENT, "url" TEXT NOT NULL UNIQUE, "address" TEXT NOT NULL, "title" TEXT, "siteName" TEXT, "excerpt" TEXT, "addedAt" DATETIME NOT NULL, "readAt" DATETIME, "copyLength" INTEGER)"#)
            try db.execute(sql: #"CREATE INDEX "readingListItem_on_readAt_addedAt" ON "readingListItem"("readAt", "addedAt")"#)
            try db.execute(sql: #"CREATE TABLE "readingListCopy" ("itemID" INTEGER PRIMARY KEY REFERENCES "readingListItem"("id") ON DELETE CASCADE, "data" BLOB NOT NULL)"#)
            try createSynchronizedFTS5(
                readingListSearch, content: readingListItem, rowID: "id", columns: ["title", "address"], prefix: "1 2", in: db)
        }

        // Each site's own page appearance (Off, Dark, Light; docs/decisions.md, "Page
        // appearance"). The sites where dark pages was turned off move in as Off.
        migrator.registerMigration("v11.sitePageAppearance") { db in
            try db.execute(sql: #"CREATE TABLE "sitePageAppearance" ("site" TEXT PRIMARY KEY NOT NULL, "appearance" TEXT NOT NULL)"#)
            try db.execute(sql: "INSERT INTO \(sitePageAppearance) (site, appearance) SELECT site, 'off' FROM \(darkPagesOff)")
            try db.execute(sql: #"DROP TABLE "darkPagesOff""#)
        }

        // History's full-text index ordered by frecency (`HistorySearchIndex`), so a keystroke
        // reads about as many rows as it shows at any history size. A small history moves in
        // here and the first index goes at once; a larger one moves in the background, a batch
        // per write (`moveHistoryIntoOrderedIndex`), while the address bar reads the first index.
        migrator.registerMigration("v12.historyRanked") { db in
            try HistorySearchIndex.create(in: db)
            let pages = try Int.fetchOne(db, sql: "SELECT count(*) FROM \(historyPlace)") ?? 0
            if pages <= FixedChoices.searchIndexInlineLimit {
                _ = try HistorySearchIndex.assignOrder(limit: pages, in: db)
                _ = try HistorySearchIndex.finishIfDone(in: db)
            }
        }

        // A window's splits, on screen or not (docs/research/split-tab-entry.md): JSON in one
        // column, as `panes` is text; and for a closed tab, the split it closed with.
        migrator.registerMigration("v13.tabSplits") { db in
            try db.execute(sql: #"ALTER TABLE "tabWindow" ADD COLUMN "splits" TEXT NOT NULL DEFAULT ''"#)
            try db.execute(sql: #"ALTER TABLE "closedTab" ADD COLUMN "splitID" TEXT; ALTER TABLE "closedTab" ADD COLUMN "splitSide" INTEGER"#)
        }

        // The Downloads list across launches (docs/decisions.md, "Downloads list"): finished
        // downloads from regular tabs only, never private ones. The file itself is in the
        // downloads folder (`fileName`); a row whose file is gone is dropped when the list is read.
        migrator.registerMigration("v14.downloads") { db in
            try db.execute(sql: #"CREATE TABLE "downloadEntry" ("id" TEXT PRIMARY KEY NOT NULL, "fileName" TEXT NOT NULL, "sourceURL" TEXT, "bytes" INTEGER NOT NULL, "finishedAt" DATETIME NOT NULL); CREATE INDEX "downloadEntry_on_finishedAt" ON "downloadEntry"("finishedAt")"#)
        }

        // A closed split's own focused half (docs/decisions.md, "A reopened split keeps its
        // focus"): a parked split has no pane focus to go by, so reopening it brought back its left
        // half. Rows written before read false, and their split falls back to the window's focus.
        migrator.registerMigration("v15.closedSplitFocus") { db in
            try db.execute(sql: #"ALTER TABLE "closedTab" ADD COLUMN "splitFocused" BOOLEAN NOT NULL DEFAULT 0"#)
        }

        // The items hidden per site with Hide Distracting Items (docs/decisions.md, "Hide
        // Distracting Items"): each site's CSS selectors, a JSON array of strings, in the order
        // they were hidden. A new table: nothing moves in.
        migrator.registerMigration("v16.siteHiddenItems") { db in
            try db.execute(sql: #"CREATE TABLE "siteHiddenItems" ("site" TEXT PRIMARY KEY NOT NULL, "selectors" TEXT NOT NULL, "changed" DOUBLE NOT NULL)"#)
        }

        // The Privacy Report's last 30 days (docs/decisions.md, "Privacy Report"): which tracker
        // was blocked on which site on which day (`PrivacyReportDay.number(for:)`), nothing more
        // (no addresses, no counts of visits). `lastBlockedAt`: the last time it was blocked there
        // that day; Clear History's ranges go by it. Regular tabs only; written through the
        // history writer, so Clear History removes it in order with history. Existing users start
        // with an empty report.
        migrator.registerMigration("v16.trackerBlock") { db in
            try db.execute(sql: #"CREATE TABLE "trackerBlock" ("day" INTEGER NOT NULL, "site" TEXT NOT NULL, "tracker" TEXT NOT NULL, "lastBlockedAt" DATETIME NOT NULL, PRIMARY KEY ("day", "site", "tracker")); CREATE INDEX "trackerBlock_on_lastBlockedAt" ON "trackerBlock"("lastBlockedAt")"#)
        }

        // Imported history (docs/research/import.md): a visit row with a count stands for that
        // many visits in another browser; at most one such row per address. Rows written before
        // read NULL: one visit each, as always.
        migrator.registerMigration("v16.historyImport") { db in
            try db.execute(sql: #"ALTER TABLE "historyVisit" ADD COLUMN "count" INTEGER"#)
        }

        // iCloud sync (docs/decisions.md, "iCloud sync"): what changed since the last send, each
        // synced thing's record, history deletes every device applies, the other devices' tabs and
        // the engine's state. Triggers mark changes from every writer, only while this database
        // syncs and never for a change sync itself applies (`SyncFlags`).
        migrator.registerMigration("v16.sync") { db in
            try SyncSchema.create(in: db)
        }

        // Saved packages (docs/research/tracking-codes.md §8.1): a code the user saved from a chat
        // or a page, with its name, until it is received (and 30 days after). `key` is the code
        // normalized (`PackageCodes.key`), one row per package; `carrier` Plain's carrier id. Sync
        // marks it through its own triggers (`SyncSchema.createPackages`).
        migrator.registerMigration("v17.packages") { db in
            try db.execute(sql: #"CREATE TABLE "package" ("id" INTEGER PRIMARY KEY AUTOINCREMENT, "key" TEXT NOT NULL UNIQUE, "code" TEXT NOT NULL, "carrier" TEXT NOT NULL, "name" TEXT NOT NULL, "savedAt" DATETIME NOT NULL, "receivedAt" DATETIME, "sourceURL" TEXT, "sourceTitle" TEXT)"#)
            try db.execute(sql: #"CREATE INDEX "package_on_receivedAt_savedAt" ON "package"("receivedAt", "savedAt")"#)
        }

        // Saved packages sync like the reading list (docs/decisions.md, "Package tracking codes"):
        // triggers mark a saved, renamed, received or removed package, keyed by its code.
        migrator.registerMigration("v17.packagesSync") { db in
            try SyncSchema.createPackages(in: db)
        }

        // A favorite, reading list page or package deleted here leaves `syncExcluded`, so one
        // added again after a switch of iCloud account syncs (`SyncSchema.createExcludedRelease`).
        // Triggers only: rows excluded now stay as they are.
        migrator.registerMigration("v18.syncExcludedRelease") { db in
            try SyncSchema.createExcludedRelease(in: db)
        }

        // A kept download remembers its file's identity (`DownloadEntry.fileNumber`), so a file
        // replaced or moved in Files while Plain was closed is never deleted as the row's. Rows
        // kept before stay NULL: their identity is unknown, and Delete File removes only the row.
        migrator.registerMigration("v19.downloadFileNumber") { db in
            try db.execute(sql: #"ALTER TABLE "downloadEntry" ADD COLUMN "fileNumber" INTEGER"#)
        }

        // Packages saved before iCloud's Production schema had their record type were refused and
        // dropped from the outbox: those go into it once more (`SyncSchema.requeuePackages`).
        migrator.registerMigration("v20.requeuePackages") { db in
            try SyncSchema.requeuePackages(in: db)
        }

        // RUNS ONCE, by the owner's order (2026-12-23), and never again: never copy, rename or
        // renumber this step. Doing so would throw away what people chose since.
        // Every saved Archive Tabs choice becomes One Week, 12 Hours, 1 Day and Never too; whatever
        // is chosen afterwards stays for good (docs/decisions.md, "Archive after a week, for
        // everyone"). Both rows are written even where nothing was saved, for a 1.0 put back on
        // this database: it reads One Week, not its own default of a day, and `archiveDayApplied`,
        // the mark of its one-time change from One Week to One Day, keeps it from making that.
        migrator.registerMigration("v21.archiveOneWeek") { db in
            try db.execute(sql: "INSERT OR REPLACE INTO \(setting) (key, value) VALUES ('archiveAfter', 'oneWeek')")
            try db.execute(sql: "INSERT OR IGNORE INTO \(setting) (key, value) VALUES ('archiveDayApplied', '1')")
        }
    }

    /// An external-content FTS5 table over `content`, kept in step by triggers, then filled from
    /// it: the statements GRDB 7.12's `synchronize(withTable:)` ran, byte for byte, with the
    /// tokenizer every Plain index uses (unicode61, diacritics removed). `rowID`: the content
    /// table's integer primary key; nil when it has none, so the index follows its rowid.
    static func createSynchronizedFTS5(
        _ name: String, content: String, rowID: String?, columns: [String], prefix: String, in db: Database
    ) throws {
        let fts = name.quotedDatabaseIdentifier, table = content.quotedDatabaseIdentifier
        let contentRowID = rowID.map { ", content_rowid='\($0)'" } ?? ""
        try db.execute(sql: """
            CREATE VIRTUAL TABLE \(fts) USING fts5(\(columns.joined(separator: ", ")), \
            tokenize='''unicode61'' ''remove_diacritics'' ''2''', content='\(content)'\(contentRowID), prefix='\(prefix)')
            """)
        let ftsColumns = (["rowid"] + columns).map(\.quotedDatabaseIdentifier).joined(separator: ", ")
        let source = [rowID ?? "rowid"] + columns
        let new = source.map { "new.\($0.quotedDatabaseIdentifier)" }.joined(separator: ", ")
        let old = source.map { "old.\($0.quotedDatabaseIdentifier)" }.joined(separator: ", ")
        try db.execute(sql: """
            CREATE TRIGGER \("__\(name)_ai".quotedDatabaseIdentifier) AFTER INSERT ON \(table) BEGIN
                INSERT INTO \(fts)(\(ftsColumns)) VALUES (\(new));
            END;
            CREATE TRIGGER \("__\(name)_ad".quotedDatabaseIdentifier) AFTER DELETE ON \(table) BEGIN
                INSERT INTO \(fts)(\(fts), \(ftsColumns)) VALUES('delete', \(old));
            END;
            CREATE TRIGGER \("__\(name)_au".quotedDatabaseIdentifier) AFTER UPDATE ON \(table) BEGIN
                INSERT INTO \(fts)(\(fts), \(ftsColumns)) VALUES('delete', \(old));
                INSERT INTO \(fts)(\(ftsColumns)) VALUES (\(new));
            END;
            """)
        try db.execute(sql: "INSERT INTO \(fts)(\(fts)) VALUES('rebuild')")
    }
}
