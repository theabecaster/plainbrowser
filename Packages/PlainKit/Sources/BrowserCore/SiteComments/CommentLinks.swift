import Foundation

/// The links in a comment's text (docs/research/site-comments.md, section 7): one parser, shared
/// with the server as fixtures (docs/messages-fixtures/comment-links.json), not the system's data
/// detector, whose rules differ.
///
/// A link is an `http://` or `https://` address, or a word starting `www.` (taken as `https://`),
/// ending at white space; leading `(`, trailing `.,;:!?` and an unbalanced `)` are not part of it. A link whose
/// host has no Site Comments key (an IP address, `localhost`, a private name, a port) stays text.
public enum CommentLinks {
    public struct Link: Equatable, Sendable {
        /// Where the link's text is in the comment.
        public let range: Range<String.Index>
        /// The address as the fixtures spell it: the text, with `https://` before a bare `www.`.
        public let address: String
        /// The same, as the tab loads it (an international host in its ASCII form).
        public let url: URL
        /// The link's host as its key shows it: ASCII, without `www.`.
        public let host: String
    }

    public static func links(in body: String) -> [Link] {
        var links: [Link] = []
        var index = body.startIndex
        let scalars = body.unicodeScalars
        while index < scalars.endIndex {
            guard !isSpace(scalars[index]) else {
                index = scalars.index(after: index)
                continue
            }
            let end = scalars[index...].firstIndex(where: isSpace) ?? scalars.endIndex
            if let link = link(in: body, word: index..<end) { links.append(link) }
            index = end
        }
        return links
    }

    /// What a row shows in a link's place: the host, then the path and query cut to
    /// `FixedChoices.commentLinkPathLength` characters, so the reader sees where a tap goes.
    public static func shown(_ link: Link) -> String {
        var rest = link.url.path(percentEncoded: true)
        if let query = link.url.query(percentEncoded: true) { rest += "?" + query }
        if rest == "/" { rest = "" }
        if rest.count > FixedChoices.commentLinkPathLength {
            rest = String(rest.prefix(FixedChoices.commentLinkPathLength)) + "…"
        }
        return link.host + rest
    }

    private static func isSpace(_ scalar: Unicode.Scalar) -> Bool {
        scalar.properties.isWhitespace
    }

    private static func link(in body: String, word: Range<String.Index>) -> Link? {
        var text = body.unicodeScalars[word]
        // A link in brackets, "(https://example.com/a)": the opening ones are not part of it.
        while text.first == "(" { text = text.dropFirst() }
        let lowered = String(text).lowercased()
        let isBare = lowered.hasPrefix("www.")
        guard isBare || lowered.hasPrefix("http://") || lowered.hasPrefix("https://") else { return nil }
        while let last = text.last {
            if ".,;:!?".unicodeScalars.contains(last) {
                text = text.dropLast()
            } else if last == ")", text.count(where: { $0 == ")" }) > text.count(where: { $0 == "(" }) {
                text = text.dropLast()
            } else {
                break
            }
        }
        let address = (isBare ? "https://" : "") + String(text)
        guard let url = URL(string: address), let host = CommentHost.key(for: url) else { return nil }
        return Link(range: text.startIndex..<text.endIndex, address: address, url: url, host: host)
    }
}

/// The address a comment travels under in Messages (section 9): `https://plainbrowser.com/c#<host>/<id>`.
/// The host and the id are in the fragment, so no web server or edge log ever sees them.
public enum SiteCommentLink {
    public static func url(host: String, comment: UUID) -> URL? {
        guard CommentHost.isKey(host) else { return nil }
        return URL(string: "https://plainbrowser.com/c#\(host)/\(comment.uuidString.lowercased())")
    }

    /// The thread and comment a link names, or nil for anything else (an ordinary link card).
    public static func target(of url: URL) -> (host: String, comment: UUID)? {
        guard url.scheme?.lowercased() == "https", url.host(percentEncoded: true)?.lowercased() == "plainbrowser.com",
              url.path(percentEncoded: true) == "/c", url.query(percentEncoded: true) == nil,
              let fragment = url.fragment(percentEncoded: true) else { return nil }
        let parts = fragment.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, CommentHost.isKey(String(parts[0])), let id = UUID(uuidString: String(parts[1])),
              // Only the form Plain writes: lowercase, with hyphens.
              id.uuidString.lowercased() == parts[1] else { return nil }
        return (String(parts[0]), id)
    }
}
