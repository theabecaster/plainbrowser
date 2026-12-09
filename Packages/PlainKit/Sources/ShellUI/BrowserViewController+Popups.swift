#if canImport(UIKit)
import BrowserCore
import DesignSystem
import Foundation
import PerfSignposts
import UIKit
import WebEngine

/// Pop-ups a page opens without a tap (docs/decisions.md, "Pop-ups: held back without a tap, said
/// once, allowed per site"; docs/state-rules.md, "Toasts"): the engine holds them back, and the
/// page on screen says so once in a toast, "Pop-up blocked · Open". Open opens the last one held
/// back; the button's menu (a long press) also has Allow Pop-ups, which remembers the site. Site
/// Settings has the same choice as its Pop-ups row.
extension BrowserViewController {
    /// Only a page on screen with nothing over it says it; the engine asks again on this page
    /// load only after the user taps the page.
    public func tab(_ tab: Tab, heldBackPopups count: Int) -> Bool {
        let root = navigationController ?? self
        guard !isShowingGallery, root.presentedViewController == nil,
              tab === currentTab || isShownInOtherPane(tab.id) else { return false }
        Signposts.signposter.emitEvent(Signposts.popupNotice, "\(count)")
        // The page the notice speaks for: once the tab has left its site, Allow changes nothing.
        let shown = tab.url
        let allow = UIAction(
            title: String(localized: "Allow Pop-ups"), subtitle: tab.url?.host().map(Self.siteName),
            image: UIImage(glyph: .popups)
        ) { [weak self, weak tab] _ in
            guard let self, let tab else { return }
            guard self.session.pool.setPopupsAllowed(true, in: tab, shown: shown) else { return }
            Haptic.selection.play(in: self.view)
            self.session.pool.openHeldPopup(in: tab)
        }
        allow.accessibilityIdentifier = "toast.allowPopups"
        // No haptic: nothing the user did was refused, and the page goes on.
        tabsUI.toast.show(
            PagePopups.notice(count: count), button: String(localized: "Open"),
            menu: UIMenu(children: [allow])
        ) { [weak self, weak tab] in
            guard let self, let tab else { return }
            self.session.pool.openHeldPopup(in: tab)
        }
        return true
    }

    /// Site Settings' Pop-ups: while the site is allowed (checked, so it can be taken back), or
    /// once this page held one back (`PagePopups.showsSiteSetting`). Allowed from the next pop-up
    /// on, without a reload; private tabs keep it for the private session.
    func popupMenuItems(for tab: Tab) -> [UIMenuElement] {
        let pool = session.pool
        let shown = tab.url
        let allowed = pool.popupsAllowed(in: tab)
        guard PagePopups.showsSiteSetting(allowed: allowed, heldOnPage: pool.heldPopups(in: tab)) else { return [] }
        let action = UIAction(
            title: String(localized: "Pop-ups"),
            subtitle: allowed ? String(localized: "Allowed") : String(localized: "Blocked"),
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
