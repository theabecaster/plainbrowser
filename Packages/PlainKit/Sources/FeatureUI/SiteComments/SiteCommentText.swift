#if os(iOS)
import BrowserCore
import Foundation
import SwiftUI

/// A comment's text as the row draws it: plain text, with each link shown in the accent as its
/// host and the start of its path (`nytimes.com/2026/12/04/tech…`), never the raw text, so the
/// reader sees where a tap goes (docs/research/site-comments.md, sections 7 and 8). The links
/// are `CommentLinks`': the parser the app and the server share as fixtures.
nonisolated enum SiteCommentText {
    /// The row's text. `prefix` is the replied-to handle ("@ana"), drawn quieter before the words.
    static func attributed(_ body: String, prefix: String? = nil, accent: Color, quiet: Color) -> AttributedString {
        var result = AttributedString()
        if let prefix {
            var mention = AttributedString("@\(prefix) ")
            mention.foregroundColor = quiet
            result += mention
        }
        var index = body.startIndex
        for link in CommentLinks.links(in: body) {
            result += AttributedString(String(body[index..<link.range.lowerBound]))
            var shown = AttributedString(CommentLinks.shown(link))
            shown.link = link.url
            shown.foregroundColor = accent
            result += shown
            index = link.range.upperBound
        }
        result += AttributedString(String(body[index...]))
        return result
    }

    /// What VoiceOver reads: each link as "Link, nytimes.com".
    static func spoken(_ body: String, prefix: String? = nil) -> String {
        var result = prefix.map { "@\($0) " } ?? ""
        var index = body.startIndex
        let links = CommentLinks.links(in: body)
        for (link, name) in zip(links, spokenNames(links)) {
            result += body[index..<link.range.lowerBound]
            result += String(localized: "Link, \(name)")
            index = link.range.upperBound
        }
        result += body[index...]
        return result
    }

    /// Each link as VoiceOver names it: its host, "nytimes.com". Two links to one site differ:
    /// each adds its path's last part as words ("nytimes.com, gift cookies"), or, where that does
    /// not tell them apart, its place among them ("nytimes.com 2").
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

    /// A path's last part as words: "gift-cookies.html" reads "gift cookies". Nil when it has no
    /// letters (an id or a date reads as noise).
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
