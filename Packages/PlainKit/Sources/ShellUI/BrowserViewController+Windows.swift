#if canImport(UIKit)
import BrowserCore
import DesignSystem
import UIKit
import WebEngine

// MARK: - Windows (Open in New Window, New Window, switching)

/// Each window is a scene with its own panes and web view pool, over the app's one tab store
/// (`AppTabs`).
extension BrowserViewController {
    var canOpenNewWindow: Bool { Windows.canOpenNew(in: traitCollection) }

    /// Nil opens the window on search. A refusal from the system (the outer screen, too many windows)
    /// says so.
    func openNewWindow(_ url: URL?, isPrivate: Bool) {
        guard canOpenNewWindow else { return Haptic.nothingThere.play() }
        Windows.openNew(url: url, isPrivate: isPrivate) { [weak self] in
            self?.showToastWhenFree(isFailure: true) { [weak self] in self?.tabsUI.toast.show(String(localized: "A new window can't open here"), haptic: .nothingThere) }
        }
    }

    /// An iPad window keeps its controls in its top-leading corner, inside the plain safe area. The top
    /// bar's row keeps clear of them itself (`StatusCorner`); in the phone's layout the page's first
    /// line would sit under them, so there the safe area's top grows (`WindowControls.topInset`).
    /// 0 on phones, a full-screen iPad and the Duo's outer screen.
    func updateWindowControlsInset() {
        let current = additionalSafeAreaInsets.top
        var extra: CGFloat = 0
        if !chromeOnTop, !usesVerticalBar {
            extra = WindowControls.topInset(in: view, limit: CGFloat(FixedChoices.windowControlsInsetLimit))
        }
        guard abs(extra - current) > 0.5 else { return }
        additionalSafeAreaInsets.top = extra
    }

    /// Links dropped on the strip or the sidebar: each opens in a tab of its own, private as the window
    /// was when the drop landed. Item providers load asynchronously, so the side-pane effect is gated;
    /// every URL opens.
    func openDroppedLinks(_ urls: [URL], private isPrivate: Bool, cause: PaneCause) {
        guard !urls.isEmpty else { return }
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
        let tab = tabForArrivingContent(private: isPrivate)
        tab.load(url)
    }

    /// The page the window shows; a private one only by its mode, locked or not.
    static func windowTitle(showing tab: TabEntry?) -> String {
        guard let tab else { return String(localized: "Start Page") }
        if tab.isPrivate { return String(localized: "Private Tab") }
        return tab.title.flatMap { $0.isEmpty ? nil : $0 } ?? tab.url?.host().map(siteName) ?? String(localized: "Start Page")
    }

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
    /// `-PlainNewWindow <url>` (Debug builds): asks for a new window once launch has settled. Only the
    /// app's first scene asks.
    public func debugNewWindow(_ address: String?) {
        guard let address, let url = URL(string: address), Windows.others(than: session.tabs.windowID).isEmpty else { return }
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            self?.openNewWindow(url, isPrivate: false)
        }
    }
    #endif

    /// More has the other windows too: the tabs menu is out of reach where the Tabs slot hides.
    func otherWindowsMenu() -> [UIMenuElement] {
        let others = windowMenuItems().filter { ($0 as? UIAction)?.accessibilityIdentifier != "menu.newWindow" }
        guard !others.isEmpty else { return [] }
        let menu = UIMenu(title: String(localized: "Other Windows"), image: UIImage(systemName: "macwindow.on.rectangle"), children: others)
        menu.accessibilityIdentifier = "menu.otherWindows"
        return [UIMenu(options: .displayInline, children: [menu])]
    }

    public func canOpenInNewWindow(from tab: Tab) -> Bool { canOpenNewWindow }
}
#endif
