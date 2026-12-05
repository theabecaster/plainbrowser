import BrowserCore
import Foundation
import PlainSQLite
@testable import Storage

/// What the current-schema fixture holds, written through `AppDatabase` so every value is
/// encoded as production encodes it: every table, with edge values (odd and sub-millisecond
/// times, far dates, nils, empty strings and Data, unicode and emoji, URLs with fragments, user
/// info, percent escapes and IDN).
enum FixtureContent {
    static let urls = [
        "https://www.a.example/path#frag", "https://user:pw@b.example:8443/x?y=1&z=%20",
        "https://xn--caf-dma.example/%C3%A9t%C3%A9", "http://c.example/", "https://d.example/emoji/%F0%9F%8C%9E",
    ].map { URL(string: $0)! }

    static func date(_ seconds: TimeInterval) -> Date { Date(timeIntervalSince1970: 1_709_251_200 + seconds) }

    static func write(into db: AppDatabase) async throws {
        try await db.startSyncTracking(account: "fixture-account", now: date(0))
        _ = try await db.syncDeviceID()
        // History: odd and sub-millisecond times, a far past and a far future visit, typed and link.
        var changes: [HistoryChange] = []
        for (n, url) in urls.enumerated() {
            changes.append(.visit(HistoryVisit(url: url, title: n == 0 ? "Été 🌞 «quote» 'x'" : (n == 1 ? "" : nil),
                                               visitedAt: date(Double(n) * 60 + 0.0015), kind: n.isMultiple(of: 2) ? .typed : .link)))
        }
        changes.append(.visit(HistoryVisit(url: urls[0], title: "Again", visitedAt: date(1_000.0004))))
        changes.append(.visit(HistoryVisit(url: URL(string: "https://far.example/")!, title: "Far past", visitedAt: Date(timeIntervalSince1970: -62_135_596_800 + 86_400))))
        changes.append(.visit(HistoryVisit(url: URL(string: "https://future.example/")!, title: "Far future", visitedAt: Date(timeIntervalSince1970: 253_402_300_000))))
        changes.append(.pick(input: "a", url: urls[0], at: date(2_000.9996)))
        changes.append(.trackers(["tracker.example"], site: "a.example", at: date(3_000)))
        try await db.apply(changes)
        _ = try await db.importHistory([ImportedPage(url: URL(string: "https://imported.example/")!, title: "Imported", date: date(4_000), count: 12)])
        // Favorites, the reading list (with an empty copy and a real one).
        for (n, url) in urls.prefix(3).enumerated() { try await db.addFavorite(url: url, title: n == 1 ? nil : "Fav \(n) ✦") }
        try await db.saveForLater(SavedPage(url: urls[0], title: "Read", siteName: "", excerpt: "Ex", copy: Data(#"{"a":1}"#.utf8), copyLength: 7), at: date(5_000))
        try await db.saveForLater(SavedPage(url: urls[3], title: nil, copy: Data()), at: date(5_001.0015))
        if let id = try await db.readingListItem(for: urls[3])?.id { try await db.setReadingListItemRead(id: id, at: date(5_002)) }
        // Tabs: two windows with a split, a pinned tab, a closed split batch, an archived tab and profiles.
        let id = { (n: Int) in UUID(uuidString: String(format: "00000000-0000-4000-8000-%012X", n))! }
        let work = id(0x200)
        var tabs: [TabEntry] = []
        for n in 1 ... 4 {
            let url: URL? = n == 4 ? nil : urls[n]
            let title: String = n == 2 ? "" : "Tab \(n)"
            let opener: UUID? = n == 3 ? id(1) : nil
            let profile: UUID = n == 4 ? work : Profile.defaultID
            let thumbnail: TabThumbnail? = n == 1 ? TabThumbnail(fileName: "t1.jpg", revision: 3) : nil
            let created = date(Double(n) + 0.0004), active = date(Double(n) * 10)
            tabs.append(TabEntry(id: id(n), url: url, title: title, openerID: opener, isPinned: n == 1, profileID: profile,
                                 createdAt: created, lastActiveAt: active, thumbnail: thumbnail))
        }
        let closed = ClosedTabBatch(id: id(0x400), closedAt: date(6_000.0015), tabs: [
            ClosedTab(entry: TabEntry(id: id(5), url: urls[4], title: "Closed", createdAt: date(5)), windowID: id(0x100), index: 2,
                      previousTabID: id(2), pane: 0, wasFocused: true, splitID: id(0x301), splitSide: 0, splitFocused: true),
        ])
        db.tabSession.enqueue(.session(TabSession(
            windows: [
                WindowSession(id: id(0x100), tabIDs: [id(1), id(2), id(3)], panes: [id(2), id(3)], focusedPane: 1,
                              splits: [TabSplit(id: id(0x300), tabs: [id(2), id(3)], focused: 1)]),
                WindowSession(id: id(0x101), tabIDs: [id(4)], panes: [nil], focusedPane: 0, profileID: work),
            ],
            tabs: tabs, recentlyClosed: [closed],
            profiles: [Profile(id: Profile.defaultID, name: "Personal"), Profile(id: work, name: "Wörk 💼")])))
        db.tabSession.enqueue(.archive([TabEntry(id: id(6), url: urls[2], title: "Archived recipes", createdAt: date(6))], at: date(7_000)))
        await db.tabSession.flush()
        // Per-site choices, downloads, favicons (one with empty data), settings.
        try await db.setSitePermissions(true, ["camera", "microphone"], forSite: "a.example")
        try await db.setSiteContentMode("desktop", forSite: "a.example")
        try await db.setSitePageZoom(1.0 / 3.0, forSite: "a.example")
        try await db.saveBlockingAllowList(["blocked.example"])
        try await db.setPageAppearance(.dark, forSite: "a.example")
        try await db.setCookieBannersOff(true, forSite: "a.example")
        try await db.setSiteHiddenItems(["div.ad", "#x > \"y\""], forSite: "a.example", changed: 1_709_251_200.123)
        try await db.saveDownload(DownloadEntry(id: id(0x500), fileName: "ünï.pdf", sourceURL: urls[1], bytes: Int64.max, finishedAt: date(8_000.0015)))
        try await db.saveDownload(DownloadEntry(id: id(0x501), fileName: "", sourceURL: nil, bytes: 0, finishedAt: date(8_001)))
        try await db.saveFavicon(Favicon(host: "WWW.A.example", data: Data([0x89, 0x50, 0x00]), updatedAt: date(9_000)))
        try await db.saveFavicon(Favicon(host: "empty.example", data: Data(), updatedAt: date(9_001)))
        var settings = BrowserSettings.defaults
        settings.searchEngine = try SearchEngine.custom(name: "Mine", template: "https://s.example/?q=%s")
        settings.pageAppearance = .light
        try await db.saveSettings(settings)
        // Sync: a record with system fields, a remote history delete, another device, state.
        _ = try await db.syncRecordName(for: SyncEntity(.favorite, urls[0].absoluteString), proposed: "rec-fav")
        try await db.saveSyncSystemFields(Data([0xCA, 0xFE, 0x00]), recordName: "rec-fav", hash: "h", modifiedAt: date(10_000))
        try await db.applySyncRecord(recordName: "rec-clear", payload: .historyClear(SyncedHistoryClear(
            id: "clear-1", url: urls[4], from: date(0), to: date(100))), modifiedAt: date(100), systemFields: nil, now: date(20_000))
        try await db.saveOtherDevice(OtherDevice(id: "dev", name: "iPad", kind: .pad, updatedAt: date(11_000), tabs: [
            DeviceTab(url: urls[0], title: nil, profileID: work, lastActiveAt: date(11_000.0015)),
        ]))
        try await db.setSyncState("engine", Data())
        await db.historyRecorder.flush()
    }

    /// `count` history pages with a visit each, in raw SQL (v1 to v11 columns), for v12's
    /// background branch. Short rows keep the file small.
    static func seedPlaces(_ count: Int, in db: Database) throws {
        let visit = try db.makeStatement(sql: "INSERT INTO historyVisit (url, title, visitedAt, kind) VALUES (?, ?, ?, 0)")
        let place = try db.makeStatement(sql: """
            INSERT INTO historyPlace (url, address, title, visitCount, lastVisitedAt, frecency) VALUES (?, ?, ?, 1, ?, ?)
            """)
        for n in 0 ..< count {
            let url = "https://p\(n).ex/", visited = date(Double(n))
            try visit.execute(arguments: [url, "P\(n)", visited])
            try place.execute(arguments: [url, "p\(n).ex", "P\(n)", visited, Frecency.adding(visitAt: visited, to: nil)])
        }
    }
}
