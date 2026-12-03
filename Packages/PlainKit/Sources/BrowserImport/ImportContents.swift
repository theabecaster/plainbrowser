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

    public init() {}

    public var added: Int { favorites + historyPages + readingList }
}
