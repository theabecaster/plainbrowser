#if os(iOS)
import BrowserCore
import Foundation
import SwiftUI

/// A comment's text as the row draws it: each link (`CommentLinks`) in the accent as its host and the
/// start of its path, so the reader sees where a tap goes; each mention by the name the writer's phone
/// knew, or `@handle`.
nonisolated enum SiteCommentText {
    /// The address a mention's run carries: the row's link handler opens the person, never a page.
    static let mentionScheme = "plain-mention"

    static func mentionURL(_ mention: SiteCommentMention) -> URL? {
        URL(string: "\(mentionScheme)://\(mention.accountID)")
    }

    static func mentionAccount(_ url: URL) -> String? {
        guard url.scheme == mentionScheme, let host = url.host(), UUID(uuidString: host) != nil else { return nil }
        return host.lowercased()
    }

    fileprivate enum Piece {
        case words(Substring)
        case link(CommentLinks.Link)
        case mention(SiteCommentMention)
    }

    struct Parsed {
        let links: [CommentLinks.Link]
        let mentions: [SiteCommentMention]
        fileprivate let pieces: [Piece]
    }

    static func parse(_ body: String, mentions: [SiteCommentMention] = []) -> Parsed {
        let links = CommentLinks.links(in: body)
        let drawable: [SiteCommentMention]
        if mentions.isEmpty {
            drawable = []
        } else {
            let linkRanges = links.map { NSRange($0.range, in: body) }
            drawable = SiteCommentMentions.drawable(mentions, in: body, linkRanges: linkRanges)
        }
        var marks: [(range: Range<String.Index>, piece: Piece)] = links.map { ($0.range, .link($0)) }
        for mention in drawable {
            if let range = Range(mention.range, in: body) { marks.append((range, .mention(mention))) }
        }
        marks.sort { $0.range.lowerBound < $1.range.lowerBound }
        var out: [Piece] = []
        var index = body.startIndex
        for mark in marks where mark.range.lowerBound >= index {
            if index < mark.range.lowerBound { out.append(.words(body[index..<mark.range.lowerBound])) }
            out.append(mark.piece)
            index = mark.range.upperBound
        }
        if index < body.endIndex { out.append(.words(body[index...])) }
        return Parsed(links: links, mentions: drawable, pieces: out)
    }

    /// The row's text. `prefix` is the replied-to handle, drawn quieter before the words. `tappable`: a
    /// mention opens its person (its run carries `mentionURL`).
    static func attributed(
        _ body: String, prefix: String? = nil, accent: Color, quiet: Color, mentions: [SiteCommentMention] = [],
        tappable: Bool = false
    ) -> AttributedString {
        attributed(body, parsed: parse(body, mentions: mentions), prefix: prefix, accent: accent, quiet: quiet, tappable: tappable)
    }

    static func attributed(
        _ body: String, parsed: Parsed, prefix: String? = nil, accent: Color, quiet: Color, tappable: Bool = false
    ) -> AttributedString {
        var result = AttributedString()
        if let prefix {
            var mention = AttributedString("@\(prefix) ")
            mention.foregroundColor = quiet
            result += mention
        }
        for piece in parsed.pieces {
            switch piece {
            case .words(let words):
                result += AttributedString(String(words))
            case .link(let link):
                var shown = AttributedString(CommentLinks.shown(link))
                shown.link = link.url
                shown.foregroundColor = accent
                result += shown
            case .mention(let mention):
                var shown = AttributedString(mention.shown(in: body))
                shown.font = Font.body.weight(.semibold)
                shown.foregroundColor = accent
                if tappable { shown.link = mentionURL(mention) }
                result += shown
            }
        }
        return result
    }

    /// What VoiceOver reads: each link as "Link, nytimes.com", each mention as its name.
    static func spoken(_ body: String, prefix: String? = nil, mentions: [SiteCommentMention] = []) -> String {
        spoken(body, parsed: parse(body, mentions: mentions), prefix: prefix)
    }

    static func spoken(_ body: String, parsed: Parsed, prefix: String? = nil) -> String {
        var result = prefix.map { "@\($0) " } ?? ""
        let links = parsed.links
        let names: [String.Index: String] = links.isEmpty
            ? [:]
            : Dictionary(zip(links.map(\.range.lowerBound), spokenNames(links)), uniquingKeysWith: { first, _ in first })
        for piece in parsed.pieces {
            switch piece {
            case .words(let words): result += words
            case .link(let link): result += String(localized: "Link, \(names[link.range.lowerBound] ?? link.host)")
            case .mention(let mention): result += mention.shown(in: body)
            }
        }
        return result
    }

    /// Each link as VoiceOver names it: its host. Two links to one site each add their path's last part as
    /// words ("nytimes.com, gift cookies"), or else their place among them ("nytimes.com 2").
    static func spokenNames(_ links: [CommentLinks.Link]) -> [String] {
        let hosts = links.map(\.host)
        return links.enumerated().map { index, link in
            let same = links.indices.filter { hosts[$0] == link.host }
            guard same.count > 1 else { return link.host }
            let words = same.map { pathWords(links[$0].url) }
            let mine = pathWords(link.url)
            if let mine, words.filter({ $0 == mine }).count == 1 { return link.host + ", " + mine }
            return link.host + " \((same.firstIndex(of: index) ?? 0) + 1)"
        }
    }

    /// A path's last part as words: "gift-cookies.html" reads "gift cookies". Nil when it has no letters.
    private static func pathWords(_ url: URL) -> String? {
        guard let last = url.pathComponents.last(where: { $0 != "/" }) else { return nil }
        let stem = last.split(separator: ".").first.map(String.init) ?? last
        let words = stem.split(whereSeparator: { $0 == "-" || $0 == "_" || $0 == "+" || $0 == " " })
            .prefix(FixedChoices.commentLinkSpokenWords)
        let text = words.joined(separator: " ")
        return text.contains(where: \.isLetter) ? text : nil
    }
}
#endif
