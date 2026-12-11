import Foundation

/// Post View (docs/research/post-viewing.md, "Post View"; owner, 2026-12-08): a social post that
/// ends up in Plain shows in Plain's own view of it, the platform's official embed under Plain's
/// header, with Show Website always on screen. Only for links met inside Plain (a page, a chat,
/// a comment, the address field): a link from outside Plain loads its page. App links come first and are never touched: Post
/// View is decided only once a page's answer has come back, after iOS had its chance to hand
/// the link to an app. Pure, so the rules are tested without a web view.
public enum PostViewRules {
    /// What Plain knows about a main-frame navigation when its answer arrives.
    public struct Navigation: Sendable, Equatable {
        /// Back, Forward or a jump in the history list: the user returns to what they saw.
        public var isBackForward = false
        /// A reload: the user asked for this page again, as it is.
        public var isReload = false
        /// A form's submission (or its resubmission): never a shared post.
        public var isFormSubmission = false
        /// The tab is restoring its saved state.
        public var isRestoring = false
        /// The address of the page the tab shows now (nil for a new tab).
        public var from: URL?
        /// The posts the user asked to see as the website in this tab (`websiteKey`).
        public var websiteWanted: Set<String> = []
        /// The link came from outside Plain (another app with Plain as the default browser, a
        /// widget, Shortcuts, Spotlight, Handoff): it loads its own page, as Apple's rule for a
        /// default browser asks ("must navigate directly to the specified destination and render
        /// the expected web content"; owner, 2026-12-09: "Real page for outside links").
        public var isFromOutside = false

        public init(
            isBackForward: Bool = false, isReload: Bool = false, isFormSubmission: Bool = false, isRestoring: Bool = false,
            from: URL? = nil, websiteWanted: Set<String> = [], isFromOutside: Bool = false
        ) {
            self.isFromOutside = isFromOutside
            self.isBackForward = isBackForward
            self.isReload = isReload
            self.isFormSubmission = isFormSubmission
            self.isRestoring = isRestoring
            self.from = from
            self.websiteWanted = websiteWanted
        }
    }

    /// The post Post View shows in place of the page at `url`, or nil when the page loads as it
    /// is. `url` is the first address of the navigation Plain recognized (a share link's hop or
    /// the post itself); `final` is where the answer came from, which must still be the same
    /// platform's site (a hop to another site is that site's page).
    public static func post(for url: URL, final: URL?, navigation: Navigation) -> SocialLink? {
        guard let link = SocialLink(url), FixedChoices.postFramePlatforms.contains(link.platform) else { return nil }
        if navigation.isBackForward || navigation.isReload || navigation.isFormSubmission || navigation.isRestoring { return nil }
        if navigation.isFromOutside { return nil }
        if navigation.websiteWanted.contains(websiteKey(link)) { return nil }
        let site = CardSite(link.platform).key
        // A tap inside the platform's own site: the user is using the site (signed in, most
        // likely), not opening a post someone shared.
        if let from = navigation.from, CardSite(from)?.key == site { return nil }
        if let final, CardSite(final)?.key != site { return nil }
        return link
    }

    /// The key a post's "Show Website" is remembered by in its tab: the platform and the post's
    /// id, so a share link and the canonical address of one post are the same post.
    public static func websiteKey(_ link: SocialLink) -> String {
        "\(link.platform.rawValue):\(link.id)"
    }

    /// Whether a link tapped inside the embed goes to the very post on screen (Instagram's
    /// picture, "View more on Instagram"): the user is already looking at it, so Post View stays
    /// and its Show Website draws the eye instead of the platform's sign-in wall taking over.
    public static func isSamePost(_ url: URL?, as link: SocialLink) -> Bool {
        guard let url, let other = SocialLink(url) else { return false }
        return other.platform == link.platform && other.id == link.id
    }
}

/// What Post View shows the user while the post is on screen, and how it leaves.
public enum PostViewExit: String, Sendable, Equatable {
    /// Show Website: the user asked for the real page.
    case website
    /// The platform would not show the post here (removed, private, embedding off, a wall, no
    /// answer): the real page takes its place by itself, as it would have without Post View.
    case unavailable
    /// Back, in a tab where Post View covers the page the link was tapped on.
    case back
}
