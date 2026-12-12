#if canImport(UIKit)
import BrowserCore
import Foundation
import PerfSignposts
import WebKit

// Pop-ups a page opens without a tap: the pool's part (PopupBlocking.swift has the watch and the
// stores; docs/decisions.md, "Pop-ups: held back without a tap, said once, allowed per site").

extension WebViewPool {
    /// The browser refused a pop-up in `slot`'s page for want of a tap. On a site the user allowed
    /// it opens now, if it came from the site itself, on a page on screen, in a tab no page opened
    /// by itself, and the page load and the tab are under their caps; otherwise it waits for the
    /// notice's Open, and the shell is told when the page should say so.
    func popupWasRefused(_ popup: HeldPopup, in slot: Slot) {
        // The page that committed, not one still loading in its place (`tab.url` moves on as a
        // navigation starts, while the old page still runs).
        guard let tab = slot.tab, let site = NavigationRules.siteKey(for: slot.popups.pageURL) else { return }
        // A frame of another site (an ad's) never rides the site's allow.
        let fromSite = NavigationRules.siteKey(for: popup.origin) == site
        // The main frame speaking for another site: the page that asked has already gone (its
        // process can report after the next page committed).
        if popup.frame.isMainFrame, !fromSite { return }
        let allows = fromSite && isAttached(tab) && !slot.popups.openedByItself
            && slot.popups.openedInTab < FixedChoices.popupsOpenedPerTab
            && siteChoices(for: tab).popups.popupsAllowed(forSite: site)
        switch slot.popups.page.refused(siteAllows: allows, at: .now) {
        case .open:
            slot.popups.openedInTab += 1
            Signposts.signposter.emitEvent(Signposts.popupHeld, "opened: site allowed")
            let ticket = host?.popupPaneTicket(for: tab)
            enqueueOpen(popup, in: slot, fallBack: false, ticket: ticket)
        case .tell(let count):
            // The one the notice speaks for: later ones held back silently never replace it.
            slot.popups.waiting = popup
            let told = host?.tab(tab, heldBackPopups: count) ?? false
            if told { slot.popups.page.didTell() }
            Signposts.signposter.emitEvent(Signposts.popupHeld, "\(told ? "told" : "not shown", privacy: .public) \(count)")
        case .hold(let count):
            Signposts.signposter.emitEvent(Signposts.popupHeld, "held \(count)")
        case .drop:
            break
        }
    }

    /// Whether a report should still be read: a page past `FixedChoices.popupsCountedPerPage`
    /// costs nothing more (checked before the report is parsed).
    func readsPopupReports(in slot: Slot) -> Bool {
        slot.popups.page.held < FixedChoices.popupsCountedPerPage
    }

    /// The notice's Open: the pop-up the notice spoke for opens now, as the child tab of the
    /// frame that asked (so `window.opener` works, as a sign-in needs). Only that one: the others
    /// held back are let go. Returns whether there was one to open.
    @discardableResult
    public func openHeldPopup(in tab: Tab, ticket: IntentGate.Ticket? = nil) -> Bool {
        #if DEBUG
        if let override = debugOpenHeldPopupOverride {
            return override(tab, ticket)
        }
        #endif
        guard let slot = slot(for: tab), let popup = slot.popups.waiting else { return false }
        slot.popups.waiting = nil
        Signposts.signposter.emitEvent(Signposts.popupOpen)
        let captured = ticket ?? host?.popupPaneTicket(for: tab)
        enqueueOpen(popup, in: slot, fallBack: true, ticket: captured)
        return true
    }

    /// Whether the notice may offer Allow Pop-ups: the pop-up it speaks for came from the page's
    /// own site (an ad's frame must not buy the site an allow), and the site isn't allowed yet.
    public func offersPopupAllow(in tab: Tab) -> Bool {
        guard let slot = slot(for: tab), let popup = slot.popups.waiting,
              let site = NavigationRules.siteKey(for: slot.popups.pageURL),
              NavigationRules.siteKey(for: popup.origin) == site
        else { return false }
        return !siteChoices(for: tab).popups.popupsAllowed(forSite: site)
    }

    /// The page whose pop-ups the tab is judging now: the one that committed last, which may not
    /// be `tab.url` while another page loads in its place. The notice speaks for this page.
    public func popupPage(in tab: Tab) -> URL? {
        slot(for: tab)?.popups.pageURL
    }

    /// How many pop-ups the tab's page held back (Site Settings shows Pop-ups once one was).
    public func heldPopups(in tab: Tab) -> Int {
        slot(for: tab)?.popups.page.held ?? 0
    }

    /// Whether `url`'s site (the tab's page by default) may open pop-ups by itself in `tab`
    /// (private tabs: the session's choice over the regular one).
    public func popupsAllowed(in tab: Tab, for url: URL? = nil) -> Bool {
        guard let site = NavigationRules.siteKey(for: url ?? tab.url) else { return false }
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

    /// A real tap on the page: a pop-up held back soon after it may be said again.
    func popupsSawTap(_ slot: Slot) {
        slot.popups.page.userTapped(at: .now)
    }

    /// A new document committed: its own page load, its own count; opens still queued for the
    /// old one are dropped, and one running loses its gate (its document is gone).
    func popupsPageDidCommit(_ slot: Slot) {
        slot.popups.page = PagePopups()
        slot.popups.waiting = nil
        slot.popups.queue = []
        slot.popups.opening = nil
        slot.popups.openingByItself = nil
        slot.popups.openingTicket = nil
        slot.popups.openedWhileOpening = false
        slot.popups.document &+= 1
        slot.popups.pageURL = slot.webView.url
    }

    /// The page's process ended: nothing it was opening will answer.
    func popupsProcessEnded(_ slot: Slot) {
        slot.popups.queue = []
        slot.popups.opening = nil
        slot.popups.openingByItself = nil
        slot.popups.openingTicket = nil
        slot.popups.openedWhileOpening = false
    }

    /// Whether a child tab may open from `opener` now: while Plain opens a held-back pop-up there,
    /// one may, and no second one (a page that opens more from its own handlers rides nothing).
    /// `replaying`: this one is Plain's own open, so the per-tab rate limit (meant for pages) does
    /// not apply to it; the one-child gate and the caps do. `byItself`: it is a pop-up an allowed
    /// site opened without the user's Open, so the child never opens pop-ups by itself in turn.
    /// `ticket`: the side-pane ticket captured when the replaying pop-up was requested (B1).
    func mayOpenChild(from opener: Tab) -> (allowed: Bool, replaying: Bool, byItself: Bool, ticket: IntentGate.Ticket?) {
        guard let slot = slot(for: opener), let id = slot.popups.opening else { return (true, false, false, nil) }
        guard !slot.popups.openedWhileOpening else { return (false, false, false, nil) }
        slot.popups.openedWhileOpening = true
        return (true, true, slot.popups.openingByItself == id, slot.popups.openingTicket)
    }

    /// Queues `popup` to open; one at a time, so each open's one-child gate is its own.
    private func enqueueOpen(_ popup: HeldPopup, in slot: Slot, fallBack: Bool, ticket: IntentGate.Ticket?) {
        slot.popups.queue.append((popup, slot.popups.document, fallBack, ticket))
        openNext(in: slot)
    }

    /// Opens the next queued pop-up from its own frame, in Plain's own world (its `window.open`
    /// is the browser's), with the user gesture WebKit gives a script the app runs: the window
    /// goes through `createWebViewWith` and becomes the opener's child tab. Always a new window
    /// (`_blank`), and only while the frame still shows a document of the origin that asked (an
    /// iframe that went to another site gets nothing). `fallBack`: when a main frame's document
    /// can no longer run it, the address opens in a new tab instead (the user asked for it);
    /// never for a frame, whose sandbox Plain can't see, nor for a blob, which lives in its page.
    private func openNext(in slot: Slot) {
        guard slot.popups.opening == nil, slot.tab != nil, !slot.popups.queue.isEmpty else { return }
        let next = slot.popups.queue.removeFirst()
        // Queued for a document that has gone.
        guard next.document == slot.popups.document else { return openNext(in: slot) }
        slot.popups.nextOpen &+= 1
        let id = slot.popups.nextOpen
        slot.popups.opening = id
        slot.popups.openingByItself = next.fallBack ? nil : id
        slot.popups.openingTicket = next.ticket
        slot.popups.openedWhileOpening = false
        let popup = next.popup
        slot.webView.callAsyncJavaScript(
            "if (location.origin !== origin) return false; window.open(url, '_blank', features); return true;",
            arguments: ["url": popup.url.absoluteString, "features": popup.features, "origin": popup.originText],
            in: popup.frame, in: PopupWatch.world
        ) { [weak self, weak slot] result in
            guard let self, let slot, slot.popups.opening == id else { return }
            let opened = slot.popups.openedWhileOpening
            slot.popups.opening = nil
            slot.popups.openingByItself = nil
            slot.popups.openingTicket = nil
            slot.popups.openedWhileOpening = false
            // Not for a page that has gone meanwhile: its address is not the new page's to open.
            if next.fallBack, !opened, next.document == slot.popups.document, popup.frame.isMainFrame,
               popup.url.scheme?.lowercased() != "blob", case .failure = result, let tab = slot.tab {
                host?.tab(tab, openPopupFallback: popup.url, ticket: next.ticket)
            }
            openNext(in: slot)
        }
    }
}
#endif
