#if canImport(UIKit)
import BrowserCore
import Foundation
import PerfSignposts
import UIKit
import UIKit.UIGestureRecognizerSubclass
import WebKit

// Links that belong to an app (docs/research/app-links.md): the engine's part. A tapped link in
// a page is WebKit's (`.allow` lets it hand a cross-host tap to the app that claims it). This is
// the rest: the redirect hops of a load Plain started from outside, and custom schemes.

// MARK: - A real tap

/// Sees touches on a web view without taking part in them: it recognizes nothing, prevents
/// nothing and delays nothing. A tap is a touch that ended where it began (a scroll is not one);
/// a hardware Return or Space counts too (a focused link activated from the keyboard).
final class RealTapRecognizer: UIGestureRecognizer {
    /// Any finger came down, or a key: the user is acting on the page.
    var onTouch: (() -> Void)?
    var onTap: (() -> Void)?
    private var start: CGPoint?
    private var isTap = false
    private static let slop = EngineChoices.tapSlop

    init() {
        super.init(target: nil, action: nil)
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
    }

    override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool { false }
    override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        onTouch?()
        // One finger only: a second one makes it a pinch.
        if start == nil, touches.count == 1, event.allTouches?.count ?? 1 == 1, let touch = touches.first {
            start = touch.location(in: nil)
            isTap = true
        } else {
            isTap = false
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        guard isTap, let start, let touch = touches.first else { return }
        let point = touch.location(in: nil)
        if abs(point.x - start.x) > Self.slop || abs(point.y - start.y) > Self.slop { isTap = false }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        if isTap { onTap?() }
        state = .failed
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        state = .failed
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent) {
        let activates = presses.contains { press in
            guard let key = press.key?.keyCode else { return false }
            return key == .keyboardReturnOrEnter || key == .keypadEnter || key == .keyboardSpacebar
        }
        onTouch?()
        if activates { onTap?() }
    }

    override func reset() {
        start = nil
        isTap = false
    }
}

// MARK: - Slot state

extension WebViewPool {
    /// A navigation decision WebKit waits on, answered exactly once.
    final class HeldDecision {
        private var decide: ((WKNavigationActionPolicy) -> Void)?

        init(_ decide: @escaping (WKNavigationActionPolicy) -> Void) {
            self.decide = decide
        }

        /// One dropped unanswered is cancelled: WebKit raises (NSInternalInconsistencyException,
        /// a crash) when a decision handler goes away uncalled, e.g. when the pool went (its
        /// window closed) while the app check waited.
        isolated deinit {
            settle(.cancel)
        }

        func settle(_ policy: WKNavigationActionPolicy) {
            let decide = self.decide
            self.decide = nil
            decide?(policy)
        }
    }

    /// The redirect window of the load Plain started in a tab (`AppLinkRedirectWindow`), tied to
    /// that load's navigation.
    final class AppLinkWindowState {
        var rules: AppLinkRedirectWindow
        /// The navigation `load(_:)` returned: a hop is one of its requests, nothing else.
        weak var navigation: WKNavigation?
        /// The hop being offered to apps: WebKit waits for this answer.
        var held: HeldDecision?

        init(rules: AppLinkRedirectWindow, navigation: WKNavigation?) {
            self.rules = rules
            self.navigation = navigation
        }
    }

    /// What a slot keeps for app links.
    struct SlotAppLinks {
        /// The last real tap on the web view; nil once it opened a direct scheme (one tap opens
        /// one composer or call, never a script's second one).
        var lastTap: ContinuousClock.Instant?
        var promptGate = ExternalPromptGate()
        /// "Couldn't open this link." showed for the page on screen (once per tab per page).
        var toldOpenFailed = false
        var window: AppLinkWindowState?
        var recognizer: RealTapRecognizer?
    }
}

// MARK: - Pool

extension WebViewPool {
    /// Watches the slot's web view for real taps.
    func installTapWatch(on slot: Slot) {
        let recognizer = RealTapRecognizer()
        // Any touch on the page (a tap, a scroll, a pinch, a long press) ends the redirect
        // window, and a held arrival's wait, as the finger comes down: the tab is the user's now.
        recognizer.onTouch = { [weak self, weak slot] in
            guard let self, let slot else { return }
            if let tab = slot.tab { self.endAppLinkWait(of: tab) } else { self.endAppLinkWindow(slot) }
        }
        recognizer.onTap = { [weak self, weak slot] in
            guard let slot else { return }
            slot.appLinks.lastTap = .now
            self?.popupsSawTap(slot)
        }
        slot.webView.addGestureRecognizer(recognizer)
        slot.appLinks.recognizer = recognizer
    }

    /// A link or form the user tapped started a page load in this window (a new window's too).
    /// The update intro reads it at launch: a tapped link started something
    /// (docs/research/update-intro.md §3.1).
    func noteTappedNavigation(_ tab: Tab, _ action: WKNavigationAction) {
        guard action.navigationType == .linkActivated || action.navigationType == .formSubmitted,
              isTapped(tab, isLinkActivation: true) else { return }
        tappedNavigations &+= 1
        tab.pageRequests &+= 1
    }

    /// Whether the user tapped for the navigation being decided now (`AppLinkRules.isTapped`).
    /// `assistive` also counts a link activation while VoiceOver or Switch Control runs.
    func isTapped(_ tab: Tab, isLinkActivation: Bool, assistive: Bool = true) -> Bool {
        AppLinkRules.isTapped(
            isLinkActivation: isLinkActivation, lastTap: slot(for: tab)?.appLinks.lastTap, now: .now,
            assistiveActivation: assistive && (UIAccessibility.isVoiceOverRunning || UIAccessibility.isSwitchControlRunning)
        )
    }

    /// A custom-scheme navigation (`mailto:`, `tel:`, another app's scheme), already cancelled in
    /// the page (docs/research/app-links.md, 4.3). Only for the tab on screen.
    func openExternally(_ url: URL, from tab: Tab, isLinkActivation: Bool, isMainFrame: Bool) {
        guard isAttached(tab), let host, let slot = slot(for: tab) else { return }
        let tapped = isTapped(tab, isLinkActivation: isLinkActivation)
        let realTap = isTapped(tab, isLinkActivation: isLinkActivation, assistive: false)
        switch NavigationRules.externalAction(for: url, tapped: tapped, realTap: realTap, isMainFrame: isMainFrame) {
        case .ignore:
            return
        case .load(let fallback):
            tab.load(fallback)
        case .own:
            host.tab(tab, openPlainLink: url)
        case .open:
            // The tap is spent: a script cannot ride it to a second composer or call.
            slot.appLinks.lastTap = nil
            Task { [weak self, weak slot] in
                let result = await host.tab(tab, openExternally: url, asking: false)
                if result == .failed, let slot { self?.tellOpenFailed(slot, tab: tab) }
            }
        case .ask:
            guard slot.appLinks.promptGate.mayAsk(tapped: tapped), externalLimiter.allow(tab.id) else { return }
            Task { [weak self, weak slot] in
                let result = await Signposts.prompt("external") { await host.tab(tab, openExternally: url, asking: true) }
                guard let slot else { return }
                switch result {
                case .opened: break
                case .declined: slot.appLinks.promptGate.didCancel()
                case .failed: self?.tellOpenFailed(slot, tab: tab)
                }
            }
        }
    }

    private func tellOpenFailed(_ slot: Slot, tab: Tab) {
        guard !slot.appLinks.toldOpenFailed else { return }
        slot.appLinks.toldOpenFailed = true
        host?.tabCouldNotOpenLink(tab)
    }

    /// The user started a navigation in `tab` (a load from Plain, Back, Forward, a real tap on a
    /// link): the page may ask about an app again, and nothing waits on an app check any more.
    func userNavigated(in tab: Tab) {
        // A navigation from a post frame leaves it: the tab's own web view is its page again.
        leavePostFrame(in: tab)
        // A navigation Plain starts is a new one: no earlier post's answer carries over.
        slot(for: tab)?.postView.pending = nil
        // And it is the user's own: a link from outside no longer speaks for the tab.
        tab.arrivedFromOutside = false
        tab.navigationCount &+= 1
        slot(for: tab)?.appLinks.promptGate.userNavigated()
        endAppLinkWait(of: tab)
    }

    // MARK: Redirect hops

    /// Loads `url` in `tab` and offers the load's GET redirect hops to apps until the page
    /// commits (4.2). `url` itself was offered before the tab was made.
    func loadOfferingRedirects(_ url: URL, in tab: Tab, closesTab: Bool) {
        userNavigated(in: tab)
        performAskedLoad(url, in: tab) { [weak self] webView in
            let navigation = webView.load(URLRequest(url: url))
            guard let self, let slot = self.slot(for: tab) else { return }
            self.endAppLinkWindow(slot)
            slot.appLinks.window = AppLinkWindowState(
                rules: AppLinkRedirectWindow(first: url, closesTab: closesTab), navigation: navigation
            )
        }
    }

    /// A main-frame web navigation about to be allowed. True when it is a redirect hop being
    /// offered to apps: `decide` is then answered later (`.cancel` when an app took it or the
    /// window ended meanwhile, `.allow` otherwise). False: the caller allows it now.
    func offerRedirectHop(
        _ action: WKNavigationAction, url: URL, in slot: Slot, tab: Tab,
        decide: @escaping (WKNavigationActionPolicy) -> Void
    ) -> Bool {
        guard let state = slot.appLinks.window else { return false }
        let isSame = state.navigation != nil && action.mainFrameNavigation === state.navigation
        switch state.rules.hop(url: url, method: action.request.httpMethod, isSameNavigation: isSame) {
        case .pass:
            return false
        case .end:
            endAppLinkWindow(slot)
            return false
        case .check:
            guard let host else {
                endAppLinkWindow(slot)
                return false
            }
            let held = HeldDecision(decide)
            // WebKit pauses a navigation while its decision waits, so none should be held here;
            // were one, it is superseded and answered now, not dropped.
            state.held?.settle(.cancel)
            state.held = held
            // Asked again just before iOS is: a window that ended while the check waited (for the
            // scene to be active) must open nothing.
            let isWanted = { [weak slot] in slot?.appLinks.window === state && state.held === held }
            Task { [weak self, weak slot] in
                let opened = await host.tab(tab, appTakes: url, isWanted: isWanted)
                // The window ended meanwhile (a stop, a touch, another load, a close): its
                // handler was answered then, and this answer changes nothing.
                guard let self, let slot, slot.appLinks.window === state, state.held === held else { return }
                state.held = nil
                guard opened else { return held.settle(.allow) }
                let closesTab = state.rules.closesTab
                held.settle(.cancel)
                self.endAppLinkWindow(slot)
                if closesTab { self.host?.pool(self, appTookLinkIn: tab) }
            }
            return true
        }
    }

    /// Ends the slot's redirect window. A hop still waiting for its answer is cancelled: the
    /// user moved on, so nothing stale loads.
    func endAppLinkWindow(_ slot: Slot) {
        guard let state = slot.appLinks.window else { return }
        slot.appLinks.window = nil
        state.rules.end()
        let held = state.held
        state.held = nil
        held?.settle(.cancel)
    }

    /// The window's navigation committed or failed.
    func appLinkNavigationEnded(_ navigation: WKNavigation?, in slot: Slot, committed: Bool) {
        guard let state = slot.appLinks.window else { return }
        if committed || navigation === state.navigation { endAppLinkWindow(slot) }
    }

    // MARK: An arrival still waiting for its answer

    /// Shows `url` as the tab's address with the load bar, loading nothing: a link from another
    /// app whose app check has not answered in time (4.4).
    func holdForApp(_ url: URL, in tab: Tab) {
        endAppLinkWait(of: tab)
        tab.appLinkHold = url
        tab.set(\.url, url)
        tab.set(\.isLoading, true)
        tab.setProgress(EngineChoices.heldLoadProgress)
    }

    /// The late answer for a held tab. `.dropped` when the tab no longer waits.
    func resolveAppHold(of tab: Tab, opened: Bool) -> Tab.AppHoldOutcome {
        guard let url = tab.appLinkHold else { return .dropped }
        tab.appLinkHold = nil
        if opened {
            tab.set(\.isLoading, false)
            return .closes
        }
        if AppLinkRules.opensRedirectWindow(source: .otherApp, isPrivate: tab.isPrivate) {
            loadOfferingRedirects(url, in: tab, closesTab: true)
        } else {
            load(url, in: tab)
        }
        // A held link is always one from another app: its page, not Post View.
        tab.arrivedFromOutside = true
        return .loaded
    }

    /// Nothing in `tab` waits on an app check any more: a held arrival is dropped (the tab goes
    /// back to what it showed) and a redirect window ends.
    func endAppLinkWait(of tab: Tab) {
        if tab.appLinkHold != nil {
            tab.appLinkHold = nil
            let webView = slot(for: tab)?.webView
            if webView?.isLoading != true {
                tab.set(\.isLoading, false)
                tab.setProgress(0)
            }
            tab.set(\.url, webView?.url)
        }
        if let slot = slot(for: tab) { endAppLinkWindow(slot) }
    }
}

// MARK: - Tab

extension Tab {
    public enum AppHoldOutcome: Sendable, Equatable {
        /// The tab stopped waiting (Stop, an address, Back, another load): nothing changes.
        case dropped
        /// No app took the link: it loads now.
        case loaded
        /// An app took the link: the shell closes the tab.
        case closes
    }

    /// Loads a link that came from outside the page (another app, a chat, a comment, a post
    /// frame) after no app took it: the load's redirect hops are offered to apps until the page
    /// commits, and when one takes a hop the engine tells the host (`appTookLinkIn`), which
    /// closes the tab if `closesTabOnHandoff`. A private tab loads it plainly.
    public func loadFromOutside(_ url: URL, closesTabOnHandoff: Bool) {
        guard let pool else { return }
        if isPrivate {
            load(url)
        } else {
            pool.loadOfferingRedirects(url, in: self, closesTab: closesTabOnHandoff)
        }
    }

    /// Shows `url` as the address with the load bar, loading nothing, until `resolveAppHold`.
    /// Stop, a load, Back or closing the tab drops the wait.
    public func holdForApp(_ url: URL) {
        pool?.holdForApp(url, in: self)
    }

    public var isHeldForApp: Bool { appLinkHold != nil }

    @discardableResult
    public func resolveAppHold(opened: Bool) -> AppHoldOutcome {
        pool?.resolveAppHold(of: self, opened: opened) ?? .dropped
    }

    /// The user acted in the tab (the address field took focus): nothing waits on an app check.
    public func endAppHandoff() {
        pool?.endAppLinkWait(of: self)
    }
}
#endif
