#if os(iOS) && DEBUG
import Foundation
import SwiftUI

/// A comment's text as the row draws it: plain text, with each link shown in the accent as its
/// host and the start of its path (`nytimes.com/2026/12/04/tech…`), never the raw text, so the
/// reader sees where a tap goes (docs/research/site-comments.md, sections 7 and 8).
///
/// The prototype's parser covers the spec's link rule for the design's fake data. Phase 1b
/// replaces `links(in:)` with the parser the app and the server share as fixtures (`BrowserCore`).
nonisolated enum SiteCommentText {
    struct Link: Equatable {
        let range: Range<String.Index>
        let url: URL
        /// What the row shows in the link's place.
        let shown: String
    }

    /// The links in `body`: an `http://` or `https://` address, or a word starting `www.`, ending
    /// at white space; trailing `.,;:!?` and an unbalanced `)` are not part of it. A link whose
    /// host is not a site's (an IP address, one label, a port) stays text.
    static func links(in body: String) -> [Link] {
        var links: [Link] = []
        var index = body.startIndex
        while index < body.endIndex {
            guard !body[index].isWhitespace else {
                index = body.index(after: index)
                continue
            }
            let end = body[index...].firstIndex(where: \.isWhitespace) ?? body.endIndex
            if let link = link(in: body, word: index..<end) { links.append(link) }
            index = end
        }
        return links
    }

    private static func link(in body: String, word: Range<String.Index>) -> Link? {
        var text = body[word]
        let lowered = text.lowercased()
        guard lowered.hasPrefix("http://") || lowered.hasPrefix("https://") || lowered.hasPrefix("www.") else { return nil }
        while let last = text.last {
            if ".,;:!?".contains(last) {
                text = text.dropLast()
            } else if last == ")", text.count(where: { $0 == ")" }) > text.count(where: { $0 == "(" }) {
                text = text.dropLast()
            } else {
                break
            }
        }
        let address = lowered.hasPrefix("www.") ? "https://" + text : String(text)
        guard let url = URL(string: address), url.port == nil, url.user == nil,
              let host = url.host(percentEncoded: true)?.lowercased(), isSite(host) else { return nil }
        return Link(range: text.startIndex..<text.endIndex, url: url, shown: shown(host: host, url: url))
    }

    /// A stand-in for section 4's key rule: a name with a dot and a last label of letters.
    private static func isSite(_ host: String) -> Bool {
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2, !labels.contains(where: \.isEmpty), let last = labels.last else { return false }
        return last.allSatisfy(\.isLetter) || last.hasPrefix("xn--")
    }

    /// The host without `www.`, then the path and query cut to `linkPathLength` characters.
    static func shown(host: String, url: URL) -> String {
        var name = host
        while name.hasPrefix("www."), name.split(separator: ".").count > 2 { name.removeFirst(4) }
        var rest = url.path(percentEncoded: true)
        if let query = url.query(percentEncoded: true) { rest += "?" + query }
        if rest == "/" { rest = "" }
        if rest.count > SiteCommentsChoices.linkPathLength {
            rest = String(rest.prefix(SiteCommentsChoices.linkPathLength)) + "…"
        }
        return name + rest
    }

    /// The row's text. `prefix` is the replied-to handle ("@ana"), drawn quieter before the words.
    static func attributed(_ body: String, prefix: String? = nil, accent: Color, quiet: Color) -> AttributedString {
        var result = AttributedString()
        if let prefix {
            var mention = AttributedString("@\(prefix) ")
            mention.foregroundColor = quiet
            result += mention
        }
        var index = body.startIndex
        for link in links(in: body) {
            result += AttributedString(String(body[index..<link.range.lowerBound]))
            var shown = AttributedString(link.shown)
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
        for link in links(in: body) {
            result += body[index..<link.range.lowerBound]
            result += String(localized: "Link, \(link.shown.split(separator: "/").first.map(String.init) ?? link.shown)")
            index = link.range.upperBound
        }
        result += body[index...]
        return result
    }
}
#endif
