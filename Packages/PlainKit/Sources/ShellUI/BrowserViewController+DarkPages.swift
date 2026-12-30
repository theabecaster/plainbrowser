#if canImport(UIKit)
import BrowserCore
import DesignSystem
import PerfSignposts
import UIKit
import WebEngine

// The rules are BrowserCore's (`PageAppearanceChoices`, `DarkPagesSuggestion`,
// `ControlRules.pageAppearanceIndicator`); the engine converts.

/// The suggestion card, its pending moment, and the crossfades running.
final class DarkPagesUIState {
    var suggestion: DarkPagesSuggestionView?
    var placement: [NSLayoutConstraint] = []
    /// The suggestion's moment, waiting `FixedChoices.darkPagesSuggestionDelay`.
    var pending: Task<Void, Never>?
    /// The page whose moment is pending, or held while something covers it (`darkPagesFollowCover`).
    weak var momentTab: Tab?
    var momentDocument: String?
    /// The snapshot over each pane's page while it crossfades, by container.
    var fades: [ObjectIdentifier: UIView] = [:]
    var fadeGeneration = 0
    let suggestions = DarkPagesSuggestionStore()
    var sceneObserver: (any NSObjectProtocol)?
    var followsPolicy = false
}

/// The app sessions the suggestion counts in: one per launch, one more per return from the background.
@MainActor
enum DarkPagesSessions {
    private static var started = false
    private static var wasInBackground = false
    private static var observers: [any NSObjectProtocol] = []

    static func start(_ store: DarkPagesSuggestionStore) {
        guard !started else { return }
        started = true
        store.beginSession()
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { wasInBackground = true }
            },
            center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated {
                    guard wasInBackground else { return }
                    wasInBackground = false
                    store.beginSession()
                }
            },
        ]
    }
}

extension BrowserViewController {
    // MARK: The default

    /// A default chosen anywhere answers the suggestion.
    func applyDarkPagesSetting() {
        DarkPagesSessions.start(darkPagesUI.suggestions)
        if !darkPagesUI.followsPolicy {
            darkPagesUI.followsPolicy = true
            session.stores.darkPages.observe { [weak self] in self?.updateButtons() }
        }
        guard let appearance = data.pageAppearance else { return }
        session.stores.darkPages.setDefault(appearance)
        if appearance != nil { darkPagesUI.suggestions.answer(true) }
    }

    // MARK: The control and Site Settings

    /// Dark, Light and Off for this site, and "Use for All Sites" while the site has a choice of its own. Says
    /// whose choice it shows: this site's, or the default.
    func pageAppearanceMenu(for tab: Tab, source: String) -> UIMenu? {
        guard let site = tab.siteKey else { return nil }
        let choices = tab.pageAppearanceChoices
        let current = choices.appearance(for: site)
        let isOwn = choices.hasOwnChoice(site)
        let picks = PageAppearance.allCases.sorted { $0.menuOrder < $1.menuOrder }.map { appearance -> UIAction in
            let action = UIAction(
                title: AddressPill.title(appearance), subtitle: appearance.menuSubtitle,
                image: UIImage(systemName: appearance.symbol), state: appearance == current ? .on : .off
            ) { [weak self, weak tab] _ in
                guard let self, let tab else { return }
                self.choosePageAppearance(appearance, for: tab, source: source)
            }
            action.accessibilityIdentifier = "pageAppearance.\(appearance.rawValue)"
            return action
        }
        var children: [UIMenuElement] = [UIMenu(options: .displayInline, children: picks)]
        if isOwn, !tab.isPrivate {
            let all = UIAction(title: String(localized: "Use for All Sites"), image: UIImage(systemName: "square.on.square")) {
                [weak self, weak tab] _ in
                guard let self, let tab else { return }
                self.usePageAppearanceForAllSites(from: tab)
            }
            all.accessibilityIdentifier = "pageAppearance.useForAll"
            children.append(UIMenu(options: .displayInline, children: [all]))
        }
        // The pill's menu is top level and shows no subtitle, so whose choice it is goes in the title; in Site
        // Settings a long title wraps, so it is the subtitle.
        let scope: String? = isOwn
            ? String(localized: "This Site")
            : choices.defaultAppearance == nil ? nil : String(localized: "All Sites")
        let title = String(localized: "Page Appearance")
        if source == "indicator" {
            return UIMenu(title: scope.map { "\(title) · \($0)" } ?? title, image: UIImage(systemName: current.symbol), children: children)
        }
        // "Page Appearance" is hyphenated in Site Settings on the narrower phones.
        return UIMenu(title: String(localized: "Appearance"), subtitle: scope, image: UIImage(systemName: current.symbol), children: children)
    }

    /// For this site only, never the default. A private tab's picks stay in the private session.
    func choosePageAppearance(_ appearance: PageAppearance, for tab: Tab, source: String) {
        guard let site = tab.siteKey else { return }
        Haptic.selection.play(in: view)
        hideDarkPagesSuggestion()
        var choices = tab.pageAppearanceChoices
        if tab.isPrivate {
            let own: PageAppearance? = appearance == choices.appearance(for: site) && !choices.hasOwnChoice(site) ? nil : appearance
            applyPageAppearance(for: tab, site: site, isPrivate: true, own: own, source: source)
            return
        }
        darkPagesUI.suggestions.answer(true)
        choices.choose(appearance, for: site)
        applyPageAppearance(for: tab, site: site, isPrivate: false, own: choices.sites[site], source: source)
    }

    private func applyPageAppearance(
        for tab: Tab, site: String, isPrivate: Bool, own: PageAppearance?, newDefault: PageAppearance? = nil, source: String
    ) {
        if let newDefault { session.stores.darkPages.setDefault(newDefault) }
        let change: () async -> Bool = { [weak self] in
            guard let self else { return false }
            return await self.session.pool.setPageAppearance(own, forSite: site, isPrivate: isPrivate, source: source)
        }
        crossfadeDarkPages(for: tab, change: change)
        if let newDefault {
            Task { [weak self] in await self?.sheets.setDefaultPageAppearance(newDefault) }
        }
        updateButtons()
    }

    /// What this site shows becomes the default; other sites keep their own.
    func usePageAppearanceForAllSites(from tab: Tab) {
        guard let site = tab.siteKey, !tab.isPrivate else { return }
        Haptic.selection.play(in: view)
        var choices = tab.pageAppearanceChoices
        choices.useForAllSites(from: site)
        guard let appearance = choices.defaultAppearance else { return }
        applyPageAppearance(for: tab, site: site, isPrivate: false, own: nil, newDefault: appearance, source: "useForAll")
        showToastWhenFree { [weak self] in
            self?.tabsUI.toast.show(String(localized: "\(AddressPill.title(appearance)) is now the default for websites"))
        }
    }

    // MARK: The crossfade

    /// Covers each pane showing `tab`'s site with a snapshot, runs `change` (which returns once the pages drew
    /// it), then fades the snapshots out. A page that never answers fades after
    /// `FixedChoices.darkPagesCrossfadeTimeout`; no snapshot, no crossfade.
    func crossfadeDarkPages(for tab: Tab, change: @escaping () async -> Bool) {
        let site = tab.siteKey
        removeDarkPagesFades()
        darkPagesUI.fadeGeneration += 1
        let generation = darkPagesUI.fadeGeneration
        let signposter = Signposts.signposter
        let interval = signposter.beginInterval(Signposts.darkPagesCrossfade, id: signposter.makeSignpostID())
        for container in darkPagesContainers(showing: site) {
            guard let snapshot = container.snapshotView(afterScreenUpdates: false) else { continue }
            snapshot.frame = container.bounds
            snapshot.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            snapshot.isUserInteractionEnabled = false
            container.addSubview(snapshot)
            darkPagesUI.fades[ObjectIdentifier(container)] = snapshot
        }
        let page = tab.url
        var finished = false
        let finish: () -> Void = { [weak self, weak tab] in
            guard !finished else { return }
            finished = true
            guard let self, generation == self.darkPagesUI.fadeGeneration else {
                signposter.endInterval(Signposts.darkPagesCrossfade, interval)
                return
            }
            // The page went somewhere else meanwhile: its old picture must not linger.
            let fades = Array(self.darkPagesUI.fades.values)
            guard tab?.url == page, !fades.isEmpty else {
                self.removeDarkPagesFades()
                signposter.endInterval(Signposts.darkPagesCrossfade, interval)
                return
            }
            // The snapshots stay registered while they fade, so a navigation or a tab switch still removes them.
            UIView.animate(
                withDuration: FixedChoices.darkPagesCrossfade, delay: 0, options: [.curveEaseInOut, .allowUserInteraction]
            ) {
                fades.forEach { $0.alpha = 0 }
            } completion: { [weak self] _ in
                signposter.endInterval(Signposts.darkPagesCrossfade, interval)
                guard let self, generation == self.darkPagesUI.fadeGeneration else { return }
                self.removeDarkPagesFades()
            }
        }
        Task {
            if await change() { finish() }
        }
        Task {
            try? await Task.sleep(for: FixedChoices.darkPagesCrossfadeTimeout)
            finish()
        }
    }

    func removeDarkPagesFades() {
        guard !darkPagesUI.fades.isEmpty else { return }
        darkPagesUI.fades.values.forEach { $0.removeFromSuperview() }
        darkPagesUI.fades = [:]
        darkPagesUI.fadeGeneration += 1
    }

    private func darkPagesContainers(showing site: String?) -> [UIView] {
        guard let site else { return [] }
        let panes = session.tabs.panes
        return shownPanes.compactMap { index -> UIView? in
            guard index < panes.count, let id = panes[index], let shown = session.tabs.existingTab(id),
                  shown.siteKey == site, index < self.panes.slots.count else { return nil }
            return self.panes.slots[index].container
        }
    }

    // MARK: The suggestion

    /// A suggestion for an earlier page goes, and a page that could be converted gets its moment. Nothing is
    /// asked over a post in Post View, and leaving it counts as another page.
    func darkPagesPageChanged(from old: TabSnapshot?, to new: TabSnapshot) {
        // A reload or any new load counts as another page from its start.
        let samePage = old != nil && old?.url == new.url && old?.darkPagesDocument == new.darkPagesDocument
            && old?.showsPostFrame == new.showsPostFrame
            && !(new.isLoading && old?.isLoading == false)
        if !samePage || new.darkPages != .available {
            hideDarkPagesSuggestion()
            if !samePage { removeDarkPagesFades() }
        }
        guard new.darkPages == .available, !new.showsPostFrame, !samePage || old?.darkPages != .available,
              let tab = currentTab, let document = new.darkPagesDocument else { return }
        scheduleDarkPagesSuggestion(for: tab, document: document)
    }

    private func scheduleDarkPagesSuggestion(for tab: Tab, document: String) {
        observeSceneDeactivation()
        let store = darkPagesUI.suggestions
        guard !tab.isPrivate, let site = tab.siteKey,
              store.state.mayShow(onSite: site, session: store.session) else { return }
        darkPagesUI.pending?.cancel()
        darkPagesUI.momentTab = tab
        darkPagesUI.momentDocument = document
        darkPagesUI.pending = Task { [weak self, weak tab] in
            try? await Task.sleep(for: FixedChoices.darkPagesSuggestionDelay)
            guard !Task.isCancelled, let self, let tab else { return }
            self.darkPagesUI.pending = nil
            self.showDarkPagesSuggestion(for: tab, document: document, site: site)
        }
    }

    /// Shows only when everything still holds, else not for this page load.
    private func showDarkPagesSuggestion(for tab: Tab, document: String, site: String) {
        guard tab === currentTab, !tab.showsPostFrame, tab.darkPagesDocument == document, tab.siteKey == site else { return }
        // Not counted: the page gets its whole moment once it is in front.
        if isPageAppearanceHeld { return }
        darkPagesUI.momentTab = nil
        darkPagesUI.momentDocument = nil
        // The card would show behind an open menu: it gets its whole moment again after the menu.
        if MenuPresence.isOpen {
            darkPagesUI.pending = Task { [weak self, weak tab] in
                await MenuPresence.untilClosed()
                guard !Task.isCancelled, let self, let tab, tab === self.currentTab else { return }
                self.scheduleDarkPagesSuggestion(for: tab, document: document)
            }
            return
        }
        let moment = DarkPagesSuggestion.Moment(
            page: tab.darkPages.page, isPrivate: tab.isPrivate, settingsLoaded: data.pageAppearance != nil,
            isBarShowing: !isChromeCollapsed && !isEditingAddress && !pill.isHidden && pill.alpha > 0.99,
            isBusy: presentedViewController != nil || isShowingGallery || isShowingReader || isFindOpen
                || tabsUI.toast.isShowing || (duo.top.isPillOnTop && inAppNoticeUI.queue.shown != nil) || tab.isLoading || isKeyboardShowing
                || view.window?.windowScene?.activationState != .foregroundActive,
            hasDefault: tab.pageAppearanceChoices.defaultAppearance != nil
        )
        let store = darkPagesUI.suggestions
        guard store.state.shouldShow(onSite: site, session: store.session, at: moment) else { return }
        // Counted the moment it shows: unanswered is ignored, however it goes.
        store.state = store.state.shown(onSite: site, session: store.session)
        // Dark on a light page in dark colors, Light on a dark page in light colors.
        let theme = tab.pageTheme
        let card = darkPagesSuggestionView()
        card.theme = theme
        placeDarkPagesSuggestion(card)
        card.onFinish = { [weak self, weak tab] outcome in
            guard let self else { return }
            switch outcome {
            case .turnOn:
                store.answer(true)
                Signposts.signposter.emitEvent(Signposts.darkPagesSwitch, "\(theme.rawValue, privacy: .public)")
                Haptic.selection.play(in: view)
                guard let tab else {
                    Task { await self.sheets.setDefaultPageAppearance(theme) }
                    return
                }
                self.crossfadeDarkPages(for: tab) { [weak self] in
                    guard let self else { return false }
                    await self.sheets.setDefaultPageAppearance(theme)
                    return await self.session.pool.darkPagesChoicesDidChange()
                }
            case .noThanks:
                store.answer(false)
            case .timedOut, .hidden:
                break
            }
        }
        card.show()
    }

    /// Unanswered: it stays ignored. While the page is covered its moment is held.
    func hideDarkPagesSuggestion() {
        darkPagesUI.pending?.cancel()
        darkPagesUI.pending = nil
        if !isPageAppearanceHeld {
            darkPagesUI.momentTab = nil
            darkPagesUI.momentDocument = nil
        }
        darkPagesUI.suggestion?.hide()
    }

    /// Under Messages (its full-window surface, up or still drawn) or a side pane with the whole width.
    var isPageCovered: Bool {
        isMessagesSurfaceOpen || messagesSurfaceHoldsMessages
            || (sidePaneUI.isRequested && duo.layout?.sidePaneTakesOver == true && !sidePaneUI.revealsPage)
    }

    private var isPageAppearanceHeld: Bool { isPageCovered || isShowingPostViewer }

    /// Messages, a side pane or a post came over the page or left it. A card already up goes (still counted) and a
    /// pending moment is held until the page is in front again.
    func darkPagesFollowCover() {
        if isPageAppearanceHeld {
            if darkPagesUI.suggestion?.isShowing == true { darkPagesUI.suggestion?.hide() }
            if darkPagesUI.momentTab != nil {
                darkPagesUI.pending?.cancel()
                darkPagesUI.pending = nil
            }
            return
        }
        guard darkPagesUI.pending == nil, darkPagesUI.suggestion?.isShowing != true,
              let tab = darkPagesUI.momentTab, let document = darkPagesUI.momentDocument else { return }
        darkPagesUI.momentTab = nil
        darkPagesUI.momentDocument = nil
        guard tab === currentTab, tab.darkPagesDocument == document else { return }
        scheduleDarkPagesSuggestion(for: tab, document: document)
    }

    /// In the window; 0 when nothing hangs under a top bar.
    func darkPagesQuestionBottom(in window: UIWindow) -> CGFloat {
        guard duo.top.isPillOnTop, let card = darkPagesUI.suggestion, card.isShowing else { return 0 }
        return card.convert(card.bounds, to: window).maxY
    }

    var isKeyboardShowing: Bool {
        let keyboard = view.keyboardLayoutGuide.layoutFrame
        return keyboard.height > view.safeAreaInsets.bottom + 1
    }

    private func darkPagesSuggestionView() -> DarkPagesSuggestionView {
        if let card = darkPagesUI.suggestion { return card }
        let card = DarkPagesSuggestionView()
        card.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(card)
        darkPagesUI.suggestion = card
        tabsUI.toast.willShow = { [weak self] in self?.darkPagesUI.suggestion?.hide() }
        return card
    }

    /// Not the app's: another window may stay in front.
    private func observeSceneDeactivation() {
        guard darkPagesUI.sceneObserver == nil else { return }
        darkPagesUI.sceneObserver = NotificationCenter.default.addObserver(
            forName: UIScene.willDeactivateNotification, object: nil, queue: .main
        ) { [weak self] note in
            let leaving = (note.object as AnyObject?).map(ObjectIdentifier.init)
            MainActor.assumeIsolated {
                guard let self, let scene = self.view.window?.windowScene, leaving == ObjectIdentifier(scene) else { return }
                self.hideDarkPagesSuggestion()
            }
        }
    }

    /// Above the pill at the bottom, under it in the top bar, as wide as the pill within limits. At the
    /// accessibility text sizes as wide as the window less its margins, or its words would break.
    func placeDarkPagesSuggestion(_ card: DarkPagesSuggestionView) {
        NSLayoutConstraint.deactivate(darkPagesUI.placement)
        view.bringSubviewToFront(card)
        let onTop = duo.top.isPillOnTop
        let isLargeText = traitCollection.preferredContentSizeCategory.isAccessibilityCategory
        // Beside the side pane the window's middle is not the page's.
        let room = onTop ? duo.chromeLane : view.safeAreaLayoutGuide
        let wide = isLargeText
            ? card.widthAnchor.constraint(equalTo: room.widthAnchor, constant: -2 * Spacing.l)
            : card.widthAnchor.constraint(equalTo: pill.widthAnchor)
        // The card follows the pill, never the pill the card: at the pill's own priority the card's cap narrows
        // the pill on the unfolded Duo.
        wide.priority = isLargeText ? .defaultHigh : TopBarLayout.followsPill
        let centered = card.centerXAnchor.constraint(equalTo: duo.top.overlayCenter.centerXAnchor)
        if isLargeText { centered.priority = .defaultLow }
        darkPagesUI.placement = [centered, wide, card.widthAnchor.constraint(lessThanOrEqualToConstant: 420)]
        darkPagesUI.placement += isLargeText || onTop
            ? [
                card.leadingAnchor.constraint(greaterThanOrEqualTo: room.leadingAnchor, constant: Spacing.l),
                card.trailingAnchor.constraint(lessThanOrEqualTo: room.trailingAnchor, constant: -Spacing.l),
            ]
            : [card.widthAnchor.constraint(lessThanOrEqualTo: pill.widthAnchor)]
        if onTop {
            // Never as narrow as a pill squeezed by a side pane; the lane's margins come first.
            let readable = card.widthAnchor.constraint(greaterThanOrEqualToConstant: DarkPagesSuggestionView.narrowest)
            readable.priority = .defaultHigh - 1
            darkPagesUI.placement.append(readable)
            var above: [NSLayoutYAxisAnchor] = [pill.bottomAnchor]
            if duo.top.isBarOnTop { above.append(buttonBar.bottomAnchor) }
            if let strip = duo.strip?.view, !strip.isHidden, strip.alpha > 0.01 { above.append(strip.bottomAnchor) }
            let close = card.topAnchor.constraint(equalTo: pill.bottomAnchor, constant: Spacing.s)
            close.priority = .defaultLow
            darkPagesUI.placement += above.map { card.topAnchor.constraint(greaterThanOrEqualTo: $0, constant: Spacing.s) } + [close]
            // The band's glass moves by transform (it rises with the strip): under where it shows.
            let band = duo.top.band
            if band.superview === view, !band.isHidden, band.alpha > 0.01 {
                let risen = min(0, band.glass.transform.ty)
                darkPagesUI.placement.append(card.topAnchor.constraint(greaterThanOrEqualTo: band.bottomAnchor, constant: Spacing.s + risen))
            }
        } else {
            darkPagesUI.placement.append(card.bottomAnchor.constraint(equalTo: pill.topAnchor, constant: -Spacing.s))
        }
        card.slideOffset = onTop ? -12 : 12
        // Off the screen it holds nothing in the layout.
        card.onHidden = { [weak self] in
            guard let self else { return }
            NSLayoutConstraint.deactivate(darkPagesUI.placement)
            darkPagesUI.placement = []
        }
        NSLayoutConstraint.activate(darkPagesUI.placement)
        view.layoutIfNeeded()
    }
}
extension PageAppearance {
    var symbol: String {
        switch self {
        case .dark: "moon.fill"
        case .light: "sun.max.fill"
        case .off: "circle.slash"
        }
    }

    var menuOrder: Int {
        switch self {
        case .dark: 0
        case .light: 1
        case .off: 2
        }
    }

    var menuSubtitle: String {
        switch self {
        case .dark: String(localized: "Light sites turn dark")
        case .light: String(localized: "Dark sites turn light")
        case .off: String(localized: "As the site made it")
        }
    }
}
#endif
