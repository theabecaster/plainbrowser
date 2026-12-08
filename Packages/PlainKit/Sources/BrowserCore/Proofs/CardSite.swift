import Foundation

/// The site a card's address is on, read from its host by Plain, never from the page: the mark
/// and the name a card shows when the address is not a post `SocialLink` recognizes (a profile,
/// a story, a share link before it is resolved) or is on a site with no post frame (Reddit,
/// Facebook, Threads, Spotify, Apple Music, Vimeo). A generic SF Symbol, never the site's logo:
/// Plain ships no one else's marks (docs/research/post-previews.md).
public struct CardSite: Hashable, Sendable {
    public enum Key: String, Hashable, Sendable, CaseIterable {
        case instagram, tiktok, youtube, x, reddit, facebook, threads, spotify, appleMusic, vimeo
    }

    public let key: Key

    public var name: String {
        switch key {
        case .instagram: "Instagram"
        case .tiktok: "TikTok"
        case .youtube: "YouTube"
        case .x: "X"
        case .reddit: "Reddit"
        case .facebook: "Facebook"
        case .threads: "Threads"
        case .spotify: "Spotify"
        case .appleMusic: "Apple Music"
        case .vimeo: "Vimeo"
        }
    }

    public var symbolName: String {
        switch key {
        case .instagram: SocialLink.Platform.instagram.symbolName
        case .tiktok: SocialLink.Platform.tiktok.symbolName
        case .youtube: SocialLink.Platform.youtube.symbolName
        case .x: SocialLink.Platform.x.symbolName
        case .reddit: SocialLink.Platform.reddit.symbolName
        case .facebook: SocialLink.Platform.facebook.symbolName
        case .threads: SocialLink.Platform.threads.symbolName
        case .spotify: SocialLink.Platform.spotify.symbolName
        case .appleMusic: "music.quarternote.3"
        case .vimeo: "play.rectangle"
        }
    }

    /// The sites by the end of their host, longest first where one ends with another.
    private static let hosts: [(String, Key)] = [
        ("instagram.com", .instagram), ("instagr.am", .instagram),
        ("tiktok.com", .tiktok),
        ("youtube.com", .youtube), ("youtu.be", .youtube),
        ("x.com", .x), ("twitter.com", .x),
        ("reddit.com", .reddit), ("redd.it", .reddit),
        ("facebook.com", .facebook), ("fb.watch", .facebook), ("fb.com", .facebook),
        ("threads.net", .threads), ("threads.com", .threads),
        ("open.spotify.com", .spotify), ("spotify.link", .spotify),
        ("music.apple.com", .appleMusic),
        ("vimeo.com", .vimeo),
    ]

    public init?(_ url: URL) {
        #if DEBUG
        if let stand = PostViewTestSite.platformURL(for: url) {
            guard let site = CardSite(stand) else { return nil }
            self = site
            return
        }
        #endif
        guard let host = url.host()?.lowercased() else { return nil }
        guard let match = Self.hosts.first(where: { host == $0.0 || host.hasSuffix("." + $0.0) }) else { return nil }
        key = match.1
    }

    public init(_ platform: SocialLink.Platform) {
        switch platform {
        case .instagram: key = .instagram
        case .tiktok: key = .tiktok
        case .youtube: key = .youtube
        case .x: key = .x
        case .reddit: key = .reddit
        case .facebook: key = .facebook
        case .threads: key = .threads
        case .spotify: key = .spotify
        }
    }
}

extension PostCard {
    /// The site of the card's address: the recognized post's platform, else the host's.
    public var site: CardSite? { platform.map(CardSite.init) ?? CardSite(url) }

    /// The SF Symbol on the card: the site's, or a link's.
    public var markSymbol: String { site?.symbolName ?? "link" }

    /// A person's or a page's own address on a social site (`instagram.com/natgeo`,
    /// `threads.com/@zuck`, `facebook.com/NASA`), not a post: its picture is a profile picture,
    /// which the card shows small (`FixedChoices.messagesCardProfilePictureSide`).
    public var isProfile: Bool {
        guard platform == nil, let key = site?.key, [.instagram, .tiktok, .x, .facebook, .threads].contains(key) else { return false }
        let parts = url.pathComponents.filter { $0 != "/" }
        // A story's card is its account's (Instagram shows a signed-out reader nothing else).
        return parts.count == 1 || (key == .instagram && parts.count == 2 && parts[0] == "stories")
    }

    /// The address's host without `www.`: what a card of no known site is called.
    public var hostName: String? {
        guard var host = url.host()?.lowercased(), !host.isEmpty else { return nil }
        if host.hasPrefix("www.") { host.removeFirst(4) }
        return host
    }
}

extension PostCard {
    /// What the sharing app handed over with the link (its title, its preview picture as the
    /// card builder's JPEG) fills what the page did not give: a title when the card has no
    /// words, the picture when it has none. What the page gave always wins.
    public func filled(title: String?, picture: (jpeg: Data, aspect: Double)?) -> PostCard {
        var card = self
        if card.title == nil, card.caption == nil, let title = CardText.clean(title, limit: 200),
           title != url.absoluteString {
            card.title = title
        }
        if card.imageData == nil, let picture, picture.aspect > 0, picture.aspect.isFinite {
            card.imageData = picture.jpeg
            card.imageAspect = picture.aspect
        }
        return card
    }
}

/// What a fetched page says about a link, checked against where the fetch ended. Pure: the
/// builder does the fetches, the rules are tested on saved pages
/// (docs/research/post-previews.md).
public enum CardRead {
    /// The fetch ended on a sign-in, consent or challenge page, or was sent from a post's
    /// address to the site's front page: what that page says is not about the link, so none of
    /// it goes on the card.
    public static func isWall(original: URL, final: URL?) -> Bool {
        guard let final else { return false }
        // A front page in a post's place is a wall on the link's own site; a shortener may well
        // lead to another site's front page.
        return isWallAddress(final, for: original, frontPageCounts: sameSite(original, final))
    }

    /// The same known site, or the same host but for `www.`, `m.` and `mobile.`.
    static func sameSite(_ a: URL, _ b: URL) -> Bool {
        if let site = CardSite(a) { return CardSite(b) == site }
        func bare(_ url: URL) -> String {
            var host = url.host()?.lowercased() ?? ""
            for prefix in ["www.", "m.", "mobile."] where host.hasPrefix(prefix) { host.removeFirst(prefix.count) }
            return host
        }
        return !bare(a).isEmpty && bare(a) == bare(b)
    }

    /// The same, and a wall served at the post's own address: the page says it is a sign-in page
    /// or the front page in its `og:url` ("https://www.facebook.com/login/").
    public static func isWall(original: URL, final: URL?, tags: [String: String]) -> Bool {
        if isWall(original: original, final: final) { return true }
        guard let said = tags["og:url"].map(HTMLEntities.decode).flatMap(URL.init(string:)) else { return false }
        // The front page in a post's place counts only on the sites Plain knows: many other
        // sites put their front page in every page's `og:url`.
        return isWallAddress(said, for: original, frontPageCounts: CardSite(original) != nil)
    }

    private static func isWallAddress(_ address: URL, for original: URL, frontPageCounts: Bool = true) -> Bool {
        let path = address.path().lowercased()
        if ["/login", "/accounts/login", "/checkpoint", "/challenge", "/signin", "/sign-in", "/consent"].contains(where: path.contains) {
            return true
        }
        if address.host()?.lowercased().hasPrefix("consent.") == true { return true }
        let wasDeep = original.pathComponents.count > 1
        return frontPageCounts && wasDeep && address.pathComponents.count <= 1
    }

    /// The fetch of a known site's link ended on another site (an outbound link through
    /// `l.facebook.com`, a profile's link out): that page is not the site's post, so a card
    /// that keeps the site's mark and address takes nothing from it. A link of no known site (a
    /// shortener) has no mark to borrow, and reads where it ends.
    public static func leftItsSite(original: URL, final: URL?) -> Bool {
        guard let final, let site = CardSite(original) else { return false }
        return CardSite(final) != site
    }

    /// The post the card is of. The address itself when Plain recognizes it; else where the
    /// fetch ended (a short or share link's redirect: `youtu.be`, `vm.tiktok.com`); else the
    /// page's own `og:url`, taken only when it is on the same site as the page that said it
    /// (Instagram's `/share/` links answer with the post's page under the share address), so a
    /// page can never claim another site's mark.
    public static func link(original: URL, final: URL?, tags: [String: String]) -> SocialLink? {
        if let link = SocialLink(original) { return link }
        if let final, let link = SocialLink(final) { return link }
        let page = final ?? original
        guard let said = tags["og:url"].map(HTMLEntities.decode).flatMap(URL.init(string:)),
              let link = SocialLink(said), let site = CardSite(page), site == CardSite(link.platform) else { return nil }
        return link
    }

    /// "Name (@handle) …": the name and the handle a title starts with (Instagram, X, Threads).
    public static func nameAndHandle(_ title: String) -> (name: String, handle: String)? {
        guard let open = title.range(of: " (@"), let close = title[open.upperBound...].firstIndex(of: ")") else { return nil }
        let handle = String(title[open.upperBound..<close])
        let name = String(title[..<open.lowerBound])
        guard !name.isEmpty, !handle.isEmpty, handle.count <= 64,
              SocialLink.isID(handle.replacingOccurrences(of: ".", with: "_")) else { return nil }
        return (name, handle)
    }

    /// An ISO 8601 duration of hours, minutes and seconds ("PT3M33S"), or plain seconds ("214").
    public static func seconds(_ text: String?) -> Int? {
        guard let text = text?.trimmingCharacters(in: .whitespaces), !text.isEmpty else { return nil }
        if text.count <= 6, let plain = Int(text) { return plain >= 0 && plain < 360_000 ? plain : nil }
        guard text.uppercased().hasPrefix("PT") else { return nil }
        var total = 0
        var number = ""
        for character in text.uppercased().dropFirst(2) {
            if character.isASCII, character.isNumber {
                number.append(character)
                // Six digits is past any length a card shows: a longer run is not a duration
                // (and could not overflow below).
                guard number.count <= 6 else { return nil }
            } else if let value = Int(number), let scale = ["H": 3600, "M": 60, "S": 1][character] {
                total += value * scale
                number = ""
                guard total < 360_000 else { return nil }
            } else {
                return nil
            }
        }
        return number.isEmpty && total > 0 && total < 360_000 ? total : nil
    }

    /// The picture's shape for a YouTube thumbnail: its oEmbed picture is 4:3 with black bars, so
    /// the card shows the middle of it at the video's own shape (16:9, or 9:16 for a Short).
    public static func youTubeAspect(_ link: SocialLink) -> Double {
        link.shape == .short ? 9.0 / 16.0 : 16.0 / 9.0
    }

    /// Reddit's keyless oEmbed for a post's address (`/comments/<id>`), or nil.
    public static func redditOEmbed(_ url: URL) -> URL? {
        guard CardSite(url)?.key == .reddit, url.pathComponents.contains("comments") else { return nil }
        var parts = URLComponents()
        parts.scheme = "https"
        parts.host = "www.reddit.com"
        parts.path = url.path()
        guard let page = parts.url?.absoluteString.addingPercentEncoding(withAllowedCharacters: .alphanumerics) else { return nil }
        return URL(string: "https://www.reddit.com/oembed?url=\(page)")
    }

    /// "r/space" from a Reddit address.
    public static func subreddit(_ url: URL) -> String? {
        let parts = url.pathComponents
        guard CardSite(url)?.key == .reddit, let index = parts.firstIndex(of: "r"), index + 1 < parts.count,
              SocialLink.isID(parts[index + 1]) else { return nil }
        return "r/" + parts[index + 1]
    }
}
