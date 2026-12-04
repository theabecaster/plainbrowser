import BrowserCore
import Foundation
import PerfSignposts
import PlainSQLite
import os

/// One tab row: an open tab (`isArchived` false, in a window) or an archived one. The web view's
/// `interactionState` (back/forward list and scroll) is a file in `TabStateStore`, not in this
/// row; the thumbnail is a file the engine owns, named here.
public struct TabRecord: Hashable, Sendable, Codable, Identifiable {
    public var id: UUID
    public var url: URL?
    public var title: String?
    /// Sort key among the window's open tabs; 0 is first.
    public var position: Int
    public var lastActiveAt: Date
    public var isArchived: Bool
    public var archivedAt: Date?
    /// Nil for archived tabs, and for rows written before windows existed.
    public var windowID: UUID?
    public var openerID: UUID?
    public var isPinned: Bool
    public var createdAt: Date?
    public var thumbnailFile: String?
    public var thumbnailRevision: Int?
    /// The tab's profile; rows from before profiles are Personal's (the column's default).
    public var profileID: UUID

    public init(
        id: UUID, url: URL?, title: String?, position: Int, lastActiveAt: Date,
        isArchived: Bool = false, archivedAt: Date? = nil, windowID: UUID? = nil, openerID: UUID? = nil,
        isPinned: Bool = false, createdAt: Date? = nil, thumbnailFile: String? = nil, thumbnailRevision: Int? = nil,
        profileID: UUID = Profile.defaultID
    ) {
        self.id = id
        self.url = url
        self.title = title
        self.position = position
        self.lastActiveAt = lastActiveAt
        self.isArchived = isArchived
        self.archivedAt = archivedAt
        self.windowID = windowID
        self.openerID = openerID
        self.isPinned = isPinned
        self.createdAt = createdAt
        self.thumbnailFile = thumbnailFile
        self.thumbnailRevision = thumbnailRevision
        self.profileID = profileID
    }

    init(entry: TabEntry, windowID: UUID?, position: Int) {
        self.init(
            id: entry.id, url: entry.url, title: entry.title, position: position, lastActiveAt: entry.lastActiveAt,
            windowID: windowID, openerID: entry.openerID, isPinned: entry.isPinned, createdAt: entry.createdAt,
            thumbnailFile: entry.thumbnail?.fileName, thumbnailRevision: entry.thumbnail?.revision,
            profileID: entry.profileID
        )
    }

    public var entry: TabEntry {
        TabEntry(
            id: id, url: url, title: title, openerID: openerID, isPinned: isPinned, profileID: profileID,
            createdAt: createdAt ?? lastActiveAt, lastActiveAt: lastActiveAt,
            thumbnail: thumbnailFile.map { TabThumbnail(fileName: $0, revision: thumbnailRevision ?? 0) }
        )
    }
}

/// A tab in the archive, for the archive screen and its search.
public struct ArchivedTab: Hashable, Sendable, Identifiable {
    public var entry: TabEntry
    public var archivedAt: Date
    public var id: TabID { entry.id }

    public init(entry: TabEntry, archivedAt: Date) {
        self.entry = entry
        self.archivedAt = archivedAt
    }
}

/// One profile: its name and place in the switcher's list.
struct ProfileRecord: Hashable, Codable {
    var id: UUID
    var name: String
    var position: Int

    init(_ profile: Profile, position: Int) {
        id = profile.id
        name = profile.name
        self.position = position
    }

    var profile: Profile { Profile(id: id, name: name) }
}

/// One window's pane selection.
struct TabWindowRecord: Hashable, Codable {
    var id: UUID
    var position: Int
    var panes: String
    var focusedPane: Int
    var profileID: UUID
    /// The window's splits as JSON; empty for none.
    var splits: String

    init(_ window: WindowSession, position: Int) {
        id = window.id
        self.position = position
        panes = window.panes.map { $0?.uuidString ?? "" }.joined(separator: ",")
        focusedPane = window.focusedPane
        profileID = window.profileID
        splits = window.splits.isEmpty
            ? "" : (try? JSONEncoder().encode(window.splits)).flatMap { String(data: $0, encoding: .utf8) } ?? ""
    }

    /// Text that does not decode is no splits: the tabs and the window still load, and
    /// `TabStore` checks every split it is given.
    var tabSplits: [TabSplit] {
        guard !splits.isEmpty, let data = splits.data(using: .utf8) else { return [] }
        return (try? JSONDecoder().decode([TabSplit].self, from: data)) ?? []
    }

    var paneTabIDs: [TabID?] {
        panes.split(separator: ",", omittingEmptySubsequences: false).map { UUID(uuidString: String($0)) }
    }
}

/// One tab of a recently closed batch.
struct ClosedTabRecord: Hashable, Codable {
    var rowID: Int64?
    var batchID: UUID
    var tabPosition: Int
    var closedAt: Date
    var id: UUID
    var windowID: UUID
    var windowIndex: Int
    var previousTabID: UUID?
    var pane: Int?
    var wasFocused: Bool
    var splitID: UUID?
    var splitSide: Int?
    var splitFocused: Bool
    var url: URL?
    var title: String?
    var openerID: UUID?
    var isPinned: Bool
    var createdAt: Date
    var lastActiveAt: Date
    var thumbnailFile: String?
    var thumbnailRevision: Int?
    var profileID: UUID

    init(_ tab: ClosedTab, batch: ClosedTabBatch, position: Int) {
        batchID = batch.id
        tabPosition = position
        closedAt = batch.closedAt
        id = tab.entry.id
        windowID = tab.windowID
        windowIndex = tab.index
        previousTabID = tab.previousTabID
        pane = tab.pane
        wasFocused = tab.wasFocused
        splitID = tab.splitID
        splitSide = tab.splitSide
        splitFocused = tab.splitFocused
        url = tab.entry.url
        title = tab.entry.title
        openerID = tab.entry.openerID
        isPinned = tab.entry.isPinned
        createdAt = tab.entry.createdAt
        lastActiveAt = tab.entry.lastActiveAt
        thumbnailFile = tab.entry.thumbnail?.fileName
        thumbnailRevision = tab.entry.thumbnail?.revision
        profileID = tab.entry.profileID
    }

    var closedTab: ClosedTab {
        ClosedTab(
            entry: TabEntry(
                id: id, url: url, title: title, openerID: openerID, isPinned: isPinned, profileID: profileID,
                createdAt: createdAt, lastActiveAt: lastActiveAt,
                thumbnail: thumbnailFile.map { TabThumbnail(fileName: $0, revision: thumbnailRevision ?? 0) }
            ),
            windowID: windowID, index: windowIndex, previousTabID: previousTabID, pane: pane,
            wasFocused: wasFocused, splitID: splitID, splitSide: splitSide, splitFocused: splitFocused
        )
    }
}

extension AppDatabase {
    /// The open session for `TabStore(session:)`: windows, their regular tabs and selection, and
    /// the recently closed stack. The archive is not read; it loads when its screen opens.
    /// Runs on the database's queue, never the caller's.
    public func loadTabSession() async throws -> TabSession {
        let signposter = Signposts.signposter
        let interval = signposter.beginInterval(Signposts.tabSessionLoad, id: signposter.makeSignpostID())
        defer { signposter.endInterval(Signposts.tabSessionLoad, interval) }
        return try await tabSession.load()
    }

    static func readTabSession(_ db: Database) throws -> TabSession {
        // The four reads are the query builder's SQL with each record's own column list in place
        // of `*`; `isArchived` is a bound 0, as the builder bound it.
        let windowRecords = try TabWindowRecord.fetchAll(
            db, sql: "SELECT \(TabWindowRecord.table.projection) FROM \"\(Schema.tabWindow)\" ORDER BY \"position\"")
        let records = try TabRecord.fetchAll(
            db,
            sql: "SELECT \(TabRecord.table.projection) FROM \"\(Schema.tab)\" WHERE \"isArchived\" = ? ORDER BY \"position\"",
            arguments: [false])
        var idsByWindow: [UUID: [TabID]] = [:]
        for record in records {
            if let window = record.windowID { idsByWindow[window, default: []].append(record.id) }
        }
        let windows = windowRecords.map { record in
            WindowSession(
                id: record.id, tabIDs: idsByWindow[record.id] ?? [], panes: record.paneTabIDs,
                focusedPane: record.focusedPane, profileID: record.profileID, splits: record.tabSplits
            )
        }
        let profiles = try ProfileRecord.fetchAll(
            db, sql: "SELECT \(ProfileRecord.table.projection) FROM \"\(Schema.profile)\" ORDER BY \"position\""
        ).map(\.profile)
        let closedRecords = try ClosedTabRecord.fetchAll(
            db, sql: "SELECT \(ClosedTabRecord.table.projection) FROM \"\(Schema.closedTab)\" ORDER BY \"rowID\"")
        var batches: [ClosedTabBatch] = []
        for record in closedRecords {
            if batches.last?.id == record.batchID {
                batches[batches.count - 1].tabs.append(record.closedTab)
            } else {
                batches.append(ClosedTabBatch(id: record.batchID, closedAt: record.closedAt, tabs: [record.closedTab]))
            }
        }
        return TabSession(windows: windows, tabs: records.map(\.entry), recentlyClosed: batches, profiles: profiles)
    }

    /// Archived tabs (of `profile`, or of every profile), most recently archived first, a page at
    /// a time.
    public func archivedTabs(
        profile: ProfileID? = nil, limit: Int = FixedChoices.archiveSearchLimit, offset: Int = 0
    ) async throws -> [ArchivedTab] {
        await tabSession.flush()
        return try await writer.read { db in
            // The limit and offset are literals in the text, as the query builder wrote them.
            let (filter, arguments) = Self.archived(of: profile)
            let projection = TabRecord.table.projection
            return try TabRecord.fetchAll(
                db,
                sql: "SELECT \(projection) FROM \"\(Schema.tab)\" WHERE \(filter) ORDER BY \"archivedAt\" DESC LIMIT \(limit) OFFSET \(offset)",
                arguments: arguments
            ).map(Self.archivedTab)
        }
    }

    /// Archived tabs whose title or address has words starting with each typed word, most
    /// recently archived first. Empty text lists the archive.
    public func searchArchivedTabs(
        _ text: String, profile: ProfileID? = nil, limit: Int = FixedChoices.archiveSearchLimit
    ) async throws -> [ArchivedTab] {
        guard let pattern = Self.archivePattern(text) else { return try await archivedTabs(profile: profile, limit: limit) }
        await tabSession.flush()
        return try await writer.read { db in
            try TabRecord.fetchAll(
                db,
                sql: """
                SELECT \(TabRecord.table.projection(alias: Schema.tab)) FROM \(Schema.tab)
                JOIN \(Schema.tabSearch) ON \(Schema.tabSearch).rowid = \(Schema.tab).rowid
                WHERE \(Schema.tabSearch) MATCH ? AND \(Schema.tab).isArchived
                  AND (? IS NULL OR \(Schema.tab).profileID = ?)
                ORDER BY \(Schema.tab).archivedAt DESC
                LIMIT ?
                """,
                arguments: [pattern, profile?.uuidString, profile?.uuidString, limit]
            ).map(Self.archivedTab)
        }
    }

    /// Archived tabs of `profile`, or of every profile.
    public func archivedTabCount(profile: ProfileID? = nil) async throws -> Int {
        await tabSession.flush()
        return try await writer.read { db in
            let (filter, arguments) = Self.archived(of: profile)
            return try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM \"\(Schema.tab)\" WHERE \(filter)", arguments: arguments) ?? 0
        }
    }

    /// The `WHERE` condition for archived rows of `profile`, or of every profile, with its
    /// arguments (`isArchived` is a bound 1, as the query builder bound it).
    private static func archived(of profile: ProfileID?) -> (filter: String, arguments: StatementArguments) {
        guard let profile else { return ("\"isArchived\" = ?", [true]) }
        return ("(\"isArchived\" = ?) AND (\"profileID\" = ?)", [true, profile.uuidString])
    }

    /// Every tab id a row still names (open, archived or recently closed). The engine prunes
    /// thumbnail files outside this set.
    public func referencedTabIDs() async throws -> Set<TabID> {
        await tabSession.flush()
        return try await writer.read { db in try Self.referencedTabIDs(db) }
    }

    /// Deletes state files that no tab row refers to (left behind by a crash between the two
    /// writes). Run once at launch, off the critical path.
    ///
    /// Safe alongside tab saves, given the callers' contract: save a tab's row before its first
    /// state file. Files written after cleanup started are skipped. A file written before that
    /// belongs to a row saved before that, which the id snapshot (taken after the start) holds.
    /// File work runs off the database's queues, so other writes never wait for it.
    ///
    /// - Parameters:
    ///   - extra: ids to keep besides the rows' (the caller's open tabs whose rows may not be
    ///     written yet).
    ///   - cutoff: only files written before it may go; take it before anything the caller
    ///     flushes, so a tab made meanwhile keeps its file. Defaults to now.
    public func removeOrphanedTabStates(alsoKeeping extra: Set<TabID> = [], writtenBefore cutoff: Date? = nil) async throws {
        let started = cutoff ?? Date()
        let ids = try await writer.read { db in try Self.referencedTabIDs(db) }
        await tabStates.removeOrphans(keeping: ids.union(extra), writtenBefore: started)
    }

    static func referencedTabIDs(_ db: Database) throws -> Set<TabID> {
        try UUID.fetchSet(db, sql: "SELECT id FROM \(Schema.tab) UNION SELECT id FROM \(Schema.closedTab)")
    }

    private static func archivedTab(_ record: TabRecord) -> ArchivedTab {
        ArchivedTab(entry: record.entry, archivedAt: record.archivedAt ?? record.lastActiveAt)
    }

    /// Each typed word as a quoted prefix phrase (`"recipes.ex"*`), which FTS5 always parses and
    /// which matches the word's tokens in order. Nil when there is nothing to search for.
    static func archivePattern(_ text: String) -> String? {
        let words = text.split(whereSeparator: { $0.isWhitespace || $0.isNewline })
            .filter { $0.contains { $0.isLetter || $0.isNumber } }
            .map { word in
                let clean = String(String.UnicodeScalarView(word.unicodeScalars.filter {
                    !CharacterSet.controlCharacters.contains($0)
                }))
                return "\"" + clean.replacingOccurrences(of: "\"", with: "\"\"") + "\"*"
            }
        return words.isEmpty ? nil : words.joined(separator: " ")
    }
}

/// `WKWebView.interactionState` blobs, one file per tab, in a folder this type owns.
///
/// All file work runs off the caller's actor (`@concurrent`), so the main thread never touches
/// the disk.
public struct TabStateStore: Sendable {
    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    /// The file holding the state of tab `id`.
    public func fileURL(for id: UUID) -> URL {
        directory.appending(path: id.uuidString + ".state", directoryHint: .notDirectory)
    }

    /// Writes the state for tab `id`, replacing any earlier one atomically.
    @concurrent
    public func write(_ data: Data, for id: UUID) async throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: fileURL(for: id), options: .atomic)
    }

    /// The state for tab `id`, or nil when there is none.
    @concurrent
    public func read(for id: UUID) async throws -> Data? {
        do {
            return try Data(contentsOf: fileURL(for: id))
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        }
    }

    @concurrent
    public func delete(_ ids: [UUID]) async {
        for id in ids {
            try? FileManager.default.removeItem(at: fileURL(for: id))
        }
    }

    /// Removes state files of tabs not in `keep` that were last written before `cutoff`.
    @concurrent
    func removeOrphans(keeping keep: Set<UUID>, writtenBefore cutoff: Date) async {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.contentModificationDateKey]
        )) ?? []
        for file in files where file.pathExtension == "state" {
            if let id = UUID(uuidString: file.deletingPathExtension().lastPathComponent), keep.contains(id) { continue }
            let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            guard let modified, modified < cutoff else { continue }
            try? FileManager.default.removeItem(at: file)
        }
    }
}
