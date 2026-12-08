import Foundation

/// A shared post's platform and canonical id, read from its address by Plain's own recognizer
/// (Messages phase 0 proofs, docs/research/messages-proofs.md). The platform mark always comes
/// from here, never from what a fetched page says (docs/research/messages.md §4, "Trust").
/// Debug only until Messages is built.
public struct SocialLink: Hashable, Sendable, Codable {
    public enum Platform: String, Hashable, Sendable, Codable, CaseIterable {
        case instagram, tiktok, youtube, x

        /// The name a card and the frame show for the platform.
        public var displayName: String {
            switch self {
            case .instagram: "Instagram"
            case .tiktok: "TikTok"
            case .youtube: "YouTube"
            case .x: "X"
            }
        }
    }

    /// What the address points at, as far as the address alone tells.
    public enum Shape: String, Hashable, Sendable, Codable {
        /// Instagram `/p/`, an X status, a YouTube video, a TikTok video.
        case post
        /// Instagram `/reel/` or `/reels/`.
        case reel
        /// YouTube `/shorts/`.
        case short
    }

    public let platform: Platform
    public let shape: Shape
    /// The post's id on the platform: only `[A-Za-z0-9_-]`, so it can go into a template as is.
    public let id: String
    /// The author's handle when the address carries it (TikTok, X), without the `@`.
    public let handle: String?
    /// The post's real address, rebuilt from the id (no tracking parameters).
    public let canonicalURL: URL

    /// Recognizes `url`, or nil when it is not a post of a known platform.
    public init?(_ url: URL) {
        #if DEBUG
        if let stand = PostViewTestSite.platformURL(for: url), let link = SocialLink(stand),
           let test = PostViewTestSite.testURL(for: link.canonicalURL) {
            self.init(platform: link.platform, shape: link.shape, id: link.id, handle: link.handle, url: test.absoluteString)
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
        default:
            return nil
        }
    }

    private init(platform: Platform, shape: Shape, id: String, handle: String?, url: String) {
        self.platform = platform
        self.shape = shape
        self.id = id
        self.handle = handle
        // Every piece was checked against a closed character set, so this always parses.
        canonicalURL = URL(string: url)!
    }

    /// Whether the address says it is a video (a reel, a Short, every TikTok). Others may be too.
    public var isVideoByAddress: Bool {
        shape == .reel || shape == .short || platform == .tiktok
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
}
