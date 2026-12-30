import Foundation

/// One mention (protocol §9 `mention_ranges`): offsets are UTF-16 units of the body's `text` as
/// sent.
public struct MentionRange: Hashable, Sendable {
    public let account: ID16
    /// UTF-16 units.
    public let start: Int
    public let length: Int

    public init(account: ID16, start: Int, length: Int) {
        self.account = account
        self.start = start
        self.length = length
    }

    public var end: Int { start + length }
    public var nsRange: NSRange { NSRange(location: start, length: length) }
}

/// The rules of `mention_ranges`. Ranges never make a body `malformed`: what fails is left out and
/// the words show as plain text.
public enum MessageMentions {
    public static let maxRanges = MessagesRules.maxGroupMembers
    /// A range's longest span: a name of 64 scalars, every one outside the BMP, is 128 units.
    public static let maxLength = 256
    public static let member = "mention_ranges"

    /// The valid ranges of a body, against its own `text`. Empty when the text rules changed the
    /// text: the offsets would point elsewhere.
    public static func ranges(inBody bytes: Data) -> [MentionRange] {
        guard let json = try? StrictJSON.parse(bytes) else { return [] }
        return ranges(inBody: json)
    }

    public static func ranges(inBody json: JSONValue) -> [MentionRange] {
        guard let list = json.member(member), let raw = json.member("text"),
              case .string(let text) = raw
        else { return [] }
        return ranges(list, rawText: text)
    }

    static func ranges(_ list: JSONValue, rawText: String) -> [MentionRange] {
        guard case .array(let items) = list, items.count <= maxRanges else { return [] }
        // Compared scalar by scalar: `String`'s `==` takes "e\u{301}" for "é", though their offsets
        // differ.
        guard MessageText.sanitized(rawText).unicodeScalars.elementsEqual(rawText.unicodeScalars) else { return [] }
        var parsed = [MentionRange]()
        for item in items {
            guard case .object = item, case .string(let a)? = item.member("a"), a == a.lowercased(), let account = ID16(uuidString: a),
                  case .int(let s)? = item.member("s"), case .int(let l)? = item.member("l"),
                  s <= UInt64(Int32.max), l <= UInt64(maxLength)
            else { continue }
            parsed.append(MentionRange(account: account, start: Int(s), length: Int(l)))
        }
        return valid(parsed, in: rawText)
    }

    /// `valid(_:in:)` also refuses a range over a web address, so a mention that alerts is always
    /// one that shows.
    public static func accepted(_ ranges: [MentionRange], in text: String) -> [MentionRange] { valid(ranges, in: text) }

    private static let linkDetector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

    /// The web addresses in `text`. `explicit`: the words spell the scheme; a bare "robin.dev" is a
    /// link only where no mention covers it (a person may be called that).
    public static func links(in text: String) -> [(range: NSRange, url: URL, explicit: Bool)] {
        // Most messages: no detector run.
        guard mightContainLink(text), let linkDetector else { return [] }
        let ns = text as NSString
        return linkDetector.matches(in: text, range: NSRange(location: 0, length: ns.length)).compactMap { match in
            guard let url = match.url, let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http" else { return nil }
            return (match.range, url, ns.substring(with: match.range).range(of: "://") != nil)
        }
    }

    /// Fast prefilter for `links(in:)`: `"://"`, or a `.` between two host-label bytes (non-ASCII
    /// counts, for IDN). It may pass prose, but never misses a URL.
    static func mightContainLink(_ text: String) -> Bool {
        @inline(__always)
        func isHostByte(_ b: UInt8) -> Bool {
            (b >= 0x61 && b <= 0x7A) || (b >= 0x41 && b <= 0x5A) || (b >= 0x30 && b <= 0x39) || b >= 0x80
        }
        func scan(_ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
            let count = bytes.count
            guard count >= 3 else { return false }
            var i = 1
            let last = count - 1
            while i < last {
                let b = bytes[i]
                if b == 0x2E {
                    if isHostByte(bytes[i - 1]) && isHostByte(bytes[i + 1]) { return true }
                } else if b == 0x2F {
                    if bytes[i - 1] == 0x3A && bytes[i + 1] == 0x2F { return true }
                }
                i += 1
            }
            return false
        }
        if let found = text.utf8.withContiguousStorageIfAvailable(scan) { return found }
        var prev2: UInt8 = 0
        var prev1: UInt8 = 0
        var seen = 0
        for b in text.utf8 {
            if seen >= 2 {
                if prev1 == 0x2E && isHostByte(prev2) && isHostByte(b) { return true }
                if prev1 == 0x2F && prev2 == 0x3A && b == 0x2F { return true }
            }
            prev2 = prev1
            prev1 = b
            seen += 1
        }
        return false
    }

    /// Only accounts that were members when it was sent, never its sender.
    public static func ofMembers(_ ranges: [MentionRange], members: Set<ID16>, sender: ID16) -> [MentionRange] {
        ranges.filter { $0.account != sender && members.contains($0.account) }
    }

    /// The ranges that hold in `text`, in the one order every device uses: each alone (whole
    /// characters, words that are not blank, one line, no web address), then by start, each dropped
    /// when it overlaps one already kept.
    public static func valid(_ ranges: [MentionRange], in text: String) -> [MentionRange] {
        guard !ranges.isEmpty else { return [] }
        let ns = text as NSString
        let count = ns.length
        let links = links(in: text).filter(\.explicit).map(\.range)
        let alone = ranges.enumerated().filter { _, r in
            // Compared before any sum: a hostile start near Int.max never overflows.
            guard r.length >= 1, r.length <= maxLength, r.start >= 0, r.start <= count - r.length,
                  isBoundary(r.start, in: text), isBoundary(r.end, in: text)
            else { return false }
            let words = ns.substring(with: r.nsRange)
            // Something to see: not only spaces or invisible marks (a zero-width space).
            guard !words.contains(where: { $0 == "\n" || $0 == "\r" || $0 == "\u{2028}" || $0 == "\u{2029}" }),
                  words.unicodeScalars.contains(where: { !$0.properties.isWhitespace && !$0.properties.isDefaultIgnorableCodePoint })
            else { return false }
            return !links.contains { NSIntersectionRange($0, r.nsRange).length > 0 }
        }
        // One total order: start, then length, then place in the list.
        var out = [MentionRange]()
        for (_, r) in alone.sorted(by: { ($0.element.start, $0.element.length, $0.offset) < ($1.element.start, $1.element.length, $1.offset) })
        where r.start >= (out.last?.end ?? 0) {
            out.append(r)
        }
        return out
    }

    /// Whether a range's words name the reader (their name, or `@` and their handle, without case,
    /// after NFC): hidden or unrelated words never alert.
    public static func wordsName(_ words: String, name: String?, handle: String?) -> Bool {
        let w = words.precomposedStringWithCanonicalMapping
        if let name = MentionDisplay.mentionName(name: name, handle: handle),
           w.compare(name.precomposedStringWithCanonicalMapping, options: [.caseInsensitive]) == .orderedSame { return true }
        if let handle, !handle.isEmpty {
            for form in ["@" + handle, "@" + ShownName.bare(handle)] where w.compare(form, options: .caseInsensitive) == .orderedSame { return true }
        }
        return false
    }

    /// The ranges the sender supplied and the `@handle`s an old sender typed, in one set; supplied
    /// ranges win where they overlap. The `ping` rule and the bubble both read it, so a mention
    /// that alerts is always one that shows.
    public static func readerRanges(
        supplied: [MentionRange], text: String, listed: [ID16], handles: (ID16) -> String?
    ) -> [MentionRange] {
        let typed = listed.compactMap { a in handles(a).map { (account: a, handle: $0) } }
        let legacy = typed.isEmpty ? [] : handleRanges(in: text, handles: typed, besides: supplied)
        return valid(supplied + legacy, in: text)
    }

    /// Whether `ranges` (accepted, in `text`) hold a mention of `account` that may alert it.
    public static func mentionsReader(_ ranges: [MentionRange], text: String, account: ID16, name: String?, handle: String?) -> Bool {
        let ns = text as NSString
        return ranges.contains { $0.account == account && wordsName(ns.substring(with: $0.nsRange), name: name, handle: handle) }
    }

    public static func isBoundary(_ offset: Int, in text: String) -> Bool {
        let utf16 = text.utf16
        guard offset >= 0, offset <= utf16.count else { return false }
        if offset == 0 || offset == utf16.count { return true }
        let index = utf16.index(utf16.startIndex, offsetBy: offset)
        return index.samePosition(in: text) != nil
    }

    public static func json(_ ranges: [MentionRange]) -> [[String: Any]] {
        ranges.map { ["a": $0.account.uuidString, "s": $0.start, "l": $0.length] }
    }

    /// `@handle` typed in `text`, as protocol §8 "When `ping` stands" finds a mention. Ranges
    /// already given win where they overlap.
    public static func handleRanges(in text: String, handles: [(account: ID16, handle: String)], besides given: [MentionRange] = []) -> [MentionRange] {
        guard text.contains("@") else { return [] }
        let ns = text as NSString
        var found = [MentionRange]()
        for (account, handle) in handles where !handle.isEmpty {
            let needle = "@" + handle
            var from = 0
            while from < ns.length {
                let r = ns.range(of: needle, options: [.caseInsensitive, .literal], range: NSRange(location: from, length: ns.length - from))
                guard r.location != NSNotFound else { break }
                from = r.location + 1
                if r.location > 0, isHandleUnit(ns.character(at: r.location - 1), dot: true) { continue }
                if r.location + r.length < ns.length, isHandleUnit(ns.character(at: r.location + r.length), dot: false) { continue }
                // `@ana.dev`, `ana@x.com`: an address goes on after the dot, a sentence does not.
                if r.location + r.length + 1 < ns.length, ns.character(at: r.location + r.length) == 0x2E,
                   isHandleUnit(ns.character(at: r.location + r.length + 1), dot: false) { continue }
                found.append(MentionRange(account: account, start: r.location, length: r.length))
            }
        }
        var taken = given
        var fresh = [MentionRange]()
        for f in found.sorted(by: { $0.start < $1.start }) where !taken.contains(where: { $0.start < f.end && f.start < $0.end }) {
            fresh.append(f)
            taken.append(f)
        }
        // One per person: every reader, the NSE included, finds the same one.
        var seen = Set<ID16>()
        return valid(fresh, in: text).filter { seen.insert($0.account).inserted }
    }

    private static func isHandleUnit(_ u: unichar, dot: Bool) -> Bool {
        switch u {
        case 0x61...0x7A, 0x41...0x5A, 0x30...0x39, 0x5F: true
        case 0x2E: dot
        default: false
        }
    }
}

/// A message's text as a reader shows it, each mention drawn as its account's current name. Spans
/// are in the shown text's UTF-16 units.
public struct MentionDisplay: Sendable {
    public struct Span: Hashable, Sendable {
        public let account: ID16
        public let range: NSRange
        /// False: the person is unknown here (left, or never seen), so the sent words show.
        public let isNamed: Bool
    }

    public let text: String
    public let mentions: [Span]
    public let links: [(range: NSRange, url: URL)]

    /// Nil when nothing is left: the sent words show then.
    public static func mentionName(_ name: String?) -> String? {
        guard let name else { return nil }
        var flat = MessageText.sanitized(name)
        for breaker in ["\n", "\r", "\u{2028}", "\u{2029}"] { flat = flat.replacingOccurrences(of: breaker, with: " ") }
        flat = flat.trimmingCharacters(in: .whitespaces)
        // Something to see: never only spaces or invisible marks.
        guard flat.unicodeScalars.contains(where: { !$0.properties.isWhitespace && !$0.properties.isDefaultIgnorableCodePoint }) else { return nil }
        return flat
    }

    /// Their name, else their bare username. One rule for the composer, the bubble, the
    /// notification and the `ping` check.
    public static func mentionName(name: String?, handle: String?) -> String? {
        mentionName(name) ?? handle.flatMap { $0.isEmpty ? nil : mentionName(ShownName.bare($0)) }
    }

    /// - Parameters:
    /// - ranges: the accepted ranges, in the sent text.
    /// - name: the name to draw for a range; nil keeps its sent words. Only a range whose words
    ///   named that person when the message came gets one.
    public static func make(text: String, ranges: [MentionRange], name: (MentionRange, String) -> String?) -> MentionDisplay {
        let ranges = MessageMentions.valid(ranges, in: text)
        // A mention wins over a bare address it covers; an explicit one was never accepted under it.
        let sentLinks = MessageMentions.links(in: text).filter { link in
            !ranges.contains { NSIntersectionRange($0.nsRange, link.range).length > 0 }
        }.map { (range: $0.range, url: $0.url) }
        guard !ranges.isEmpty else { return MentionDisplay(text: text, mentions: [], links: sentLinks) }
        var keepSent = Set<Int>()
        // A name that would join its neighbour into one character keeps the sent words; at most one
        // more pass per range.
        for _ in 0...ranges.count {
            let built = build(text, ranges, name: name, keepSent: keepSent)
            let broken = built.mentions.enumerated().filter { _, span in
                !MessageMentions.isBoundary(span.range.location, in: built.text)
                    || !MessageMentions.isBoundary(span.range.location + span.range.length, in: built.text)
            }.map(\.offset)
            if broken.isEmpty || broken.allSatisfy(keepSent.contains) {
                return MentionDisplay(text: built.text, mentions: built.mentions, links: shift(sentLinks, by: built.shifts))
            }
            keepSent.formUnion(broken)
        }
        return MentionDisplay(text: text, mentions: ranges.map { Span(account: $0.account, range: $0.nsRange, isNamed: false) }, links: sentLinks)
    }

    private static func build(
        _ text: String, _ ranges: [MentionRange], name: (MentionRange, String) -> String?, keepSent: Set<Int>
    ) -> (text: String, mentions: [Span], shifts: [(at: Int, by: Int)]) {
        let sent = text as NSString
        let shown = NSMutableString(string: text)
        var spans = [Span]()
        var shifts = [(at: Int, by: Int)]()
        var delta = 0
        for (i, r) in ranges.enumerated() {
            let named = keepSent.contains(i) ? nil : mentionName(name(r, sent.substring(with: r.nsRange)))
            let location = r.start + delta
            if let named, !named.isEmpty {
                shown.replaceCharacters(in: NSRange(location: location, length: r.length), with: named)
                let length = (named as NSString).length
                spans.append(Span(account: r.account, range: NSRange(location: location, length: length), isNamed: true))
                delta += length - r.length
                shifts.append((r.end, delta))
            } else {
                spans.append(Span(account: r.account, range: NSRange(location: location, length: r.length), isNamed: false))
            }
        }
        return (shown as String, spans, shifts)
    }

    /// Links never overlap a range: each moves by the change of the names before it.
    private static func shift(_ links: [(range: NSRange, url: URL)], by shifts: [(at: Int, by: Int)]) -> [(range: NSRange, url: URL)] {
        links.map { link in
            let by = shifts.last { $0.at <= link.range.location }?.by ?? 0
            return (NSRange(location: link.range.location + by, length: link.range.length), link.url)
        }
    }
}
