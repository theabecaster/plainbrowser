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
        for link in CommentLinks.links(in: body) {
            result += body[index..<link.range.lowerBound]
            result += String(localized: "Link, \(link.host)")
            index = link.range.upperBound
        }
        result += body[index...]
        return result
    }
}
#endif
