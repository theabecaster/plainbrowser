#if canImport(UIKit)
import BrowserCore
import FeatureUI
import DesignSystem
import Foundation
import PerfSignposts
import PlainShared
import UIKit
import WebEngine

// Links that belong to an app (docs/research/app-links.md). What Safari does: a link Plain is
// asked to open that an installed app claims goes straight to the app, with no question and no
// page first. A tapped link in a page is WebKit's; these are the links Plain loads itself.

// MARK: - Links from other apps

extension BrowserViewController {
    /// A web link Plain was asked to open from outside. `.otherApp` (another app or a
    /// notification, Plain being the default browser, docs/research/sign-in.md) is offered to the
    /// app that claims it before any tab exists; `.system` (a widget, Siri, Shortcuts, Spotlight,
    /// Handoff: the user asked for Plain) never is. A link no app took opens in a new tab of the
    /// window's mode, on screen, in place of a sheet or the gallery. Anything but http and https
    /// is ignored.
    ///
    /// `fromOutside`: the link brought Plain forward from another app or the system (the scene's
    /// links, `SceneDelegate`), so Messages in every form gives the page way (`.linkFromOutside`).
    /// A link Plain itself opens (a Passport's, a chat's own-scheme link) keeps `.outside`.
    public func open(externalURL url: URL, source: LinkSource = .system, fromOutside: Bool = false, cause: PaneCause) {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return }
        Signposts.signposter.emitEvent(Signposts.linkFromOtherApp)
        let center = AppLinkCenter.shared
        let ask: PageAsk = fromOutside ? .linkFromOutside : .outside
        guard source == .otherApp, AppLinkRules.shouldCheck(source: source, url: url, searchEngine: data.searchEngine) else {
            showArrival(url, offersRedirects: false, ask: ask, cause: cause)
            return
        }
        // Sent back by the app Plain handed it to ("open in browser"): it stays, redirects too.
        if center.isReturning(url) {
            Signposts.signposter.emitEvent(Signposts.appLinkReturn)
            showArrival(url, offersRedirects: false, ask: ask, cause: cause)
            return
        }
        center.arrive(url, in: self, ask: ask, cause: cause)
    }

    /// Runs `open(externalURL:)`'s content flow while dropping only the side-pane change (when
    /// deferred work such as a Passport link lands in another window or without a bound ticket).
    public func openDroppingPane(externalURL url: URL, door: StaticString) {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return }
        Signposts.signposter.emitEvent(Signposts.linkFromOtherApp)
        dropStalePaneIntent(door: door)
        _ = showArrivalContent(url, offersRedirects: false)
    }

    /// A link from outside that landed in this window because the one it arrived in closed: its
    /// pane choice is dropped as for any late work, but no message may show beside or over the
    /// link's page, so Messages still steps away here (owner, 2026-12-18).
    func linkFromOutsideLandedHere(_ ask: PageAsk) {
        guard ask == .linkFromOutside else { return }
        givePageItsRoom(for: .linkFromOutside, cause: .user)
    }

    /// The tab for a link from outside that no app took, loading it. With `offersRedirects`, the
    /// load's redirect hops are offered to apps until the page commits (a tracker link that ends
    /// in an app), and the tab closes when one takes it.
    @discardableResult
    func showArrival(_ link: URL, offersRedirects: Bool, ask: PageAsk = .outside, cause: PaneCause) -> Tab {
        var opened: Tab!
        switch cause {
        case .user:
            givePageItsRoom(for: ask, cause: .user)
            opened = showArrivalContent(link, offersRedirects: offersRedirects)
        case .late(let ticket, let door):
            sidePaneUI.finish(LateWork(ticket: ticket), door: door, content: {
                opened = self.showArrivalContent(link, offersRedirects: offersRedirects)
            }, pane: {
                self.givePageItsRoom(for: ask, cause: .late(ticket, door: door))
            })
        }
        return opened
    }

    /// Content half of `showArrival`: cleans tracking parameters, opens the arriving tab, and
    /// starts the load without touching side-pane state (callers gate the pane via `LateWork` /
    /// `givePageItsRoom(cause:)`).
    @discardableResult
    func showArrivalContent(_ link: URL, offersRedirects: Bool) -> Tab {
        // Without its click identifiers (`LinkTracking`), as Safari loads a link from Mail or
        // Messages. An app that claims the link got it as it was sent, before this.
        let url = LinkTracking.cleanedNoting(link, for: .navigation, at: "open")
        let tab = arrivalTabContent()
        if offersRedirects {
            tab.loadFromOutside(url, closesTabOnHandoff: true)
        } else {
            tab.load(url)
        }
        // Its own page, never Post View: the link came from outside Plain (owner, 2026-12-09).
        tab.markArrivedFromOutside()
        return tab
    }

    /// The tab arriving content lands in, on screen, without changing side-pane state. Before the
    /// saved tabs are in, the tab joins them and stays on screen (`EngineTabs.restoreSession`).
    func arrivalTabContent() -> Tab {
        closeWhatCoversAnArrivingPage()
        // A private window stays private: the link opens in a new private tab (owner D11 = B,
        // 2026-11-30; until then the window switched to regular for it). Private before the load,
        // so nothing of it reaches history. The window's fallback takes it when it is on screen
        // (principle 1).
        let isPrivate = showsPrivateMode
        endAddressEditing()
        let previous = currentTab?.id
        let tab = tabForArrivingContent(private: isPrivate)
        AppLinkCenter.shared.notePrevious(previous, for: tab)
        return tab
    }

    /// Sheets (Settings, History...) and the previous page's questions close so the new page is
    /// what shows, and the switcher with them. A question closed unanswered gets its safe answer
    /// (cancel, deny): its alert is released, and `PromptAnswer` answers with the fallback.
    private func closeWhatCoversAnArrivingPage() {
        let root = navigationController ?? self
        // Under the private shield at once: a sheet over the private list never outlives the shield.
        if isUnderPrivateShield {
            closeSheetAtOnce()
        } else if root.presentedViewController != nil {
            root.dismiss(animated: true)
        }
        if isShowingGallery { dismissGalleryFading() }
    }

    /// An app took the link `tab` was made for before it showed a page: the tab closes with no
    /// Reopen offer (that is navigation, not a close by hand) and the tab before it shows again.
    func closeTabTakenByApp(_ tab: Tab) {
        guard session.tabs.entry(tab.id) != nil else { return }
        Signposts.signposter.emitEvent(Signposts.appLinkTabClosed)
        let wasShown = tab === currentTab
        let previous = AppLinkCenter.shared.takePrevious(for: tab)
        closeTab(tab, offer: .undoOnly)
        guard wasShown, let previous, session.tabs.entry(previous) != nil else { return }
        let before = session.tabs.tab(previous)
        if before !== currentTab { show(before) }
    }

    /// The window the user is in takes the pending links of a window that closed.
    func noteActiveForAppLinks() {
        AppLinkCenter.shared.activeBrowser = self
    }

    #if DEBUG
    private static let exposesArrivals = ProcessInfo.processInfo.arguments.contains("-PlainAppLinkAnswer")

    /// Creates (once) and updates the `debug.arrivals` accessibility element when
    /// `-PlainAppLinkAnswer` is set, so UI tests can observe arrival milestones (`pending`,
    /// `timedout`, `answered`), held-tab load counts, whether the arrival timed out, and whether
    /// its pane effect was dropped because a newer pane request landed while pending (M2).
    func updateDebugArrivals(state: String, loads: Int, timedOut: Bool = false, droppedPane: Bool = false) {
        guard Self.exposesArrivals, isViewLoaded else { return }
        let marker: UIView
        if let existing = messagesUI.debugArrivalsView {
            marker = existing
        } else {
            let made = UIView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
            made.isAccessibilityElement = true
            made.accessibilityIdentifier = "debug.arrivals"
            made.isUserInteractionEnabled = false
            made.alpha = 0.02
            view.addSubview(made)
            messagesUI.debugArrivalsView = made
            marker = made
        }
        view.bringSubviewToFront(marker)
        marker.accessibilityValue = "arrival=\(state) loads=\(loads) timedout=\(timedOut ? 1 : 0) droppedPane=\(droppedPane ? 1 : 0)"
    }
    #endif
}

// MARK: - Links from Messages and Site Comments

/// Where a link opened through `openLink(_:from:)` went.
public enum OpenedLink {
    /// An app took it; Plain shows nothing new.
    case app
    /// It loads in this tab.
    case tab(Tab)
    /// Nothing opened (a refused scheme, a Cancel, or no app for Open in App).
    case nothing
}

extension BrowserViewController {
    /// Opens a link the user tapped outside a page: in a Messages chat, a Site Comments comment,
    /// a post card's Open in App, or leaving a post frame. The app that claims the link gets it
    /// first; otherwise:
    /// - `.chat`, `.comments`: a new tab after the one on screen, shown, of the window's mode and profile.
    /// - `.card` (Open in App only; a card's tap opens the post frame, owner 2026-12-04): the
    ///   toast "Couldn't open this link" and nothing else.
    /// - `.frameExit`: the full site in the frame's own tab.
    /// - `.otherApp`, `.system`: as `open(externalURL:source:)`.
    /// A custom scheme from a chat or a comment asks as a tapped page link does; from a post
    /// frame or a card it is refused.
    /// - Parameter isWanted: asked once iOS has answered; false opens nothing.
    @discardableResult
    public func openLink(
        _ url: URL, from source: LinkSource, cause: PaneCause, isWanted: @escaping () -> Bool = { true }
    ) async -> OpenedLink {
        switch AppLinkRules.tappedLink(url) {
        case .web:
            return await openWebLink(url, from: source, cause: cause, isWanted: isWanted)
        case .fallback(let page):
            guard source.allowsOtherSchemes else { return .nothing }
            return await openWebLink(page, from: source, cause: cause, isWanted: isWanted)
        case .open:
            return await openOtherScheme(url, from: source, asking: false)
        case .ask:
            return await openOtherScheme(url, from: source, asking: true)
        case .own:
            guard source.allowsOtherSchemes, let command = PlainLink.command(from: url) else { return .nothing }
            perform(command, cause: cause)
            return .nothing
        case .refuse:
            return .nothing
        }
    }

    private func openOtherScheme(_ url: URL, from source: LinkSource, asking: Bool) async -> OpenedLink {
        guard source.allowsOtherSchemes else { return .nothing }
        let signposter = Signposts.signposter
        let interval = signposter.beginInterval(Signposts.enginePrompt, id: signposter.makeSignpostID(), "external")
        let result = await openExternally(url, asking: asking)
        signposter.endInterval(Signposts.enginePrompt, interval)
        if result == .failed { tabsUI.toast.show(Self.couldNotOpenLinkMessage, haptic: .nothingThere) }
        return result == .opened ? .app : .nothing
    }

    private func openWebLink(
        _ url: URL, from source: LinkSource, cause: PaneCause, isWanted isStillWanted: @escaping () -> Bool
    ) async -> OpenedLink {
        if source == .otherApp || source == .system {
            open(externalURL: url, source: source, cause: cause)
            return .nothing
        }
        let ticket = cause.ticket ?? sidePaneUI.ticket()
        let door: StaticString = if case .late(_, let d) = cause { d } else { "openWebLink" }
        // A post frame's tab may move on while iOS is asked (an address typed, Back): the link
        // then loads nothing over what the user chose.
        let frameTab: Tab? = if case .frameExit(let id) = source { session.tabs.existingTab(id) } else { nil }
        let navigations = frameTab?.navigationCount
        // Asked again just before iOS is: a frame that navigated meanwhile opens no app either.
        let isWanted = { [weak frameTab] in
            frameTab?.navigationCount == navigations && isStillWanted()
        }
        if AppLinkRules.shouldCheck(source: source, url: url, searchEngine: data.searchEngine) {
            #if DEBUG
            messagesUI.debugLinkCheckStarts += 1
            #endif
            let opened = await AppLinkCenter.shared.check(url, source: source.signpostName, in: view.window?.windowScene, isWanted: isWanted)
            #if DEBUG
            messagesUI.debugLinkCheckAnswers += 1
            #endif
            if opened { return .app }
        }
        guard isStillWanted() else { return .nothing }
        switch source {
        case .card:
            tabsUI.toast.show(Self.couldNotOpenLinkMessage, haptic: .nothingThere)
            return .nothing
        case .frameExit(let id):
            guard session.tabs.entry(id) != nil, let tab = frameTab, tab.navigationCount == navigations else { return .nothing }
            tab.loadFromOutside(url, closesTabOnHandoff: false)
            return .tab(tab)
        case .chat, .comments, .packages, .otherApp, .system:
            // Only the pane effect is gated via `LateWork`: the link's tab still opens even when a
            // newer pane choice arrived while iOS answered (M1).
            var openedTab: Tab!
            sidePaneUI.finish(LateWork(ticket: ticket), door: door, content: {
                self.closeWhatCoversAnArrivingPage()
                self.endAddressEditing()
                let previous = self.currentTab
                // After the tab on screen, in its mode and profile; where the window has no tab of
                // the user's, its fallback is filled, as any arriving link fills it.
                let tab = if let previous, !self.session.tabs.isFallback(previous.id) {
                    self.session.tabs.newTab(opener: previous)
                } else {
                    self.tabForArrivingContent(private: self.showsPrivateMode)
                }
                AppLinkCenter.shared.notePrevious(previous?.id, for: tab)
                tab.loadFromOutside(url, closesTabOnHandoff: true)
                self.show(tab)
                openedTab = tab
            }, pane: {
                let isFromMessages = source == .chat || source == .packages
                self.givePageItsRoom(for: isFromMessages ? .chat : .outside, cause: .late(ticket, door: door))
            })
            return .tab(openedTab)
        }
    }

    static let couldNotOpenLinkMessage = String(localized: "Couldn't open this link")
}

private extension LinkSource {
    /// A chat bubble or a comment may hold any link; a post frame's exits and a card are web
    /// links only (docs/research/messages.md §6).
    var allowsOtherSchemes: Bool {
        switch self {
        case .chat, .comments: true
        case .otherApp, .system, .card, .frameExit, .packages: false
        }
    }
}

// MARK: - The engine's questions

extension BrowserViewController {
    /// A redirect hop of a load Plain started from outside (`Tab.loadFromOutside`).
    public func tab(_ tab: Tab, appTakes url: URL, isWanted: @escaping () -> Bool) async -> Bool {
        guard AppLinkRules.shouldCheck(source: .otherApp, url: url, searchEngine: data.searchEngine) else { return false }
        return await AppLinkCenter.shared.check(url, source: "redirect", in: view.window?.windowScene, isWanted: isWanted)
    }

    public func pool(_ pool: WebViewPool, appTookLinkIn tab: Tab) {
        closeTabTakenByApp(tab)
    }

    /// Only for a page on screen, and not under a sheet or an alert (the toast would be hidden).
    public func tabCouldNotOpenLink(_ tab: Tab) {
        let root = navigationController ?? self
        guard !isShowingGallery, root.presentedViewController == nil,
              tab === currentTab || isShownInOtherPane(tab.id) else { return }
        tabsUI.toast.show(Self.couldNotOpenLinkMessage, haptic: .nothingThere)
    }

    /// A tapped `plainbrowser:` link in a page does what a widget's does. Another build's scheme
    /// (Plain Dev's in the TestFlight app) is not this app's and does nothing.
    public func tab(_ tab: Tab, openPlainLink url: URL) {
        // The `/@handle` and `/join` pages' Open in Plain button.
        if PassportLinkCenter.shared.take(url) { return }
        guard let command = PlainLink.command(from: url) else { return }
        perform(command, cause: .user)
    }

    /// A link tapped in a post frame's embed: iOS offers it to the app that claims it before
    /// it loads in the frame's tab (never suppressed, owner 2026-12-08).
    public func tab(_ tab: Tab, leavesPostFrameTo url: URL) {
        let ticket = sidePaneUI.ticket()
        Task { await openLink(url, from: .frameExit(tab: tab.id), cause: .late(ticket, door: "postFrame.exit")) }
    }
}
#endif
