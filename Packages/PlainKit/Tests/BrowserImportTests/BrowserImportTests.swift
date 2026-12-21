@testable import BrowserImport
import BrowserCore
import Compression
import Foundation
import Storage
import Testing

/// Synthetic exports (no real browsing data): Safari's zip, Chrome and Firefox bookmark files,
/// Takeout history, damaged and huge input.
@Suite struct BrowserImportTests {
    let now = Date()
    private func micros(daysAgo: Double) -> Int64 { Int64((now.timeIntervalSince1970 - daysAgo * 86_400) * 1_000_000) }

    // MARK: Fixtures

    static let safariBookmarks = """
        <!DOCTYPE NETSCAPE-Bookmark-file-1>
        <HTML>
        <META HTTP-EQUIV="Content-Type" CONTENT="text/html; charset=UTF-8">
        <Title>Bookmarks</Title>
        <H1>Bookmarks</H1>
        <DT><H3 FOLDED>Bookmarks Menu</H3>
        <DL><p>
            <DT><A HREF="https://menu.example/">Menu &amp; More</A>
            <DT><H3 FOLDED>Recipes</H3>
            <DL><p>
                <DT><A HREF="https://soup.example/tomato?x=1&amp;y=2" ADD_DATE="1767225600">Tomato Soup</A>
                <DT><A HREF="javascript:alert(1)">A bookmarklet</A>
            </DL><p>
        </DL><p>
        <DT><H3 PERSONAL_TOOLBAR_FOLDER="true">Favorites</H3>
        <DL><p>
            <DT><A HREF="https://bar.example/">Bar <b>One</b></A>
        </DL><p>
        <DT><H3 id="com.apple.ReadingList">Reading List</H3>
        <DL><p>
            <DT><A HREF="https://read.example/long">A Long Read</A>
            <DT><A HREF="https://read.example/later">Later</A>
        </DL><p>
        </HTML>
        """

    static let chromeBookmarks = """
        <!DOCTYPE NETSCAPE-Bookmark-file-1>
        <!-- This is an automatically generated file. -->
        <META HTTP-EQUIV="Content-Type" CONTENT="text/html; charset=UTF-8">
        <TITLE>Bookmarks</TITLE>
        <H1>Bookmarks</H1>
        <DL><p>
            <DT><H3 ADD_DATE="1700000000" LAST_MODIFIED="1700000001" PERSONAL_TOOLBAR_FOLDER="true">Bookmarks bar</H3>
            <DL><p>
                <DT><A HREF="https://docs.example/" ADD_DATE="1700000002" ICON="data:image/png;base64,AAAA">Docs</A>
                <DT><A HREF="chrome://settings">Settings</A>
            </DL><p>
            <DT><H3 ADD_DATE="1700000000">Other bookmarks</H3>
            <DL><p>
                <DT><A HREF='https://single.example/'>Single &#39;quoted&#39; &#x2014; dash</A>
            </DL><p>
        </DL><p>
        """

    private func safariHistory(_ entries: [[String: Any]]) throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "metadata": ["browser_name": "Safari", "browser_version": "27.2", "data_type": "history",
                         "export_time_usec": micros(daysAgo: 0), "schema_version": 1],
            "history": entries,
        ])
    }

    private var historyEntries: [[String: Any]] {
        [
            ["url": "https://maps.example/", "time_usec": micros(daysAgo: 1), "visits_count": 1,
             "destination_url": "https://www.maps.example/", "destination_time_usec": micros(daysAgo: 1) + 10],
            ["url": "https://www.maps.example/", "title": "Maps", "time_usec": micros(daysAgo: 1) + 10, "visits_count": 6,
             "source_url": "https://maps.example/", "source_time_usec": micros(daysAgo: 1)],
            ["url": "https://broken.example/", "time_usec": micros(daysAgo: 2), "visits_count": 1, "latest_visit_was_load_failure": true],
            ["url": "https://old.example/", "title": "Old", "time_usec": micros(daysAgo: 400), "visits_count": 3],
            ["url": "https://news.example/", "title": "News", "time_usec": micros(daysAgo: 3), "visits_count": 20],
        ]
    }

    private func safariZip(profiles: [String] = ["History"]) throws -> Data {
        var files: [(String, Data, Bool)] = [
            ("Safari Export/Bookmarks.html", Data(Self.safariBookmarks.utf8), true),
            ("Safari Export/Passwords.csv", Data("Title,URL,Username,Password\n".utf8), false),
            ("Safari Export/PaymentCards.json", Data(#"{"metadata":{"data_type":"payment_cards"},"payment_cards":[]}"#.utf8), true),
            ("__MACOSX/._Bookmarks.html", Data("junk".utf8), false),
        ]
        for (index, name) in profiles.enumerated() {
            var entries = historyEntries
            if index > 0 { entries = [["url": "https://work.example/", "title": "Work", "time_usec": micros(daysAgo: 1), "visits_count": 2]] }
            files.append(("Safari Export/\(name).json", try safariHistory(entries), index % 2 == 0))
        }
        return ZipBuilder.zip(files)
    }

    private func write(_ data: Data, name: String) throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: "PlainImportTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: name)
        try data.write(to: file)
        return file
    }

    // MARK: Reading

    @Test func safariZipGivesFavoritesReadingListAndHistory() async throws {
        let file = try write(try safariZip(), name: "Safari Export.zip")
        let contents = try await ImportReader.read([file], now: now)
        // The toolbar first, then the rest in file order; the bookmarklet left out.
        #expect(contents.favorites.map(\.title) == ["Bar One", "Menu & More", "Tomato Soup"])
        #expect(contents.favorites[2].url.absoluteString == "https://soup.example/tomato?x=1&y=2")
        #expect(contents.readingList.map(\.title) == ["A Long Read", "Later"])
        #expect(contents.readingList[0].addedAt > contents.readingList[1].addedAt, "file order kept")
        #expect(contents.historySources.count == 1)
        #expect(contents.historySources[0].name == nil)
        let pages = contents.history(contents.defaultHistorySource(profileName: "Personal"))
        // Redirect hops, failed-only visits and pages past a year are left out; newest first.
        #expect(pages.map(\.url.absoluteString) == ["https://www.maps.example/", "https://news.example/"])
        #expect(pages.map(\.count) == [6, 20])
    }

    @Test func safariProfilesAreNamedFromTheirFiles() async throws {
        let file = try write(try safariZip(profiles: ["History", "History - Work"]), name: "export.zip")
        let contents = try await ImportReader.read([file], now: now)
        #expect(contents.historySources.map(\.name) == [nil, "Work"])
        #expect(contents.defaultHistorySource(profileName: "work") == 1, "the window's profile's namesake")
        #expect(contents.defaultHistorySource(profileName: "Personal") == 0, "else the default profile")
        #expect(contents.history(1).map { $0.url.host() } == ["work.example"])
    }

    @Test func chromeAndFirefoxBookmarkFiles() async throws {
        let chrome = try write(Data(Self.chromeBookmarks.utf8), name: "bookmarks_12_3_26.html")
        let contents = try await ImportReader.read([chrome], now: now)
        #expect(contents.favorites.map(\.title) == ["Docs", "Single 'quoted' \u{2014} dash"])
        #expect(contents.readingList.isEmpty)
        // Firefox: the toolbar folder is named, the menu folder is the root's.
        let firefox = """
            <!DOCTYPE NETSCAPE-Bookmark-file-1>
            <TITLE>Bookmarks</TITLE><H1>Bookmarks Menu</H1>
            <DL><p>
            <DT><A HREF="https://menu.example/a" ADD_DATE="1700000000" LAST_MODIFIED="1700000000">A</A>
            <DT><H3 ADD_DATE="1700000000" PERSONAL_TOOLBAR_FOLDER="true">Bookmarks Toolbar</H3>
            <DL><p><DT><A HREF="https://tool.example/">Tool</A></DL><p>
            <DT><A HREF="place:sort=8&maxResults=10">Recent Tags</A>
            </DL>
            """
        let fox = try await ImportReader.read([try write(Data(firefox.utf8), name: "bookmarks.html")], now: now)
        #expect(fox.favorites.map(\.title) == ["Tool", "A"])
    }

    @Test func takeoutHistoryKeepsEachVisit() async throws {
        let takeout: [String: Any] = ["Browser History": [
            ["title": "Docs", "url": "https://docs.example/", "time_usec": micros(daysAgo: 1), "page_transition": "LINK"],
            ["title": "Docs", "url": "https://docs.example/", "time_usec": micros(daysAgo: 2), "page_transition": "TYPED"],
            ["title": "Ancient", "url": "https://old.example/", "time_usec": micros(daysAgo: 500)],
            ["title": "Ext", "url": "chrome-extension://abc/page.html", "time_usec": micros(daysAgo: 1)],
        ]]
        let file = try write(try JSONSerialization.data(withJSONObject: takeout), name: "BrowserHistory.json")
        let contents = try await ImportReader.read([file], now: now)
        let pages = contents.history(contents.defaultHistorySource(profileName: nil))
        #expect(pages.count == 2)
        #expect(pages.allSatisfy { $0.count == nil })
    }

    @Test func severalFilesPickedTogether() async throws {
        let bookmarks = try write(Data(Self.chromeBookmarks.utf8), name: "Bookmarks.html")
        let history = try write(try safariHistory(historyEntries), name: "History.json")
        let contents = try await ImportReader.read([bookmarks, history], now: now)
        #expect(contents.favorites.count == 2)
        #expect(contents.historySources.count == 1)
    }

    @Test func damagedAndEmptyInputSaySo() async throws {
        let notAFile = try write(Data("hello there".utf8), name: "notes.txt")
        await #expect(throws: ImportFailure.unreadable) { try await ImportReader.read([notAFile], now: now) }

        var zip = try safariZip()
        zip[zip.count - 6] ^= 0xFF  // the central directory's offset
        await #expect(throws: ImportFailure.unreadable) { try await ImportReader.read([try write(zip, name: "a.zip")], now: now) }

        let truncated = try safariZip().prefix(200)
        await #expect(throws: ImportFailure.unreadable) {
            try await ImportReader.read([try write(Data(truncated), name: "b.zip")], now: now)
        }

        let passwordsOnly = ZipBuilder.zip([("Passwords.csv", Data("Title,URL\n".utf8), true)])
        await #expect(throws: ImportFailure.nothingToImport) {
            try await ImportReader.read([try write(passwordsOnly, name: "c.zip")], now: now)
        }

        let html = try write(Data("<!DOCTYPE NETSCAPE-Bookmark-file-1><DL><DT><A HREF=\"javascript:x\">x</A></DL>".utf8), name: "d.html")
        await #expect(throws: ImportFailure.nothingToImport) { try await ImportReader.read([html], now: now) }

        let brokenJSON = try write(Data(#"{"metadata":{"data_type":"history"},"history":[{"url":"#.utf8), name: "e.json")
        await #expect(throws: ImportFailure.unreadable) { try await ImportReader.read([brokenJSON], now: now) }
    }

    @Test func zipChecksTheCRCAndRefusesEncryptedEntries() throws {
        let body = Data("<!DOCTYPE NETSCAPE-Bookmark-file-1><DL><DT><A HREF=\"https://a.example/\">A</A></DL>".utf8)
        let good = ZipBuilder.zip([("Bookmarks.html", body, true)])
        let reader = try ZipReader(good)
        #expect(try reader.contents(of: reader.entries[0], limit: 1_000) == body)
        #expect(throws: ZipReader.Failure.tooLarge) { try reader.contents(of: reader.entries[0], limit: 10) }

        let badCRC = ZipBuilder.zip([("Bookmarks.html", body, false)], crc: { _ in 0x1234 })
        let crcReader = try ZipReader(badCRC)
        #expect(throws: ZipReader.Failure.unreadable) { try crcReader.contents(of: crcReader.entries[0], limit: 1_000) }

        let encrypted = ZipBuilder.zip([("Bookmarks.html", body, false)], flags: 0x1)
        let encryptedReader = try ZipReader(encrypted)
        #expect(throws: ZipReader.Failure.unreadable) { try encryptedReader.contents(of: encryptedReader.entries[0], limit: 1_000) }
    }

    @Test func zip64SizesAreRead() throws {
        let body = Data("<DL><DT><A HREF=\"https://z.example/\">Z</A></DL>".utf8)
        let zip = ZipBuilder.zip([("Bookmarks.html", body, false)], zip64: true)
        let reader = try ZipReader(zip)
        #expect(reader.entries.count == 1)
        #expect(try reader.contents(of: reader.entries[0], limit: 1_000) == body)
    }

    @Test func crc32MatchesStandardVectorsAndSlices() {
        #expect(CRC32.checksum(Data()) == 0)
        #expect(CRC32.checksum(Data("123456789".utf8)) == 0xCBF4_3926)
        let padded = Data("xx123456789yy".utf8)
        #expect(CRC32.checksum(padded[2..<11]) == 0xCBF4_3926)
    }

    @Test func netscapeBookmarksSkipsLargeIconsAndHandlesAttributeShapes() throws {
        let bigIcon = String(repeating: "ABCD1234", count: 1_024)
        let html = """
            <!DOCTYPE NETSCAPE-Bookmark-file-1>
            <DL><p>
                <DT><H3 FOLDED PERSONAL_TOOLBAR_FOLDER="TRUE">Bar</H3>
                <DL><p>
                    <DT><A ICON="data:image/png;base64,\(bigIcon)" HREF="https://icon.example/?a=1&amp;b=2" ADD_DATE="1700000002">With Icon</A>
                    <DT><A HREF=https://unquoted.example/ ADD_DATE=1700000005>Unquoted</A>
                </DL><p>
                <DT><H3 id="com.apple.ReadingList">Reading</H3>
                <DL><p>
                    <DT><A href='https://read.example/item' icon='data:image/png;base64,\(bigIcon)'>Read Me</A>
                </DL><p>
            </DL>
            """
        let padded = Data(("xxxx" + html + "yyyy").utf8)
        let slice = padded[4..<(padded.count - 4)]
        let parsed = try NetscapeBookmarks(slice)
        #expect(parsed.links.count == 3)
        #expect(parsed.links[0].url.absoluteString == "https://icon.example/?a=1&b=2")
        #expect(parsed.links[0].title == "With Icon")
        #expect(parsed.links[0].added == Date(timeIntervalSince1970: 1_700_000_002))
        #expect(parsed.links[0].inToolbar && !parsed.links[0].inReadingList)
        #expect(parsed.links[1].url.absoluteString == "https://unquoted.example/")
        #expect(parsed.links[1].added == Date(timeIntervalSince1970: 1_700_000_005))
        #expect(parsed.links[1].inToolbar)
        #expect(parsed.links[2].url.absoluteString == "https://read.example/item")
        #expect(parsed.links[2].title == "Read Me")
        #expect(!parsed.links[2].inToolbar && parsed.links[2].inReadingList)
    }

    @Test func netscapeBookmarksPreservesUnicodeWhitespaceInAttributes() throws {
        let nbsp = "\u{00A0}"
        let html = """
            <!DOCTYPE NETSCAPE-Bookmark-file-1>
            <DL><p>
                <DT><A HREF\(nbsp)="https://example.com/">NBSP Before Equals</A>
                <DT><A ICON="data:image/png;base64,AAAA" HREF=\(nbsp)"https://after.example/">NBSP After Equals</A>
                <DT><A \(nbsp)HREF=https://unquoted.example/\(nbsp)ADD_DATE=1700000009>NBSP Unquoted</A>
                <DT><A TITLE="caf\u{00E9}" HREF="https://quoted.example/">Quoted UTF-8</A>
            </DL>
            """
        let parsed = try NetscapeBookmarks(Data(html.utf8))
        #expect(parsed.links.count == 4)
        #expect(parsed.links[0].url.absoluteString == "https://example.com/")
        #expect(parsed.links[0].title == "NBSP Before Equals")
        #expect(parsed.links[1].url.absoluteString == "https://after.example/")
        #expect(parsed.links[2].url.absoluteString == "https://unquoted.example/")
        #expect(parsed.links[2].added == Date(timeIntervalSince1970: 1_700_000_009))
        #expect(parsed.links[3].url.absoluteString == "https://quoted.example/")
    }

    /// Bug audit W18: a `>` inside a quoted attribute ended the tag early, so the link was lost.
    @Test func netscapeBookmarksKeepsLinkWhoseQuotedAttributeHoldsGreaterThan() throws {
        let html = """
            <!DOCTYPE NETSCAPE-Bookmark-file-1>
            <DL><p>
                <DT><H3 TITLE="a > b" PERSONAL_TOOLBAR_FOLDER="true">Toolbar</H3>
                <DL><p>
                    <DT><A TAGS="x>y" HREF="https://quoted.example/" ADD_DATE="1700000003">Quoted</A>
                    <DT><A DESCRIPTION='it > that' HREF='https://single.example/'>Single</A>
                    <DT><A HREF="https://after.example/">After</A>
                </DL><p>
            </DL>
            """
        let parsed = try NetscapeBookmarks(Data(html.utf8))
        #expect(parsed.links.map(\.url.absoluteString) == [
            "https://quoted.example/", "https://single.example/", "https://after.example/",
        ])
        #expect(parsed.links.allSatisfy { $0.inToolbar })
        #expect(parsed.links[0].title == "Quoted")
        #expect(parsed.links[0].added == Date(timeIntervalSince1970: 1_700_000_003))

        // A quote that never closes in its tag does not take the next bookmark with it.
        let broken = """
            <DL><p>
                <DT><A TITLE="broken>Bad</A>
                <DT><A HREF="https://good.example/">Good</A>
            </DL>
            """
        let kept = try NetscapeBookmarks(Data(broken.utf8))
        #expect(kept.links.last?.url.absoluteString == "https://good.example/")
    }

    @Test func netscapeBookmarksUsesLastValueForDuplicateAttributes() throws {
        let html = """
            <!DOCTYPE NETSCAPE-Bookmark-file-1>
            <DL><p>
                <DT><H3 ID="com.apple.ReadingList" id="ordinary">Overwritten Reading List</H3>
                <DL><p>
                    <DT><A HREF="https://not-reading.example/">Not Reading List</A>
                </DL><p>
                <DT><H3 id="ordinary" ID="com.apple.&#82;eadingList">Entity Reading List</H3>
                <DL><p>
                    <DT><A HREF="https://reading.example/">Is Reading List</A>
                </DL><p>
                <DT><H3 ID="com.apple.ReadingList" DATA-ALT="com.apple.ReadingList" id="ordinary">Still Reading List</H3>
                <DL><p>
                    <DT><A HREF="https://still-reading.example/">Still Reading</A>
                </DL><p>
                <DT><H3 PERSONAL_TOOLBAR_FOLDER="true" personal_toolbar_folder="false">Not Toolbar</H3>
                <DL><p>
                    <DT><A HREF="https://not-toolbar.example/">Plain Folder</A>
                </DL><p>
                <DT><H3 PERSONAL_TOOLBAR_FOLDER="false" personal_toolbar_folder="&#116;rue">Entity Toolbar</H3>
                <DL><p>
                    <DT><A HREF="https://first.example/" href="https://second.example/" ADD_DATE="1700000001" add_date="1700000002">Duplicate Link</A>
                    <DT><A HREF="https://dropped.example/" href>Cleared Link</A>
                </DL><p>
            </DL>
            """
        let parsed = try NetscapeBookmarks(Data(html.utf8))
        #expect(parsed.links.count == 5)
        #expect(parsed.links[0].url.absoluteString == "https://not-reading.example/")
        #expect(!parsed.links[0].inReadingList && !parsed.links[0].inToolbar)
        #expect(parsed.links[1].url.absoluteString == "https://reading.example/")
        #expect(parsed.links[1].inReadingList && !parsed.links[1].inToolbar)
        #expect(parsed.links[2].url.absoluteString == "https://still-reading.example/")
        #expect(parsed.links[2].inReadingList)
        #expect(parsed.links[3].url.absoluteString == "https://not-toolbar.example/")
        #expect(!parsed.links[3].inToolbar)
        #expect(parsed.links[4].url.absoluteString == "https://second.example/")
        #expect(parsed.links[4].added == Date(timeIntervalSince1970: 1_700_000_002))
        #expect(parsed.links[4].inToolbar && !parsed.links[4].inReadingList)
    }

    @Test func aHugeExportReadsQuickly() async throws {
        let entries: [[String: Any]] = (0..<50_000).map {
            ["url": "https://site\($0 % 5_000).example/page/\($0)", "title": "Page \($0)",
             "time_usec": micros(daysAgo: Double($0 % 300)), "visits_count": 1 + $0 % 7]
        }
        let zip = ZipBuilder.zip([("History.json", try safariHistory(entries), true)])
        let file = try write(zip, name: "big.zip")
        let clock = ContinuousClock()
        var contents = ImportContents()
        let elapsed = try await clock.measure { contents = try await ImportReader.read([file], now: now) }
        #expect(contents.historySources.first?.pages.count == 50_000)
        #expect(elapsed < .seconds(10), "\(elapsed)")
    }

    // MARK: Writing

    @Test func importingASafariExportMergesAndReportsWhatItAdded() async throws {
        let database = try AppDatabase.inMemory()
        try await database.addFavorite(url: URL(string: "https://bar.example/")!, title: "Mine")
        let file = try write(try safariZip(), name: "Safari Export.zip")
        let contents = try await ImportReader.read([file], now: now)
        let source = contents.defaultHistorySource(profileName: nil)
        let result = try await BrowserImporter.run(contents, historySource: source, into: database)
        #expect(result.favorites == 2)
        #expect(result.readingList == 2)
        #expect(result.historyPages == 2)
        #expect(result.offered == 7)
        #expect(!result.stopped)
        #expect(try await database.favorites().map(\.title) == ["Mine", "Menu & More", "Tomato Soup"])
        let again = try await BrowserImporter.run(contents, historySource: source, into: database)
        #expect(again.added == 0, "the same export twice adds nothing")
    }

    @Test func cancellingAnImportReportsItStopped() async throws {
        let database = try AppDatabase.inMemory()
        let pages = (0..<(FixedChoices.importBatchSize * 3)).map {
            ImportedPage(url: URL(string: "https://p\($0).example/")!, title: nil, date: now, count: 1)
        }
        let contents = ImportContents(historySources: [HistorySource(id: 0, name: nil, pages: pages)])
        let task = Task { try await BrowserImporter.run(contents, historySource: 0, into: database) }
        task.cancel()
        let result = try await task.value
        #expect(result.stopped)
    }
}

/// Builds zips for the tests: stored or deflated entries, optional ZIP64 records.
enum ZipBuilder {
    static func zip(
        _ files: [(name: String, data: Data, deflate: Bool)], flags: UInt16 = 0, zip64: Bool = false,
        crc: (Data) -> UInt32 = CRC32.checksum
    ) -> Data {
        var out = Data()
        var directory = Data()
        for file in files {
            let packed = file.deflate ? deflate(file.data) : file.data
            let method: UInt16 = file.deflate ? 8 : 0
            let name = Data(file.name.utf8)
            let offset = out.count
            let checksum = crc(file.data)
            out.le32(0x0403_4B50); out.le16(20); out.le16(flags); out.le16(method); out.le16(0); out.le16(0)
            out.le32(checksum); out.le32(UInt32(packed.count)); out.le32(UInt32(file.data.count))
            out.le16(UInt16(name.count)); out.le16(0); out.append(name); out.append(packed)

            var extra = Data()
            if zip64 {
                extra.le16(0x0001); extra.le16(24)
                extra.le64(UInt64(file.data.count)); extra.le64(UInt64(packed.count)); extra.le64(UInt64(offset))
            }
            directory.le32(0x0201_4B50); directory.le16(45); directory.le16(45); directory.le16(flags); directory.le16(method)
            directory.le16(0); directory.le16(0); directory.le32(checksum)
            directory.le32(zip64 ? 0xFFFF_FFFF : UInt32(packed.count)); directory.le32(zip64 ? 0xFFFF_FFFF : UInt32(file.data.count))
            directory.le16(UInt16(name.count)); directory.le16(UInt16(extra.count)); directory.le16(0)
            directory.le16(0); directory.le16(0); directory.le32(0)
            directory.le32(zip64 ? 0xFFFF_FFFF : UInt32(offset))
            directory.append(name); directory.append(extra)
        }
        let directoryOffset = out.count
        out.append(directory)
        if zip64 {
            let record = out.count
            out.le32(0x0606_4B50); out.le64(44); out.le16(45); out.le16(45); out.le32(0); out.le32(0)
            out.le64(UInt64(files.count)); out.le64(UInt64(files.count))
            out.le64(UInt64(directory.count)); out.le64(UInt64(directoryOffset))
            out.le32(0x0706_4B50); out.le32(0); out.le64(UInt64(record)); out.le32(1)
        }
        out.le32(0x0605_4B50); out.le16(0); out.le16(0)
        out.le16(zip64 ? 0xFFFF : UInt16(files.count)); out.le16(zip64 ? 0xFFFF : UInt16(files.count))
        out.le32(UInt32(directory.count)); out.le32(zip64 ? 0xFFFF_FFFF : UInt32(directoryOffset)); out.le16(0)
        return out
    }

    static func deflate(_ data: Data) -> Data {
        let capacity = data.count + 1_024
        var output = Data(count: capacity)
        let written = output.withUnsafeMutableBytes { (destination: UnsafeMutableRawBufferPointer) in
            data.withUnsafeBytes { (source: UnsafeRawBufferPointer) in
                compression_encode_buffer(
                    destination.bindMemory(to: UInt8.self).baseAddress!, capacity,
                    source.bindMemory(to: UInt8.self).baseAddress!, data.count, nil, COMPRESSION_ZLIB
                )
            }
        }
        return output.prefix(written)
    }
}

extension Data {
    mutating func le16(_ value: UInt16) { append(UInt8(value & 0xFF)); append(UInt8(value >> 8)) }
    mutating func le32(_ value: UInt32) { le16(UInt16(value & 0xFFFF)); le16(UInt16(value >> 16)) }
    mutating func le64(_ value: UInt64) { le32(UInt32(value & 0xFFFF_FFFF)); le32(UInt32(value >> 32)) }
}
