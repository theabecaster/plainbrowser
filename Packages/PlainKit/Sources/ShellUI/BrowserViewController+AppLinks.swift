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

/// How an arriving link's side-pane effect (`givePageItsRoom`) is gated. Content (making the tab
/// and loading the link) is never dropped.
enum ArrivalPaneGate {
    /// Synchronous arrival with no wait: applies immediately.
    case immediate
    /// Deferred arrival in its original window: applies only while `ticket` is still current.
    case ifCurrent(IntentGate.Ticket, StaticString)
    /// Fallback window (the arrival's ticket belongs to another window): skips the pane change
    /// and emits the stale-intent signpost.
    case drop(StaticString)
}

extension BrowserViewController {
    /// A web link Plain was asked to open from outside. `.otherApp` (another app or a
    /// notification, Plain being the default browser, docs/research/sign-in.md) is offered to the
    /// app that claims it before any tab exists; `.system` (a widget, Siri, Shortcuts, Spotlight,
    /// Handoff: the user asked for Plain) never is. A link no app took opens in a new tab of the
    /// window's mode, on screen, in place of a sheet or the gallery. Anything but http and https
    /// is ignored.
    public func open(externalURL url: URL, source: LinkSource = .system) {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return }
        Signposts.signposter.emitEvent(Signposts.linkFromOtherApp)
        let center = AppLinkCenter.shared
        guard source == .otherApp, AppLinkRules.shouldCheck(source: source, url: url, searchEngine: data.searchEngine) else {
            showArrival(url, offersRedirects: false)
            return
        }
        // Sent back by the app Plain handed it to ("open in browser"): it stays, redirects too.
        if center.isReturning(url) {
            Signposts.signposter.emitEvent(Signposts.appLinkReturn)
            showArrival(url, offersRedirects: false)
            return
        }
        center.arrive(url, in: self)
    }

    /// The tab for a link from outside that no app took, loading it. With `offersRedirects`, the
    /// load's redirect hops are offered to apps until the page commits (a tracker link that ends
    /// in an app), and the tab closes when one takes it.
    @discardableResult
    func showArrival(_ link: URL, offersRedirects: Bool, paneGate: ArrivalPaneGate = .immediate) -> Tab {
        // Without its click identifiers (`LinkTracking`), as Safari loads a link from Mail or
        // Messages. An app that claims the link got it as it was sent, before this.
        let url = LinkTracking.cleanedNoting(link, for: .navigation, at: "open")
        let tab = arrivalTab(paneGate: paneGate)
        if offersRedirects {
            tab.loadFromOutside(url, closesTabOnHandoff: true)
        } else {
            tab.load(url)
        }
        // Its own page, never Post View: the link came from outside Plain (owner, 2026-12-09).
        tab.markArrivedFromOutside()
        return tab
    }

    /// The tab arriving content lands in, on screen. Before the saved tabs are in, the tab joins
    /// them and stays on screen (`EngineTabs.restoreSession`).
    func arrivalTab(paneGate: ArrivalPaneGate = .immediate) -> Tab {
        // Sheets (Settings, History...) and the previous page's questions close so the new page
        // is what shows. A question closed unanswered gets its safe answer (cancel, deny): its
        // alert is released, and `PromptAnswer` answers with the fallback.
        let root = navigationController ?? self
        if root.presentedViewController != nil { root.dismiss(animated: true) }
        if isShowingGallery { dismissGalleryFading() }
        // A private window stays private: the link opens in a new private tab (owner D11 = B,
        // 2026-11-30; until then the window switched to regular for it). Private before the load,
        // so nothing of it reaches history. The window's fallback takes it when it is on screen
        // (principle 1).
        let isPrivate = showsPrivateMode
        endAddressEditing()
        // Only the pane effect is gated: the arriving tab still opens even after a newer pane
        // request.
        switch paneGate {
        case .immediate:
            givePageItsRoom(for: .outside)
        case .ifCurrent(let ticket, let door):
            givePageItsRoom(for: .outside, ifCurrent: ticket, door: door)
        case .drop(let door):
            Signposts.signposter.emitEvent(Signposts.staleIntentDropped, "\(door, privacy: .public)")
        }
        let previous = currentTab?.id
        let tab = tabForArrivingContent(private: isPrivate)
        AppLinkCenter.shared.notePrevious(previous, for: tab)
        return tab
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
    /// - `.chat`: a new tab after the one on screen, shown. The caller makes the conversation
    ///   its Back target (the ids in the source).
    /// - `.comments`: a new tab after the one on screen, shown, of the window's mode and profile.
    /// - `.card` (Open in App only; a card's tap opens the post frame, owner 2026-12-04): the
    ///   toast "No app opened this link." and nothing else.
    /// - `.frameExit`: the full site in the frame's own tab.
    /// - `.otherApp`, `.system`: as `open(externalURL:source:)`.
    /// A custom scheme from a chat or a comment asks as a tapped page link does; from a post
    /// frame or a card it is refused.
    @discardableResult
    public func openLink(_ url: URL, from source: LinkSource, ticket: IntentGate.Ticket? = nil) async -> OpenedLink {
        switch AppLinkRules.tappedLink(url) {
        case .web:
            return await openWebLink(url, from: source, ticket: ticket)
        case .fallback(let page):
            guard source.allowsOtherSchemes else { return .nothing }
            return await openWebLink(page, from: source, ticket: ticket)
        case .open:
            return await openOtherScheme(url, from: source, asking: false)
        case .ask:
            return await openOtherScheme(url, from: source, asking: true)
        case .own:
            guard source.allowsOtherSchemes, let command = PlainLink.command(from: url) else { return .nothing }
            perform(command)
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

    private func openWebLink(_ url: URL, from source: LinkSource, ticket: IntentGate.Ticket? = nil) async -> OpenedLink {
        if source == .otherApp || source == .system {
            open(externalURL: url, source: source)
            return .nothing
        }
        let ticket = ticket ?? sidePaneUI.ticket()
        // A post frame's tab may move on while iOS is asked (an address typed, Back): the link
        // then loads nothing over what the user chose.
        let frameTab: Tab? = if case .frameExit(let id) = source { session.tabs.existingTab(id) } else { nil }
        let navigations = frameTab?.navigationCount
        // Asked again just before iOS is: a frame that navigated meanwhile opens no app either.
        let isWanted = { [weak frameTab] in
            frameTab?.navigationCount == navigations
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
        switch source {
        case .card:
            tabsUI.toast.show(Self.noAppOpenedLinkMessage, haptic: .nothingThere)
            return .nothing
        case .frameExit(let id):
            guard session.tabs.entry(id) != nil, let tab = frameTab, tab.navigationCount == navigations else { return .nothing }
            tab.loadFromOutside(url, closesTabOnHandoff: false)
            return .tab(tab)
        case .chat, .comments, .otherApp, .system:
            if isShowingGallery { dismissGalleryFading() }
            endAddressEditing()
            // Only the pane effect is gated: the link's tab still opens even when a newer pane
            // choice arrived while iOS answered.
            givePageItsRoom(for: .outside, ifCurrent: ticket, door: "openWebLink")
            let previous = currentTab
            // After the tab on screen, in its mode and profile; with none (the start screen), a
            // tab of the window's mode.
            let tab = previous.map { session.tabs.newTab(opener: $0) } ?? session.tabs.newTab(isPrivate: showsPrivateMode)
            AppLinkCenter.shared.notePrevious(previous?.id, for: tab)
            tab.loadFromOutside(url, closesTabOnHandoff: true)
            show(tab)
            return .tab(tab)
        }
    }

    static let couldNotOpenLinkMessage = "Couldn't open this link."
    static let noAppOpenedLinkMessage = "No app opened this link."
}

private extension LinkSource {
    /// A chat bubble or a comment may hold any link; a post frame's exits and a card are web
    /// links only (docs/research/messages.md §6).
    var allowsOtherSchemes: Bool {
        switch self {
        case .chat, .comments: true
        case .otherApp, .system, .card, .frameExit: false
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
        perform(command)
    }

    /// A link tapped in a post frame's embed: iOS offers it to the app that claims it before
    /// it loads in the frame's tab (never suppressed, owner 2026-12-08).
    public func tab(_ tab: Tab, leavesPostFrameTo url: URL) {
        let ticket = sidePaneUI.ticket()
        Task { await openLink(url, from: .frameExit(tab: tab.id), ticket: ticket) }
    }
}
#endif
