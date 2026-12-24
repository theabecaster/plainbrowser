import BrowserCore
import Foundation
import Storage

/// Why a file could not be imported, in the words the import screen shows.
public enum ImportFailure: Error, Sendable, Equatable {
    /// Not a file Plain understands, or a damaged one.
    case unreadable
    /// Over Plain's size limits (`FixedChoices.importMaxEntryBytes`, `importMaxTotalBytes`).
    case tooLarge
    /// Read, but with nothing Plain imports in it (passwords only, an empty export).
    case nothingToImport
}

extension ImportFailure {
    /// `ZipReader` (BrowserCore, shared with Wallet bundles) throws its own failures.
    nonisolated static func mapping<T>(_ body: () throws -> T) throws -> T {
        do {
            return try body()
        } catch let failure as ZipReader.Failure {
            throw failure == .tooLarge ? ImportFailure.tooLarge : ImportFailure.unreadable
        }
    }
}

/// One browser profile's history in the files picked: Safari exports one file per profile.
public struct HistorySource: Sendable, Equatable, Identifiable {
    public var id: Int
    /// The other browser's profile, from the file's name; nil for its default profile (or a file
    /// with no name to go by).
    public var name: String?
    public var pages: [ImportedPage]

    public init(id: Int, name: String?, pages: [ImportedPage]) {
        self.id = id
        self.name = name
        self.pages = pages
    }
}

/// What the picked files hold, ready to import: the summary's counts come from here.
public struct ImportContents: Sendable, Equatable {
    public var favorites: [ImportedFavorite] = []
    public var readingList: [ImportedReadingItem] = []
    /// One per history file; the person picks one when there are several (`HistorySource`).
    public var historySources: [HistorySource] = []

    public init(favorites: [ImportedFavorite] = [], readingList: [ImportedReadingItem] = [], historySources: [HistorySource] = []) {
        self.favorites = favorites
        self.readingList = readingList
        self.historySources = historySources
    }

    public var isEmpty: Bool {
        favorites.isEmpty && readingList.isEmpty && historySources.allSatisfy(\.pages.isEmpty)
    }

    /// The history to import when nobody picks: the file of the profile named like Plain's
    /// window profile, else the other browser's default profile, else the first.
    public func defaultHistorySource(profileName: String?) -> HistorySource.ID? {
        guard !historySources.isEmpty else { return nil }
        if let profileName,
           let named = historySources.first(where: { $0.name?.localizedCaseInsensitiveCompare(profileName) == .orderedSame }) {
            return named.id
        }
        return (historySources.first { $0.name == nil } ?? historySources[0]).id
    }

    public func history(_ source: HistorySource.ID?) -> [ImportedPage] {
        historySources.first { $0.id == source }?.pages ?? []
    }

    /// Adds `other`'s items after this one's (several files picked at once).
    mutating func merge(_ other: ImportContents) {
        favorites += other.favorites
        readingList += other.readingList
        for source in other.historySources {
            historySources.append(HistorySource(id: historySources.count, name: source.name, pages: source.pages))
        }
    }
}

/// What an import added; the rest of each kind was already there.
public struct ImportResult: Sendable, Equatable {
    public var favorites = 0
    public var historyPages = 0
    public var readingList = 0
    /// Items in the file of each kind, for "were already in Plain".
    public var offered = 0
    /// Stopped early: Cancel, or history deleted meanwhile (`historyCleared`).
    public var stopped = false
    public var historyCleared = false
    /// New favorites past `FixedChoices.importMaxFavorites`, left out.
    public var overLimit = 0

    public init() {}

    public var added: Int { favorites + historyPages + readingList }
}

/// Builds `ImportContents` from items arriving one by one (the system's import stream, which
/// delivers another browser's data as objects rather than files), with the same rules as the
/// files: web pages only, a year of history, titles cleaned, a record cap.
public nonisolated struct ImportCollector: Sendable {
    private var favorites: [ImportedFavorite] = []
    private var readingList: [ImportedReadingItem] = []
    private var pages: [String: ImportedPage] = [:]
    private var records = 0
    private let now: Date

    public init(now: Date = Date()) {
        self.now = now
    }

    /// Whether another record fits (`FixedChoices.importMaxRecords`).
    public var isFull: Bool { records >= FixedChoices.importMaxRecords }

    /// A bookmark; folders are passed as nil and dropped (Plain's favorites are flat).
    public mutating func addBookmark(url: URL?, title: String?) {
        records += 1
        guard let url = url.flatMap({ ImportURL.page($0.absoluteString) }) else { return }
        favorites.append(ImportedFavorite(url: url, title: ImportText.title(title)))
    }

    /// A reading list page; one the other browser opened comes in read.
    public mutating func addReadingItem(url: URL, title: String?, lastVisit: Date?) {
        records += 1
        guard let url = ImportURL.page(url.absoluteString) else { return }
        let added = now.addingTimeInterval(-Double(readingList.count) / 1_000)
        readingList.append(ImportedReadingItem(url: url, title: ImportText.title(title), addedAt: added, readAt: lastVisit))
    }

    /// A history page with its latest visit and count. Redirect hops (`redirectsOnward`) and
    /// pages whose only visit failed are left out, as in Safari's file.
    public mutating func addVisit(url: URL, title: String?, date: Date, count: Int, loaded: Bool, redirectsOnward: Bool) {
        records += 1
        guard !redirectsOnward, loaded || count > 1, let url = ImportURL.page(url.absoluteString),
              date >= now.addingTimeInterval(-FixedChoices.historyMaxAge)
        else { return }
        let key = url.absoluteString
        if let kept = pages[key], kept.date >= date { return }
        pages[key] = ImportedPage(
            url: url, title: ImportText.title(title), date: date, count: min(max(1, count), FixedChoices.importMaxVisitCount)
        )
    }

    public func contents() -> ImportContents {
        let history = Array(pages.values.sorted { $0.date > $1.date }.prefix(FixedChoices.historyMaxPlaces))
        return ImportContents(
            favorites: favorites, readingList: readingList,
            historySources: history.isEmpty ? [] : [HistorySource(id: 0, name: nil, pages: history)]
        )
    }
}

#if DEBUG
/// UI tests' stand-in for a picked file (`-PlainImportFixture`): a synthetic Safari-style
/// bookmarks file and history file, never anyone's real data.
public nonisolated enum ImportFixture {
    /// One moment per launch, so picking the fixture twice is the same export twice.
    public static let exported = Date()

    /// Writes the files into a fresh temporary folder and returns them.
    public static func write(now: Date = exported) throws -> [URL] {
        let folder = FileManager.default.temporaryDirectory.appending(path: "PlainImportFixture-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let bookmarks = """
            <!DOCTYPE NETSCAPE-Bookmark-file-1>
            <TITLE>Bookmarks</TITLE><H1>Bookmarks</H1>
            <DT><H3 PERSONAL_TOOLBAR_FOLDER="true">Favorites</H3>
            <DL><p>
                <DT><A HREF="https://tides.example/">Tide Tables</A>
                <DT><A HREF="https://harbor.example/">Harbor Notes</A>
            </DL><p>
            <DT><H3 id="com.apple.ReadingList">Reading List</H3>
            <DL><p>
                <DT><A HREF="https://longread.example/kelp">Kelp Forests, Slowly</A>
            </DL><p>
            """
        let micros = Int64(now.timeIntervalSince1970 * 1_000_000)
        let history: [String: Any] = [
            "metadata": ["browser_name": "Safari", "browser_version": "27.2", "data_type": "history",
                         "export_time_usec": micros, "schema_version": 1],
            "history": [
                ["url": "https://lighthouse.example/", "title": "Lighthouse Keepers", "time_usec": micros - 86_400_000_000, "visits_count": 9],
                ["url": "https://ferry.example/times", "title": "Ferry Times", "time_usec": micros - 2 * 86_400_000_000, "visits_count": 2],
                ["url": "https://dunes.example/", "title": "Dune Walks", "time_usec": micros - 3 * 86_400_000_000, "visits_count": 1],
            ],
        ]
        let bookmarksFile = folder.appending(path: "Bookmarks.html")
        let historyFile = folder.appending(path: "History.json")
        try Data(bookmarks.utf8).write(to: bookmarksFile)
        try JSONSerialization.data(withJSONObject: history).write(to: historyFile)
        return [bookmarksFile, historyFile]
    }
}
#endif
