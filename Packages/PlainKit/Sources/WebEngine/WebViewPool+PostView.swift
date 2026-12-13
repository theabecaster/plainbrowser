#if canImport(UIKit)
import BrowserCore
import PerfSignposts
import UIKit
import WebKit

/// Post View in a tab (docs/research/post-viewing.md, "Post View"; owner, 2026-12-08): a post of
/// a platform with an official embed that ends up in Plain shows in the post frame, Plain's own
/// view of it, with Show Website always on screen.
///
/// It is decided when the page's answer arrives (`decidePolicyFor response`), never when the
/// navigation starts: by then WebKit has already offered a tapped link to the app that claims it
/// (`.allow` in the action's decision), and Plain's own loads from other apps and chats were
/// offered before the tab was made (`AppLinkCenter`). An app link that an app takes never
/// reaches this point, so Post View never stands in the way of iOS's app links.
extension WebViewPool {
    /// What a slot keeps for Post View.
    struct SlotPostView {
        /// The main-frame navigation in flight that went to a post: the first post address it
        /// reached and what Plain knew of the navigation then. Nil for any other navigation.
        var pending: (url: URL, navigation: PostViewRules.Navigation, id: WKNavigation?)?
        /// The page Show Website's load of a post already in History showed (`Tab.postViewVisited`): its title does not rename the post's visit.
        weak var quietItem: WKBackForwardListItem?
        /// Post View's picture over the website while it loads (`revealWebsite`).
        var revealCover: UIView?
        var revealWatch: Task<Void, Never>?
    }

    /// A main-frame navigation's decision: notes whether it is going to a post. A hop of the
    /// same navigation (a share link's redirect, or the platform's own redirect to a sign-in
    /// page) keeps the post it already reached.
    func notePostViewAction(_ action: WKNavigationAction, url: URL, in slot: Slot, webView: WKWebView) {
        // A redirect hop of the navigation that reached the post keeps it: the same navigation
        // where WebKit names it, else an untapped hop while that navigation is in flight (Plain's
        // own loads, Back and Forward clear the post first: `userNavigated`).
        let isHop: Bool = {
            guard let pending = slot.postView.pending, slot.isNavigationProvisional else { return false }
            if let id = pending.id, let current = action.mainFrameNavigation { return id === current }
            return action.navigationType == .other
        }()
        if isHop { return }
        // A link the user taps in the page an outside link opened is met inside Plain. A real
        // tap only: WebKit calls a script's `click()` a link activation too, and a page an
        // outside link opened must not click its way into Post View.
        if let tab = slot.tab, tab.arrivedFromOutside,
           action.navigationType == .linkActivated || action.navigationType == .formSubmitted,
           isTapped(tab, isLinkActivation: true) {
            tab.arrivedFromOutside = false
        }
        guard let link = SocialLink(url), FixedChoices.postFramePlatforms.contains(link.platform) else {
            slot.postView.pending = nil
            return
        }
        let isForm = action.request.httpMethod == "POST" || action.navigationType == .formSubmitted
            || action.navigationType == .formResubmitted
        slot.postView.pending = (url, PostViewRules.Navigation(
            isBackForward: action.navigationType == .backForward, isReload: action.navigationType == .reload,
            // The page on screen: its committed history item. `webView.url` is already the new
            // address for a load Plain starts (a typed address, a link from another app or a
            // chat), which made such a post look like a tap inside its own site.
            isFormSubmission: isForm, isRestoring: slot.isRestoring, from: webView.backForwardList.currentItem?.url,
            websiteWanted: slot.tab?.postViewWebsiteWanted ?? [],
            // The load Plain started for a link from outside, its redirects and whatever the
            // page it shows does by itself; a real tap in that page is a link met inside Plain.
            isFromOutside: slot.tab?.arrivedFromOutside == true
        ), action.mainFrameNavigation)
    }

    /// The page's answer came: the post Post View shows in its place, or nil when the page
    /// loads. Called once per main-frame answer that WebKit will show.
    func postViewAnswer(final: URL?, in slot: Slot) -> SocialLink? {
        guard let pending = slot.postView.pending else { return nil }
        slot.postView.pending = nil
        guard let tab = slot.tab, !tab.showsPostFrame else { return nil }
        return PostViewRules.post(for: pending.url, final: final, navigation: pending.navigation)
    }

    /// The tab's navigation was answered with a post: Post View takes the page's place. The
    /// page the link was tapped on, if any, stays in the web view under it; Back shows it again.
    func showPostView(_ link: SocialLink, in tab: Tab) {
        guard let slot = slot(for: tab) else { return }
        let coversPage = slot.webView.url != nil
        Signposts.signposter.emitEvent(Signposts.postViewShow, "\(link.platform.rawValue, privacy: .public) \(coversPage ? "over" : "new", privacy: .public)")
        framePost(FramedPost(link: link), in: tab)
        tab.postFrame?.coversPage = coversPage
        TestIsolation.note("postView")
        // A change of what the page area shows, in place: a crossfade from the page the link was
        // on (ui-motion §4.2), never a cut.
        if let surface = tab.postFrame?.surface, surface.window != nil {
            surface.alpha = 0
            UIView.animate(
                withDuration: EngineChoices.postViewRevealFade, delay: 0, options: [.allowUserInteraction, .beginFromCurrentState]
            ) {
                surface.alpha = 1
            }
            UIAccessibility.post(notification: .screenChanged, argument: surface)
        }
        if coversPage { tab.set(\.canGoBack, true) }
        // The tab shows the post now: its title, its address (`showPostFrame`) and, once the
        // frame is on screen, its embed. The page under it is no longer loading.
        tab.set(\.isLoading, tab.postFrame?.phase == .loading)
        // A visit to the post once the post shows, as its page's would be once it loaded
        // (`PostFrame.change`). A post the platform will not show falls back to its page, whose
        // own load is then the one visit.
        tab.postFrame?.recordsVisit = true
    }

    /// The post Post View took a page's place for is on screen: one visit to it, as its page
    /// would have been. History finds it later (the shell keeps none for a private tab, and a
    /// viewer's page in no list reports nothing).
    func recordPostViewVisit(_ frame: PostFrame) {
        guard let tab = frame.tab, tab.postFrame === frame, tab.showsPostFrame else { return }
        tab.onVisit?(frame.post.url, frame.post.title)
        tab.postViewVisited = PostViewRules.websiteKey(frame.post.link)
    }

    /// Show Website (or the platform would not show the post): the post's own page loads in
    /// the tab, through Plain's normal navigation, with Post View's picture over it until the
    /// page has drawn, then one crossfade. The user's choice stays for this post in this tab.
    func showWebsite(in tab: Tab, why: PostViewExit) {
        guard tab.pool === self, tab.showsPostFrame, let frame = tab.postFrame else { return }
        let link = frame.post.link
        Signposts.signposter.emitEvent(Signposts.postFrameLeave, "\(why.rawValue, privacy: .public)")
        let slot = slot(for: tab)
        tab.postViewWebsiteWanted.insert(PostViewRules.websiteKey(link))
        let cover = frame.surface?.window == nil ? nil : frame.surface?.snapshotView(afterScreenUpdates: false)
        let covered = frame.coversPage
        // A post not shown yet left no visit: the website's own load is the one.
        frame.recordsVisit = false
        load(frame.post.url, in: tab)
        // Over a page the link was tapped on, Post View was a stand-in for this one load: the
        // website now has its place in the tab's history, and Back goes to the page before.
        if covered { dropPostFrame(of: tab) }
        if let slot, let cover { revealWebsite(in: slot, under: cover, url: frame.post.url) }
    }

    /// Back on Post View over the page its link was tapped on: that page shows again, as it was.
    func leavePostView(in tab: Tab) {
        guard tab.showsPostFrame, tab.postFrame?.coversPage == true, let slot = slot(for: tab) else { return }
        Signposts.signposter.emitEvent(Signposts.postFrameLeave, "\(PostViewExit.back.rawValue, privacy: .public)")
        // Left before it showed: no visit to a post the user never saw.
        tab.postFrame?.recordsVisit = false
        // The live surface fades over the page first: a snapshot of it goes blank once the frame
        // rests (its embed web view leaves), so Back would cut instead of crossfading.
        if let surface = tab.postFrame?.surface, surface.window != nil, surface.alpha > 0 {
            surface.isUserInteractionEnabled = false
            UIView.animate(
                withDuration: EngineChoices.postViewRevealFade, delay: 0, options: [.beginFromCurrentState]
            ) {
                surface.alpha = 0
            } completion: { [weak self, weak tab] _ in
                // Off screen by then (the frame rests): whole again for its next showing.
                defer { surface.alpha = 1; surface.isUserInteractionEnabled = true }
                guard let self, let tab, tab.postFrame?.surface === surface else { return }
                self.finishLeavingPostView(in: tab, slot: slot)
            }
            return
        }
        finishLeavingPostView(in: tab, slot: slot)
    }

    private func finishLeavingPostView(in tab: Tab, slot: Slot) {
        guard tab.showsPostFrame, tab.postFrame?.coversPage == true else { return }
        leavePostFrame(in: tab)
        dropPostFrame(of: tab)
        let webView = slot.webView
        tab.set(\.canGoBack, webView.canGoBack)
        tab.set(\.isLoading, webView.isLoading)
        // The page's own connection verdict again ("Not Secure" on http).
        slot.handler.updateSecurity(of: webView)
        UIAccessibility.post(notification: .screenChanged, argument: webView)
    }

    /// The tab has no post frame any more (nothing to return to).
    private func dropPostFrame(of tab: Tab) {
        restPostFrame(of: tab)
        tab.postFrame = nil
        postFrameDidChange?(tab)
    }

    /// Keeps `cover` (Post View's picture) over the tab's page until the website has drawn its
    /// first screen (committed, and `FixedChoices.postViewRevealProgress` of its load), at most
    /// `postViewRevealWait`, then fades it.
    private func revealWebsite(in slot: Slot, under cover: UIView, url: URL) {
        endReveal(slot)
        guard let container = slot.container else { return }
        cover.frame = container.bounds
        cover.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        cover.isUserInteractionEnabled = false
        cover.accessibilityElementsHidden = true
        container.addSubview(cover)
        slot.postView.revealCover = cover
        let site = CardSite(url)?.key
        let deadline = ContinuousClock.now + FixedChoices.postViewRevealWait
        slot.postView.revealWatch = Task { [weak self, weak slot] in
            while ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(50))
                // The tab closed or its page went: the picture goes with it, now.
                guard !Task.isCancelled, let slot, slot.postView.revealCover === cover,
                      slot.container != nil, slot.webView.superview === cover.superview else {
                    return cover.removeFromSuperview()
                }
                let webView = slot.webView
                let committed = !slot.isNavigationProvisional && webView.url.map { CardSite($0)?.key == site } == true
                if committed, !webView.isLoading || webView.estimatedProgress >= FixedChoices.postViewRevealProgress { break }
                if slot.tab?.loadError != nil { break }
            }
            guard !Task.isCancelled, let self, let slot, slot.postView.revealCover === cover else { return }
            slot.postView.revealCover = nil
            slot.postView.revealWatch = nil
            self.fadeOut(cover, in: slot)
        }
    }

    private func fadeOut(_ cover: UIView, in slot: Slot) {
        guard let container = slot.container, cover.superview == nil || cover.superview === container else {
            return cover.removeFromSuperview()
        }
        if cover.superview == nil {
            cover.frame = container.bounds
            cover.isUserInteractionEnabled = false
            container.addSubview(cover)
        }
        UIView.animate(
            withDuration: EngineChoices.postViewRevealFade, delay: 0, options: [.allowUserInteraction, .beginFromCurrentState]
        ) {
            cover.alpha = 0
        } completion: { _ in
            cover.removeFromSuperview()
        }
    }

    /// The tab left the screen or its page changed hands: the reveal's picture goes now.
    func endReveal(_ slot: Slot) {
        slot.postView.revealWatch?.cancel()
        slot.postView.revealWatch = nil
        slot.postView.revealCover?.removeFromSuperview()
        slot.postView.revealCover = nil
    }
}

extension Tab {
    /// Post View shows over the page the post's link was tapped on: Back shows that page again.
    public var postViewCoversPage: Bool { showsPostFrame && postFrame?.coversPage == true }

    /// Show Website in Post View: the post's own page, in this tab.
    public func showWebsite() {
        pool?.showWebsite(in: self, why: .website)
    }
}
#endif
