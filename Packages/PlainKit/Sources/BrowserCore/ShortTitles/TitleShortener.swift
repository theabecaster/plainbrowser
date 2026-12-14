import Foundation

/// A page title cut down for a row too narrow for it: the words that tell the page apart, and the
/// site's name as the title spelled it. The full title stays the truth everywhere else (history,
/// search, share, VoiceOver); this is only what a cut row shows (docs/decisions.md, "Short tab
/// titles").
public struct ShortTitle: Sendable, Equatable, Hashable {
    /// Who wrote `core`.
    public enum Source: Sendable, Equatable, Hashable {
        /// `TitleShortener`'s rules: no model, the same on every phone.
        case rules
        /// Apple's on-device model, checked by `ShortTitleGuard`.
        case model
    }

    /// The page's own words, without the site's name: "Swift (programming language)".
    public var core: String
    /// The site's name as the title spelled it ("Wikipedia", "Amazon"), when the title carried
    /// it; a row with room shows "core – site".
    public var site: String?
    public var source: Source

    public init(core: String, site: String?, source: Source = .rules) {
        self.core = core
        self.site = site
        self.source = source
    }

    /// The texts a row tries, longest first, after the full title: "core – site", then "core".
    /// Repeats and texts no shorter than `full` are left out.
    public func candidates(after full: String) -> [String] {
        var list: [String] = []
        if let site, !site.isEmpty { list.append("\(core) \(FixedChoices.shortTitleSiteSeparator) \(site)") }
        list.append(core)
        var seen: Set<String> = [full]
        return list.filter { $0.count < full.count && seen.insert($0).inserted }
    }
}

/// Shortens page titles by rule, with no model: the site's name and its separators come off the
/// ends, boilerplate goes, and an over-long title keeps its first clause. Pure and fast (a few
/// microseconds), the same on every phone; Apple's model only improves on it where it can run
/// (`ShortTitles`). Measured on the corpus in `TitleShortenerCorpus` (docs/research/notes.md,
/// "Short tab titles").
public enum TitleShortener {
    /// The separators titles put between the page's words and the site's name, widest first.
    static let separators = [" | ", " – ", " — ", " - ", " · ", " • ", " :: ", " : ", " » ", " // ", " / ", " ~ "]

    private static let unreadPrefixRegex = try! NSRegularExpression(pattern: #"^\(\d+\+?\)\s+"#)
    private static let issueNumberRegex = try! NSRegularExpression(pattern: #"^(issue|pull request|discussion|mls|item|no\.?) ?#\s?\d+"#)
    private static let repoOrCommunityRegex = try! NSRegularExpression(pattern: #"^(r/|u/)?[\w.-]+/[\w.-]+$|^(r|u)/[\w-]+$"#)
    private static let bareHostRegex = try! NSRegularExpression(pattern: #"^[\w-]+(\.[a-z]{2,})+$"#)
    private static let fillerWords: Set<Substring> = Set(FixedChoices.shortTitleFillerWords.map { Substring($0) })

    private static func firstRange(of regex: NSRegularExpression, in text: String) -> Range<String.Index>? {
        guard let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
        return Range(match.range, in: text)
    }

    /// The short title for a page at `url`.
    public static func shorten(_ title: String, url: URL?) -> ShortTitle {
        let path = url?.path() ?? ""
        let isRoot = (path.isEmpty || path == "/") && (url?.query() ?? "").isEmpty
        return shorten(title, host: url?.host(), isSiteRoot: isRoot)
    }

    /// - Parameter isSiteRoot: the page is the site's front page, whose title is the site's name and
    ///   its slogan ("Reddit - Dive into anything"): the name is the short title.
    public static func shorten(_ title: String, host: String?, isSiteRoot: Bool = false) -> ShortTitle {
        let clean = normalized(title)
        let site = SiteName(host: host)
        var segments = split(clean)
        guard !segments.isEmpty else { return ShortTitle(core: clean, site: nil) }
        var siteText: String?

        // A label before a colon: the site ("Amazon.com: …"), a person or group on the site
        // ("Tim Cook on X: …", "r/swift on Reddit: …"), or a news label ("Live updates: …").
        if let colon = segments[0].range(of: ": ") {
            let head = String(segments[0][..<colon.lowerBound])
            let rest = String(segments[0][colon.upperBound...]).trimmingCharacters(in: .whitespaces)
            if !rest.isEmpty {
                if site.matches(head) {
                    siteText = site.displayName(head)
                    segments[0] = rest
                } else if let who = site.matches(trailingOn: head) {
                    siteText = site.displayName(head)
                    segments[0] = who.hasPrefix("r/") || who.hasPrefix("u/") ? rest : "\(who): \(rest)"
                } else if FixedChoices.shortTitleLabels.contains(head.lowercased()) {
                    segments[0] = rest
                }
            }
        }
        // Site segments at the end, else at the start, as long as page words remain. A title with
        // the site at its end has the page's own words first ("Apple Event - September 9 - Apple
        // Newsroom"), so nothing more comes off its front.
        var trailing = false
        while segments.count > 1, let last = segments.last, site.matches(last) {
            siteText = siteText ?? site.displayName(last)
            segments.removeLast()
            trailing = true
        }
        while !trailing, segments.count > 1, let first = segments.first, site.matches(first) {
            siteText = siteText ?? site.displayName(first)
            segments.removeFirst()
        }
        // Furniture around the page's words, while other words remain.
        for index in segments.indices.reversed() where segments.count > 1 {
            if isFurniture(segments[index], at: index) { segments.remove(at: index) }
        }

        // The page's words: the first piece, with the next when the first is only a name
        // ("Migraine – Symptoms and causes", "Joe's Pizza – New York, NY").
        var core = segments[0]
        if segments.count > 1, wordCount(core) <= 2, wordCount(segments[1]) >= 2 {
            core += " \(FixedChoices.shortTitleSiteSeparator) " + segments[1]
        }
        if let on = site.matches(trailingOn: core) { core = on }
        if let dot = core.range(of: ". ", options: .backwards), site.matches(String(core[dot.upperBound...])) {
            core = String(core[..<dot.lowerBound])
        }
        core = withoutFillerParenthesis(core)
        core = firstClause(of: core)
        core = core.trimmingCharacters(in: CharacterSet(charactersIn: " :-–—|·•")).trimmingCharacters(in: .whitespaces)
        if core.isEmpty { core = clean }
        // A front page, or one titled only "Home": the site's name says it.
        if let name = siteText, isSiteRoot || isBoilerplate(core) {
            return ShortTitle(core: name, site: nil)
        }
        // A title that is only the site's name ("YouTube") has no site to add.
        if site.matches(core) { siteText = nil }
        return ShortTitle(core: core, site: siteText)
    }

    // MARK: Steps

    /// One line, single spaces, no zero-width marks, no unread count in front ("(3) Inbox").
    static func normalized(_ title: String) -> String {
        var text = String(String.UnicodeScalarView(title.unicodeScalars.filter {
            !["\u{200B}", "\u{200C}", "\u{200D}", "\u{FEFF}", "\u{200E}", "\u{200F}"].contains($0)
        }))
        text = text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ")
        if text.hasPrefix("("), let range = firstRange(of: unreadPrefixRegex, in: text) { text.removeSubrange(range) }
        return text
    }

    /// The title cut at its separators (the separators themselves dropped).
    static func split(_ text: String) -> [String] {
        var parts = [text]
        for separator in separators where text.contains(separator) {
            var next: [String] = []
            next.reserveCapacity(parts.count)
            for part in parts {
                if part.contains(separator) {
                    next.append(contentsOf: part.components(separatedBy: separator))
                } else {
                    next.append(part)
                }
            }
            parts = next
        }
        return parts.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    /// Words a site puts in its titles that say nothing about the page.
    static func isBoilerplate(_ segment: String) -> Bool {
        let key = segment.lowercased().trimmingCharacters(in: .punctuationCharacters)
        return FixedChoices.shortTitleBoilerplate.contains(key)
    }

    /// A piece of a title that is not the page's words: boilerplate, a news label ("Opinion"), a
    /// tag in front ("swift - …"; letters only, so "1984 - George Orwell" keeps the book), an author ("by Jane Doe"), an issue or listing number, a repo
    /// or community name after the title, a keyword list, or an address the row already shows.
    static func isFurniture(_ segment: String, at index: Int) -> Bool {
        if isBoilerplate(segment) || isAddress(segment) { return true }
        let lower = segment.lowercased()
        if FixedChoices.shortTitleLabels.contains(lower) { return true }
        if index == 0, !segment.contains(" "), segment == lower, segment.count <= 20,
           segment.allSatisfy({ $0.isASCII && ($0.isLetter || "-+#.".contains($0)) }) { return true }
        if index > 0, lower.split(separator: " ").contains(where: { $0 == "documentation" || $0 == "docs" }) { return true }
        if lower.hasPrefix("by ") { return true }
        if lower.utf8.contains(UInt8(ascii: "#")), firstRange(of: issueNumberRegex, in: lower) != nil { return true }
        if index > 0, segment.utf8.contains(UInt8(ascii: "/")), firstRange(of: repoOrCommunityRegex, in: segment) != nil { return true }
        if index > 0, segment.components(separatedBy: ", ").count > 3 { return true }
        return false
    }

    /// An email address or a bare host ("abe@gmail.com", "example.com"): the account or site,
    /// already shown elsewhere in the row.
    static func isAddress(_ segment: String) -> Bool {
        !segment.contains(" ") && !segment.contains("/")
            && (segment.contains("@") || (segment.utf8.contains(UInt8(ascii: ".")) && firstRange(of: bareHostRegex, in: segment) != nil))
    }

    /// A parenthesis at the end that only sells ("(Official Music Video)", "(with Pictures)",
    /// "(Moist and Delicious!)", "(updated prices 2025)") comes off; one that names the thing
    /// ("(programming language)", "(2024)", "(16 GB)") stays.
    static func withoutFillerParenthesis(_ text: String) -> String {
        guard text.hasSuffix(")"), let open = text.range(of: " (", options: .backwards) else { return text }
        let inside = text[open.upperBound..<text.index(before: text.endIndex)].lowercased()
        let filler = inside.contains("!") || inside.split(whereSeparator: { !$0.isLetter }).contains { fillerWords.contains($0) }
        guard filler else { return text }
        let head = String(text[..<open.lowerBound])
        return head.isEmpty ? text : head
    }

    /// An over-long title (a store's product line, a headline with a dek) keeps its first clause,
    /// cut at a colon, a comma, " with ", " for " or a dash, when what stays still reads as a name.
    static func firstClause(of text: String) -> String {
        guard wordCount(text) > FixedChoices.shortTitleLongWords else { return text }
        let cuts: [(String, Int)] = [
            (": ", 1), (", ", FixedChoices.shortTitleMinimumWords), (" with ", FixedChoices.shortTitleMinimumWords),
            (" With ", FixedChoices.shortTitleMinimumWords), (" for ", FixedChoices.shortTitleMinimumWords),
            (" For ", FixedChoices.shortTitleMinimumWords), ("; ", FixedChoices.shortTitleMinimumWords),
        ]
        var best: String.Index?
        for (cut, minimum) in cuts {
            guard let range = text.range(of: cut) else { continue }
            let head = String(text[..<range.lowerBound])
            // A one-word label before a colon ("Shop: …") is not the name; a repo ("owner/repo: …") is.
            let needed = cut == ": " && !head.contains("/") ? 2 : minimum
            guard wordCount(head) >= needed else { continue }
            if best == nil || range.lowerBound < best! { best = range.lowerBound }
        }
        guard let best else { return text }
        return String(text[..<best]).trimmingCharacters(in: .whitespaces)
    }

    static func wordCount(_ text: String) -> Int {
        text.split(whereSeparator: { $0.isWhitespace }).count
    }
}

/// The site's name read from its host, and whether a piece of a title names it.
struct SiteName {
    /// "amazon" for www.amazon.com, "bbc" for bbc.co.uk, "nytimes" for nytimes.com.
    let name: String?
    /// The registrable domain without dots: "amazoncom".
    let domain: String?

    init(host: String?) {
        guard let host = host?.lowercased(), !host.isEmpty else { name = nil; domain = nil; return }
        var labels = host.split(separator: ".").map(String.init)
        if labels.first == "www" || labels.first == "m" || labels.first == "mobile" { labels.removeFirst() }
        guard labels.count > 1 else { name = labels.first; domain = labels.first; return }
        let suffix = labels.removeLast()
        var tail = suffix
        if labels.count > 1, let last = labels.last, ["co", "com", "org", "net", "ac", "gov", "edu"].contains(last) {
            tail = labels.removeLast() + suffix
        }
        let found = labels.last.map { $0.filter { $0.isLetter || $0.isNumber } }
        name = (found?.isEmpty ?? true) ? nil : found
        domain = name.map { $0 + tail }
    }

    static func key(_ text: String) -> String {
        text.lowercased().folding(options: .diacriticInsensitive, locale: nil).filter { $0.isLetter || $0.isNumber }
    }

    /// Whether `segment` is the site's name: the name itself ("YouTube", "Amazon.com"), a short
    /// phrase that starts or ends with it ("Google Search", "BBC News", "The Verge"), or a name
    /// the host abbreviates ("The New York Times" on nytimes.com).
    func matches(_ segment: String) -> Bool {
        guard let name else { return false }
        let key = Self.key(segment)
        guard !key.isEmpty else { return false }
        if key == name || key == domain || key == "the" + name { return true }
        // A one-letter name (x.com) matches only itself.
        guard name.count > 1 else { return false }
        let words = segment.split(whereSeparator: { $0.isWhitespace }).map { Self.key(String($0)) }.filter { !$0.isEmpty }
        guard words.count <= FixedChoices.shortTitleSiteWords else { return false }
        if words.first == name || words.last == name || words.first == domain { return true }
        if words.count >= 2, name.count >= 4, Self.key(words.joined()).hasPrefix(name) { return true }
        // One word that is the name and then a non-Latin name for it ("Yahoo!天気・災害").
        if words.count == 1, name.count >= 4, key.hasPrefix(name), let next = key.dropFirst(name.count).first,
           !(next.isASCII && next.isLetter) { return true }
        // An abbreviation: the host's letters run through the words in order, from the first word's
        // first letter (nytimes in "The New York Times", wsj in "The Wall Street Journal").
        let content = words.first == "the" ? Array(words.dropFirst()) : words
        guard content.count >= 2, let first = content.first?.first, first == name.first else { return false }
        return Self.isSubsequence(name, of: content.joined()) && Self.initialsCover(name, words: content)
    }

    /// "Topic on Site" (as Reddit and X write it) or "query at Site" (DuckDuckGo): the topic, or nil.
    func matches(trailingOn segment: String) -> String? {
        for joiner in [" on ", " at "] {
            guard let range = segment.range(of: joiner, options: .backwards) else { continue }
            guard matches(String(segment[range.upperBound...])) else { continue }
            let head = segment[..<range.lowerBound].trimmingCharacters(in: .whitespaces)
            if !head.isEmpty { return head }
        }
        return nil
    }

    private static let tldSuffixRegex = try! NSRegularExpression(pattern: #"\.[a-z]{2,4}(\.[a-z]{2})?$"#, options: [.caseInsensitive])

    /// The site's name for the row: "Amazon.com" reads "Amazon", "r/swift on Reddit" reads
    /// "Reddit", "Wikipedia, la enciclopedia libre" reads "Wikipedia", "Instagram photos and
    /// videos" reads "Instagram".
    func displayName(_ segment: String) -> String {
        var text = segment
        for joiner in [" on ", " at "] {
            if let range = text.range(of: joiner, options: .backwards), matches(String(text[range.upperBound...])) {
                text = String(text[range.upperBound...])
            }
        }
        if let comma = text.range(of: ", ") { text = String(text[..<comma.lowerBound]) }
        let words = text.split(separator: " ")
        if words.count > 3, let first = words.first, Self.key(String(first)) == name { text = String(first) }
        if text.utf8.contains(UInt8(ascii: ".")),
           let match = Self.tldSuffixRegex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
           let dot = Range(match.range, in: text),
           text.distance(from: text.startIndex, to: dot.lowerBound) > 3 {
            text.removeSubrange(dot)
        }
        return text
    }

    static func isSubsequence(_ needle: String, of haystack: String) -> Bool {
        var index = haystack.startIndex
        for character in needle {
            guard let found = haystack[index...].firstIndex(of: character) else { return false }
            index = haystack.index(after: found)
        }
        return true
    }

    /// Every word's first letter is in the name in order: an abbreviation uses each word.
    static func initialsCover(_ name: String, words: [String]) -> Bool {
        isSubsequence(String(words.compactMap(\.first)), of: name)
    }
}
