import Foundation

/// Finds open tabs by what the user types, with the same rules the address bar's history rows
/// use (`HistoryQuery` in Storage, docs/decisions.md "Frecency-ordered history index"), so a tab
/// and a visited page match the same text: the scheme and `www.` are dropped; text shorter than
/// `FixedChoices.minTitleSearchLength` matches only addresses whose first word starts with it;
/// longer text matches when every typed word, as a run of its words with the last one a prefix,
/// is in the title's words or the address's (docs/decisions.md, "Find an open tab").
///
/// Words are cut as SQLite's FTS5 `unicode61` tokenizer cuts them (letters and digits, the rest
/// separates) with case and diacritics folded, so "Café" matches "cafe". Pure and in memory:
/// tabs live in `TabStore`, never in the database (private tabs never touch it).
public enum OpenTabSearch {
    /// One open tab that may be offered.
    public struct Candidate: Hashable, Sendable {
        public var id: TabID
        public var url: URL
        public var title: String?
        public var lastActiveAt: Date
        /// The tab is in another window of the app (its row says so, and a pick brings that
        /// window forward).
        public var isInOtherWindow: Bool

        public init(id: TabID, url: URL, title: String?, lastActiveAt: Date, isInOtherWindow: Bool = false) {
            self.id = id
            self.url = url
            self.title = title
            self.lastActiveAt = lastActiveAt
            self.isInOtherWindow = isInOtherWindow
        }
    }

    /// How a tab matched, best first.
    public enum Strength: Int, Comparable, Sendable {
        /// The typed text is the tab's whole address.
        case exact = 0
        /// The tab's address starts with the typed text.
        case addressPrefix = 1
        /// Every typed word is in the title or the address.
        case words = 2

        public static func < (lhs: Strength, rhs: Strength) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    public struct Match: Hashable, Sendable {
        public var candidate: Candidate
        public var strength: Strength
    }

    /// Typed text, cut the way the history query cuts it.
    public struct Query: Sendable {
        /// Without control characters, the scheme and `www.`; trimmed.
        public let text: String
        /// Each typed word as its folded words (only words with a letter or digit).
        let phrases: [[String]]
        /// Too short for titles: only addresses whose first word starts with it.
        let addressesOnly: Bool
        /// The text as the start of an address, lowercased; nil with spaces in it.
        let addressPrefix: String?

        public init(_ typed: String) {
            // Control characters become spaces (as `HistoryQuery`).
            var text = String(String.UnicodeScalarView(typed.unicodeScalars.map {
                CharacterSet.controlCharacters.contains($0) ? " " : $0
            })).trimmingCharacters(in: .whitespacesAndNewlines)
            for scheme in ["https://", "http://"] {
                if let range = text.range(of: scheme, options: [.anchored, .caseInsensitive]) {
                    text.removeSubrange(range)
                    break
                }
            }
            if let range = text.range(of: "www.", options: [.anchored, .caseInsensitive]) {
                text.removeSubrange(range)
            }
            self.text = text
            addressPrefix = text.isEmpty || text.contains(where: \.isWhitespace) ? nil : text.lowercased()
            let phrases = text.split(whereSeparator: \.isWhitespace)
                .filter { $0.contains { $0.isLetter || $0.isNumber } }
                .map { OpenTabSearch.words(of: String($0)) }
                .filter { !$0.isEmpty }
            addressesOnly = text.count < FixedChoices.minTitleSearchLength
            // One letter matches only the address's first word (`address : ^ "g"*`).
            self.phrases = addressesOnly ? Array(phrases.prefix(1)) : phrases
        }

        public var isEmpty: Bool { phrases.isEmpty }
    }

    /// A tab's words, folded once and kept while its address and title stay the same
    /// (`Index`): a keystroke then only compares words.
    struct Folded: Sendable {
        var url: URL
        var title: String?
        var titleWords: [String]
        var addressWords: [String]
        /// The address as history keeps it (`searchableAddress`), lowercased.
        var address: String

        /// Folded from `tab`'s present address and title, scalar for scalar: Swift's `==` takes
        /// "ή" and "η" + U+0301 as equal, which the tokenizer cuts differently.
        func isCurrent(for tab: Candidate) -> Bool {
            url == tab.url && title?.unicodeScalars.elementsEqual(tab.title?.unicodeScalars ?? "".unicodeScalars) ?? (tab.title == nil)
        }
    }

    /// The folded words of the tabs seen so far, by tab. Reading it is all a keystroke costs;
    /// a tab is folded again only when its address or title changed. Lives on the caller's
    /// actor (the shell's main actor) for one search session.
    public struct Index: Sendable {
        private var folded: [TabID: Folded] = [:]

        public init() {}

        /// The tabs in `candidates` that match `query`, best first: exact address, then addresses
        /// starting with the text, then words; each group by most recently active. At most `limit`.
        ///
        /// `foldsMissing` false (the shell's keystrokes): nothing is folded here. A tab whose
        /// title or address changed since it was folded matches by its words as they were, and a
        /// tab never folded is left out; the caller folds `stale(in:)` off its actor and asks
        /// again (`warmed`, `adopt`), so a keystroke only ever compares words.
        public mutating func matches(_ query: Query, in candidates: [Candidate], limit: Int, foldsMissing: Bool = true) -> [Match] {
            guard !query.isEmpty, limit > 0 else { return [] }
            var found: [Match] = []
            var seen = Set<TabID>()
            for candidate in candidates where seen.insert(candidate.id).inserted {
                let words: Folded
                if foldsMissing {
                    words = fold(candidate)
                } else if let known = folded[candidate.id] {
                    words = known
                } else {
                    continue
                }
                let tab = words
                guard let strength = OpenTabSearch.strength(of: tab, for: query) else { continue }
                found.append(Match(candidate: candidate, strength: strength))
            }
            // Drop the words of tabs no longer listed, so the index never grows past the tabs.
            if folded.count > seen.count * 2 + 16 { folded = folded.filter { seen.contains($0.key) } }
            found.sort { lhs, rhs in
                if lhs.strength != rhs.strength { return lhs.strength < rhs.strength }
                if lhs.candidate.lastActiveAt != rhs.candidate.lastActiveAt {
                    return lhs.candidate.lastActiveAt > rhs.candidate.lastActiveAt
                }
                return lhs.candidate.id.uuidString < rhs.candidate.id.uuidString
            }
            return Array(found.prefix(limit))
        }

        /// An index with `candidates` folded, made off the caller's actor ahead of the first
        /// keystroke (the field taking focus), so that keystroke only compares words.
        @concurrent
        public static func warmed(_ candidates: [Candidate]) async -> Index {
            var index = Index()
            for candidate in candidates { _ = index.fold(candidate) }
            return index
        }

        /// Takes from `other` (a warm-up) the folded tabs that are current for `tabs` (the tabs as
        /// the store has them now) where this index has none current: whichever of the two folded
        /// a tab's present title and address wins, so neither an older warm-up nor an older
        /// keystroke's words stay in place of current ones.
        public mutating func adopt(_ other: Index, current tabs: [Candidate]) {
            for tab in tabs {
                if let mine = folded[tab.id], mine.isCurrent(for: tab) { continue }
                guard let theirs = other.folded[tab.id], theirs.isCurrent(for: tab) else { continue }
                folded[tab.id] = theirs
            }
        }

        /// The tabs in `candidates` whose words are missing or out of date (a new tab, a title
        /// that arrived or changed, a new address): what a warm-up folds.
        public func stale(in candidates: [Candidate]) -> [Candidate] {
            candidates.filter { candidate in !(folded[candidate.id]?.isCurrent(for: candidate) ?? false) }
        }

        private mutating func fold(_ candidate: Candidate) -> Folded {
            if let known = folded[candidate.id], known.isCurrent(for: candidate) { return known }
            let address = OpenTabSearch.searchableAddress(candidate.url)
            let tab = Folded(
                url: candidate.url, title: candidate.title,
                titleWords: OpenTabSearch.words(of: candidate.title ?? ""),
                addressWords: OpenTabSearch.words(of: address),
                address: address.lowercased()
            )
            folded[candidate.id] = tab
            return tab
        }
    }

    /// One search, no index kept (tests, the Search Tabs sheet's few keystrokes).
    public static func matches(_ text: String, in candidates: [Candidate], limit: Int) -> [Match] {
        var index = Index()
        return index.matches(Query(text), in: candidates, limit: limit)
    }

    static func strength(of tab: Folded, for query: Query) -> Strength? {
        if query.addressesOnly {
            // `address : ^ "g"*`: the address's first word starts with it.
            guard let first = query.phrases.first?.first, tab.addressWords.first?.hasPrefix(first) == true else { return nil }
            return tab.address.hasPrefix(query.addressPrefix ?? "\u{0}") ? .addressPrefix : .words
        }
        for phrase in query.phrases where !contains(phrase, in: tab.titleWords) && !contains(phrase, in: tab.addressWords) {
            return nil
        }
        guard let prefix = query.addressPrefix else { return .words }
        var typed = prefix
        while typed.hasSuffix("/") { typed.removeLast() }
        if !typed.isEmpty, tab.address == typed { return .exact }
        return tab.address.hasPrefix(prefix) ? .addressPrefix : .words
    }

    /// `phrase`'s words in a row in `words`, the last one a prefix (an FTS5 prefix phrase).
    static func contains(_ phrase: [String], in words: [String]) -> Bool {
        guard let last = phrase.last, words.count >= phrase.count else { return false }
        let head = phrase.dropLast()
        for start in 0...(words.count - phrase.count) {
            var all = true
            for (offset, word) in head.enumerated() where words[start + offset] != word {
                all = false
                break
            }
            if all, words[start + head.count].hasPrefix(last) { return true }
        }
        return false
    }

    /// Words as FTS5's `unicode61` tokenizer with `remove_diacritics 2` makes them: runs of
    /// letters, digits (and private-use characters), case-folded, diacritics removed only from
    /// Latin letters ("Café" is "cafe", "Αθήνα" stays "αθήνα", "й" stays "й"), as SQLite does.
    static func words(of text: String) -> [String] {
        guard !text.isEmpty else { return [] }
        var words: [String] = []
        var buffer: [UInt8] = []
        buffer.reserveCapacity(32)
        func flush() {
            if !buffer.isEmpty {
                words.append(String(decoding: buffer, as: UTF8.self))
                buffer.removeAll(keepingCapacity: true)
            }
        }
        // Scalars as written, as SQLite reads them: a precomposed Latin letter loses its accent,
        // a separate combining mark is dropped, a precomposed non-Latin letter stays itself.
        for scalar in text.unicodeScalars {
            let value = scalar.value
            if value < 0x80 {
                if (value >= 0x61 && value <= 0x7A) || (value >= 0x30 && value <= 0x39) {
                    buffer.append(UInt8(value))
                } else if value >= 0x41 && value <= 0x5A {
                    buffer.append(UInt8(value | 0x20))
                } else {
                    flush()
                }
                continue
            }
            switch scalar.properties.generalCategory {
            case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
                 .decimalNumber, .letterNumber, .otherNumber, .privateUse:
                let lower = String(scalar).lowercased()
                if isLatin(scalar) {
                    buffer.append(contentsOf: lower.folding(options: .diacriticInsensitive, locale: nil).utf8)
                } else {
                    buffer.append(contentsOf: lower.utf8)
                }
            case .nonspacingMark, .spacingMark, .enclosingMark:
                // A combining mark: FTS5 drops it inside a word.
                continue
            default:
                flush()
            }
        }
        flush()
        return words
    }

    /// Latin letters, whose diacritics `unicode61` removes (Basic Latin through Latin Extended-B,
    /// and Latin Extended Additional).
    private static func isLatin(_ scalar: Unicode.Scalar) -> Bool {
        let value = scalar.value
        return value < 0x250 || (0x1E00...0x1EFF).contains(value)
    }

    /// The address as history indexes it (Storage's `HistoryPlace.searchableAddress`): no
    /// scheme, no `www.`, no fragment, no trailing slash, percent escapes decoded.
    public static func searchableAddress(_ url: URL) -> String {
        var text = url.absoluteString
        if let scheme = url.scheme, let range = text.range(of: scheme + "://", options: [.anchored, .caseInsensitive]) {
            text.removeSubrange(range)
        }
        if text.lowercased().hasPrefix("www.") { text.removeFirst(4) }
        if let hash = text.firstIndex(of: "#") { text = String(text[..<hash]) }
        while text.hasSuffix("/") { text.removeLast() }
        return text.removingPercentEncoding ?? text
    }
}

/// The address bar's rows with open tabs among them (docs/state-rules.md, "Search field"): the
/// tabs first, nearest the field, then the page rows left after any with a tab's address, then
/// the searches. Tabs take page rows' places, so pages and tabs together stay within
/// `FixedChoices.maxPageSuggestions` and the whole list within `maxAddressBarSuggestions`.
public enum OpenTabSuggestions {
    public static func merge(
        tabs: [OpenTabSearch.Match],
        suggestions: [AddressBarSuggestion],
        maxPages: Int = FixedChoices.maxPageSuggestions,
        maxTotal: Int = FixedChoices.maxAddressBarSuggestions
    ) -> (tabs: [OpenTabSearch.Match], rest: [AddressBarSuggestion]) {
        let shownTabs = Array(tabs.prefix(min(maxPages, maxTotal)))
        guard !shownTabs.isEmpty else { return ([], suggestions) }
        let taken = Set(shownTabs.map { AddressBarSuggestions.addressKey($0.candidate.url) })
        var pagesLeft = maxPages - shownTabs.count
        var rest: [AddressBarSuggestion] = []
        for suggestion in suggestions where shownTabs.count + rest.count < maxTotal {
            switch suggestion {
            case .page(let url, _, _, _):
                guard pagesLeft > 0, !taken.contains(AddressBarSuggestions.addressKey(url)) else { continue }
                pagesLeft -= 1
                rest.append(suggestion)
            case .search:
                rest.append(suggestion)
            }
        }
        return (shownTabs, rest)
    }
}
