import Foundation

/// A shared post that opens in Plain's post frame (docs/research/messages.md §4, "Opening a
/// shared post"): the platform's official embed in Plain's own page, under Plain's header.
/// The platform, the id and the address come from Plain's recognizer (`SocialLink`), never from
/// the card; the author's name and handle come from the card, which the sender built, and show
/// as plain text only (§4, "Trust").
public struct FramedPost: Hashable, Sendable, Codable {
    public let link: SocialLink
    public var authorName: String?
    /// Without the `@`.
    public var handle: String?

    /// The post a card opens in the frame, or nil when its address opens as a page: not a post
    /// Plain recognizes, or a platform whose own page plays (`FixedChoices.postFramePlatforms`).
    public init?(_ card: PostCard) {
        guard let link = SocialLink(card.url), FixedChoices.postFramePlatforms.contains(link.platform) else { return nil }
        self.link = link
        authorName = CardText.clean(card.authorName, limit: 80)
        let named = CardText.clean(card.handle, limit: 64).map { $0.hasPrefix("@") ? String($0.dropFirst()) : $0 }
        handle = link.handle ?? named.flatMap { $0.isEmpty ? nil : $0 }
    }

    /// A post Post View shows in a tab (no card: a link that ended up in Plain). The author is
    /// the handle the address carries, if any.
    public init(link: SocialLink) {
        self.link = link
        authorName = nil
        handle = link.handle
    }

    /// The post's real address: what the address field, Copy Link and Share give, and what
    /// "Open in <platform>" opens.
    public var url: URL { link.canonicalURL }

    /// The tab's title: who posted it where, or "<Platform> post".
    public var title: String {
        let platform = link.platform.displayName
        if let authorName { return "\(authorName) · \(platform)" }
        if let handle { return "@\(handle) · \(platform)" }
        return String(localized: "\(platform) post")
    }

    /// Video by its address (a reel, a TikTok): the frame's ground is black, as a player's is.
    public var isVideo: Bool { link.isVideoByAddress }
}

/// A tab's post frame as kept across a relaunch: the post, and whether the frame or the full
/// site was the tab's page.
public struct SavedPostFrame: Hashable, Sendable, Codable {
    public var post: FramedPost
    public var isShown: Bool

    public init(post: FramedPost, isShown: Bool) {
        self.post = post
        self.isShown = isShown
    }

    /// The platforms of the first builds with saved frames (before 2026-12-08). Those builds
    /// decode the whole list or nothing, and a platform they do not know fails it, so they get
    /// only these frames, under the store's first key (`PostFrames`).
    public static let firstPlatforms: Set<SocialLink.Platform> = [.instagram, .tiktok, .youtube, .x]

    /// Whether a build from before 2026-12-08 can decode this frame.
    public var isReadableByFirstBuilds: Bool { Self.firstPlatforms.contains(post.link.platform) }
}

/// A list decoded element by element: one that fails (a platform a later build added) is left
/// out, never the whole list.
public struct LossyList<Element: Decodable>: Decodable {
    public var elements: [Element]

    public init(from decoder: any Decoder) throws {
        var container = try decoder.unkeyedContainer()
        var elements: [Element] = []
        while !container.isAtEnd {
            if let element = try? container.decode(Element.self) {
                elements.append(element)
            } else {
                // Step past the element that failed (a failed decode does not move on); one
                // that is not even an object ends the list.
                guard (try? container.decode(Skipped.self)) != nil else { break }
            }
        }
        self.elements = elements
    }

    private struct Skipped: Decodable {}
}

/// What the frame shows in place of the embed.
public enum PostFramePhase: String, Sendable, Equatable {
    /// Nothing asked of the platform yet (the tab is not on screen).
    case idle
    /// The embed is loading.
    case loading
    /// The embed shows the post.
    case shown
    /// The platform will not show the post here (removed, private, age-gated, embedding off, a
    /// wall, no answer): Plain's fallback, with the way to the full site.
    case unavailable
    /// The embed's web view is gone (its process ended, or a newer embed took its place):
    /// "Tap to reload".
    case stopped
}

/// What an embed's own signs say about the post, with no script in it: the checked messages of
/// the host page's bridge, the frame's navigations and the waits the frame runs. Pure, so the
/// rules are tested without a web view. The signs are the ones the embed proof's verdicts use
/// (docs/research/messages-proofs.md, measured on the Duo and the simulator).
public struct PostFrameWatch: Sendable, Equatable {
    public private(set) var phase = PostFramePhase.idle
    /// The embed's own frame loaded.
    public private(set) var frameLoaded = false
    private var frameNavigations = 0
    private let measuresItself: Bool
    /// The embed's document is read before the post shows (`EmbedDocumentCheck`).
    private let checksDocument: Bool
    /// The document's answer: nil until it comes.
    private var documentShowsPost: Bool?
    /// The embed's own signs said "shown" while the document's answer was still out.
    private var shownByEmbed = false

    public init(_ page: EmbedHostPage) {
        measuresItself = page.measuresItself
        checksDocument = EmbedDocumentCheck.applies(to: page.link)
    }

    /// The embed starts loading (again).
    public mutating func begin() {
        phase = .loading
        frameLoaded = false
        frameNavigations = 0
        documentShowsPost = nil
        shownByEmbed = false
    }

    /// The embed's document was read (`EmbedDocumentCheck.showsPost`): a post it will not show
    /// falls back; one it shows waits for the embed's own signs, if they have not come yet.
    public mutating func noteDocument(showsPost: Bool) {
        guard checksDocument, phase == .loading else { return }
        documentShowsPost = showsPost
        if !showsPost {
            phase = .unavailable
        } else if shownByEmbed {
            phase = .shown
        }
    }

    /// The embed's own signs say the post is in: shown, unless its document is still being read.
    private mutating func show() {
        guard phase == .loading else { return }
        if checksDocument, documentShowsPost == nil {
            shownByEmbed = true
        } else {
            phase = .shown
        }
    }

    /// The tab left the screen: the embed is released and nothing is asked until it is back.
    public mutating func rest() {
        phase = .idle
        frameLoaded = false
        frameNavigations = 0
        documentShowsPost = nil
        shownByEmbed = false
    }

    public mutating func note(_ message: EmbedMessage) {
        switch message {
        case .frameLoad:
            frameLoaded = true
            // A player shows once its frame is in; a post that sizes itself, once it says its
            // height (Instagram's page for a post it will not show never does).
            if !measuresItself { show() }
        case .measure:
            if measuresItself { show() }
        case .player(.youtube, .error, _, _):
            // YouTube's player says why it shows nothing: a bad id (2, 100), an HTML5 error (5),
            // embedding turned off by the owner (101, 150), no Referer (152, 153). The page is
            // the way to that video.
            if phase == .loading || phase == .shown { phase = .unavailable }
        case .player(let platform, let event, let value, _):
            guard platform == .tiktok, phase == .loading || phase == .shown else { return }
            // TikTok's player says why it shows nothing: an invalid video, embedding turned
            // off, its server's error or too many requests. A playback or autoplay error is the
            // player's own to show.
            if event == .error || (event == .playerError && [1001, 1002, 2001, 2005].contains(value ?? 0)) {
                phase = .unavailable
            }
        }
    }

    /// The embed's frame went to `url`. Its first navigation is the embed itself; a later one to
    /// a sign-in or consent page is a wall.
    public mutating func noteFrameNavigation(_ url: URL) {
        frameNavigations += 1
        guard frameNavigations > 1, phase == .loading || phase == .shown else { return }
        let text = url.absoluteString
        if ["/accounts/login", "/challenge", "/login", "consent."].contains(where: text.contains) { phase = .unavailable }
    }

    /// The host page failed, or nothing came within `FixedChoices.postFrameLoadWait`.
    public mutating func noteNoAnswer() {
        if phase == .loading { phase = .unavailable }
    }

    /// `FixedChoices.postFrameMeasureWait` after the frame loaded, a post that sizes itself has
    /// not said its height: the platform's own "may have been removed" page.
    public mutating func noteMeasureWaitEnded() {
        if phase == .loading, frameLoaded, measuresItself, !shownByEmbed { phase = .unavailable }
    }

    /// The embed's web view is gone: its process ended, or the pool took it for a newer embed.
    public mutating func noteStopped() {
        if phase == .loading || phase == .shown { phase = .stopped }
    }
}

extension SocialLink.Platform {
    /// The SF Symbol standing for the platform on a card and in the post frame's header. A
    /// generic symbol, never the platform's logo: Plain ships no one else's marks.
    public var symbolName: String {
        switch self {
        case .instagram: "camera"
        case .tiktok: "music.note"
        case .youtube: "play.rectangle"
        // Not `text.bubble`, which is Site Comments (docs/ui-motion.md §2.1).
        case .x: "quote.bubble"
        case .reddit: "bubble.left.and.bubble.right"
        case .facebook: "person.2"
        case .threads: "at"
        case .spotify: "waveform"
        }
    }
}
