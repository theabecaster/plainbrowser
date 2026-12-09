import BrowserCore
import Foundation

/// A page the Share extension saved for the app: Read Later or Add to Favorites, from another
/// app's share sheet (docs/decisions.md, "Share sheet: Read Later and Add to Favorites").
///
/// The extension never opens the app's database (a second writer from a process iOS may suspend
/// at any moment risks the 0xdead10cc kill and a torn write). It leaves one small file per save in
/// the App Group; the app reads them at launch, at each return and when the extension says it
/// wrote one, puts each in the real store (`AppDatabase`, which syncs it to iCloud as any other
/// change) and deletes the file.
public struct ShareSave: Equatable, Sendable {
    /// Where the page goes. Raw values are stored: never rename one.
    public enum Place: String, Equatable, Sendable, CaseIterable {
        case readingList = "reading_list"
        case favorites
    }

    public var place: Place
    public var url: URL
    /// The page's title as the sharing app gave it, when it gave one.
    public var title: String?
    /// When the person tapped: the reading list orders by it.
    public var savedAt: Date
    /// Words that came with the link: only an older build's Save for Later note, kept as the
    /// reading list item's excerpt so none of it is lost. The extension writes none.
    public var note: String?

    public init(place: Place, url: URL, title: String?, savedAt: Date, note: String? = nil) {
        self.place = place
        self.url = url
        self.title = title
        self.savedAt = savedAt
        self.note = note
    }

    /// One version-1 record: `{"v":1,"place":…,"url":…,"title":…,"saved_at":<ms>}`.
    struct File: Codable {
        var v: Int
        var place: String
        var url: String
        var title: String?
        var saved_at: UInt64
    }

    static let version = 1

    var json: Data {
        let f = File(
            v: Self.version, place: place.rawValue, url: url.absoluteString, title: title,
            saved_at: UInt64(max(0, savedAt.timeIntervalSince1970 * 1000))
        )
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? e.encode(f)) ?? Data()
    }

    /// Nil for anything that is not a whole version-1 record of a web page.
    static func parse(_ data: Data) -> ShareSave? {
        guard let f = try? JSONDecoder().decode(File.self, from: data), f.v == version, let place = Place(rawValue: f.place),
              let url = URL(string: f.url), ShareSaveInbox.isWebPage(url)
        else { return nil }
        let title = f.title?.trimmingCharacters(in: .whitespacesAndNewlines)
        return ShareSave(
            place: place, url: url, title: title?.isEmpty == false ? title : nil,
            savedAt: Date(timeIntervalSince1970: Double(f.saved_at) / 1000)
        )
    }
}

/// The App Group folder the Share extension leaves its saves in, and the app's reading of it.
///
/// Each save is one file, `<ms>-<uuid>.json`, written whole under a `.tmp-` name, made durable
/// and then renamed (one atomic step): the app never reads half a record, and a record is never
/// read before it is complete. Only the app deletes records, and only once the store has them.
///
/// It also reads what shipped builds left: Save for Later, signed out of Messages, wrote
/// `Messages/Handoff/saved-<uuid>/record.json`, which no build ever read. Those become Reading
/// List items too.
public struct ShareSaveInbox: Sendable {
    public let directory: URL
    /// `Messages/Handoff/` in the same App Group (`MessagesSharedFiles.handoff`).
    public let legacyDirectory: URL?

    public init(directory: URL, legacyDirectory: URL? = nil) {
        self.directory = directory
        self.legacyDirectory = legacyDirectory
    }

    /// In the App Group, or nil in a process without it (an isolated test run gets its own).
    public static var shared: ShareSaveInbox? {
        AppGroup.containerURL.map(Self.init(container:))
    }

    public init(container: URL) {
        directory = container.appending(path: "ShareSaves", directoryHint: .isDirectory)
        legacyDirectory = container.appending(path: "Messages", directoryHint: .isDirectory)
            .appending(path: "Handoff", directoryHint: .isDirectory)
    }

    static let tmpPrefix = ".tmp-"
    static let suffix = ".json"
    /// Messages' `HandoffStore.savedPrefix` and `recordName`.
    static let legacyPrefix = "saved-"
    static let legacyRecord = "record.json"
    /// A record is a few hundred bytes; past this it is not one. The extension never writes one
    /// this large (`canHold`), so the app may treat a larger file as damaged.
    static let maxBytes = 256 * 1024
    /// The longest address the extension offers to keep: far past any real page's, well inside
    /// `maxBytes` with a title beside it.
    public static let maxURLBytes = 64 * 1024

    /// A page the extension can write a record for: a web page whose address fits.
    public static func canHold(_ url: URL) -> Bool {
        isWebPage(url) && url.absoluteString.utf8.count <= maxURLBytes
    }

    /// Only web pages are saved: what the reading list and favorites hold.
    public static func isWebPage(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return false }
        return url.host()?.isEmpty == false
    }

    // MARK: Writing (the Share extension)

    /// Writes one save, durably; the writer then tells a running app to look (`notifyApp`).
    /// Throws when it could not be written whole (the phone is full, most often): nothing of it
    /// is left.
    public func write(_ save: ShareSave) throws {
        let json = save.json
        guard Self.canHold(save.url), json.count <= Self.maxBytes else { throw CocoaError(.fileWriteUnsupportedScheme) }
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var dir = directory
        try? dir.setResourceValues(values)
        let ms = UInt64(max(0, save.savedAt.timeIntervalSince1970 * 1000))
        let name = String(format: "%013llu", ms) + "-" + UUID().uuidString.lowercased() + Self.suffix
        try DurableWrite.publish(json, at: directory.appending(path: name))
    }

    // MARK: Reading (the app)

    /// One record waiting for the app: what it holds and where it is, to delete once stored.
    public struct Pending: Sendable {
        public var save: ShareSave
        public var file: URL
    }

    /// Every save waiting, oldest first, so favorites keep the order they were shared in.
    /// Clears what can never be read: a record that does not parse (removed at once), and
    /// a `.tmp-` file a killed extension left (after `FixedChoices.shareSaveTempLife`).
    public func pending(now: Date = Date()) -> [Pending] {
        let fm = FileManager.default
        var found: [Pending] = []
        for name in (try? fm.contentsOfDirectory(atPath: directory.path)) ?? [] {
            let file = directory.appending(path: name)
            if name.hasPrefix(Self.tmpPrefix) {
                // `.tmp-<ms>-<uuid>`: its age from its name (no file timestamps read here, so the
                // widget extension, which links this module, needs no reason for them). A name
                // that says no time is no writer's: it goes too.
                let made = name.dropFirst(Self.tmpPrefix.count).split(separator: "-").first.flatMap { UInt64($0) }
                let age = made.map { now.timeIntervalSince1970 - Double($0) / 1000 } ?? .infinity
                if age > FixedChoices.shareSaveTempLife { try? fm.removeItem(at: file) }
                continue
            }
            guard name.hasSuffix(Self.suffix) else { continue }
            switch read(file) {
            case .unreadable:
                // Not readable now (locked, an I/O error): kept for the next look.
                continue
            case .tooLarge:
                try? fm.removeItem(at: file)
            case .data(let data):
                guard let save = ShareSave.parse(data) else {
                    try? fm.removeItem(at: file)
                    continue
                }
                found.append(Pending(save: save, file: file))
            }
        }
        found += legacy()
        return found.sorted { ($0.save.savedAt, $0.file.lastPathComponent) < ($1.save.savedAt, $1.file.lastPathComponent) }
    }

    /// The records shipped builds wrote for Save for Later, as Reading List saves, whatever their
    /// age (Messages no longer sweeps them). A record with a link is the link; a note with a link
    /// in it is that link, the note whole as the item's excerpt. Left where they are, untouched: a
    /// note with no link (Plain has no place for it; it is never deleted here) and a record that
    /// cannot be read now or does not parse.
    func legacy() -> [Pending] {
        guard let legacyDirectory else { return [] }
        let fm = FileManager.default
        return ((try? fm.contentsOfDirectory(atPath: legacyDirectory.path)) ?? []).filter { $0.hasPrefix(Self.legacyPrefix) }.compactMap { name in
            let folder = legacyDirectory.appending(path: name, directoryHint: .isDirectory)
            guard case .data(let data) = read(folder.appending(path: Self.legacyRecord)),
                  let f = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let created = (f["created_at"] as? NSNumber)?.uint64Value
            else { return nil }
            let title = (f["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let text = (f["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let link = (f["url"] as? String).flatMap(URL.init(string:)).flatMap { Self.canHold($0) ? $0 : nil }
            guard let url = link ?? text.flatMap(Self.firstLink(in:)) else { return nil }
            // The words that came with it, unless they are only the address.
            let note = text.flatMap { $0.isEmpty || $0 == url.absoluteString ? nil : $0 }
            return Pending(
                save: ShareSave(
                    place: .readingList, url: url, title: title?.isEmpty == false ? title : nil,
                    savedAt: Date(timeIntervalSince1970: Double(created) / 1000), note: note
                ),
                file: folder
            )
        }
    }

    /// The first web link in a note.
    static func firstLink(in text: String) -> URL? {
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        return detector.matches(in: text, range: range).lazy.compactMap(\.url).first(where: canHold)
    }

    /// The store has it: the record goes (a folder for an old Save for Later record).
    public func remove(_ pending: Pending) {
        try? FileManager.default.removeItem(at: pending.file)
    }

    /// How many records wait (`.tmp-` files aside), for a test.
    var count: Int {
        ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []).filter { !$0.hasPrefix(Self.tmpPrefix) }.count
    }

    private enum Read {
        case data(Data)
        /// Past `maxBytes`: no writer's record.
        case tooLarge
        /// It could not be read now (not there, locked, an I/O error): never taken for damaged.
        case unreadable
    }

    private func read(_ file: URL) -> Read {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return .unreadable }
        defer { try? handle.close() }
        do {
            // Nil at once: an empty file, which no writer leaves (it renames only whole records).
            let data = try handle.read(upToCount: Self.maxBytes + 1) ?? Data()
            return data.count > Self.maxBytes ? .tooLarge : .data(data)
        } catch {
            return .unreadable
        }
    }

    // MARK: Telling the app

    /// The Darwin notification the extension posts after a write, so a running app imports at
    /// once. Named after the App Group, which follows the bundle suffix: Plain Dev's extension
    /// never wakes the TestFlight app.
    public static var notificationName: String? { AppGroup.identifier.map { $0 + ".share-saves" } }

    /// "Look again": carries nothing.
    public static func notifyApp(_ name: String? = notificationName) {
        guard let name else { return }
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(), CFNotificationName(name as CFString), nil, nil, true)
    }
}

/// Durable rename: write under a `.tmp-` name, `fsync` the file, rename, `fsync` the folder. The
/// same steps as Messages' `DurableFile`, which this module cannot import.
enum DurableWrite {
    static func publish(_ data: Data, at url: URL) throws {
        let dir = url.deletingLastPathComponent()
        let ms = UInt64(max(0, Date().timeIntervalSince1970 * 1000))
        let tmp = dir.appending(path: ShareSaveInbox.tmpPrefix + "\(ms)-" + UUID().uuidString.lowercased())
        do {
            try write(data, to: tmp)
            guard rename(tmp.path, url.path) == 0 else { throw failure() }
        } catch {
            unlink(tmp.path)
            throw error
        }
        // Past the rename the record is in place and whole: a failed folder sync is not "not
        // saved", which would invite a second save of the same page.
        let fd = open(dir.path, O_RDONLY)
        if fd >= 0 {
            fsync(fd)
            close(fd)
        }
    }

    /// Out of space only when the system says so (the sheet then asks to free some); any other
    /// failure is just "not saved".
    private static func failure(_ code: Int32 = errno) -> CocoaError {
        CocoaError(code == ENOSPC || code == EDQUOT ? .fileWriteOutOfSpace : .fileWriteUnknown)
    }

    private static func write(_ data: Data, to url: URL) throws {
        let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else { throw failure() }
        defer { close(fd) }
        var cause: Int32 = 0
        let written = data.withUnsafeBytes { buffer -> Bool in
            var offset = 0
            while offset < buffer.count {
                let n = Foundation.write(fd, buffer.baseAddress! + offset, buffer.count - offset)
                if n < 0 {
                    if errno == EINTR { continue }
                    cause = errno
                    return false
                }
                offset += n
            }
            return true
        }
        guard written else { throw failure(cause) }
        guard fsync(fd) == 0 else { throw failure() }
        #if os(iOS)
        // Readable by the app after the first unlock, as Messages' shared files.
        try? FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: url.path)
        #endif
    }
}
