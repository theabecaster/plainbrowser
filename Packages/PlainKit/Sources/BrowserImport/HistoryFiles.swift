import BrowserCore
import Foundation
import Storage

/// History files Plain reads: Safari's export (`History.json`, one entry per address with its
/// visit count) and Google Takeout's Chrome history (`BrowserHistory.json`, one entry per visit).
/// Both are recognized by their content, never their file name (Safari's names are localized).
nonisolated enum HistoryFile {
    /// Safari's history file: `metadata.data_type == "history"`, a `history` array.
    /// - Parameters:
    ///   - now: pages last seen before a year ago (`FixedChoices.historyMaxAge`) are left out:
    ///     maintenance would remove them.
    static func safari(_ object: [String: Any], now: Date, limit: Int = FixedChoices.importMaxRecords) -> [ImportedPage]? {
        guard let metadata = object["metadata"] as? [String: Any], metadata["data_type"] as? String == "history",
              let entries = object["history"] as? [Any]
        else { return nil }
        let cutoff = now.addingTimeInterval(-FixedChoices.historyMaxAge)
        var pages: [String: ImportedPage] = [:]
        for case let entry as [String: Any] in entries.prefix(limit) {
            // A redirect's first hops: the page it ended on has its own entry.
            if entry["destination_url"] is String { continue }
            let count = min(max(1, (entry["visits_count"] as? NSNumber)?.intValue ?? 1), FixedChoices.importMaxVisitCount)
            // A page whose only visit failed was never seen.
            if (entry["latest_visit_was_load_failure"] as? Bool) == true, count <= 1 { continue }
            guard let address = entry["url"] as? String, let url = ImportURL.page(address),
                  let micros = (entry["time_usec"] as? NSNumber)?.doubleValue, let date = ImportDates.micros(micros),
                  date >= cutoff
            else { continue }
            let page = ImportedPage(url: url, title: ImportText.title(entry["title"] as? String), date: date, count: count)
            let key = url.absoluteString
            if let kept = pages[key], kept.date >= date { continue }
            pages[key] = page
        }
        return newest(Array(pages.values), limit: FixedChoices.historyMaxPlaces)
    }

    /// Google Takeout's Chrome history: a `Browser History` array, one entry per visit, kept as
    /// visits at their own dates.
    static func takeout(_ object: [String: Any], now: Date, limit: Int = FixedChoices.importMaxRecords) -> [ImportedPage]? {
        guard let entries = object["Browser History"] as? [Any] else { return nil }
        let cutoff = now.addingTimeInterval(-FixedChoices.historyMaxAge)
        var visits: [ImportedPage] = []
        var addresses: Set<String> = []
        for case let entry as [String: Any] in entries.prefix(limit) {
            guard let address = entry["url"] as? String, let url = ImportURL.page(address),
                  let micros = (entry["time_usec"] as? NSNumber)?.doubleValue, let date = ImportDates.micros(micros),
                  date >= cutoff
            else { continue }
            visits.append(ImportedPage(url: url, title: ImportText.title(entry["title"] as? String), date: date))
            addresses.insert(url.absoluteString)
        }
        visits.sort { $0.date > $1.date }
        guard addresses.count > FixedChoices.historyMaxPlaces else { return visits }
        // Only the newest pages fit in history; their visits stay, the others' go.
        var kept: Set<String> = []
        for visit in visits where kept.count < FixedChoices.historyMaxPlaces { kept.insert(visit.url.absoluteString) }
        return visits.filter { kept.contains($0.url.absoluteString) }
    }

    private static func newest(_ pages: [ImportedPage], limit: Int) -> [ImportedPage] {
        let sorted = pages.sorted { $0.date > $1.date }
        return Array(sorted.prefix(limit))
    }
}

/// Addresses Plain imports: web pages only.
nonisolated enum ImportURL {
    /// `text` as a web page's URL: `http` or `https` with a host, at most
    /// `FixedChoices.importMaxURLLength` long. Bookmarklets, `place:`, `chrome://`, `file:` and
    /// the like are left out: they aren't pages Plain can open.
    static func page(_ text: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.utf8.count <= FixedChoices.importMaxURLLength, let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host(), !host.isEmpty
        else { return nil }
        return url
    }
}

nonisolated enum ImportDates {
    /// Microseconds since 1970 (Safari and Takeout), or nil when out of any sensible range.
    static func micros(_ value: Double) -> Date? { value.isFinite ? seconds(value / 1_000_000) : nil }

    /// Seconds since 1970 (`ADD_DATE`); some exporters write microseconds or milliseconds.
    static func seconds(_ value: Double) -> Date? {
        guard value.isFinite else { return nil }
        var seconds = value
        while seconds > 10_000_000_000 { seconds /= 1_000 }
        // 1990 to a day from now: anything else is a broken date.
        guard seconds > 631_152_000, seconds < Date().timeIntervalSince1970 + 86_400 else { return nil }
        return Date(timeIntervalSince1970: seconds)
    }
}

nonisolated enum ImportText {
    /// A title as Plain keeps it: tags and entities gone, white space folded, cut to
    /// `FixedChoices.importMaxTitleLength`; nil when nothing is left.
    static func title(_ raw: String?) -> String? {
        guard var text = raw else { return nil }
        if text.contains("<") { text = text.replacingOccurrences(of: "<[^>]*>", with: "", options: .regularExpression) }
        text = decodeEntities(text)
        let folded = text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ")
        guard !folded.isEmpty else { return nil }
        return String(folded.prefix(FixedChoices.importMaxTitleLength))
    }

    static func decodeEntities(_ text: String) -> String {
        guard text.contains("&") else { return text }
        var result = ""
        result.reserveCapacity(text.count)
        var index = text.startIndex
        while index < text.endIndex {
            let character = text[index]
            guard character == "&", let semicolon = text[index...].prefix(12).firstIndex(of: ";") else {
                result.append(character)
                index = text.index(after: index)
                continue
            }
            let name = text[text.index(after: index)..<semicolon]
            if let decoded = entity(name) {
                result.append(decoded)
                index = text.index(after: semicolon)
            } else {
                result.append(character)
                index = text.index(after: index)
            }
        }
        return result
    }

    private static func entity(_ name: Substring) -> Character? {
        switch name {
        case "amp": return "&"
        case "lt": return "<"
        case "gt": return ">"
        case "quot": return "\""
        case "apos": return "'"
        case "nbsp": return " "
        default:
            guard name.first == "#" else { return nil }
            let digits = name.dropFirst()
            let value = digits.first == "x" || digits.first == "X"
                ? UInt32(digits.dropFirst(), radix: 16) : UInt32(digits, radix: 10)
            return value.flatMap(Unicode.Scalar.init).map(Character.init)
        }
    }
}
