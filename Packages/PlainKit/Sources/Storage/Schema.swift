import BrowserCore
import Foundation
import GRDB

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

    static func register(in migrator: inout DatabaseMigrator) {
        migrator.registerMigration("v1.history") { db in
            try db.create(table: historyVisit) { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("url", .text).notNull()
                t.column("title", .text)
                t.column("visitedAt", .datetime).notNull().indexed()
            }
        }

        // One row per address with its visit count and frecency, plus the full-text index the
        // address bar searches. Visits stay in `historyVisit` for the History screen.
        migrator.registerMigration("v2.historyPlaces") { db in
            try db.create(index: "historyVisit_on_url", on: historyVisit, columns: ["url"])
            try db.create(table: historyPlace) { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("url", .text).notNull().unique()
                // The URL without scheme and `www.`: what people type, and what the index holds.
                t.column("address", .text).notNull()
                t.column("title", .text)
                t.column("visitCount", .integer).notNull()
                t.column("lastVisitedAt", .datetime).notNull()
                t.column("frecency", .double).notNull().indexed()
            }
            try db.create(virtualTable: historySearch, using: FTS5()) { t in
                t.synchronize(withTable: historyPlace)
                // Diacritics removed so "cafe" finds "Café".
                t.tokenizer = .unicode61(diacritics: .remove)
                // Prefix indexes make the one- and two-letter queries of the first keystrokes fast.
                t.prefixes = [1, 2]
                t.column("title")
                t.column("address")
            }

            // Carry over visits recorded before this migration.
            let rows = try Row.fetchAll(db, sql: "SELECT url, title, visitedAt FROM \(historyVisit) ORDER BY visitedAt")
            for row in rows {
                guard let url = URL(string: row["url"]) else { continue }
                try HistoryPlace.recordVisit(url: url, title: row["title"], at: row["visitedAt"], in: db)
            }
        }

        migrator.registerMigration("v2.favorites") { db in
            try db.create(table: favorite) { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("url", .text).notNull().unique()
                t.column("title", .text)
                t.column("position", .integer).notNull().indexed()
            }
        }

        migrator.registerMigration("v2.tabs") { db in
            try db.create(table: tab) { t in
                t.primaryKey("id", .text)
                t.column("url", .text)
                t.column("title", .text)
                t.column("position", .integer).notNull()
                t.column("lastActiveAt", .datetime).notNull()
                t.column("isArchived", .boolean).notNull().defaults(to: false)
                t.column("archivedAt", .datetime)
            }
            try db.create(index: "tab_on_isArchived_position", on: tab, columns: ["isArchived", "position"])
        }

        migrator.registerMigration("v2.favicons") { db in
            try db.create(table: favicon) { t in
                t.primaryKey("host", .text)
                t.column("data", .blob).notNull()
                t.column("updatedAt", .datetime).notNull().indexed()
            }
        }

        migrator.registerMigration("v2.settings") { db in
            try db.create(table: setting) { t in
                t.primaryKey("key", .text)
                t.column("value", .text).notNull()
            }
        }

        // How each visit was reached (`VisitKind`): typed visits weigh more in frecency. Visits
        // recorded before this were not told apart and stay links, so stored frecency is unchanged.
        migrator.registerMigration("v3.visitKind") { db in
            try db.alter(table: historyVisit) { t in
                t.add(column: "kind", .integer).notNull().defaults(to: VisitKind.link.rawValue)
            }
        }

        // Adaptive history, like Firefox's `moz_inputhistory`: the page picked from the address
        // bar for a typed input, with a use count that grows with each pick and decays daily.
        migrator.registerMigration("v3.inputHistory") { db in
            try db.create(table: inputHistory) { t in
                // Normalized as `HistoryQuery` shapes typed text: lowercased, no scheme or `www.`.
                t.column("input", .text).notNull()
                t.column("url", .text).notNull().indexed()
                t.column("useCount", .double).notNull()
                t.column("lastUsedAt", .datetime).notNull()
                t.primaryKey(["input", "url"])
            }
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
        // archive.
        migrator.registerMigration("v4.tabSession") { db in
            try db.alter(table: tab) { t in
                t.add(column: "windowID", .text)
                t.add(column: "openerID", .text)
                t.add(column: "isPinned", .boolean).notNull().defaults(to: false)
                t.add(column: "createdAt", .datetime)
                t.add(column: "thumbnailFile", .text)
                t.add(column: "thumbnailRevision", .integer)
            }
            try db.create(index: "tab_on_isArchived_archivedAt", on: tab, columns: ["isArchived", "archivedAt"])
            try db.create(table: tabWindow) { t in
                t.primaryKey("id", .text)
                t.column("position", .integer).notNull()
                // The tab id each pane shows, comma separated; an empty item is the start page.
                t.column("panes", .text).notNull()
                t.column("focusedPane", .integer).notNull()
            }
            try db.create(table: closedTab) { t in
                t.autoIncrementedPrimaryKey("rowID")
                // Batches are only appended and removed whole, so `rowID` order is stack order.
                t.column("batchID", .text).notNull().indexed()
                // The tab's position in its batch.
                t.column("tabPosition", .integer).notNull()
                t.column("closedAt", .datetime).notNull()
                t.column("id", .text).notNull()
                t.column("windowID", .text).notNull()
                t.column("windowIndex", .integer).notNull()
                t.column("previousTabID", .text)
                // The pane it was shown in, if any, and whether that pane had focus.
                t.column("pane", .integer)
                t.column("wasFocused", .boolean).notNull()
                t.column("url", .text)
                t.column("title", .text)
                t.column("openerID", .text)
                t.column("isPinned", .boolean).notNull()
                t.column("createdAt", .datetime).notNull()
                t.column("lastActiveAt", .datetime).notNull()
                t.column("thumbnailFile", .text)
                t.column("thumbnailRevision", .integer)
            }
            try db.create(virtualTable: tabSearch, using: FTS5()) { t in
                t.synchronize(withTable: tab)
                t.tokenizer = .unicode61(diacritics: .remove)
                t.prefixes = [2]
                t.column("title")
                t.column("url")
            }
        }

        // Per-site choices remembered automatically (docs/plan.md, section 4b): permission
        // answers, desktop or mobile site, and the sites where blocking is off.
        migrator.registerMigration("v5.siteSettings") { db in
            try db.create(table: sitePermission) { t in
                t.column("site", .text).notNull()
                t.column("permission", .text).notNull()
                t.column("allowed", .boolean).notNull()
                t.primaryKey(["site", "permission"])
            }
            try db.create(table: siteContentMode) { t in
                t.primaryKey("site", .text)
                t.column("mode", .text).notNull()
            }
            try db.create(table: blockingAllowList) { t in
                t.primaryKey("site", .text)
            }
        }

        // Page zoom remembered per site (docs/plan.md, section 4b), set from the page menu.
        migrator.registerMigration("v6.sitePageZoom") { db in
            try db.create(table: sitePageZoom) { t in
                t.primaryKey("site", .text)
                t.column("zoom", .double).notNull()
            }
        }

        // The sites where the user turned off dark pages from the page menu.
        migrator.registerMigration("v7.darkPagesOff") { db in
            try db.create(table: darkPagesOff) { t in
                t.primaryKey("site", .text)
            }
        }

        // The sites where the user turned off cookie banner handling from the page menu.
        migrator.registerMigration("v8.cookieBannersOff") { db in
            try db.create(table: cookieBannersOff) { t in
                t.primaryKey("site", .text)
            }
        }

        // Profiles (docs/decisions.md, "Profiles, no tab groups"): the list, and each tab's,
        // closed tab's and window's profile. Every row written before belongs to Personal, the
        // fixed first profile. A profile's history and favorites live in a database of their own
        // (`ProfileDataLocation`); Personal's stay in this one.
        migrator.registerMigration("v9.profiles") { db in
            try db.create(table: profile) { t in
                t.primaryKey("id", .text)
                t.column("name", .text).notNull()
                t.column("position", .integer).notNull()
            }
            let personal = Profile.defaultID.uuidString
            for table in [tab, closedTab, tabWindow] {
                try db.alter(table: table) { t in
                    t.add(column: "profileID", .text).notNull().defaults(to: personal)
                }
            }
        }

        // The reading list (docs/research/bookmarks.md): pages saved to read later, unread until
        // opened from the list, each with its reader copy for offline reading in a table of its
        // own, so the list and the address bar never read the copies. Full-text search over title
        // and address, like history. After profiles, which shipped first on dev.
        migrator.registerMigration("v10.readingList") { db in
            try db.create(table: readingListItem) { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("url", .text).notNull().unique()
                // As `historyPlace.address`: what people type, and what the index holds.
                t.column("address", .text).notNull()
                t.column("title", .text)
                t.column("siteName", .text)
                t.column("excerpt", .text)
                t.column("addedAt", .datetime).notNull()
                t.column("readAt", .datetime)
                // The saved copy's text length, for the reading time; nil without a copy.
                t.column("copyLength", .integer)
            }
            try db.create(index: "readingListItem_on_readAt_addedAt", on: readingListItem, columns: ["readAt", "addedAt"])
            try db.create(table: readingListCopy) { t in
                t.primaryKey("itemID", .integer)
                    .references(readingListItem, onDelete: .cascade)
                // The article as JSON, LZFSE-compressed.
                t.column("data", .blob).notNull()
            }
            try db.create(virtualTable: readingListSearch, using: FTS5()) { t in
                t.synchronize(withTable: readingListItem)
                t.tokenizer = .unicode61(diacritics: .remove)
                t.prefixes = [1, 2]
                t.column("title")
                t.column("address")
            }
        }

        // Each site's own page appearance (Off, Dark, Light; docs/decisions.md, "Page
        // appearance"). The sites where dark pages was turned off move in as Off.
        migrator.registerMigration("v11.sitePageAppearance") { db in
            try db.create(table: sitePageAppearance) { t in
                t.primaryKey("site", .text)
                t.column("appearance", .text).notNull()
            }
            try db.execute(sql: "INSERT INTO \(sitePageAppearance) (site, appearance) SELECT site, 'off' FROM \(darkPagesOff)")
            try db.drop(table: darkPagesOff)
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
            try db.alter(table: tabWindow) { t in
                t.add(column: "splits", .text).notNull().defaults(to: "")
            }
            try db.alter(table: closedTab) { t in
                t.add(column: "splitID", .text)
                t.add(column: "splitSide", .integer)
            }
        }

        // The Downloads list across launches (docs/decisions.md, "Downloads list"): finished
        // downloads from regular tabs only, never private ones. The file itself is in the
        // downloads folder; a row whose file is gone is dropped when the list is read.
        migrator.registerMigration("v14.downloads") { db in
            try db.create(table: downloadEntry) { t in
                t.primaryKey("id", .text)
                // The file's name in the downloads folder.
                t.column("fileName", .text).notNull()
                t.column("sourceURL", .text)
                t.column("bytes", .integer).notNull()
                t.column("finishedAt", .datetime).notNull().indexed()
            }
        }

        // A closed split's own focused half (docs/decisions.md, "A reopened split keeps its
        // focus"): a parked split has no pane focus to go by, so reopening it brought back its left
        // half. Rows written before read false, and their split falls back to the window's focus.
        migrator.registerMigration("v15.closedSplitFocus") { db in
            try db.alter(table: closedTab) { t in
                t.add(column: "splitFocused", .boolean).notNull().defaults(to: false)
            }
        }

        // The items hidden per site with Hide Distracting Items (docs/decisions.md, "Hide
        // Distracting Items"): each site's CSS selectors, a JSON array of strings, in the order
        // they were hidden. A new table: nothing moves in.
        migrator.registerMigration("v16.siteHiddenItems") { db in
            try db.create(table: siteHiddenItems) { t in
                t.primaryKey("site", .text)
                t.column("selectors", .text).notNull()
                t.column("changed", .double).notNull()
            }
        }

        // The Privacy Report's last 30 days (docs/decisions.md, "Privacy Report"): which tracker
        // was blocked on which site on which day, nothing more (no addresses, no counts of
        // visits). Regular tabs only; written through the history writer, so Clear History
        // removes it in order with history. Existing users start with an empty report.
        migrator.registerMigration("v16.trackerBlock") { db in
            try db.create(table: trackerBlock) { t in
                // `PrivacyReportDay.number(for:)`.
                t.column("day", .integer).notNull()
                t.column("site", .text).notNull()
                t.column("tracker", .text).notNull()
                // The last time it was blocked there that day: Clear History's ranges go by it.
                t.column("lastBlockedAt", .datetime).notNull().indexed()
                t.primaryKey(["day", "site", "tracker"])
            }
        }

        // Imported history (docs/research/import.md): a visit row with a count stands for that
        // many visits in another browser; at most one such row per address. Rows written before
        // read NULL: one visit each, as always.
        migrator.registerMigration("v16.historyImport") { db in
            try db.alter(table: historyVisit) { t in
                t.add(column: "count", .integer)
            }
        }

        // iCloud sync (docs/decisions.md, "iCloud sync"): what changed since the last send, each
        // synced thing's record, history deletes every device applies, the other devices' tabs and
        // the engine's state. Triggers mark changes from every writer, only while this database
        // syncs and never for a change sync itself applies (`SyncFlags`).
        migrator.registerMigration("v16.sync") { db in
            try SyncSchema.create(in: db)
        }
    }
}
