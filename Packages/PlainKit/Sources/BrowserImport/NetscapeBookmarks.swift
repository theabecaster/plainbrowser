import BrowserCore
import Foundation

/// The Netscape bookmark file every browser exports (Safari's Bookmarks.html, Chrome, Edge,
/// Firefox, Arc, Brave): nested `<DL>` lists of `<DT><H3>` folders and `<DT><A HREF>` links. A
/// tolerant scanner, not an HTML parser: the format is loose (unclosed `<DT>` and `<p>`), and only
/// folders, links and their attributes matter.
nonisolated struct NetscapeBookmarks {
    struct Link: Equatable {
        var url: URL
        var title: String?
        /// `ADD_DATE`, when the file has one.
        var added: Date?
        /// Inside the toolbar folder (`PERSONAL_TOOLBAR_FOLDER`: Chrome's Bookmarks Bar, Safari's
        /// Favorites, Firefox's Bookmarks Toolbar).
        var inToolbar: Bool
        /// Inside Safari's Reading List folder (`com.apple.ReadingList`).
        var inReadingList: Bool
    }

    var links: [Link] = []

    /// Whether `data` looks like a bookmark file: the doctype, or a `<DL>` list with links in its
    /// first few KB.
    static func matches(_ data: Data) -> Bool {
        let head = String(decoding: data.prefix(4_096), as: UTF8.self).lowercased()
        return head.contains("netscape-bookmark-file") || (head.contains("<dl") && head.contains("<a "))
    }

    init(_ data: Data, limit: Int = FixedChoices.importMaxRecords) throws {
        let bytes = [UInt8](data)
        var folders: [(toolbar: Bool, readingList: Bool)] = []
        // The folder whose `<H3>` was read and whose `<DL>` has not opened yet.
        var pending: (toolbar: Bool, readingList: Bool)?
        var index = 0
        while let open = Self.find(UInt8(ascii: "<"), in: bytes, from: index) {
            guard let close = Self.find(UInt8(ascii: ">"), in: bytes, from: open + 1) else { break }
            index = close + 1
            let tag = Self.tagName(bytes, open + 1, close)
            switch tag {
            case "h3":
                let attributes = Self.attributes(bytes, open + 1, close)
                let toolbar = attributes["personal_toolbar_folder"]?.lowercased() == "true"
                let readingList = attributes.values.contains("com.apple.ReadingList")
                pending = (toolbar, readingList)
                index = Self.skipText(until: "h3", bytes, from: index)
            case "dl":
                let parent = folders.last ?? (false, false)
                let folder = pending ?? (false, false)
                folders.append((parent.toolbar || folder.toolbar, parent.readingList || folder.readingList))
                pending = nil
            case "/dl":
                if !folders.isEmpty { folders.removeLast() }
            case "a":
                let attributes = Self.attributes(bytes, open + 1, close)
                let (text, end) = Self.text(until: "a", bytes, from: index)
                index = end
                guard let href = attributes["href"], let url = ImportURL.page(href) else { continue }
                let added = attributes["add_date"].flatMap(Double.init).flatMap(ImportDates.seconds)
                let folder = folders.last ?? (false, false)
                links.append(Link(
                    url: url, title: ImportText.title(text), added: added, inToolbar: folder.toolbar,
                    inReadingList: folder.readingList
                ))
                guard links.count < limit else { return }
            default:
                continue
            }
        }
    }

    // MARK: Scanning

    private static func find(_ byte: UInt8, in bytes: [UInt8], from start: Int) -> Int? {
        var index = start
        while index < bytes.count {
            if bytes[index] == byte { return index }
            index += 1
        }
        return nil
    }

    /// The lowercased tag name of `<...>` between `start` (after `<`) and `end` (the `>`), with a
    /// leading "/" for a closing tag.
    private static func tagName(_ bytes: [UInt8], _ start: Int, _ end: Int) -> String {
        var index = start
        var name: [UInt8] = []
        while index < end {
            let byte = bytes[index]
            if byte == UInt8(ascii: " ") || byte == UInt8(ascii: "\t") || byte == UInt8(ascii: "\n")
                || byte == UInt8(ascii: "\r") || byte == UInt8(ascii: ">") {
                break
            }
            name.append(byte | (byte >= 65 && byte <= 90 ? 0x20 : 0))
            index += 1
            if name.count > 8 { break }
        }
        return String(decoding: name, as: UTF8.self)
    }

    /// The tag's attributes, names lowercased, values with their entities decoded.
    private static func attributes(_ bytes: [UInt8], _ start: Int, _ end: Int) -> [String: String] {
        let text = String(decoding: bytes[start..<end], as: UTF8.self)
        var result: [String: String] = [:]
        var scanner = Substring(text)
        // Past the tag name.
        if let space = scanner.firstIndex(where: \.isWhitespace) { scanner = scanner[space...] } else { return [:] }
        while true {
            scanner = scanner.drop(while: \.isWhitespace)
            guard !scanner.isEmpty else { break }
            let name = scanner.prefix { !$0.isWhitespace && $0 != "=" && $0 != ">" && $0 != "/" }
            guard !name.isEmpty else { scanner = scanner.dropFirst(); continue }
            scanner = scanner[name.endIndex...].drop(while: \.isWhitespace)
            var value = ""
            if scanner.first == "=" {
                scanner = scanner.dropFirst().drop(while: \.isWhitespace)
                if let quote = scanner.first, quote == "\"" || quote == "'" {
                    let body = scanner.dropFirst()
                    let closing = body.firstIndex(of: quote) ?? body.endIndex
                    value = String(body[..<closing])
                    scanner = closing < body.endIndex ? body[body.index(after: closing)...] : body[closing...]
                } else {
                    let raw = scanner.prefix { !$0.isWhitespace }
                    value = String(raw)
                    scanner = scanner[raw.endIndex...]
                }
            }
            result[name.lowercased()] = ImportText.decodeEntities(value)
        }
        return result
    }

    /// The text up to `</name>` (or the next tag that ends it), and the index after.
    private static func text(until name: String, _ bytes: [UInt8], from start: Int) -> (String, Int) {
        var index = start
        while let open = find(UInt8(ascii: "<"), in: bytes, from: index) {
            guard let close = find(UInt8(ascii: ">"), in: bytes, from: open + 1) else { break }
            let tag = tagName(bytes, open + 1, close)
            if tag == "/" + name || tag == "dt" || tag == "dl" || tag == "/dl" {
                let text = String(decoding: bytes[start..<open], as: UTF8.self)
                return (text, tag == "/" + name ? close + 1 : open)
            }
            index = close + 1
        }
        return (String(decoding: bytes[start...], as: UTF8.self), bytes.count)
    }

    private static func skipText(until name: String, _ bytes: [UInt8], from start: Int) -> Int {
        text(until: name, bytes, from: start).1
    }
}
