#if canImport(UIKit)
import BrowserCore
import DesignSystem
import Foundation
import PerfSignposts
import UIKit
import WebEngine

/// Pop-ups a page opens without a tap (docs/decisions.md, "Pop-ups: held back without a tap, said
/// once, allowed per site"; docs/state-rules.md, "Toasts"): the engine holds them back, and the
/// page on screen says so once in a toast, "Pop-up blocked · Open". Open opens the one it speaks
/// for; the button's menu (a long press) also has Allow Pop-ups, which remembers the site. Site
/// Settings has the same choice as its Pop-ups row.
extension BrowserViewController {
    /// Only a page on screen with nothing over it says it; the engine asks again on this page
    /// load only after the user taps the page.
    public func tab(_ tab: Tab, heldBackPopups count: Int) -> Bool {
        let root = navigationController ?? self
        // Nothing over the page: a sheet, the switcher, the search field, the reader, the lock.
        guard !isShowingGallery, root.presentedViewController == nil, !isEditingAddress, !isShowingReader,
              !isPrivateLocked, tab === currentTab || isShownInOtherPane(tab.id) else { return false }
        Signposts.signposter.emitEvent(Signposts.popupNotice, "\(count)")
        // The page the notice speaks for, the one that committed (not one loading in its place):
        // once the tab has left its site, or while another site loads, Allow changes nothing.
        let shown = session.pool.popupPage(in: tab)
        // Only for a pop-up of the page's own site, on a site not allowed yet: an ad's frame
        // must not buy the site an allow.
        var choices: [UIMenuElement] = []
        if session.pool.offersPopupAllow(in: tab) { choices.append(allowAction(for: tab, shown: shown)) }
        // No haptic: nothing the user did was refused, and the page goes on.
        tabsUI.toast.show(
            PagePopups.notice(count: count), button: String(localized: "Open"),
            menu: choices.isEmpty ? nil : UIMenu(children: choices)
        ) { [weak self, weak tab] in
            // The notice outlived its page on screen (another tab, a pane changed): nothing opens.
            guard let self, let tab, tab === self.currentTab || self.isShownInOtherPane(tab.id) else { return }
            let ticket = self.sidePaneUI.ticket()
            _ = self.session.pool.openHeldPopup(in: tab, ticket: ticket)
        }
        return true
    }

    public func popupPaneTicket(for tab: Tab) -> IntentGate.Ticket? {
        sidePaneUI.ticket()
    }

    /// Fallback when a held-back pop-up's replay script failed: the tab still opens, and only the
    /// side-pane effect is gated through `LateWork` using the ticket captured at the request (B1).
    public func tab(_ tab: Tab, openPopupFallback url: URL, ticket: IntentGate.Ticket?) {
        let resolved = ticket ?? sidePaneUI.ticket()
        sidePaneUI.finish(LateWork(ticket: resolved), door: "popup.fallback", content: {
            let new = self.session.tabs.newTab(opener: tab)
            new.load(url)
            self.show(new)
        }, pane: {
            self.givePageItsRoom(for: .outside, cause: .late(resolved, door: "popup.fallback"))
        })
    }

    /// The notice's Allow Pop-ups: remembers the site and opens the pop-up the notice spoke for.
    private func allowAction(for tab: Tab, shown: URL?) -> UIAction {
        let allow = UIAction(
            title: String(localized: "Allow Pop-ups"), subtitle: shown?.host().map(Self.siteName),
            image: UIImage(glyph: .popups)
        ) { [weak self, weak tab] _ in
            guard let self, let tab, tab === self.currentTab || self.isShownInOtherPane(tab.id),
                  self.session.pool.setPopupsAllowed(true, in: tab, shown: shown) else { return }
            Haptic.selection.play(in: self.view)
            let ticket = self.sidePaneUI.ticket()
            _ = self.session.pool.openHeldPopup(in: tab, ticket: ticket)
        }
        allow.accessibilityIdentifier = "toast.allowPopups"
        return allow
    }

    /// Site Settings' Pop-ups: while the site is allowed (checked, so it can be taken back), or
    /// once this page held one back (`PagePopups.showsSiteSetting`). Allowed from the next pop-up
    /// on, without a reload; private tabs keep it for the private session.
    func popupMenuItems(for tab: Tab, url: URL) -> [UIMenuElement] {
        let pool = session.pool
        // The page the sheet shows (a failed load's address too), as Site Settings' title does.
        let shown = url
        let allowed = pool.popupsAllowed(in: tab, for: url)
        guard PagePopups.showsSiteSetting(allowed: allowed, heldOnPage: pool.heldPopups(in: tab)) else { return [] }
        let action = UIAction(
            title: String(localized: "Pop-ups"),
            subtitle: allowed
                ? String(localized: "popups.allowed", defaultValue: "Allowed", comment: "Pop-ups menu row value: this site may open pop-ups (pop-ups, plural)")
                : String(localized: "popups.blocked", defaultValue: "Blocked", comment: "Pop-ups menu row value: this site may not open pop-ups (pop-ups, plural)"),
            image: UIImage(glyph: .popups), state: allowed ? .on : .off
        ) { [weak self, weak tab] _ in
            guard let self, let tab else { return }
            // The menu outlived its page (the tab went to another site): nothing changes.
            guard self.session.pool.setPopupsAllowed(!allowed, in: tab, shown: shown) else { return }
            Haptic.selection.play(in: self.view)
        }
        action.accessibilityIdentifier = "menu.popups"
        return [action]
    }
}
#endif
