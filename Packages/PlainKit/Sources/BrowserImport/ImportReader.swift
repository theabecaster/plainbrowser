import BrowserCore
import Foundation
import PerfSignposts
import Storage

/// Reads the files the person picked (Safari's export zip, bookmark HTML, history JSON) into
/// `ImportContents`, off the caller's actor. Files are recognized by their content: Safari's
/// names are localized. Passwords and payment cards in an export are skipped, never kept.
public nonisolated enum ImportReader {
    /// - Parameter now: history older than a year from it is left out.
    @concurrent
    public static func read(_ files: [URL], now: Date = Date()) async throws -> ImportContents {
        let signposter = Signposts.signposter
        let interval = signposter.beginInterval(Signposts.importRead)
        defer { signposter.endInterval(Signposts.importRead, interval) }
        var budget = FixedChoices.importMaxTotalBytes
        var contents = ImportContents()
        var sawFile = false
        for file in files {
            try Task.checkCancellation()
            let size = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            guard size <= budget else { throw ImportFailure.tooLarge }
            let data: Data
            do { data = try Data(contentsOf: file, options: .mappedIfSafe) } catch { throw ImportFailure.unreadable }
            budget -= data.count
            let name = file.deletingPathExtension().lastPathComponent
            if let read = try self.read(data, name: name, now: now, budget: &budget) {
                contents.merge(read)
                sawFile = true
            }
        }
        guard sawFile else { throw ImportFailure.unreadable }
        Self.nameHistorySources(&contents)
        guard !contents.isEmpty else { throw ImportFailure.nothingToImport }
        return contents
    }

    /// One file's contents; nil when it isn't a kind Plain reads. `budget`: bytes still allowed
    /// to inflate from zips.
    static func read(_ data: Data, name: String, now: Date, budget: inout Int) throws -> ImportContents? {
        if ZipReader.isZip(data) {
            let zip = try ImportFailure.mapping { try ZipReader(data) }
            var contents = ImportContents()
            var any = false
            var read = 0
            for entry in zip.entries {
                let last = entry.name.split(separator: "/").last.map(String.init) ?? entry.name
                let lower = last.lowercased()
                // Folders, macOS's resource forks, hidden files; and passwords (CSV) never read.
                guard !entry.name.hasSuffix("/"), !entry.name.hasPrefix("__MACOSX/"), !last.hasPrefix("."),
                      lower.hasSuffix(".html") || lower.hasSuffix(".htm") || lower.hasSuffix(".json")
                else { continue }
                guard read < FixedChoices.importMaxZipEntries else { break }
                read += 1
                guard entry.size <= budget else { throw ImportFailure.tooLarge }
                let bytes = try ImportFailure.mapping {
                    try zip.contents(of: entry, limit: min(budget, FixedChoices.importMaxEntryBytes))
                }
                budget -= bytes.count
                let stem = (last as NSString).deletingPathExtension
                if let inner = try self.read(bytes, name: stem, now: now, budget: &budget) {
                    contents.merge(inner)
                    any = true
                }
            }
            return any ? contents : ImportContents()
        }
        if NetscapeBookmarks.matches(data) {
            return contents(of: try NetscapeBookmarks(data), now: now)
        }
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        if let pages = HistoryFile.safari(object, now: now) {
            return ImportContents(historySources: [HistorySource(id: 0, name: name, pages: pages)])
        }
        if let pages = HistoryFile.takeout(object, now: now) {
            return ImportContents(historySources: [HistorySource(id: 0, name: nil, pages: pages)])
        }
        // Another browser file Plain doesn't import (extensions, payment cards): read, then dropped.
        if object["metadata"] != nil { return ImportContents() }
        return nil
    }

    /// Favorites and the reading list from a bookmark file: the toolbar's links first, then the
    /// rest in the file's order (Plain's favorites have no folders); Safari's Reading List folder
    /// goes to the reading list. Reading list pages with no date keep the file's order.
    static func contents(of file: NetscapeBookmarks, now: Date) -> ImportContents {
        var toolbar: [ImportedFavorite] = []
        var others: [ImportedFavorite] = []
        var readingList: [ImportedReadingItem] = []
        for link in file.links {
            if link.inReadingList {
                let fallback = now.addingTimeInterval(-Double(readingList.count) / 1_000)
                readingList.append(ImportedReadingItem(url: link.url, title: link.title, addedAt: link.added ?? fallback))
            } else if link.inToolbar {
                toolbar.append(ImportedFavorite(url: link.url, title: link.title))
            } else {
                others.append(ImportedFavorite(url: link.url, title: link.title))
            }
        }
        return ImportContents(favorites: toolbar + others, readingList: readingList)
    }

    /// Safari names each extra profile's history file after the profile ("History - Work"): the
    /// shortest name is the default profile's (no name); the others keep what follows it.
    static func nameHistorySources(_ contents: inout ImportContents) {
        let named = contents.historySources.filter { $0.name != nil }
        guard named.count > 1 else {
            for index in contents.historySources.indices { contents.historySources[index].name = nil }
            return
        }
        let base = named.compactMap(\.name).min { $0.count < $1.count } ?? ""
        for index in contents.historySources.indices {
            guard let name = contents.historySources[index].name else { continue }
            if name == base { contents.historySources[index].name = nil; continue }
            var rest = name.hasPrefix(base) ? String(name.dropFirst(base.count)) : name
            rest = rest.trimmingCharacters(in: CharacterSet(charactersIn: " -_–—()").union(.whitespaces))
            contents.historySources[index].name = rest.isEmpty ? name : rest
        }
    }
}
