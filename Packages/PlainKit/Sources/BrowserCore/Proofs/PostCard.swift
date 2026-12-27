import Foundation

/// A shared post's card, as "The card" describes it (docs/research/messages.md §4): every field
/// but the address and the platform is optional. Built on the sender's phone (§6, "How a card is
/// built"). Debug only until Messages is built (Messages phase 0 proofs).
public struct PostCard: Hashable, Sendable, Codable {
    public var url: URL
    /// From Plain's recognizer, never from the page.
    public var platform: SocialLink.Platform?
    public var authorName: String?
    public var handle: String?
    public var caption: String?
    public var title: String?
    /// The image's width over height, when an image came.
    public var imageAspect: Double?
    public var isVideo: Bool
    public var durationSeconds: Int?
    /// The image re-encoded (JPEG), never a CDN link: those expire in days.
    public var imageData: Data?

    public init(
        url: URL, platform: SocialLink.Platform?, authorName: String? = nil, handle: String? = nil, caption: String? = nil,
        title: String? = nil, imageAspect: Double? = nil, isVideo: Bool = false, durationSeconds: Int? = nil, imageData: Data? = nil
    ) {
        self.url = url
        self.platform = platform
        self.authorName = authorName
        self.handle = handle
        self.caption = caption
        self.title = title
        self.imageAspect = imageAspect
        self.isVideo = isVideo
        self.durationSeconds = durationSeconds
        self.imageData = imageData
    }

    /// Nothing could be read: the card shows the mark, the address and "<Platform> post".
    public var isFallback: Bool {
        authorName == nil && caption == nil && title == nil && imageData == nil
    }

    /// Open Graph into the self, by the site of the address (docs/research/post-previews.md has
    /// each site's shapes, measured 2026-12-07). The platform comes from the recognizer only.
    public mutating func apply(openGraph tags: [String: String], link: SocialLink?) {
        // Entities first, so the quotes around Instagram's caption can be taken off.
        // A known site's bare `<title>` and `description` are its own name and slogan when it
        // shows no post ("TikTok - Make Your Day", "Reddit"): only a page of no known site is
        // read from them.
        let known = link != nil || CardSite(url) != nil
        let title = (tags["og:title"] ?? tags["twitter:title"] ?? (known ? nil : tags["title"])).map(HTMLEntities.decode)
        let description = (tags["og:description"] ?? tags["twitter:description"] ?? (known ? nil : tags["description"]))
            .map(HTMLEntities.decode)
        switch link.map({ CardSite($0.platform).key }) ?? CardSite(url)?.key {
        case .instagram:
            if let title, let range = title.range(of: " on Instagram: ") ?? title.range(of: " on Instagram | ")
                ?? (title.hasSuffix(" on Instagram") ? title.range(of: " on Instagram", options: .backwards) : nil) {
                // "Author on Instagram: "caption"" (or "… | Instagram").
                self.authorName = CardText.clean(String(title[..<range.lowerBound]), limit: 80)
                let rest = title[range.upperBound...].drop(while: { $0 == ":" || $0 == " " })
                self.caption = CardText.clean(String(rest).trimmingCharacters(in: CharacterSet(charactersIn: "\"“”")), limit: 400)
                if self.caption == nil { self.caption = CardText.clean(description, limit: 400) }
            } else if let title, let named = CardRead.nameAndHandle(title) {
                // A profile: "Name (@handle) • Instagram photos and videos".
                self.authorName = CardText.clean(named.name, limit: 80)
                self.handle = named.handle
                self.caption = CardText.clean(description, limit: 400)
            } else {
                self.title = CardText.clean(title, limit: 200)
                self.caption = CardText.clean(description, limit: 400)
            }
            // The handle: "Name (@handle) • Instagram reel".
            if handle == nil, let named = tags["twitter:title"].map(HTMLEntities.decode).flatMap(CardRead.nameAndHandle) {
                self.handle = named.handle
            }
        case .x, .threads:
            // "Name (@handle) on X", "Name (@handle) on Threads"; the post's text is the description.
            if let title, let named = CardRead.nameAndHandle(title) {
                self.authorName = CardText.clean(named.name, limit: 80)
                if handle == nil { self.handle = named.handle }
            } else {
                self.title = CardText.clean(title, limit: 200)
            }
            self.caption = CardText.clean(description, limit: 400)
        case .spotify:
            // "Artist · Album · Song · 1987".
            self.title = CardText.clean(title, limit: 200)
            let parts = description?.components(separatedBy: " · ") ?? []
            if tags["og:type"]?.lowercased().hasPrefix("music") == true, parts.count >= 2 {
                self.authorName = CardText.clean(parts[0], limit: 80)
            } else {
                self.caption = CardText.clean(description, limit: 400)
            }
        case .appleMusic:
            // "Song by Artist on Apple Music" (the live page writes it with no-break spaces).
            var name = title?.replacingOccurrences(of: "\u{00A0}", with: " ")
            if let all = name, let end = all.range(of: " on Apple Music", options: .backwards) { name = String(all[..<end.lowerBound]) }
            if let all = name, let by = all.range(of: " by ", options: .backwards) {
                self.authorName = CardText.clean(String(all[by.upperBound...]), limit: 80)
                name = String(all[..<by.lowerBound])
            }
            self.title = CardText.clean(name, limit: 200)
        default:
            self.title = CardText.clean(title, limit: 200)
            self.caption = CardText.clean(description, limit: 400)
            // A page of no known site is headed by what it calls itself.
            if link == nil, site == nil { self.authorName = CardText.clean(tags["og:site_name"], limit: 80) }
        }
        if let type = tags["og:type"]?.lowercased(), type.contains("video") { self.isVideo = true }
        if tags["og:video"] != nil || tags["og:video:url"] != nil { self.isVideo = true }
        let duration = tags["og:video:duration"] ?? tags["video:duration"] ?? tags["music:duration"] ?? tags["music:song:duration"]
        if let seconds = CardRead.seconds(duration) { self.durationSeconds = seconds }
    }

    /// The card's fallback line: "Instagram reel", "YouTube Short", "Reddit", or the host.
    public var fallbackTitle: String {
        guard let link = SocialLink(url), let platform else { return site?.name ?? hostName ?? FallbackTitles.link }
        switch link.shape {
        case .reel: return FallbackTitles.reels[platform] ?? platform.displayName
        case .short: return FallbackTitles.shorts[platform] ?? platform.displayName
        case .post:
            switch platform {
            case .youtube, .tiktok, .facebook: return FallbackTitles.videos[platform] ?? platform.displayName
            case .spotify:
                return FallbackTitles.spotify[link.scope ?? ""] ?? "Spotify"
            default: return FallbackTitles.posts[platform] ?? platform.displayName
            }
        }
    }
}

/// The fallback lines, looked up once: a chat asks for them while it measures and fills its rows.
private enum FallbackTitles {
    static let link = String(localized: "Link")
    static let reels = each { String(localized: "\($0.displayName) reel") }
    static let shorts = each { String(localized: "\($0.displayName) Short", comment: "YouTube's short video, by its own name") }
    static let videos = each { String(localized: "\($0.displayName) video") }
    static let posts = each { String(localized: "\($0.displayName) post") }
    static let spotify = [
        "track": String(localized: "Spotify song"), "album": String(localized: "Spotify album"),
        "playlist": String(localized: "Spotify playlist"), "episode": String(localized: "Spotify episode"),
    ]

    private static func each(_ title: (SocialLink.Platform) -> String) -> [SocialLink.Platform: String] {
        Dictionary(uniqueKeysWithValues: SocialLink.Platform.allCases.map { ($0, title($0)) })
    }
}

/// Text from a page or an oEmbed answer, made safe to show: controls and bidi overrides removed,
/// whitespace collapsed, cut to `limit` characters.
public enum CardText {
    public static func clean(_ raw: String?, limit: Int) -> String? {
        guard let raw else { return nil }
        let decoded = HTMLEntities.decode(raw)
        var out = ""
        var lastWasSpace = true
        for scalar in decoded.unicodeScalars {
            if isDropped(scalar) { continue }
            if CharacterSet.whitespacesAndNewlines.contains(scalar) {
                if !lastWasSpace { out.append(" ") }
                lastWasSpace = true
                continue
            }
            out.unicodeScalars.append(scalar)
            lastWasSpace = false
        }
        let trimmed = out.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        guard trimmed.count > limit else { return trimmed }
        return String(trimmed.prefix(limit - 1)).trimmingCharacters(in: .whitespaces) + "…"
    }

    /// Controls (but tab and newlines, which become spaces) and the bidi embedding, override and
    /// isolate marks, which could make a name read as something else.
    static func isDropped(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x09, 0x0A, 0x0D: false
        case 0x00...0x1F, 0x7F...0x9F: true
        case 0x200E, 0x200F, 0x202A...0x202E, 0x2066...0x2069, 0x061C: true
        default: false
        }
    }
}

/// The few HTML entities Open Graph values carry.
enum HTMLEntities {
    static func decode(_ text: String) -> String {
        guard text.contains("&") else { return text }
        var out = ""
        var index = text.startIndex
        while index < text.endIndex {
            let character = text[index]
            guard character == "&", let semicolon = text[index...].prefix(12).firstIndex(of: ";") else {
                out.append(character)
                index = text.index(after: index)
                continue
            }
            let name = text[text.index(after: index)..<semicolon]
            if let decoded = entity(String(name)) {
                out.append(decoded)
                index = text.index(after: semicolon)
            } else {
                out.append(character)
                index = text.index(after: index)
            }
        }
        return out
    }

    private static func entity(_ name: String) -> String? {
        switch name {
        case "amp": return "&"
        case "lt": return "<"
        case "gt": return ">"
        case "quot": return "\""
        case "apos", "#39", "#x27": return "'"
        case "nbsp": return " "
        default:
            let number: UInt32?
            if name.hasPrefix("#x") || name.hasPrefix("#X") {
                number = UInt32(name.dropFirst(2), radix: 16)
            } else if name.hasPrefix("#") {
                number = UInt32(name.dropFirst())
            } else {
                number = nil
            }
            return number.flatMap(Unicode.Scalar.init).map { String(Character($0)) }
        }
    }
}

/// Reads Open Graph tags (and the title) from a page's `<head>` only. A small scanner, not an
/// HTML parser: `<meta property|name="og:…" content="…">` in either attribute order, either quote.
public enum OpenGraph {
    /// The `<head>`'s meta values by property (`og:title`, `og:image`, `twitter:image`…), first
    /// one wins, plus `title` from `<title>`.
    public static func parse(_ html: String) -> [String: String] {
        // The head only: everything before `</head>` (or `<body`), whichever comes first.
        var end = html.endIndex
        if let range = html.range(of: "</head>", options: .caseInsensitive) { end = range.lowerBound }
        if let range = html.range(of: "<body", options: .caseInsensitive), range.lowerBound < end { end = range.lowerBound }
        let head = html[..<end]
        var values: [String: String] = [:]
        var search = head.startIndex
        while let open = head.range(of: "<meta", options: .caseInsensitive, range: search..<head.endIndex) {
            guard let close = head[open.upperBound...].firstIndex(of: ">") else { break }
            let tag = head[open.upperBound..<close]
            if let key = attribute("property", in: tag) ?? attribute("name", in: tag),
               let content = attribute("content", in: tag) {
                let key = key.lowercased()
                if values[key] == nil { values[key] = content }
            }
            search = head.index(after: close)
        }
        if let open = head.range(of: "<title", options: .caseInsensitive),
           let gt = head[open.upperBound...].firstIndex(of: ">"),
           let close = head.range(of: "</title>", options: .caseInsensitive, range: gt..<head.endIndex) {
            values["title"] = String(head[head.index(after: gt)..<close.lowerBound])
        }
        return values
    }

    /// The card's picture: `og:image` (else `twitter:image`), its entities decoded (Instagram's
    /// signed links carry `&amp;`, and a link left encoded is refused by the CDN).
    public static func imageURL(_ tags: [String: String]) -> URL? {
        (tags["og:image"] ?? tags["twitter:image"]).map(HTMLEntities.decode).flatMap(URL.init(string:))
    }

    /// The picture's width over height, known before the picture: from `og:image:width` and
    /// `og:image:height` when the page gives them, else Instagram's own shapes (its Open Graph
    /// picture is a square crop for a post and 9:16 for a reel; measured 2026-12-05). Nil when
    /// nothing tells: the card then takes the shape from the picture when it lands.
    public static func imageAspect(_ tags: [String: String], link: SocialLink?) -> Double? {
        if let width = tags["og:image:width"].flatMap(Double.init), let height = tags["og:image:height"].flatMap(Double.init),
           width > 0, height > 0, width.isFinite, height.isFinite {
            return width / height
        }
        guard let link, link.platform == .instagram else { return nil }
        return link.shape == .reel ? 9.0 / 16.0 : 1
    }

    /// The value of attribute `name` in a tag's text, quoted or not.
    static func attribute(_ name: String, in tag: Substring) -> String? {
        var search = tag.startIndex
        while let range = tag.range(of: name, options: .caseInsensitive, range: search..<tag.endIndex) {
            // A whole attribute name: preceded by whitespace and followed by `=`.
            let before: Character = range.lowerBound == tag.startIndex ? " " : tag[tag.index(before: range.lowerBound)]
            var cursor = range.upperBound
            while cursor < tag.endIndex, tag[cursor] == " " { cursor = tag.index(after: cursor) }
            guard before.isWhitespace, cursor < tag.endIndex, tag[cursor] == "=" else {
                search = range.upperBound
                continue
            }
            cursor = tag.index(after: cursor)
            while cursor < tag.endIndex, tag[cursor] == " " { cursor = tag.index(after: cursor) }
            guard cursor < tag.endIndex else { return nil }
            let quote = tag[cursor]
            if quote == "\"" || quote == "'" {
                let start = tag.index(after: cursor)
                guard let stop = tag[start...].firstIndex(of: quote) else { return nil }
                return String(tag[start..<stop])
            }
            let stop = tag[cursor...].firstIndex(where: { $0.isWhitespace || $0 == "/" }) ?? tag.endIndex
            return String(tag[cursor..<stop])
        }
        return nil
    }
}

/// Keyless oEmbed (YouTube, X): the JSON fields a card uses.
public struct OEmbed: Decodable, Sendable {
    public var title: String?
    public var authorName: String?
    public var authorURL: String?
    public var thumbnailURL: String?
    public var thumbnailWidth: Double?
    public var thumbnailHeight: Double?
    /// X: the post as a blockquote; the text is read from it.
    public var html: String?

    enum CodingKeys: String, CodingKey {
        case title, html
        case authorName = "author_name"
        case authorURL = "author_url"
        case thumbnailURL = "thumbnail_url"
        case thumbnailWidth = "thumbnail_width"
        case thumbnailHeight = "thumbnail_height"
    }

    /// The endpoint for `link`, or nil when its platform has no keyless oEmbed with metadata.
    public static func endpoint(for link: SocialLink) -> URL? {
        let encoded = link.canonicalURL.absoluteString.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
        switch link.platform {
        case .youtube: return URL(string: "https://www.youtube.com/oembed?format=json&url=\(encoded)")
        case .x: return URL(string: "https://publish.x.com/oembed?omit_script=1&dnt=true&url=\(encoded)")
        // Reddit's oEmbed is read by its address (`CardRead.redditOEmbed`), with the community.
        case .instagram, .tiktok, .reddit, .facebook, .threads, .spotify: return nil
        }
    }

    /// The text of X's blockquote: the first `<p>`'s contents with tags removed.
    public var postText: String? {
        guard let html, let open = html.range(of: "<p"), let gt = html[open.upperBound...].firstIndex(of: ">"),
              let close = html[gt...].range(of: "</p>") else { return nil }
        var text = ""
        var inTag = false
        for character in html[html.index(after: gt)..<close.lowerBound] {
            if character == "<" { inTag = true; continue }
            if character == ">" { inTag = false; continue }
            if !inTag { text.append(character) }
        }
        return text
    }
}
