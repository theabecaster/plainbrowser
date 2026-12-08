import Foundation

/// The post viewer's rules (docs/research/post-viewing.md; owner, 2026-12-07): a card's tap opens
/// its post in a viewer over the chat, not in a new tab. The viewer's page becomes a tab only
/// when the user asks ("Open as Tab"), and then without a reload. Pure, so the rules are tested
/// without a web view.

/// What a card's tap shows in the viewer.
public enum PostViewerContent: Hashable, Sendable {
    /// The platform's official embed in Plain's post frame (`FixedChoices.postFramePlatforms`).
    case frame(FramedPost)
    /// The page at the card's address (YouTube's mobile page, an article, any other link).
    case page(URL)

    /// Nil for an address the viewer never loads: only web pages open in it.
    public init?(_ card: PostCard) {
        if let post = FramedPost(card) {
            self = .frame(post)
            return
        }
        guard let scheme = card.url.scheme?.lowercased(), scheme == "https" || scheme == "http", card.url.host() != nil else { return nil }
        self = .page(card.url)
    }

    /// The post's address: what Copy Link and Share give.
    public var url: URL {
        switch self {
        case .frame(let post): post.url
        case .page(let url): url
        }
    }
}

/// Where the viewer sits (docs/state-rules.md, "The post viewer").
public enum PostViewerPlacement: String, Sendable, Equatable {
    /// Over Messages' full-screen surface: the viewer is the screen, and zooms from the card.
    case overMessages
    /// Messages is in the side pane: the viewer takes the page area beside it, and the chat stays.
    case pageArea

    public init(messagesInSidePane: Bool) {
        self = messagesInSidePane ? .pageArea : .overMessages
    }
}

/// The viewer's life. One viewer per window.
public enum PostViewerPhase: String, Sendable, Equatable {
    case closed
    /// The zoom from the card runs; the page loads under it.
    case opening
    case shown
    /// The zoom back to the card runs (a button's, or a swipe down under the finger).
    case closing
}

/// One card's post, as the viewer knows it: the message it came from and its address.
public struct PostViewerKey: Hashable, Sendable {
    public var message: UUID
    public var url: URL

    public init(message: UUID, url: URL) {
        self.message = message
        self.url = url
    }
}

/// The viewer's state on one window: its phase, the post it shows and the one kept warm after a
/// close. At most one page shows and one more waits (`FixedChoices.postViewerWarmSeconds`).
public struct PostViewerState: Sendable, Equatable {
    public private(set) var phase = PostViewerPhase.closed
    /// The post on screen (opening, shown or closing).
    public private(set) var shown: PostViewerKey?
    /// The post closed last, its page kept alive and paused until `warmUntil`.
    public private(set) var warm: PostViewerKey?
    public private(set) var warmUntil: Date?

    public init() {}

    /// What an open does with the pages the viewer holds.
    public enum Open: Sendable, Equatable {
        /// The warm page is this post's: it shows again as it was, with no load.
        case reuseWarm
        /// A new page loads. `dropsWarm`: a warm page (another post's, or this one's past its
        /// time) goes first.
        case load(dropsWarm: Bool)
        /// A viewer is already opening or closing, or shows this very post: nothing happens.
        case refused
        /// Another post shows (the page area, beside the chat): its page goes and this one loads.
        case replace
    }

    /// A card was tapped at `now`.
    public mutating func open(_ key: PostViewerKey, now: Date) -> Open {
        switch phase {
        case .opening, .closing:
            return .refused
        case .shown:
            guard shown != key else { return .refused }
            shown = key
            phase = .opening
            return .replace
        case .closed:
            // A warm page past its time whose expiry has not run yet is released by this open.
            let hadWarm = warm != nil
            expire(now: now)
            shown = key
            phase = .opening
            if warm == key {
                warm = nil
                warmUntil = nil
                return .reuseWarm
            }
            warm = nil
            warmUntil = nil
            return .load(dropsWarm: hadWarm)
        }
    }

    /// The opening zoom landed (or was turned back to the card: `landed` false closes it, and
    /// the page that had begun to load is not kept).
    public mutating func openEnded(landed: Bool) {
        guard phase == .opening else { return }
        phase = landed ? .shown : .closed
        if !landed { shown = nil }
    }

    /// Close was asked (the button, a swipe down's start). False when there is nothing to close.
    public mutating func beginClose() -> Bool {
        guard phase == .shown else { return false }
        phase = .closing
        return true
    }

    /// The closing zoom ended: in the card (`closed`), where the page is kept warm until
    /// `FixedChoices.postViewerWarmSeconds` from `now`; or back on the viewer (a swipe let go short).
    public mutating func closeEnded(closed: Bool, now: Date) {
        guard phase == .closing else { return }
        guard closed else {
            phase = .shown
            return
        }
        phase = .closed
        warm = shown
        warmUntil = now.addingTimeInterval(FixedChoices.postViewerWarmSeconds)
        shown = nil
    }

    /// Whether "Open as Tab" acts now: only on a viewer at rest.
    public var mayPromote: Bool { phase == .shown }

    /// "Open as Tab": the page is a tab's from here on and the viewer holds nothing of it.
    /// False when it cannot happen now.
    public mutating func promote() -> Bool {
        guard mayPromote else { return false }
        phase = .closed
        shown = nil
        return true
    }

    /// The viewer's page went without a zoom (its page asked to close, an app took the link).
    public mutating func dropShown() {
        guard phase != .closed else { return }
        phase = .closed
        shown = nil
    }

    /// The warm page's time is up at `now`. True when the caller must release it.
    @discardableResult
    public mutating func expire(now: Date) -> Bool {
        guard let until = warmUntil, warm != nil, now >= until else { return false }
        warm = nil
        warmUntil = nil
        return true
    }

    /// Memory is short, or the window closes: the warm page goes now. True when there was one.
    @discardableResult
    public mutating func dropWarm() -> Bool {
        guard warm != nil else { return false }
        warm = nil
        warmUntil = nil
        return true
    }
}

/// A swipe down on the viewer: how far it has closed, and whether letting go closes it.
public enum PostViewerSwipe {
    /// The zoom's progress (0 the viewer, 1 the card) for a finger `translation` points down a
    /// viewer `height` points tall.
    public static func progress(translation: Double, height: Double) -> Double {
        guard height > 0 else { return 0 }
        return min(max(translation / (height * FixedChoices.postViewerSwipeTravel), 0), 1)
    }

    /// Letting go at `progress` with `velocity` points a second downward closes the viewer.
    public static func closes(progress: Double, velocity: Double) -> Bool {
        if velocity < -FixedChoices.postViewerSwipeFlickSpeed { return false }
        return progress > FixedChoices.postViewerSwipeCommit || velocity > FixedChoices.postViewerSwipeFlickSpeed
    }
}
