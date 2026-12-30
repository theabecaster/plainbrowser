#if canImport(UIKit)
import BrowserCore
import PerfSignposts
import UIKit
import WebKit

/// Post View in a tab: a post of a platform with an official embed shows in the post frame, Plain's
/// own view of it, with Show Website always on screen.
///
/// It is decided when the page's answer arrives (`decidePolicyFor response`), never when the
/// navigation starts: by then the link has already been offered to the app that claims it, so Post
/// View never stands in the way of iOS's app links.
extension WebViewPool {
    struct SlotPostView {
        /// The main-frame navigation in flight that went to a post: the first post address it
        /// reached and what Plain knew of the navigation then.
        var pending: (url: URL, navigation: PostViewRules.Navigation, id: WKNavigation?)?
        /// The page Show Website's load of a post already in History showed (`Tab.postViewVisited`): its title does not rename the post's visit.
        weak var quietItem: WKBackForwardListItem?
        /// Post View's picture over the website while it loads (`revealWebsite`).
        var revealCover: UIView?
        var revealWatch: Task<Void, Never>?
    }

    /// Notes whether a main-frame navigation is going to a post. A hop of the same navigation (a
    /// share link's redirect, or the platform's own redirect to a sign-in page) keeps the post it
    /// already reached.
    func notePostViewAction(_ action: WKNavigationAction, url: URL, in slot: Slot, webView: WKWebView) {
        // The same navigation where WebKit names it, else an untapped hop while that navigation is
        // in flight (Plain's own loads, Back and Forward clear the post first: `userNavigated`).
        let isHop: Bool = {
            guard let pending = slot.postView.pending, slot.isNavigationProvisional else { return false }
            if let id = pending.id, let current = action.mainFrameNavigation { return id === current }
            return action.navigationType == .other
        }()
        if isHop { return }
        // A real tap only: WebKit calls a script's `click()` a link activation too, and a page an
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
            // The page on screen is its committed history item: `webView.url` is already the new
            // address for a load Plain starts, which would make such a post look like a tap inside
            // its own site.
            isFormSubmission: isForm, isRestoring: slot.isRestoring, from: webView.backForwardList.currentItem?.url,
            websiteWanted: slot.tab?.postViewWebsiteWanted ?? [],
            // The load Plain started for a link from outside, its redirects and whatever the
            // page it shows does by itself; a real tap in that page is a link met inside Plain.
            isFromOutside: slot.tab?.arrivedFromOutside == true
        ), action.mainFrameNavigation)
    }

    /// The post Post View shows in place of the page, or nil when the page loads. Called once per
    /// main-frame answer that WebKit will show.
    func postViewAnswer(final: URL?, in slot: Slot) -> SocialLink? {
        guard let pending = slot.postView.pending else { return nil }
        slot.postView.pending = nil
        guard let tab = slot.tab, !tab.showsPostFrame else { return nil }
        return PostViewRules.post(for: pending.url, final: final, navigation: pending.navigation)
    }

    /// The page the link was tapped on, if any, stays in the web view under Post View; Back shows
    /// it again.
    func showPostView(_ link: SocialLink, in tab: Tab) {
        guard let slot = slot(for: tab) else { return }
        let coversPage = slot.webView.url != nil
        Signposts.signposter.emitEvent(Signposts.postViewShow, "\(link.platform.rawValue, privacy: .public) \(coversPage ? "over" : "new", privacy: .public)")
        framePost(FramedPost(link: link), in: tab)
        tab.postFrame?.coversPage = coversPage
        TestIsolation.note("postView")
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
        // The page under it is no longer loading.
        tab.set(\.isLoading, tab.postFrame?.phase == .loading)
        // One visit, once the post shows. A post the platform will not show falls back to its page,
        // whose own load is then the one visit.
        tab.postFrame?.recordsVisit = true
    }

    /// The post is on screen: one visit to it, as its page would have been.
    func recordPostViewVisit(_ frame: PostFrame) {
        guard let tab = frame.tab, tab.postFrame === frame, tab.showsPostFrame else { return }
        tab.onVisit?(frame.post.url, frame.post.title)
        tab.postViewVisited = PostViewRules.websiteKey(frame.post.link)
    }

    /// The post's own page loads in the tab, with Post View's picture over it until the page has
    /// drawn. The user's choice stays for this post in this tab.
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
        // Post View was a stand-in for this one load: the website now has its place in the tab's
        // history, and Back goes to the page before.
        if covered { dropPostFrame(of: tab) }
        if let slot, let cover { revealWebsite(in: slot, under: cover, url: frame.post.url) }
    }

    /// Back on Post View over the page its link was tapped on: that page shows again, as it was.
    func leavePostView(in tab: Tab) {
        guard tab.showsPostFrame, tab.postFrame?.coversPage == true, let slot = slot(for: tab) else { return }
        Signposts.signposter.emitEvent(Signposts.postFrameLeave, "\(PostViewExit.back.rawValue, privacy: .public)")
        // Left before it showed: no visit to a post the user never saw.
        tab.postFrame?.recordsVisit = false
        // The live surface fades, not a snapshot: that goes blank once the frame rests (its embed
        // web view leaves).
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

    private func dropPostFrame(of tab: Tab) {
        restPostFrame(of: tab)
        tab.postFrame = nil
        postFrameDidChange?(tab)
    }

    /// Keeps `cover` over the tab's page until the website has committed and reached
    /// `FixedChoices.postViewRevealProgress` of its load, at most `postViewRevealWait`, then fades
    /// it.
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

    public func showWebsite() {
        pool?.showWebsite(in: self, why: .website)
    }
}
#endif
