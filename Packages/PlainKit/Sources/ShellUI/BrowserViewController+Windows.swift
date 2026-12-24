#if canImport(UIKit)
import BrowserCore
import DesignSystem
import UIKit
import WebEngine

// MARK: - Windows (Open in New Window, New Window, switching)

/// Each window is a scene with its own tabs and panes in the app's one tab store (`AppTabs`), its
/// own web view pool, and the app's per-site stores. New windows exist where the system allows
/// them: the Duo's inner screen and iPad-size windows (`Windows.canOpenNew`).
extension BrowserViewController {
    /// A new window can open from here now.
    var canOpenNewWindow: Bool { Windows.canOpenNew(in: traitCollection) }

    /// Opens `url` in a new window, in a private tab when `isPrivate`; nil opens the window on
    /// search. A refusal from the system (the outer screen, too many windows) plays the "nothing
    /// there" haptic and says so.
    func openNewWindow(_ url: URL?, isPrivate: Bool) {
        guard canOpenNewWindow else { return Haptic.nothingThere.play() }
        Windows.openNew(url: url, isPrivate: isPrivate) { [weak self] in
            // The bump plays with the toast that says why, when it shows.
            self?.showToastWhenFree(isFailure: true) { [weak self] in self?.tabsUI.toast.show(String(localized: "A new window can't open here"), haptic: .nothingThere) }
        }
    }

    /// An iPad window keeps its controls (close, minimize, tile) in its top-leading corner, inside
    /// the plain safe area. Under the top bar the row keeps clear of them itself (`StatusCorner`);
    /// in the phone's layout (a compact window) nothing would, and the page's first line, a fixed
    /// header and the status edge would sit under them. There the safe area's top grows to the
    /// corner-adaptive one's (`WindowControls.topInset`, the controls' corner only), so the page starts
    /// under them as it starts under a phone's status bar. 0 on phones, a full-screen iPad and the
    /// Duo's outer screen, whose status items keep to a trailing corner.
    func updateWindowControlsInset() {
        let current = additionalSafeAreaInsets.top
        var extra: CGFloat = 0
        // Not on the Duo's outer screen (its vertical side bar): its page stays at row 0.
        if !chromeOnTop, !usesVerticalBar {
            extra = WindowControls.topInset(in: view, limit: CGFloat(FixedChoices.windowControlsInsetLimit))
        }
        guard abs(extra - current) > 0.5 else { return }
        additionalSafeAreaInsets.top = extra
    }

    /// Links dropped on the strip or the sidebar (from another app, or a tab of another window):
    /// each opens in a tab of its own here, the last one on screen, private as the window was when
    /// the drop landed. Because item providers load asynchronously, only the side-pane effect is
    /// gated through `LateWork`; every delivered URL opens (F2).
    func openDroppedLinks(_ urls: [URL], private isPrivate: Bool, cause: PaneCause) {
        guard !urls.isEmpty else { return }
        // The drop lands: one firm tick (haptics plan: a drop, `.threshold` for now).
        Haptic.threshold.play()
        let openAll = {
            for url in urls {
                self.openContentInThisWindow(url, isPrivate: isPrivate)
            }
        }
        switch cause {
        case .user:
            givePageItsRoom(for: .outside, cause: .user)
            openAll()
        case .late(let ticket, let door):
            sidePaneUI.finish(LateWork(ticket: ticket), door: door, content: openAll, pane: {
                self.givePageItsRoom(for: .outside, cause: .late(ticket, door: door))
            })
        }
    }

    /// The page a new window was made for, in a tab of its own here (a private one when asked).
    public func openInThisWindow(_ url: URL, isPrivate: Bool, cause: PaneCause) {
        switch cause {
        case .user:
            givePageItsRoom(for: .outside, cause: .user)
            openContentInThisWindow(url, isPrivate: isPrivate)
        case .late(let ticket, let door):
            sidePaneUI.finish(LateWork(ticket: ticket), door: door, content: {
                self.openContentInThisWindow(url, isPrivate: isPrivate)
            }, pane: {
                self.givePageItsRoom(for: .outside, cause: .late(ticket, door: door))
            })
        }
    }

    private func openContentInThisWindow(_ url: URL, isPrivate: Bool) {
        if isShowingGallery { dismissGalleryFading() }
        endAddressEditing()
        // The window's fallback of that mode takes it when it is on screen (principle 1).
        let tab = tabForArrivingContent(private: isPrivate)
        tab.load(url)
    }

    /// How the menu names a window: the page it shows; a private one only by its mode, locked or
    /// not (owner, 2026-12-22).
    static func windowTitle(showing tab: TabEntry?) -> String {
        guard let tab else { return String(localized: "Start Page") }
        if tab.isPrivate { return String(localized: "Private Tab") }
        return tab.title.flatMap { $0.isEmpty ? nil : $0 } ?? tab.url?.host().map(siteName) ?? String(localized: "Start Page")
    }

    /// The tabs menu's window items: New Window where one can open, and the app's other windows,
    /// each by the page it shows, to bring it forward.
    func windowMenuItems() -> [UIMenuElement] {
        var items: [UIMenuElement] = []
        if canOpenNewWindow {
            let newWindow = UIAction(title: String(localized: "New Window"), image: UIImage(systemName: "macwindow.badge.plus")) { [weak self] _ in
                self?.openNewWindow(nil, isPrivate: false)
            }
            newWindow.accessibilityIdentifier = "menu.newWindow"
            items.append(newWindow)
        }
        let store = session.tabs.store
        for (index, other) in Windows.others(than: session.tabs.windowID).enumerated() {
            let selected = store.selectedTabID(in: other.window).flatMap { store.tabs[$0] }
            let count = store.tabs(in: other.window).count
            let title = Self.windowTitle(showing: selected)
            let subtitle = String(localized: "\(count) tabs")
            let action = UIAction(title: title, subtitle: subtitle, image: UIImage(systemName: "macwindow")) { [weak self] _ in
                Windows.activate(other.session) { [weak self] in
                    Haptic.nothingThere.play()
                    self?.tabsUI.toast.show(String(localized: "That window was closed"))
                }
            }
            action.accessibilityIdentifier = "menu.window.\(index)"
            items.append(action)
        }
        return items
    }

    #if DEBUG
    /// `-PlainNewWindow <url>` (Debug builds): asks for a new window with `url` once launch has
    /// settled, for captures of two windows. Only the app's first scene asks.
    public func debugNewWindow(_ address: String?) {
        guard let address, let url = URL(string: address), Windows.others(than: session.tabs.windowID).isEmpty else { return }
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            self?.openNewWindow(url, isPrivate: false)
        }
    }
    #endif

    /// More's way to the other windows, while there are any: one submenu, since the tabs menu
    /// (where they also are) is out of reach while a window has a single tab and its Tabs slot
    /// hides.
    func otherWindowsMenu() -> [UIMenuElement] {
        let others = windowMenuItems().filter { ($0 as? UIAction)?.accessibilityIdentifier != "menu.newWindow" }
        guard !others.isEmpty else { return [] }
        let menu = UIMenu(title: String(localized: "Other Windows"), image: UIImage(systemName: "macwindow.on.rectangle"), children: others)
        menu.accessibilityIdentifier = "menu.otherWindows"
        return [UIMenu(options: .displayInline, children: [menu])]
    }

    /// The link menu's Open in New Window applies where a new window can open.
    public func canOpenInNewWindow(from tab: Tab) -> Bool { canOpenNewWindow }
}
#endif
