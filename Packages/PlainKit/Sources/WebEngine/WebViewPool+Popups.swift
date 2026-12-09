#if canImport(UIKit)
import BrowserCore
import Foundation
import PerfSignposts
import WebKit

// Pop-ups a page opens without a tap: the pool's part (PopupBlocking.swift has the watch and the
// stores; docs/decisions.md, "Pop-ups: held back without a tap, said once, allowed per site").

extension WebViewPool {
    /// The browser refused a pop-up in `slot`'s page for want of a tap. On a site the user allowed
    /// it opens now, if it came from the site itself and the page load is under the cap;
    /// otherwise it waits for the notice's Open, and the shell is told when the page should say so.
    func popupWasRefused(_ popup: HeldPopup, in slot: Slot) {
        guard let tab = slot.tab, let site = NavigationRules.siteKey(for: tab.url) else { return }
        // A frame of another site (an ad's) never rides the site's allow.
        let fromSite = NavigationRules.siteKey(for: Self.originURL(of: popup.frame)) == site
        // The main frame speaking for another site: the page that asked has already gone (its
        // process can report after the next page committed).
        if popup.frame.isMainFrame, !fromSite { return }
        let allows = fromSite && siteChoices(for: tab).popups.popupsAllowed(forSite: site)
        switch slot.popups.page.refused(siteAllows: allows) {
        case .open:
            Signposts.signposter.emitEvent(Signposts.popupHeld, "opened: site allowed")
            enqueueOpen(popup, in: slot, fallBack: false)
        case .tell(let count):
            slot.popups.waiting = popup
            let told = host?.tab(tab, heldBackPopups: count) ?? false
            if told { slot.popups.page.didTell() }
            Signposts.signposter.emitEvent(Signposts.popupHeld, "\(told ? "told" : "not shown", privacy: .public) \(count)")
        case .hold(let count):
            slot.popups.waiting = popup
            Signposts.signposter.emitEvent(Signposts.popupHeld, "held \(count)")
        case .drop:
            break
        }
    }

    /// The notice's Open: the last pop-up held back on the tab's page opens now, as the child tab
    /// of the frame that asked (so `window.opener` works, as a sign-in needs). Only that one: the
    /// others held back are let go. Returns whether there was one to open.
    @discardableResult
    public func openHeldPopup(in tab: Tab) -> Bool {
        guard let slot = slot(for: tab), let popup = slot.popups.waiting else { return false }
        slot.popups.waiting = nil
        Signposts.signposter.emitEvent(Signposts.popupOpen)
        enqueueOpen(popup, in: slot, fallBack: true)
        return true
    }

    /// How many pop-ups the tab's page held back (Site Settings shows Pop-ups once one was).
    public func heldPopups(in tab: Tab) -> Int {
        slot(for: tab)?.popups.page.held ?? 0
    }

    /// Whether the tab's site may open pop-ups by itself (private tabs: the session's choice over
    /// the regular one).
    public func popupsAllowed(in tab: Tab) -> Bool {
        guard let site = NavigationRules.siteKey(for: tab.url) else { return false }
        return siteChoices(for: tab).popups.popupsAllowed(forSite: site)
    }

    /// Lets the tab's site open pop-ups by itself, or takes it back; remembered like the other
    /// per-site choices (a private tab's for its session only). From the next pop-up on: nothing
    /// held back opens by this. `shown`: the page the choice was offered on (a menu or the
    /// notice); when the tab has gone to another site since, nothing changes. Returns whether it
    /// did.
    @discardableResult
    public func setPopupsAllowed(_ allowed: Bool, in tab: Tab, shown: URL?) -> Bool {
        guard let site = NavigationRules.siteKey(for: tab.url), NavigationRules.siteKey(for: shown) == site else {
            return false
        }
        siteChoices(for: tab).popups.setPopupsAllowed(allowed, forSite: site)
        Signposts.signposter.emitEvent(Signposts.popupsAllowedChange, "\(allowed ? "allow" : "block", privacy: .public)")
        return true
    }

    /// A real tap on the page: a pop-up held back after it may be said again.
    func popupsSawTap(_ slot: Slot) {
        slot.popups.page.userTapped()
    }

    /// A new document committed: its own page load, its own count; opens still queued for the
    /// old one are dropped (one running finishes its own script).
    func popupsPageDidCommit(_ slot: Slot) {
        slot.popups.page = PagePopups()
        slot.popups.waiting = nil
        slot.popups.queue = []
        slot.popups.document &+= 1
    }

    /// Whether a child tab may open from `opener` now: while Plain opens a held-back pop-up there,
    /// one may, and no second one (a page that opens more from its own handlers rides nothing).
    func mayOpenChild(from opener: Tab) -> Bool {
        guard let slot = slot(for: opener), slot.popups.opening != nil else { return true }
        guard !slot.popups.openedWhileOpening else { return false }
        slot.popups.openedWhileOpening = true
        return true
    }

    /// Queues `popup` to open; one at a time, so each open's one-child gate is its own.
    private func enqueueOpen(_ popup: HeldPopup, in slot: Slot, fallBack: Bool) {
        slot.popups.queue.append((popup, slot.popups.document, fallBack))
        openNext(in: slot)
    }

    /// Opens the next queued pop-up from its own frame, in Plain's own world (its `window.open`
    /// is the browser's), with the user gesture WebKit gives a script the app runs: the window
    /// goes through `createWebViewWith` and becomes the opener's child tab. Always a new window
    /// (`_blank`). `fallBack`: when the frame is gone, the address opens in a new tab instead
    /// (the user asked for it).
    private func openNext(in slot: Slot) {
        guard slot.popups.opening == nil, slot.tab != nil, !slot.popups.queue.isEmpty else { return }
        let next = slot.popups.queue.removeFirst()
        // Queued for a document that has gone.
        guard next.document == slot.popups.document else { return openNext(in: slot) }
        slot.popups.nextOpen &+= 1
        let id = slot.popups.nextOpen
        slot.popups.opening = id
        slot.popups.openedWhileOpening = false
        let popup = next.popup
        slot.webView.callAsyncJavaScript(
            "window.open(url, '_blank', features); return true;",
            arguments: ["url": popup.url.absoluteString, "features": popup.features],
            in: popup.frame, in: PopupWatch.world
        ) { [weak self, weak slot] result in
            guard let self, let slot, slot.popups.opening == id else { return }
            let opened = slot.popups.openedWhileOpening
            slot.popups.opening = nil
            slot.popups.openedWhileOpening = false
            // Not for a page that has gone meanwhile: its address is not the new page's to open.
            if next.fallBack, !opened, next.document == slot.popups.document, case .failure = result, let tab = slot.tab {
                host?.tab(tab, open: popup.url, placement: .newTab)
            }
            openNext(in: slot)
        }
    }

    /// The address a frame's security origin stands for (its site, for the site check).
    static func originURL(of frame: WKFrameInfo) -> URL? {
        let origin = frame.securityOrigin
        guard !origin.host.isEmpty else { return nil }
        return URL(string: "\(origin.protocol)://\(origin.host)")
    }
}
#endif
