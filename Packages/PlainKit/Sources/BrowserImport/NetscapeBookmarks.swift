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
        var parsed: [Link] = []
        data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            var folders: [(toolbar: Bool, readingList: Bool)] = []
            // The folder whose `<H3>` was read and whose `<DL>` has not opened yet.
            var pending: (toolbar: Bool, readingList: Bool)?
            var index = 0
            while let open = Self.find(UInt8(ascii: "<"), in: bytes, from: index) {
                guard let close = Self.find(UInt8(ascii: ">"), in: bytes, from: open + 1) else { break }
                index = close + 1
                switch Self.tag(bytes, open + 1, close) {
                case .h3:
                    var toolbar = false
                    var readingList = false
                    Self.forEachAttribute(in: bytes, open + 1, close) { name, value in
                        if Self.asciiEqualsLowercase(bytes, name, "personal_toolbar_folder") {
                            if Self.asciiEqualsLowercase(bytes, value, "true") {
                                toolbar = true
                            } else if Self.find(UInt8(ascii: "&"), in: bytes, from: value.lowerBound, upTo: value.upperBound) != nil {
                                toolbar = Self.decodeValue(bytes, value).lowercased() == "true"
                            } else {
                                toolbar = false
                            }
                        }
                        if !readingList {
                            if Self.equalsExact(bytes, value, "com.apple.ReadingList") {
                                readingList = true
                            } else if Self.find(UInt8(ascii: "&"), in: bytes, from: value.lowerBound, upTo: value.upperBound) != nil {
                                readingList = Self.decodeValue(bytes, value) == "com.apple.ReadingList"
                            }
                        }
                    }
                    pending = (toolbar, readingList)
                    index = Self.skipText(until: .closeH3, bytes, from: index)
                case .dl:
                    let parent = folders.last ?? (false, false)
                    let folder = pending ?? (false, false)
                    folders.append((parent.toolbar || folder.toolbar, parent.readingList || folder.readingList))
                    pending = nil
                case .closeDL:
                    if !folders.isEmpty { folders.removeLast() }
                case .a:
                    var hrefRange: Range<Int>?
                    var addDateRange: Range<Int>?
                    Self.forEachAttribute(in: bytes, open + 1, close) { name, value in
                        if Self.asciiEqualsLowercase(bytes, name, "href") {
                            hrefRange = value
                        } else if Self.asciiEqualsLowercase(bytes, name, "add_date") {
                            addDateRange = value
                        }
                    }
                    let (text, end) = Self.text(until: .closeA, bytes, from: index)
                    index = end
                    guard let hrefRange else { continue }
                    let href = Self.decodeValue(bytes, hrefRange)
                    guard let url = ImportURL.page(href) else { continue }
                    let added = addDateRange.map { Self.decodeValue(bytes, $0) }.flatMap(Double.init).flatMap(ImportDates.seconds)
                    let folder = folders.last ?? (false, false)
                    parsed.append(Link(
                        url: url, title: ImportText.title(text), added: added, inToolbar: folder.toolbar,
                        inReadingList: folder.readingList
                    ))
                    guard parsed.count < limit else { return }
                case .closeA, .closeH3, .dt, .other:
                    continue
                }
            }
        }
        links = parsed
    }

    // MARK: Scanning

    private enum Tag {
        case a, closeA, h3, closeH3, dl, closeDL, dt, other
    }

    @inline(__always)
    private static func isASCIIWhitespace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D || byte == 0x0C || byte == 0x0B
    }

    private static func find(_ byte: UInt8, in bytes: UnsafeRawBufferPointer, from start: Int) -> Int? {
        find(byte, in: bytes, from: start, upTo: bytes.count)
    }

    private static func find(_ byte: UInt8, in bytes: UnsafeRawBufferPointer, from start: Int, upTo end: Int) -> Int? {
        guard start < end, let base = bytes.baseAddress else { return nil }
        guard let found = memchr(base.advanced(by: start), Int32(byte), end - start) else { return nil }
        return base.distance(to: UnsafeRawPointer(found))
    }

    private static func asciiEqualsLowercase(_ bytes: UnsafeRawBufferPointer, _ range: Range<Int>, _ lower: StaticString) -> Bool {
        guard range.count == lower.utf8CodeUnitCount else { return false }
        return lower.withUTF8Buffer { target in
            var offset = 0
            for index in range {
                let b = bytes[index]
                let folded = (b >= 65 && b <= 90) ? (b | 0x20) : b
                if folded != target[offset] { return false }
                offset += 1
            }
            return true
        }
    }

    private static func equalsExact(_ bytes: UnsafeRawBufferPointer, _ range: Range<Int>, _ literal: StaticString) -> Bool {
        guard range.count == literal.utf8CodeUnitCount else { return false }
        return literal.withUTF8Buffer { target in
            var offset = 0
            for index in range {
                if bytes[index] != target[offset] { return false }
                offset += 1
            }
            return true
        }
    }

    private static func decodeValue(_ bytes: UnsafeRawBufferPointer, _ range: Range<Int>) -> String {
        ImportText.decodeEntities(String(decoding: bytes[range], as: UTF8.self))
    }

    /// The tag of `<...>` between `start` (after `<`) and `end` (the `>`).
    private static func tag(_ bytes: UnsafeRawBufferPointer, _ start: Int, _ end: Int) -> Tag {
        var index = start
        while index < end {
            let byte = bytes[index]
            if byte == UInt8(ascii: " ") || byte == UInt8(ascii: "\t") || byte == UInt8(ascii: "\n")
                || byte == UInt8(ascii: "\r") || byte == UInt8(ascii: ">") {
                break
            }
            index += 1
        }
        let range = start..<index
        switch range.count {
        case 1:
            return asciiEqualsLowercase(bytes, range, "a") ? .a : .other
        case 2:
            if asciiEqualsLowercase(bytes, range, "h3") { return .h3 }
            if asciiEqualsLowercase(bytes, range, "dl") { return .dl }
            if asciiEqualsLowercase(bytes, range, "dt") { return .dt }
            if asciiEqualsLowercase(bytes, range, "/a") { return .closeA }
            return .other
        case 3:
            if asciiEqualsLowercase(bytes, range, "/dl") { return .closeDL }
            if asciiEqualsLowercase(bytes, range, "/h3") { return .closeH3 }
            return .other
        default:
            return .other
        }
    }

    /// Scans the tag's attributes at the byte level, yielding raw byte ranges so unused attributes
    /// (such as multi-KB base64 `ICON` data) are skipped without decoding.
    private static func forEachAttribute(
        in bytes: UnsafeRawBufferPointer, _ start: Int, _ end: Int,
        _ body: (_ name: Range<Int>, _ value: Range<Int>) -> Void
    ) {
        var i = start
        // Past the tag name.
        while i < end, !isASCIIWhitespace(bytes[i]) { i += 1 }
        guard i < end else { return }
        while i < end {
            while i < end, isASCIIWhitespace(bytes[i]) { i += 1 }
            guard i < end else { break }
            let nameStart = i
            while i < end {
                let b = bytes[i]
                if isASCIIWhitespace(b) || b == UInt8(ascii: "=") || b == UInt8(ascii: ">") || b == UInt8(ascii: "/") {
                    break
                }
                i += 1
            }
            let nameEnd = i
            guard nameEnd > nameStart else { i += 1; continue }
            while i < end, isASCIIWhitespace(bytes[i]) { i += 1 }
            var valueStart = i
            var valueEnd = i
            if i < end, bytes[i] == UInt8(ascii: "=") {
                i += 1
                while i < end, isASCIIWhitespace(bytes[i]) { i += 1 }
                if i < end, bytes[i] == UInt8(ascii: "\"") || bytes[i] == UInt8(ascii: "'") {
                    let quote = bytes[i]
                    valueStart = i + 1
                    if let closing = find(quote, in: bytes, from: valueStart, upTo: end) {
                        valueEnd = closing
                        i = closing + 1
                    } else {
                        valueEnd = end
                        i = end
                    }
                } else {
                    valueStart = i
                    while i < end, !isASCIIWhitespace(bytes[i]) { i += 1 }
                    valueEnd = i
                }
            }
            body(nameStart..<nameEnd, valueStart..<valueEnd)
        }
    }

    /// The text up to `closing` (or the next tag that ends it), and the index after.
    private static func text(until closing: Tag, _ bytes: UnsafeRawBufferPointer, from start: Int) -> (String, Int) {
        var index = start
        while let open = find(UInt8(ascii: "<"), in: bytes, from: index) {
            guard let close = find(UInt8(ascii: ">"), in: bytes, from: open + 1) else { break }
            let found = tag(bytes, open + 1, close)
            if found == closing || found == .dt || found == .dl || found == .closeDL {
                let text = String(decoding: bytes[start..<open], as: UTF8.self)
                return (text, found == closing ? close + 1 : open)
            }
            index = close + 1
        }
        return (String(decoding: bytes[start..<bytes.count], as: UTF8.self), bytes.count)
    }

    private static func skipText(until closing: Tag, _ bytes: UnsafeRawBufferPointer, from start: Int) -> Int {
        var index = start
        while let open = find(UInt8(ascii: "<"), in: bytes, from: index) {
            guard let close = find(UInt8(ascii: ">"), in: bytes, from: open + 1) else { break }
            let found = tag(bytes, open + 1, close)
            if found == closing || found == .dt || found == .dl || found == .closeDL {
                return found == closing ? close + 1 : open
            }
            index = close + 1
        }
        return bytes.count
    }
}
