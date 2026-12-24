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

    mutating func asked(check: Task<Void, Never>?) {
        self.check?.cancel()
        self.check = check
        isShown = true
    }

    /// The person, or the page, asks for another load: that one ends the stopped load, and Plain
    /// has nothing left to do. The tab shows loading again when it starts.
    mutating func newLoadAsked() {
        check?.cancel()
        check = nil
        wayOut = nil
        wayOutURL = nil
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
// view says it is loading for good and `stopLoading()` does nothing (measured on iOS 27.2,
// docs/decisions.md). Only another load gets it out. A reload would lose what was typed on the page
// still on screen; a load of its address that is stopped as it starts keeps the page as it is.
extension WebViewPool {
    /// Stop was tapped, and the web view told. What the tab shows ends here, whatever WebKit does.
    func stopAsked(in tab: Tab) {
        guard let slot = slot(for: tab), !tab.showsPostFrame, slot.webView.isLoading else { return }
        // The page on its way has not begun: the tab is back on the one still on screen.
        let page = slot.committed?.url
        slot.stop.asked(check: !slot.isNavigationProvisional ? nil : Task { [weak self, weak slot] in
            try? await Task.sleep(for: EngineChoices.stopSettle)
            guard !Task.isCancelled, let self, let slot else { return }
            self.stopDidNotEnd(slot, page: page)
        })
        if slot.isNavigationProvisional, let page { tab.set(\.url, page) }
        tab.set(\.isLoading, false)
    }

    /// WebKit still says it is loading: its process for the page on its way is gone.
    private func stopDidNotEnd(_ slot: Slot, page: URL?) {
        guard let tab = slot.tab, slots[tab.id] === slot, !slot.isDiscarding, !tab.showsPostFrame,
              slot.stop.isShown, slot.isNavigationProvisional, slot.webView.isLoading else { return }
        guard let page else {
            // Never had a page: back to Start. A restored tab keeps its address, for Reload.
            if slot.webView.backForwardList.currentItem == nil { tab.set(\.url, nil) }
            return
        }
        // The rules and the scheme were set for the page that never came.
        reapplyContentRules(for: tab, mainFrameURL: page)
        applyInterfaceStyle(to: slot.webView, site: NavigationRules.siteKey(for: page), isPrivate: tab.isPrivate)
        // A form's result is never asked for again, not even for a moment. The tab works without
        // it: whatever the person loads next ends the stopped load.
        guard !tab.isFormResult, !tab.isAwaitingResubmit, !slot.holdsForm, NavigationRules.schemeKind(of: page) == .web,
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
        guard slot.stop.isShown, let tab = slot.tab else { return }
        slot.stop.ended()
        guard !tab.showsPostFrame else { return }
        if let url = slot.webView.url { tab.set(\.url, url) }
        tab.set(\.isLoading, slot.webView.isLoading)
    }

    /// The load in flight committed or ended. One that committed as Stop was tapped is the tab's
    /// page, under its own address. While another load ends the stopped one, only that load's end counts.
    func stoppedLoadEnded(_ slot: Slot, _ navigation: WKNavigation?) {
        guard slot.stop.isShown else { return }
        if let wayOut = slot.stop.wayOut, let navigation, wayOut !== navigation { return }
        slot.stop.ended()
        guard let tab = slot.tab, !tab.showsPostFrame, let url = slot.webView.url else { return }
        tab.set(\.url, url)
    }
}
#endif
