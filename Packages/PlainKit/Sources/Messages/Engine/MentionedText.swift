import CryptoKit
import Foundation
import MessagesCore

/// A message's text and its mentions as they go out: cleaned piece by piece so every range still
/// covers its name after the text rules, the offsets counted in the final text.
struct MentionedText: Equatable, Sendable {
    var text: String
    var ranges: [MentionRange]

    /// `mentions` are in `raw`'s UTF-16 units; `limit` is in Unicode scalars.
    static func make(raw: String, mentions: [OutgoingMention], limit: Int = MessagesRules.maxTextScalars) -> MentionedText {
        let ns = raw as NSString
        var picked = [(range: NSRange, account: ID16)]()
        for m in mentions.sorted(by: { $0.range.location < $1.range.location }) {
            guard let account = ID16(uuidString: m.accountID.lowercased()), m.range.location >= 0, m.range.length > 0,
                  m.range.location <= ns.length - m.range.length,
                  MessageMentions.isBoundary(m.range.location, in: raw), MessageMentions.isBoundary(NSMaxRange(m.range), in: raw),
                  picked.last.map({ NSMaxRange($0.range) <= m.range.location }) ?? true
            else { continue }
            picked.append((m.range, account))
        }
        var pieces = [(text: String, account: ID16?)]()
        var at = 0
        for p in picked {
            pieces.append((ns.substring(with: NSRange(location: at, length: p.range.location - at)), nil))
            pieces.append((ns.substring(with: p.range), p.account))
            at = NSMaxRange(p.range)
        }
        pieces.append((ns.substring(from: at), nil))
        // A name whose edge the text rules would change (a combining mark typed right after it)
        // goes as plain words. At most one more pass per name.
        for _ in 0...picked.count {
            let built = join(pieces, limit: limit)
            let whole = BodyEncoder.clean(built.text)
            if whole.unicodeScalars.elementsEqual(built.text.unicodeScalars) {
                return MentionedText(text: built.text, ranges: MessageMentions.valid(built.ranges, in: built.text))
            }
            // The first scalar that differs names the piece to give up.
            let a = Array(built.text.unicodeScalars), b = Array(whole.unicodeScalars)
            let first = zip(a, b).enumerated().first { $0.element.0 != $0.element.1 }?.offset ?? min(a.count, b.count)
            guard let index = built.pieceAt(first, true) else { return MentionedText(text: whole, ranges: []) }
            pieces[index].account = nil
            // So the next pass cleans them together.
            var merged = [(text: String, account: ID16?)]()
            for piece in pieces {
                if piece.account == nil, let last = merged.last, last.account == nil {
                    merged[merged.count - 1].text += piece.text
                } else {
                    merged.append(piece)
                }
            }
            pieces = merged
        }
        return MentionedText(text: BodyEncoder.clean(join(pieces, limit: limit).text), ranges: [])
    }

    /// The pieces cleaned one by one, then the whole trimmed and cut at `limit`.
    private static func join(_ pieces: [(text: String, account: ID16?)], limit: Int) -> (text: String, ranges: [MentionRange], pieceAt: (Int, Bool) -> Int?) {
        // Not trimmed here: the engine stores other senders' text as given.
        let cleaned = pieces.map { (text: BodyEncoder.clean($0.text), account: $0.account) }
        let space = CharacterSet.whitespacesAndNewlines
        var text = ""
        var ranges = [MentionRange]()
        var scalars = 0
        var spans = [(scalarStart: Int, scalarEnd: Int, index: Int, isMention: Bool)]()
        for (index, piece) in cleaned.enumerated() {
            let room = limit - scalars
            guard room > 0 else { break }
            var words = piece.text
            let count = words.unicodeScalars.count
            if count > room {
                // A name cut at the limit goes as plain words.
                words = String(String.UnicodeScalarView(words.unicodeScalars.prefix(room)))
                spans.append((scalars, scalars + room, index, false))
                text += words
                break
            }
            if let account = piece.account, !words.trimmingCharacters(in: space).isEmpty {
                ranges.append(MentionRange(account: account, start: text.utf16.count, length: words.utf16.count))
            }
            spans.append((scalars, scalars + count, index, piece.account != nil))
            text += words
            scalars += count
        }
        let pieceAt: (Int, Bool) -> Int? = { scalar, _ in
            // The mention at the scalar, or right before it: a mark may compose into a name's last
            // scalar, or an earlier scalar with its first.
            spans.last { $0.isMention && $0.scalarStart - 1 <= scalar && scalar <= $0.scalarEnd }?.index
        }
        return (text, ranges, pieceAt)
    }
}

/// Where the picked name sits in the text as typed (UTF-16 units).
public struct OutgoingMention: Hashable, Sendable {
    public var accountID: String
    public var range: NSRange

    public init(accountID: String, range: NSRange) {
        self.accountID = accountID
        self.range = range
    }
}

/// Whether the range's words named that person when the message came to this phone. Only a named
/// range is drawn as the person's current name; another keeps its sent words.
struct StoredMention: Equatable, Sendable {
    var range: MentionRange
    var named: Bool
}

/// Ranges as stored (`message.mentions`, `draft.mentions`), bound to the text they count by its
/// hash: a path that changes the text without them leaves ranges readers ignore.
enum StoredMentions {
    private struct Stored: Codable {
        var h: String
        /// `[account, start, length, named]` each; `named` "1" or "0".
        var r: [[String]]
        /// The membership version the ranges were checked at. Absent: the message's own version.
        var v: UInt64?
    }

    static func hash(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    /// Nil for no ranges: the column stays NULL.
    static func bind(_ mentions: [StoredMention], to text: String?, version: UInt64? = nil) -> String? {
        guard let text, !mentions.isEmpty else { return nil }
        let stored = Stored(
            h: hash(text), r: mentions.map { [$0.range.account.uuidString, String($0.range.start), String($0.range.length), $0.named ? "1" : "0"] },
            v: version
        )
        return (try? JSONEncoder().encode(stored)).flatMap { String(data: $0, encoding: .utf8) }
    }

    /// Every one names its person: the sender picked or typed them.
    static func bind(_ ranges: [MentionRange], to text: String?) -> String? {
        bind(ranges.map { StoredMention(range: $0, named: true) }, to: text)
    }

    /// Checked again as any received range is.
    static func mentions(_ stored: String?, for text: String?) -> [StoredMention] { read(stored, for: text).mentions }

    /// The membership version the stored ranges were checked at, when kept.
    static func version(_ stored: String?) -> UInt64? {
        stored?.data(using: .utf8).flatMap { try? JSONDecoder().decode(Stored.self, from: $0) }?.v
    }

    private static func read(_ stored: String?, for text: String?) -> (mentions: [StoredMention], version: UInt64?) {
        guard let stored, let text, let data = stored.data(using: .utf8), let value = try? JSONDecoder().decode(Stored.self, from: data),
              value.h == hash(text)
        else { return ([], nil) }
        var named = [MentionRange: Bool]()
        let ranges = value.r.compactMap { r -> MentionRange? in
            guard r.count >= 3, let a = ID16(uuidString: r[0]), let s = Int(r[1]), let l = Int(r[2]) else { return nil }
            let range = MentionRange(account: a, start: s, length: l)
            named[range] = r.count < 4 || r[3] == "1"
            return range
        }
        return (MessageMentions.valid(ranges, in: text).map { StoredMention(range: $0, named: named[$0] ?? false) }, value.v)
    }

    static func ranges(_ stored: String?, for text: String?) -> [MentionRange] { mentions(stored, for: text).map(\.range) }
}
