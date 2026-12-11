import Foundation

/// A shared post's platform and canonical id, read from its address by Plain's own recognizer
/// (Messages phase 0 proofs, docs/research/messages-proofs.md). The platform mark always comes
/// from here, never from what a fetched page says (docs/research/messages.md §4, "Trust").
/// Debug only until Messages is built.
public struct SocialLink: Hashable, Sendable, Codable {
    public enum Platform: String, Hashable, Sendable, Codable, CaseIterable {
        // Reddit, Facebook, Threads and Spotify joined on 2026-12-08 (post-view-2). No sealed
        // record carries a platform: a card on the wire is its address and its words, and each
        // build reads the platform from the address itself (`BodyEncoder.Card`), so an older
        // build shows these cards as their site's, as it always did.
        case instagram, tiktok, youtube, x, reddit, facebook, threads, spotify

        /// The name a card and the frame show for the platform.
        public var displayName: String {
            switch self {
            case .instagram: "Instagram"
            case .tiktok: "TikTok"
            case .youtube: "YouTube"
            case .x: "X"
            case .reddit: "Reddit"
            case .facebook: "Facebook"
            case .threads: "Threads"
            case .spotify: "Spotify"
            }
        }
    }

    /// What the address points at, as far as the address alone tells.
    public enum Shape: String, Hashable, Sendable, Codable {
        /// Instagram `/p/`, an X status, a YouTube video, a TikTok video, a Reddit or Threads post,
        /// a Facebook video, a Spotify track, album, playlist or episode.
        case post
        /// Instagram `/reel/` or `/reels/`, Facebook `/reel/`.
        case reel
        /// YouTube `/shorts/`.
        case short
    }

    public let platform: Platform
    public let shape: Shape
    /// The post's id on the platform: only `[A-Za-z0-9_-]`, so it can go into a template as is.
    public let id: String
    /// The author's handle when the address carries it (TikTok, X, Threads), without the `@`.
    public let handle: String?
    /// What else the embed needs from the address: Reddit's community (`space` for r/space),
    /// Spotify's kind (`track`, `album`, `playlist`, `episode`). `[A-Za-z0-9_-]` only. Nil for
    /// the other platforms. Optional, so a frame saved before it existed still decodes.
    public let scope: String?
    /// The post's real address, rebuilt from the id (no tracking parameters).
    public let canonicalURL: URL

    /// Recognizes `url`, or nil when it is not a post of a known platform.
    public init?(_ url: URL) {
        #if DEBUG
        if let stand = PostViewTestSite.platformURL(for: url), let link = SocialLink(stand),
           let test = PostViewTestSite.testURL(for: link.canonicalURL) {
            self.init(
                platform: link.platform, shape: link.shape, id: link.id, handle: link.handle, scope: link.scope, url: test.absoluteString
            )
            return
        }
        #endif
        guard let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              var host = url.host()?.lowercased() else { return nil }
        for prefix in ["www.", "m.", "mobile."] where host.hasPrefix(prefix) { host.removeFirst(prefix.count) }
        let parts = url.pathComponents.filter { $0 != "/" }
        switch host {
        case "instagram.com", "instagr.am":
            // /p/<code>, /reel/<code>, /reels/<code>, /tv/<code>, and /<user>/p/<code>.
            // Not /share/reel/<code>: a share link's code is not the post's, and only its page
            // says which post it is (`CardRead.link`).
            guard parts.first != "share" else { return nil }
            let path = parts.count >= 3 && ["p", "reel", "reels", "tv"].contains(parts[1]) ? Array(parts.dropFirst()) : parts
            guard path.count >= 2, let shape = Self.instagramShape(path[0]), Self.isID(path[1]) else { return nil }
            let segment = shape == .reel ? "reel" : "p"
            self.init(platform: .instagram, shape: shape, id: path[1], handle: nil,
                      url: "https://www.instagram.com/\(segment)/\(path[1])/")
        case "tiktok.com":
            // /@user/video/<digits>
            guard parts.count >= 3, parts[0].hasPrefix("@"), parts[1] == "video", Self.isDigits(parts[2]) else { return nil }
            let handle = String(parts[0].dropFirst())
            // TikTok handles may hold dots; nothing else outside the id set.
            guard Self.isID(handle.replacingOccurrences(of: ".", with: "_")) else { return nil }
            self.init(platform: .tiktok, shape: .post, id: parts[2], handle: handle,
                      url: "https://www.tiktok.com/@\(handle)/video/\(parts[2])")
        case "youtube.com", "music.youtube.com":
            if parts.first == "watch",
               let id = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "v" })?.value,
               Self.isYouTubeID(id) {
                self.init(platform: .youtube, shape: .post, id: id, handle: nil, url: "https://www.youtube.com/watch?v=\(id)")
            } else if parts.count >= 2, ["shorts", "embed", "live"].contains(parts[0]), Self.isYouTubeID(parts[1]) {
                let short = parts[0] == "shorts"
                self.init(platform: .youtube, shape: short ? .short : .post, id: parts[1], handle: nil,
                          url: short ? "https://www.youtube.com/shorts/\(parts[1])" : "https://www.youtube.com/watch?v=\(parts[1])")
            } else {
                return nil
            }
        case "youtu.be":
            guard let id = parts.first, Self.isYouTubeID(id) else { return nil }
            self.init(platform: .youtube, shape: .post, id: id, handle: nil, url: "https://www.youtube.com/watch?v=\(id)")
        case "x.com", "twitter.com":
            // /<user>/status/<digits>
            guard parts.count >= 3, parts[1] == "status", Self.isDigits(parts[2]), Self.isID(parts[0]) else { return nil }
            self.init(platform: .x, shape: .post, id: parts[2], handle: parts[0],
                      url: "https://x.com/\(parts[0])/status/\(parts[2])")
        case "reddit.com", "old.reddit.com", "new.reddit.com":
            // /r/<community>/comments/<id>[/<slug>[/<comment>]]. Not /comments/<id> alone or
            // redd.it/<id>: Reddit's embed needs the community, and those addresses redirect to
            // one that names it. Not /r/<community>/s/<code>: a share link, resolved the same way.
            guard parts.count >= 4, parts[0] == "r", parts[2] == "comments", Self.isRedditCommunity(parts[1]),
                  Self.isBase36(parts[3]) else { return nil }
            self.init(platform: .reddit, shape: .post, id: parts[3], handle: nil, scope: parts[1],
                      url: "https://www.reddit.com/r/\(parts[1])/comments/\(parts[3])/")
        case "facebook.com", "web.facebook.com":
            // Videos and reels only: Facebook's video embed plays a public one signed out. A
            // post's embed refuses most people's posts with no sign Plain could read, so a post
            // stays its page (docs/research/post-viewing.md, "Post View, more sites").
            guard let (id, reel) = Self.facebookVideo(url, parts: parts) else { return nil }
            self.init(platform: .facebook, shape: reel ? .reel : .post, id: id, handle: nil,
                      url: reel ? "https://www.facebook.com/reel/\(id)/" : "https://www.facebook.com/watch/?v=\(id)")
        case "threads.net", "threads.com":
            // /@<user>/post/<code>
            guard parts.count >= 3, parts[0].hasPrefix("@"), parts[1] == "post", Self.isID(parts[2]) else { return nil }
            let handle = String(parts[0].dropFirst())
            // Threads handles are Instagram's: letters, digits, `_` and `.`.
            guard Self.isID(handle.replacingOccurrences(of: ".", with: "_")) else { return nil }
            self.init(platform: .threads, shape: .post, id: parts[2], handle: handle,
                      url: "https://www.threads.com/@\(handle)/post/\(parts[2])")
        case "open.spotify.com":
            // [/intl-<language>]/<kind>/<id>: what a person shares (a song, an album, a
            // playlist, an episode), not an artist's or a show's page.
            let path = parts.first?.hasPrefix("intl-") == true ? Array(parts.dropFirst()) : parts
            guard path.count >= 2, ["track", "album", "playlist", "episode"].contains(path[0]), Self.isSpotifyID(path[1]) else {
                return nil
            }
            self.init(platform: .spotify, shape: .post, id: path[1], handle: nil, scope: path[0],
                      url: "https://open.spotify.com/\(path[0])/\(path[1])")
        default:
            return nil
        }
    }

    private init(platform: Platform, shape: Shape, id: String, handle: String?, scope: String? = nil, url: String) {
        self.platform = platform
        self.shape = shape
        self.id = id
        self.handle = handle
        self.scope = scope
        // Every piece was checked against a closed character set, so this always parses.
        canonicalURL = URL(string: url)!
    }

    /// Whether the address says it is a video (a reel, a Short, every TikTok). Others may be too.
    public var isVideoByAddress: Bool {
        shape == .reel || shape == .short || platform == .tiktok || platform == .facebook
    }

    private static func instagramShape(_ segment: String) -> Shape? {
        switch segment {
        case "p": .post
        case "reel", "reels", "tv": .reel
        default: nil
        }
    }

    /// `[A-Za-z0-9_-]`, 1 to 64 characters: safe in a path, a query and HTML without escaping.
    static func isID(_ text: String) -> Bool {
        !text.isEmpty && text.count <= 64 && text.unicodeScalars.allSatisfy {
            ($0 >= "a" && $0 <= "z") || ($0 >= "A" && $0 <= "Z") || ($0 >= "0" && $0 <= "9") || $0 == "_" || $0 == "-"
        }
    }

    private static func isDigits(_ text: String) -> Bool {
        !text.isEmpty && text.count <= 25 && text.unicodeScalars.allSatisfy { $0 >= "0" && $0 <= "9" }
    }

    private static func isYouTubeID(_ text: String) -> Bool {
        text.count == 11 && isID(text)
    }

    /// A Reddit community's name: 2 to 21 letters, digits and `_`.
    private static func isRedditCommunity(_ text: String) -> Bool {
        (2...21).contains(text.count) && isID(text) && !text.contains("-")
    }

    /// A Reddit post's id: base 36, lowercase.
    private static func isBase36(_ text: String) -> Bool {
        !text.isEmpty && text.count <= 12 && text.unicodeScalars.allSatisfy { ($0 >= "a" && $0 <= "z") || ($0 >= "0" && $0 <= "9") }
    }

    /// A Spotify id: 22 letters and digits (base 62).
    private static func isSpotifyID(_ text: String) -> Bool {
        text.count == 22 && isID(text) && !text.contains("-") && !text.contains("_")
    }

    /// A Facebook video's id and whether the address calls it a reel: `/reel/<id>`,
    /// `/watch/?v=<id>`, `/video.php?v=<id>`, `/<page>/videos/[<slug>/]<id>`.
    private static func facebookVideo(_ url: URL, parts: [String]) -> (String, Bool)? {
        if parts.count >= 2, parts[0] == "reel", isDigits(parts[1]) { return (parts[1], true) }
        if parts.first == "watch" || parts.first == "video.php" {
            let v = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "v" }?.value
            guard let v, isDigits(v) else { return nil }
            return (v, false)
        }
        if parts.count >= 3, parts[1] == "videos", let id = parts.dropFirst(2).first(where: isDigits) { return (id, false) }
        return nil
    }
}
