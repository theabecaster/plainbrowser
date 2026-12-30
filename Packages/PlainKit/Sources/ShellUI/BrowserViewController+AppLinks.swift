#if canImport(UIKit)
import BrowserCore
import FeatureUI
import DesignSystem
import Foundation
import PerfSignposts
import PlainShared
import UIKit
import WebEngine

// A link Plain loads itself goes straight to the app that claims it, with no question and no page first. A
// tapped link in a page is WebKit's.

// MARK: - Links from other apps

extension BrowserViewController {
    /// A web link Plain was asked to open from outside. `.otherApp` is offered to the app that claims it before
    /// any tab exists; `.system` (a widget, Siri, Shortcuts, Spotlight, Handoff: the user asked for Plain) never
    /// is. Anything but http and https is ignored.
    ///
    /// `fromOutside`: the link brought Plain forward, so Messages in every form gives the page way
    /// (`.linkFromOutside`). A link Plain itself opens keeps `.outside`.
    public func open(externalURL url: URL, source: LinkSource = .system, fromOutside: Bool = false, cause: PaneCause) {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return }
        Signposts.signposter.emitEvent(Signposts.linkFromOtherApp)
        let center = AppLinkCenter.shared
        let ask: PageAsk = fromOutside ? .linkFromOutside : .outside
        guard source == .otherApp, AppLinkRules.shouldCheck(source: source, url: url, searchEngine: data.searchEngine) else {
            showArrival(url, offersRedirects: false, ask: ask, cause: cause)
            return
        }
        // Sent back by the app Plain handed it to ("open in browser"): it stays.
        if center.isReturning(url) {
            Signposts.signposter.emitEvent(Signposts.appLinkReturn)
            showArrival(url, offersRedirects: false, ask: ask, cause: cause)
            return
        }
        center.arrive(url, in: self, ask: ask, cause: cause)
    }

    /// Without the side-pane change, for deferred work that lands in another window or without a bound ticket.
    public func openDroppingPane(externalURL url: URL, door: StaticString) {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return }
        Signposts.signposter.emitEvent(Signposts.linkFromOtherApp)
        dropStalePaneIntent(door: door)
        _ = showArrivalContent(url, offersRedirects: false)
    }

    /// The window the link arrived in closed: its pane choice is dropped as for any late work, but Messages still
    /// steps away from the link's page.
    func linkFromOutsideLandedHere(_ ask: PageAsk) {
        guard ask == .linkFromOutside else { return }
        givePageItsRoom(for: .linkFromOutside, cause: .user)
    }

    /// With `offersRedirects`, the load's redirect hops are offered to apps until the page commits, and the tab
    /// closes when one takes it.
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

    /// Leaves the side pane alone: callers gate it (`LateWork`, `givePageItsRoom(cause:)`).
    @discardableResult
    func showArrivalContent(_ link: URL, offersRedirects: Bool) -> Tab {
        // Without its click identifiers. An app that claims the link got it as it was sent, before this.
        let url = LinkTracking.cleanedNoting(link, for: .navigation, at: "open")
        let tab = arrivalTabContent()
        if offersRedirects {
            tab.loadFromOutside(url, closesTabOnHandoff: true)
        } else {
            tab.load(url)
        }
        // Never Post View: the link came from outside Plain.
        tab.markArrivedFromOutside()
        return tab
    }

    /// Before the saved tabs are in, the tab joins them and stays on screen (`EngineTabs.restoreSession`).
    func arrivalTabContent() -> Tab {
        closeWhatCoversAnArrivingPage()
        // Private before the load, so nothing of it reaches history.
        let isPrivate = showsPrivateMode
        endAddressEditing()
        let previous = currentTab?.id
        let tab = tabForArrivingContent(private: isPrivate)
        AppLinkCenter.shared.notePrevious(previous, for: tab)
        return tab
    }

    /// A question closed unanswered gets its safe answer: `PromptAnswer` answers with the fallback.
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

    /// Closes with no Reopen offer: that is navigation, not a close by hand.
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

    /// With `-PlainAppLinkAnswer`: the `debug.arrivals` element, so UI tests can observe an arrival. `droppedPane`:
    /// a newer pane request landed while it was pending.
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

public enum OpenedLink {
    /// An app took it; Plain shows nothing new.
    case app
    case tab(Tab)
    /// A refused scheme, a Cancel, or no app for Open in App.
    case nothing
}

extension BrowserViewController {
    /// Opens a link the user tapped outside a page. The app that claims it gets it first; otherwise:
    /// - `.chat`, `.comments`: a new tab after the one on screen, of the window's mode and profile.
    /// - `.card` (Open in App only): the toast "Couldn't open this link".
    /// - `.frameExit`: the full site in the frame's own tab.
    /// - `.otherApp`, `.system`: as `open(externalURL:source:)`.
    /// A custom scheme from a chat or a comment asks first; from a post frame or a card it is refused.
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
        // The frame's tab may move on while iOS is asked: the link then loads nothing over what the user chose.
        let frameTab: Tab? = if case .frameExit(let id) = source { session.tabs.existingTab(id) } else { nil }
        let navigations = frameTab?.navigationCount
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
            // The link's tab still opens even when a newer pane choice arrived while iOS answered.
            var openedTab: Tab!
            sidePaneUI.finish(LateWork(ticket: ticket), door: door, content: {
                self.closeWhatCoversAnArrivingPage()
                self.endAddressEditing()
                let previous = self.currentTab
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
    /// A post frame's exits and a card are web links only.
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

    /// Not under a sheet or an alert, which would hide the toast.
    public func tabCouldNotOpenLink(_ tab: Tab) {
        let root = navigationController ?? self
        guard !isShowingGallery, root.presentedViewController == nil,
              tab === currentTab || isShownInOtherPane(tab.id) else { return }
        tabsUI.toast.show(Self.couldNotOpenLinkMessage, haptic: .nothingThere)
    }

    /// Does what a widget's link does. Another build's scheme is not this app's and does nothing.
    public func tab(_ tab: Tab, openPlainLink url: URL) {
        // The `/@handle` and `/join` pages' Open in Plain button.
        if PassportLinkCenter.shared.take(url) { return }
        guard let command = PlainLink.command(from: url) else { return }
        perform(command, cause: .user)
    }

    /// A link tapped in a post frame's embed: offered to the app that claims it before it loads in the frame's
    /// tab.
    public func tab(_ tab: Tab, leavesPostFrameTo url: URL) {
        let ticket = sidePaneUI.ticket()
        Task { await openLink(url, from: .frameExit(tab: tab.id), cause: .late(ticket, door: "postFrame.exit")) }
    }
}
#endif
