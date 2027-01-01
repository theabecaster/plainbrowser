#if canImport(UIKit)
import BrowserCore
import Foundation
import WebKit

/// The person's Stop, from the tap until WebKit has ended the load too.
@MainActor struct StoppedLoad {
    /// The tab shows the load as ended while the web view still says it is loading.
    private(set) var isShown = false
    /// The address whose load makes WebKit let go of a stopped one, and that load, until it ends.
    private(set) var wayOutURL: URL?
    var wayOut: WKNavigation?
    private var check: Task<Void, Never>?
    /// The stopped load's address, when its start was still to come.
    private var unstartedURL: URL?
    /// Another load was asked for since: the next start is that one's, not the stopped load's own.
    private(set) var isSuperseded = false

    mutating func asked(unstartedURL: URL?, check: Task<Void, Never>) {
        self.check?.cancel()
        self.check = check
        self.unstartedURL = unstartedURL
        isSuperseded = false
        isShown = true
    }

    /// The person, or the page, asks for another load: that one ends the stopped load, and Plain
    /// has nothing left to do.
    mutating func newLoadAsked() {
        check?.cancel()
        check = nil
        wayOut = nil
        wayOutURL = nil
        unstartedURL = nil
        isSuperseded = true
    }

    /// A main-frame load is being decided: a new one, unless it is the stopped load's own, decided late.
    mutating func loadDecided(_ url: URL) {
        if unstartedURL == nil || unstartedURL != url { newLoadAsked() }
    }

    mutating func ended() {
        newLoadAsked()
        isShown = false
    }

    mutating func leaves(by url: URL) { wayOutURL = url }

    func isWayOut(_ action: WKNavigationAction) -> Bool {
        wayOutURL != nil && action.navigationType == .other && action.request.url == wayOutURL
    }
}

// Stop ends the load at once in what the person sees, always (docs/state-rules.md §7).
//
// WebKit ends a stopped load by asking its process. When a page of another site is on its way, that
// process is a new one, and if it dies before the page begins WebKit tells the app nothing: the web
// view says it is loading for good and `stopLoading()` does nothing (iOS 27.2). Only another load
// gets it out. A reload would lose what was typed on the page still on screen; a load of its
// address that is stopped as it starts keeps the page as it is.
extension WebViewPool {
    /// What the tab shows ends here, whatever WebKit does.
    func stopAsked(in tab: Tab) {
        guard let slot = slot(for: tab), !tab.showsPostFrame else { return }
        // WebKit may report no end for a load stopped before its start.
        if slot.settingsLoad != nil, !slot.isNavigationProvisional || !slot.hasSettings(of: slot.provisionalNavigation) {
            restorePageSettings(of: slot)
        }
        guard slot.webView.isLoading else { return }
        slot.stop.asked(
            unstartedURL: slot.isNavigationProvisional ? nil : slot.webView.url,
            check: Task { [weak self, weak slot] in
                try? await Task.sleep(for: EngineChoices.stopSettle)
                guard !Task.isCancelled, let self, let slot else { return }
                self.stopDidNotEnd(slot)
            }
        )
        // The page on its way has not begun: the tab is back on the one still on screen.
        if slot.hasPageOnItsWay, let page = slot.shownURL { tab.set(\.url, page) }
        tab.set(\.isLoading, false)
    }

    /// WebKit still says it is loading: its process for the page on its way is gone.
    private func stopDidNotEnd(_ slot: Slot) {
        guard let tab = slot.tab, self.slot(for: tab) === slot, !slot.isDiscarding, !tab.showsPostFrame,
              slot.stop.isShown, slot.hasPageOnItsWay, slot.webView.isLoading else { return }
        guard let page = slot.shownURL else {
            // Never had a page: back to Start. A restored tab keeps its address, for Reload.
            if slot.webView.backForwardList.currentItem == nil { tab.set(\.url, nil) }
            return
        }
        // The settings and the scheme were set for the page that never came.
        restorePageSettings(of: slot)
        applyInterfaceStyle(to: slot.webView, site: NavigationRules.siteKey(for: page), isPrivate: tab.isPrivate)
        // A form's result is never asked for again, not even for a moment, and nothing is asked for
        // behind the private lock. Whatever the person loads next ends the stopped load.
        guard !(tab.isPrivate && privateTabsAreLocked()), !tab.isFormResult, !tab.isAwaitingResubmit, !slot.holdsForm, NavigationRules.schemeKind(of: page) == .web,
              var address = URLComponents(url: page, resolvingAgainstBaseURL: true) else { return }
        // With its fragment it would be a jump within the page, which ends nothing.
        address.fragment = nil
        guard let url = address.url else { return }
        // First the address, then the load: WebKit publishes its address inside `load`.
        slot.stop.leaves(by: url)
        slot.stop.wayOut = slot.webView.load(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData))
    }

    /// A main-frame load started: the one that ends a stopped load is stopped in its turn; any
    /// other is shown, also when the web view never stopped saying it is loading (no KVO then).
    func loadStarted(_ slot: Slot, _ navigation: WKNavigation?) {
        if let wayOut = slot.stop.wayOut, wayOut === navigation { return slot.webView.stopLoading() }
        guard let tab = slot.tab, !tab.showsPostFrame else { return }
        // Stop came before the load's own start: that start changes nothing the person sees.
        if slot.stop.isShown, !slot.stop.isSuperseded {
            slot.webView.stopLoading()
            return stopAsked(in: tab)
        }
        slot.stop.ended()
        if let url = slot.webView.url { tab.set(\.url, url) }
        tab.set(\.isLoading, slot.webView.isLoading)
    }

    /// The page's process ended just as Stop was tapped on a tab that never had a page: it goes
    /// back to Start, and nothing loads again. False: the crash is handled as any other.
    func stoppedFirstPageDied(_ slot: Slot) -> Bool {
        guard slot.stop.isShown, !slot.stop.isSuperseded, let tab = slot.tab, !tab.showsPostFrame,
              slot.shownURL == nil, slot.webView.backForwardList.currentItem == nil else { return false }
        navigationLeftProvisional(slot, nil)
        slot.stop.ended()
        tab.set(\.url, nil)
        tab.set(\.isLoading, false)
        return true
    }

    /// The load in flight committed or ended. One that committed as Stop was tapped is the tab's
    /// page, under its own address. While another load ends the stopped one, only that load's end counts.
    func stoppedLoadEnded(_ slot: Slot, _ navigation: WKNavigation?) {
        guard slot.stop.isShown else { return }
        if let wayOut = slot.stop.wayOut, let navigation, wayOut !== navigation { return }
        let isSuperseded = slot.stop.isSuperseded
        slot.stop.ended()
        guard let tab = slot.tab, !tab.showsPostFrame, let url = slot.webView.url else { return }
        tab.set(\.url, url)
        // The next load is already on its way: the web view never stopped loading between them.
        if isSuperseded { tab.set(\.isLoading, slot.webView.isLoading) }
    }
}

extension WebViewPool.Slot {
    /// A page has been asked for and has not begun, its start told or not.
    var hasPageOnItsWay: Bool {
        isNavigationProvisional || (webView.url != shownURL && webView.url != webView.backForwardList.currentItem?.url)
    }
}
#endif
