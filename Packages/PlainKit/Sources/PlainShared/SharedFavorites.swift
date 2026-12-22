import BrowserCore
import CryptoKit
import Foundation

/// The App Group the app and its widget extension share. Both targets list it in their
/// entitlements; automatic signing registers it (docs/development.md, "Widgets and App Group").
public enum AppGroup {
    /// The group's id, from the `PlainAppGroup` key both Info.plists carry (`PLAIN_APP_GROUP` in
    /// project.yml): `group.dev.abrahamgonzalez.plainbrowser`, plus `.dev` for Plain Dev, so the
    /// device build and the TestFlight app never share a group. Nil in a process without the key
    /// (unit tests on macOS).
    public static let identifier: String? = {
        guard let value = Bundle.main.object(forInfoDictionaryKey: "PlainAppGroup") as? String,
              value.hasPrefix("group.") else { return nil }
        return value
    }()

    /// The shared folder, or nil when the process is not signed with the group (unit tests on
    /// macOS, an unsigned build). An isolated test run gets a folder of its own under
    /// `TestIsolation.directory` instead: it never reads or writes the owner's group, so the
    /// owner's widgets and Shortcuts never see a test's favorites.
    public static var containerURL: URL? {
        if TestIsolation.isActive { return TestIsolation.folder("AppGroup") }
        guard let identifier else { return nil }
        return FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: identifier)
    }

    #if DEBUG
    /// The group's real folder even in an isolated run: only the countdown card probe uses it, so
    /// a design proof's card (in the widget extension, which is never isolated) finds its record.
    public static var realContainerURLForProbe: URL? {
        identifier.flatMap { FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: $0) }
    }
    #endif
}

/// A favorite as the widgets and the Open Favorite intent see it: a name and a page.
public struct SharedFavorite: Hashable, Sendable, Codable, Identifiable {
    public var url: URL
    public var title: String
    /// The site icon's file in `SharedFavoritesFile.iconsDirectory`, nil while the site has none
    /// (the widget shows the monogram). Named by its content, so a new icon is a new name.
    public var icon: String?

    public var id: String { url.absoluteString }

    /// The favorite's name is its title, or the site's host without "www." when it has none. The
    /// same rule as the favorites above the keyboard, so a favorite reads the same everywhere.
    public init(url: URL, title: String?, icon: String? = nil) {
        let trimmed = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.url = url
        self.title = trimmed.isEmpty ? Self.siteName(url) : trimmed
        self.icon = icon
    }

    /// The same favorite without its icon.
    public var withoutIcon: SharedFavorite {
        var copy = self
        copy.icon = nil
        return copy
    }

    /// The key site icons are stored under: the host, lowercased, without a leading "www." (as
    /// `FaviconService` keeps them). Nil for anything but a web page.
    public var iconSite: String? {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              var host = url.host()?.lowercased(), !host.isEmpty else { return nil }
        if host.hasPrefix("www.") { host.removeFirst(4) }
        return host.isEmpty ? nil : host
    }

    /// The disc's letter: the name's first letter or digit, uppercased.
    public var monogram: String {
        title.first { $0.isLetter || $0.isNumber }.map { String($0).uppercased() } ?? "•"
    }

    static func siteName(_ url: URL) -> String {
        guard var host = url.host(), !host.isEmpty else { return url.absoluteString }
        if host.hasPrefix("www.") { host.removeFirst(4) }
        return host
    }
}

/// The favorites list written for other processes: the widget extension and App Intents read it
/// without opening the database. The app writes it whenever favorites change (`SystemSync`).
///
/// One small JSON file in the App Group folder. Reads and writes touch the disk, so callers run
/// them off the main thread.
public struct SharedFavoritesFile: Sendable {
    public let url: URL

    public init(url: URL) {
        self.url = url
    }

    /// The file in the App Group folder, or nil when the group is not available.
    public static var shared: SharedFavoritesFile? {
        AppGroup.containerURL.map { SharedFavoritesFile(url: $0.appending(path: "favorites.json")) }
    }

    /// The saved favorites in order; empty when there is no file or it can't be read.
    public func read() -> [SharedFavorite] {
        readIfPresent() ?? []
    }

    /// The saved favorites, or nil when there is no file or it can't be read: "unknown", which an
    /// empty list is not.
    public func readIfPresent() -> [SharedFavorite]? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode([SharedFavorite].self, from: data)
    }

    /// Replaces the file atomically, so a widget never reads half a list.
    public func write(_ favorites: [SharedFavorite]) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(favorites).write(to: url, options: [.atomic])
    }

    // MARK: Site icons

    /// Where the favorites' icons are, next to the file: one small PNG per icon.
    public var iconsDirectory: URL {
        url.deletingLastPathComponent().appending(path: "icons", directoryHint: .isDirectory)
    }

    /// The favorite's icon as stored (PNG), or nil when it has none or the file is gone.
    public func iconData(for favorite: SharedFavorite) -> Data? {
        guard let name = favorite.icon, Self.isIconName(name) else { return nil }
        return try? Data(contentsOf: iconsDirectory.appending(path: name))
    }

    /// Writes `data` under a name made from its content and returns the name. The same icon
    /// twice is one file, written once.
    public func writeIcon(_ data: Data) throws -> String {
        let name = SHA256.hash(data: data).prefix(12).map { String(format: "%02x", $0) }.joined() + ".png"
        let file = iconsDirectory.appending(path: name)
        guard !FileManager.default.fileExists(atPath: file.path) else { return name }
        try FileManager.default.createDirectory(at: iconsDirectory, withIntermediateDirectories: true)
        try data.write(to: file, options: [.atomic])
        return name
    }

    /// Removes the icons no name in `kept` points to. Call it after the list naming `kept` is
    /// written, so a widget reading the list never finds an icon gone.
    public func removeIcons(except kept: Set<String>) {
        let manager = FileManager.default
        guard let names = try? manager.contentsOfDirectory(atPath: iconsDirectory.path) else { return }
        for name in names where !kept.contains(name) {
            try? manager.removeItem(at: iconsDirectory.appending(path: name))
        }
    }

    private static func isIconName(_ name: String) -> Bool {
        name.hasSuffix(".png") && !name.contains("/") && !name.hasPrefix(".")
    }
}

/// What the search widget shows: the first favorites that fit its row. Plain values, so the
/// widget's timeline is tested on macOS.
public struct SearchWidgetContent: Hashable, Sendable {
    /// The medium widget's row holds four 44 pt targets with their names.
    public static let favoriteSlots = 4

    /// How long a widget that could not read the file waits to read it again (bug audit W13). The
    /// app reloads the widget only when the list changes, so without a retry one failed read
    /// (before the first unlock, say) would leave it empty until the next change. A quarter hour
    /// is about as often as WidgetKit's budget lets a widget refresh all day.
    public static let retryAfterFailedRead: TimeInterval = 15 * 60

    public var favorites: [SharedFavorite]
    /// The shown favorites' icons (PNG), by favorite id; a favorite without one shows its monogram.
    public var icons: [String: Data]
    /// The file is there but could not be read: the list is unknown, not empty.
    public var readFailed: Bool

    public init(favorites: [SharedFavorite], icons: [String: Data] = [:], readFailed: Bool = false) {
        self.favorites = Array(favorites.prefix(Self.favoriteSlots))
        let shown = Set(self.favorites.map(\.id))
        self.icons = icons.filter { shown.contains($0.key) }
        self.readFailed = readFailed
    }

    /// From the App Group file (empty when there is none), with the icons of the favorites shown.
    public init(file: SharedFavoritesFile?) {
        // No file yet is an empty list (the app writes one and reloads the widget); any other
        // failure (a file the lock keeps closed, a damaged one) is a failed read.
        var failed = false
        var read: [SharedFavorite]?
        if let file {
            do {
                read = try JSONDecoder().decode([SharedFavorite].self, from: Data(contentsOf: file.url))
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
                read = nil
            } catch {
                failed = true
            }
        }
        let favorites = Array((read ?? []).prefix(Self.favoriteSlots))
        var icons: [String: Data] = [:]
        for favorite in favorites {
            if let data = file?.iconData(for: favorite) { icons[favorite.id] = data }
        }
        self.init(favorites: favorites, icons: icons, readFailed: failed)
    }

    /// The widget gallery's sample, before the user has favorites of their own.
    public static let sample = SearchWidgetContent(favorites: [
        SharedFavorite(url: URL(string: "https://en.wikipedia.org")!, title: "Wikipedia"),
        SharedFavorite(url: URL(string: "https://news.ycombinator.com")!, title: "Hacker News"),
        SharedFavorite(url: URL(string: "https://github.com")!, title: "GitHub"),
        SharedFavorite(url: URL(string: "https://www.theverge.com")!, title: "The Verge"),
    ])
}
