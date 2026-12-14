import BrowserCore
import Foundation
import Messages
import MessagesCore

// Comment mentions in the sheet (docs/research/comment-mentions-design.md §1): what a comment's
// stored mentions are, who the field offers, and the words a Post sends. Pure: no views, so it
// is tested on macOS.

/// One mention a comment carries, as the server stored it (design §1.1): the friend's account,
/// their current handle, where the words `@handle` sit in the body (UTF-16 units) and the name
/// the writer's phone knew at Post. Without a name the mention shows `@handle`.
nonisolated public struct SiteCommentMention: Hashable, Sendable {
    /// Lowercase.
    public var accountID: String
    /// The current handle, without `@`; nil when the answer had none.
    public var handle: String?
    public var start: Int
    public var length: Int
    public var name: String?

    public init(accountID: String, handle: String?, start: Int, length: Int, name: String?) {
        self.accountID = accountID.lowercased()
        self.handle = handle
        self.start = start
        self.length = length
        self.name = name
    }

    public var range: NSRange { NSRange(location: start, length: length) }

    /// The words the mention draws: the name (one line, never blank), else `@handle`, else the
    /// words the body holds.
    func shown(in body: String) -> String {
        if let name = MentionDisplay.mentionName(name) { return name }
        if let handle, !handle.isEmpty { return "@" + handle }
        return (body as NSString).substring(with: range)
    }
}

/// A friend the comment field can mention (design §1, "Who can be mentioned").
nonisolated public struct CommentFriend: Hashable, Sendable {
    /// Lowercase.
    public var accountID: String
    /// Without `@`, the whole handle (a `plain.` one included): the words the server checks.
    public var handle: String
    /// The name they set, as a mention draws it (one line); nil when they set none.
    public var name: String?
    /// The name a post sends: the one they set when it passes the name rules
    /// (`CommentMentionRules.sendableName`; a line break, a link or more than 64 scalars fail),
    /// else none, and readers see `@handle` (design §1.6, rows 4e and 51e).
    public var sentName: String?

    public init(accountID: String, handle: String, name: String?) {
        self.accountID = accountID.lowercased()
        self.handle = handle
        self.name = MentionDisplay.mentionName(name)
        self.sentName = CommentMentionRules.sendableName(name)
    }

    /// The words a pick puts in the field: the name, else `@handle` (design §1.6).
    public var insertion: String { name ?? "@" + handle }
}

/// A name in the field at Post: where its words are, and whose.
nonisolated struct CommentToken: Hashable, Sendable {
    var range: NSRange
    var friend: CommentFriend
}

nonisolated enum SiteCommentMentions {
    /// What a Post sends: the words with every token as `@handle`, and each one's range.
    struct Serialized: Equatable, Sendable {
        var body: String
        var mentions: [CommentMentionOut]
    }

    /// The friends the field may offer (design §1): the peers of this account's active DMs, never
    /// this account, never someone it blocked, never a pending request or a group-only member
    /// (those have no DM), in name order.
    static func eligible(_ friends: [Friend], me: String?) -> [CommentFriend] {
        let me = me?.lowercased()
        return friends
            .filter { $0.conversationID != nil && !$0.isBlocked && $0.id.lowercased() != me && UUID(uuidString: $0.id) != nil && !$0.handle.isEmpty }
            .map { CommentFriend(accountID: $0.id, handle: $0.handle, name: $0.name) }
            .sorted { ($0.name ?? $0.handle).localizedStandardCompare($1.name ?? $1.handle) == .orderedAscending }
    }

    /// The strip's people: the eligible friends below the daily limit (design §2.3), and not
    /// already in the field (one token per person, §1.6).
    static func offered(_ eligible: [CommentFriend], counts: [String: Int], taken: Set<String>) -> [CommentFriend] {
        eligible.filter { counts[$0.accountID, default: 0] < FixedChoices.commentMentionsPerFriendPerDay && !taken.contains($0.accountID) }
    }

    /// Turns `unnamed` tokens (case-insensitive) into plain `@handle` text using the same spacing
    /// and link-overlap rules as `serialize`, shifting every remaining token's UTF-16 range to
    /// match (Codex round 46, item 3). Posting the returned draft with `posted(_:tokens:)` sends
    /// the same body as before, while restoring it on a failure keeps over-limit friends as plain
    /// words so an unchanged retry matches `failedPost`.
    static func unnamedDraft(
        _ text: String, tokens: [CommentToken], unnamed: Set<String>
    ) -> (text: String, tokens: [CommentToken]) {
        guard !unnamed.isEmpty, !tokens.isEmpty else { return (text, tokens) }
        let ns = text as NSString
        var sorted: [CommentToken] = []
        for token in tokens.sorted(by: { $0.range.location < $1.range.location })
        where token.range.length > 0 && NSMaxRange(token.range) <= ns.length
            && (sorted.last.map { NSMaxRange($0.range) <= token.range.location } ?? true) {
            sorted.append(token)
        }
        let drop = Set(unnamed.map { $0.lowercased() })
        guard sorted.contains(where: { drop.contains($0.friend.accountID.lowercased()) }) else { return (text, tokens) }
        var forced = Set<Int>()
        var result: (text: String, tokens: [CommentToken]) = (text, sorted)
        for _ in 0...sorted.count {
            var out = ""
            var kept: [CommentToken] = []
            var unnamedRanges: [(index: Int, start: Int, length: Int)] = []
            var cursor = 0
            var previousWasKept = false
            var previousWasUnnamed = false
            for (index, token) in sorted.enumerated() {
                let gap = ns.substring(with: NSRange(location: cursor, length: token.range.location - cursor))
                out += gap
                if drop.contains(token.friend.accountID.lowercased()) {
                    let touchesKept = previousWasKept && gap.isEmpty
                    if let last = out.last, !last.isWhitespace,
                       continuesBefore(last) || touchesKept || forced.contains(index) {
                        out += " "
                    }
                    let words = "@" + token.friend.handle
                    let start = out.utf16.count
                    out += words
                    unnamedRanges.append((index, start, words.utf16.count))
                    cursor = NSMaxRange(token.range)
                    if continuesAfter(ns.substring(from: cursor)) { out += " " }
                    previousWasKept = false
                    previousWasUnnamed = true
                } else {
                    if previousWasUnnamed, gap.isEmpty, let last = out.last, !last.isWhitespace {
                        out += " "
                    }
                    let slice = ns.substring(with: token.range)
                    let start = out.utf16.count
                    out += slice
                    kept.append(CommentToken(range: NSRange(location: start, length: slice.utf16.count), friend: token.friend))
                    cursor = NSMaxRange(token.range)
                    previousWasKept = true
                    previousWasUnnamed = false
                }
            }
            out += ns.substring(from: cursor)
            result = (out, kept)
            let links = CommentLinks.links(in: out)
            guard !links.isEmpty else { return result }
            var again = false
            for entry in unnamedRanges where !forced.contains(entry.index) {
                guard let words = Range(NSRange(location: entry.start, length: entry.length), in: out) else { continue }
                if links.contains(where: { $0.range.overlaps(words) }) {
                    forced.insert(entry.index)
                    again = true
                }
            }
            if !again { return result }
        }
        return result
    }

    /// The words a Post sends (design §1.6, "Serializing at Post"): each token becomes `@` and the
    /// friend's current handle. Where a token touches a character that would continue a handle
    /// (before the `@`: a letter, a digit, `.` or `_`; after it: a letter, a digit, `_`, or a `.`
    /// followed by one), or another token, one space goes between. Then the text is read as
    /// comments read links (`CommentLinks`): where a link would swallow an `@handle`, one space
    /// goes before its `@` too. Every range is in the sent body's UTF-16 units.
    static func serialize(_ text: String, tokens: [CommentToken]) -> Serialized {
        let ns = text as NSString
        var sorted: [CommentToken] = []
        for token in tokens.sorted(by: { $0.range.location < $1.range.location })
        where token.range.length > 0 && NSMaxRange(token.range) <= ns.length
            && (sorted.last.map { NSMaxRange($0.range) <= token.range.location } ?? true) {
            sorted.append(token)
        }
        guard !sorted.isEmpty else { return Serialized(body: text, mentions: []) }
        var forced = Set<Int>()
        var result = Serialized(body: text, mentions: [])
        // Each pass can only add a forced space, so it ends within one pass per token.
        for _ in 0...sorted.count {
            var out = ""
            var mentions: [CommentMentionOut] = []
            var ranges: [(index: Int, start: Int, length: Int)] = []
            var cursor = 0
            for (index, token) in sorted.enumerated() {
                out += ns.substring(with: NSRange(location: cursor, length: token.range.location - cursor))
                if let last = out.last, !last.isWhitespace, continuesBefore(last) || forced.contains(index) { out += " " }
                let words = "@" + token.friend.handle
                let start = out.utf16.count
                out += words
                let length = words.utf16.count
                mentions.append(CommentMentionOut(
                    accountID: token.friend.accountID, start: start, length: length,
                    name: token.friend.sentName
                ))
                ranges.append((index, start, length))
                cursor = NSMaxRange(token.range)
                if continuesAfter(ns.substring(from: cursor)) { out += " " }
            }
            out += ns.substring(from: cursor)
            result = Serialized(body: out, mentions: mentions)
            let links = CommentLinks.links(in: out)
            guard !links.isEmpty else { return result }
            var again = false
            for entry in ranges where !forced.contains(entry.index) {
                guard let words = Range(NSRange(location: entry.start, length: entry.length), in: out) else { continue }
                if links.contains(where: { $0.range.overlaps(words) }) {
                    forced.insert(entry.index)
                    again = true
                }
            }
            if !again { return result }
        }
        return result
    }

    /// The words a Post sends: `serialize`, then white space trimmed from both ends as every post
    /// is, each range moved by what left the front (design §1.6, row 7).
    static func posted(_ text: String, tokens: [CommentToken]) -> Serialized {
        let serialized = serialize(text, tokens: tokens)
        let body = serialized.body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard body != serialized.body else { return serialized }
        // Only white space stands before the kept words, so their first match is where they start.
        guard let kept = serialized.body.range(of: body, options: .literal) else { return Serialized(body: body, mentions: []) }
        let lead = serialized.body.utf16.distance(from: serialized.body.startIndex, to: kept.lowerBound)
        let mentions = serialized.mentions.compactMap { mention -> CommentMentionOut? in
            let start = mention.start - lead
            guard start >= 0, start + mention.length <= body.utf16.count else { return nil }
            return CommentMentionOut(accountID: mention.accountID, start: start, length: mention.length, name: mention.name)
        }
        return Serialized(body: body, mentions: mentions)
    }

    /// The capsule's page for a tab's address (design §2.1, D3): cleaned as Send in Plain cleans
    /// one, no fragment, then `CommentMentionRules.sendablePage` (https only, 2,048 bytes, no user
    /// name or password, this thread's host). With Reader open the caller passes the article's
    /// address. Nil for a private tab and for anything that fails a rule.
    static func page(for url: URL?, host: String, isPrivate: Bool) -> String? {
        guard !isPrivate, let url else { return nil }
        var cleaned = LinkTracking.cleaned(url, for: .sharing)
        if var parts = URLComponents(url: cleaned, resolvingAgainstBaseURL: false), parts.fragment != nil {
            parts.fragment = nil
            cleaned = parts.url ?? cleaned
        }
        return CommentMentionRules.sendablePage(cleaned, host: host, isPrivate: isPrivate)
    }

    /// A character that continues a handle when it stands right before its `@` (protocol §8).
    static func continuesBefore(_ c: Character) -> Bool {
        c.isLetter || c.isNumber || c == "_" || c == "."
    }

    /// Whether the text after a handle continues it: a letter, a digit or `_`, or a `.` followed
    /// by one (`@robin.garcia` is another handle).
    static func continuesAfter(_ rest: String) -> Bool {
        var characters = rest.makeIterator()
        guard let first = characters.next() else { return false }
        if first.isLetter || first.isNumber || first == "_" { return true }
        guard first == ".", let second = characters.next() else { return false }
        return second.isLetter || second.isNumber || second == "_"
    }

    /// What the counter counts (design §1.6): the serialized text in Unicode scalars, the limit
    /// the server checks. 500 scalars are at most 2,000 bytes (4 each in UTF-8), so the byte
    /// limit can never be the one reached first.
    static func counted(_ text: String, tokens: [CommentToken]) -> Int {
        tokens.isEmpty ? text.unicodeScalars.count : serialize(text, tokens: tokens).body.unicodeScalars.count
    }

    /// The mentions a reader can draw in `body`: inside it, starting with `@` (the words the
    /// server checked), none overlapping each other or a link (a link stays whole).
    static func drawable(_ mentions: [SiteCommentMention], in body: String) -> [SiteCommentMention] {
        guard !mentions.isEmpty else { return [] }
        let linkRanges = CommentLinks.links(in: body).map { NSRange($0.range, in: body) }
        return drawable(mentions, in: body, linkRanges: linkRanges)
    }

    /// Same as `drawable(_:in:)`, reusing precomputed link ranges so callers that already ran
    /// `CommentLinks.links(in:)` do not scan the body twice while keeping one validation rule.
    static func drawable(_ mentions: [SiteCommentMention], in body: String, linkRanges: [NSRange]) -> [SiteCommentMention] {
        guard !mentions.isEmpty else { return [] }
        let ns = body as NSString
        var out: [SiteCommentMention] = []
        out.reserveCapacity(mentions.count)
        for m in mentions.sorted(by: { $0.start < $1.start })
        where m.start >= 0 && m.length > 0 && m.start <= ns.length - m.length
            && ns.substring(with: m.range).hasPrefix("@")
            && Range(m.range, in: body) != nil
            && !linkRanges.contains(where: { NSIntersectionRange($0, m.range).length > 0 })
            && (out.last.map { $0.start + $0.length <= m.start } ?? true) {
            out.append(m)
        }
        return out
    }

    /// The comment's words as read aloud and copied: each mention as the words it draws.
    static func text(_ body: String, mentions: [SiteCommentMention]) -> String {
        let ns = body as NSString
        var out = ""
        var cursor = 0
        for m in drawable(mentions, in: body) {
            out += ns.substring(with: NSRange(location: cursor, length: m.start - cursor))
            out += m.shown(in: body)
            cursor = m.start + m.length
        }
        return out + ns.substring(from: cursor)
    }
}
