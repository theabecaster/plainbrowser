#if canImport(UIKit)
import BrowserCore
import DesignSystem
import PerfSignposts
import UIKit
import WebEngine

// Page appearance in the shell (docs/research/dark-pages-optin.md): the default from Settings
// reaching the engine, the control's menu, the crossfade between a page's light and dark
// rendering, and the one suggestion by the address bar. The rules are BrowserCore's
// (`PageAppearanceChoices`, `DarkPagesSuggestion`, `ControlRules.pageAppearanceIndicator`); the
// engine converts, either way.

/// The suggestion card, its pending moment, and the crossfades running.
final class DarkPagesUIState {
    var suggestion: DarkPagesSuggestionView?
    var placement: [NSLayoutConstraint] = []
    /// The suggestion's moment, waiting `FixedChoices.darkPagesSuggestionDelay` after its page
    /// said it could be converted.
    var pending: Task<Void, Never>?
    /// The page whose moment is pending, or held while Messages (a chat, Plain Team) or a side
    /// pane with the whole width covers it: the card is the page's, so it waits for the page to
    /// be in front again (`darkPagesFollowCover`).
    weak var momentTab: Tab?
    var momentDocument: String?
    /// The snapshot over each pane's page while it crossfades, by container.
    var fades: [ObjectIdentifier: UIView] = [:]
    var fadeGeneration = 0
    let suggestions = DarkPagesSuggestionStore()
    /// This window's scene leaving the foreground hides the card.
    var sceneObserver: (any NSObjectProtocol)?
    /// The chrome redraws on every change of the page appearance policy.
    var followsPolicy = false
}

/// The app sessions the suggestion counts in: one per launch, one more per return from the
/// background (`DarkPagesSuggestionStore.session`).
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

    /// The settings in effect changed (read at launch, or saved, here or in Settings): the engine
    /// takes the default page appearance. A default chosen anywhere answers the suggestion.
    func applyDarkPagesSetting() {
        DarkPagesSessions.start(darkPagesUI.suggestions)
        if !darkPagesUI.followsPolicy {
            // Any change of the policy (this window, another, Settings) redraws the control.
            darkPagesUI.followsPolicy = true
            session.stores.darkPages.observe { [weak self] in self?.updateButtons() }
        }
        guard let appearance = data.pageAppearance else { return }
        session.stores.darkPages.setDefault(appearance)
        if appearance != nil { darkPagesUI.suggestions.answer(true) }
    }

    // MARK: The control and Site Settings

    /// The page appearance menu, for the control in the pill and Site Settings: Dark, Light and
    /// Off for this site, the one it shows checked, and "Use for All Sites" while the site has a
    /// choice of its own. Its subtitle says whose choice it shows: this site's, or the default.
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
        // Whose choice the check shows. The pill's menu is top level and shows no subtitle, so it
        // goes in the title; in Site Settings it is a row, where a long title wraps: the subtitle.
        let scope: String? = isOwn
            ? String(localized: "This Site")
            : choices.defaultAppearance == nil ? nil : String(localized: "All Sites")
        let title = String(localized: "Page Appearance")
        if source == "indicator" {
            return UIMenu(title: scope.map { "\(title) · \($0)" } ?? title, image: UIImage(systemName: current.symbol), children: children)
        }
        // In Site Settings, under the site's name, "Appearance" says the same: "Page Appearance"
        // was hyphenated there on the narrower phones (menu rows are about 250 pt wide).
        return UIMenu(title: String(localized: "Appearance"), subtitle: scope, image: UIImage(systemName: current.symbol), children: children)
    }

    /// A pick from the menu (docs/decisions.md, "Page appearance"): the first pick ever becomes
    /// the default for every site, with a toast to keep it for this site only; after that, a
    /// pick is for this site. A private tab's picks stay in the private session and never set
    /// the default. A tick and a crossfade either way. The policy changes at once, in memory
    /// (`StoragePageAppearanceStore`, one owner), for the site picked on; the default is saved
    /// behind it like a Settings change.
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
        switch choices.choose(appearance, for: site) {
        case .becameDefault(let previous):
            applyPageAppearance(for: tab, site: site, isPrivate: false, own: nil, newDefault: .some(appearance), source: source)
            showToastWhenFree { [weak self] in
                guard let self else { return }
                self.tabsUI.toast.show(
                    String(localized: "\(AddressPill.title(appearance)) is now the default for websites"),
                    button: String(localized: "This Site Only")
                ) { [weak self, weak tab] in
                    guard let self else { return }
                    self.keepPageAppearanceForThisSite(appearance, tab: tab, site: site, previous: previous)
                }
            }
        case .thisSite:
            applyPageAppearance(for: tab, site: site, isPrivate: false, own: choices.sites[site], source: source)
        }
    }

    /// Puts a change in effect at once (the site's own choice, and the default when given), then
    /// crossfades the panes showing the site, and saves the default like a Settings change.
    private func applyPageAppearance(
        for tab: Tab?, site: String, isPrivate: Bool, own: PageAppearance?, newDefault: PageAppearance?? = nil, source: String
    ) {
        if let newDefault, !isPrivate { session.stores.darkPages.setDefault(newDefault) }
        let change: () async -> Bool = { [weak self] in
            guard let self else { return false }
            return await self.session.pool.setPageAppearance(own, forSite: site, isPrivate: isPrivate, source: source)
        }
        if let tab, tab.siteKey == site {
            crossfadeDarkPages(for: tab, change: change)
        } else {
            Task { _ = await change() }
        }
        if let newDefault, !isPrivate {
            Task { [weak self] in await self?.sheets.setDefaultPageAppearance(newDefault) }
        }
        updateButtons()
    }

    /// "This Site Only" on the first pick's toast: the default goes back, the pick stays on the
    /// site it was made on (wherever the tab went since).
    private func keepPageAppearanceForThisSite(_ appearance: PageAppearance, tab: Tab?, site: String, previous: PageAppearance?) {
        Haptic.selection.play(in: view)
        var choices = session.stores.darkPages.choices
        choices.keepForThisSiteOnly(appearance, site: site, previous: previous)
        applyPageAppearance(for: tab, site: site, isPrivate: false, own: choices.sites[site], newDefault: .some(previous), source: "thisSiteOnly")
    }

    /// "Use for All Sites": what this site shows becomes the default; other sites keep their own.
    func usePageAppearanceForAllSites(from tab: Tab) {
        guard let site = tab.siteKey, !tab.isPrivate else { return }
        Haptic.selection.play(in: view)
        var choices = tab.pageAppearanceChoices
        choices.useForAllSites(from: site)
        let appearance = choices.defaultAppearance
        applyPageAppearance(for: tab, site: site, isPrivate: false, own: nil, newDefault: .some(appearance), source: "useForAll")
        if let appearance {
            showToastWhenFree { [weak self] in
                self?.tabsUI.toast.show(String(localized: "\(AddressPill.title(appearance)) is now the default for websites"))
            }
        }
    }

    // MARK: The crossfade

    /// Covers each pane showing `tab`'s site with a snapshot of its page as it is now, runs
    /// `change` (which returns once the pages drew it), then fades the snapshots out. A navigation,
    /// a tab switch or a second change removes them at once; a page that never answers fades
    /// after `FixedChoices.darkPagesCrossfadeTimeout`; no snapshot, no crossfade.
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
        // Whichever comes first: the pages answer, or the timeout.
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
            // The snapshots stay registered while they fade, so a navigation, a tab switch, a
            // layout change or another tap still removes them at once.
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
            // A page that never answered for this document fades with the timeout instead.
            if await change() { finish() }
        }
        Task {
            try? await Task.sleep(for: FixedChoices.darkPagesCrossfadeTimeout)
            finish()
        }
    }

    /// Removes any crossfade's snapshots at once (a navigation, a tab switch, a new change).
    func removeDarkPagesFades() {
        guard !darkPagesUI.fades.isEmpty else { return }
        darkPagesUI.fades.values.forEach { $0.removeFromSuperview() }
        darkPagesUI.fades = [:]
        darkPagesUI.fadeGeneration += 1
    }

    /// The containers of the panes on screen whose page is on `site` (both panes of a split can).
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

    /// The tab's page appearance state or document changed: a suggestion for an earlier page
    /// goes, and a page that could be converted gets its moment.
    func darkPagesPageChanged(from old: TabSnapshot?, to new: TabSnapshot) {
        // A reload or any new load counts as another page from its start.
        let samePage = old != nil && old?.url == new.url && old?.darkPagesDocument == new.darkPagesDocument
            && !(new.isLoading && old?.isLoading == false)
        if !samePage || new.darkPages != .available {
            hideDarkPagesSuggestion()
            if !samePage { removeDarkPagesFades() }
        }
        guard new.darkPages == .available, !samePage || old?.darkPages != .available,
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

    /// The suggestion's moment came: it shows when everything still holds (the same page on
    /// screen, still `available`, nothing else up), else not for this page load.
    private func showDarkPagesSuggestion(for tab: Tab, document: String, site: String) {
        guard tab === currentTab, tab.darkPagesDocument == document, tab.siteKey == site else { return }
        // Messages or a side pane covers the page: a page's card never shows over a chat. Not
        // counted; the moment is held, and the page gets it whole once it is in front.
        if isPageCovered { return }
        darkPagesUI.momentTab = nil
        darkPagesUI.momentDocument = nil
        // A menu is open (a sidebar row's, a button's): the card would show behind it. It waits
        // until the menu ends, then gets its whole moment again, the page read first.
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

    /// Takes the suggestion away unanswered (it stays ignored), and drops a pending one. While
    /// the page is covered (a chat's keyboard, a rotation under Messages) its moment is held.
    func hideDarkPagesSuggestion() {
        darkPagesUI.pending?.cancel()
        darkPagesUI.pending = nil
        if !isPageCovered {
            darkPagesUI.momentTab = nil
            darkPagesUI.momentDocument = nil
        }
        darkPagesUI.suggestion?.hide()
    }

    /// The page is out of sight under Messages (its full-window surface, up or still drawn) or
    /// under a side pane with the whole width.
    var isPageCovered: Bool {
        isMessagesSurfaceOpen || messagesSurfaceHoldsMessages
            || (sidePaneUI.isRequested && duo.layout?.sidePaneTakesOver == true && !sidePaneUI.revealsPage)
    }

    /// Messages or a side pane came over the page or left it. Over it, a card already up goes (it
    /// was seen: still counted) and a pending moment is held (`showDarkPagesSuggestion`); with the
    /// page in front again, the page that waited gets its whole moment, the page read first.
    func darkPagesFollowCover() {
        if isPageCovered {
            if darkPagesUI.suggestion?.isShowing == true { darkPagesUI.suggestion?.hide() }
            return
        }
        guard darkPagesUI.pending == nil, darkPagesUI.suggestion?.isShowing != true,
              let tab = darkPagesUI.momentTab, let document = darkPagesUI.momentDocument else { return }
        darkPagesUI.momentTab = nil
        darkPagesUI.momentDocument = nil
        guard tab === currentTab, tab.darkPagesDocument == document else { return }
        scheduleDarkPagesSuggestion(for: tab, document: document)
    }

    /// Where the card ends while it hangs under a top bar, in the window; 0 when nothing hangs there.
    func darkPagesQuestionBottom(in window: UIWindow) -> CGFloat {
        guard duo.top.isPillOnTop, let card = darkPagesUI.suggestion, card.isShowing else { return 0 }
        return card.convert(card.bounds, to: window).maxY
    }

    /// The keyboard is up (a page's form): the card never shows over it.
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
        // Another toast takes the place by the bar: the card gives way.
        tabsUI.toast.willShow = { [weak self] in self?.darkPagesUI.suggestion?.hide() }
        return card
    }

    /// This window leaving the foreground (another window may stay): a pending or shown card goes.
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

    /// By the address bar, on the side away from the screen's edge: above the pill at the bottom,
    /// under it in the top bar (the Duo's inner screen, iPad), there centered on the page
    /// (`TopBarLayout.overlayCenter`). As wide as the pill, capped, and under a top bar never narrower
    /// than its question reads well; at the accessibility text sizes
    /// as wide as the window (the page under a top bar) less its margins, or its words would break.
    func placeDarkPagesSuggestion(_ card: DarkPagesSuggestionView) {
        NSLayoutConstraint.deactivate(darkPagesUI.placement)
        view.bringSubviewToFront(card)
        let onTop = duo.top.isPillOnTop
        let isLargeText = traitCollection.preferredContentSizeCategory.isAccessibilityCategory
        // Under a top bar, the lane: beside the side pane the window's middle is not the page's.
        let room = onTop ? duo.chromeLane : view.safeAreaLayoutGuide
        let wide = isLargeText
            ? card.widthAnchor.constraint(equalTo: room.widthAnchor, constant: -2 * Spacing.l)
            : card.widthAnchor.constraint(equalTo: pill.widthAnchor)
        // The card follows the pill, never the pill the card (2026-12-22: at the pill's own priority the
        // card's cap narrowed the pill on the unfolded Duo).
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
            // Under the whole top chrome: the row (pill and button capsules), the glass band
            // behind them and the tab strip when they show, as close under the lowest as it can be.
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
    /// The glyph that names it at a glance, the same in the pill and the menus.
    var symbol: String {
        switch self {
        case .dark: "moon.fill"
        case .light: "sun.max.fill"
        case .off: "circle.slash"
        }
    }

    /// Dark, Light, then Off: the two that change the page first.
    var menuOrder: Int {
        switch self {
        case .dark: 0
        case .light: 1
        case .off: 2
        }
    }

    /// The line under it in the menu: what the choice does to a site, in the same shape for all
    /// three, so they read as three themes for the page.
    var menuSubtitle: String {
        switch self {
        case .dark: String(localized: "Light sites turn dark")
        case .light: String(localized: "Dark sites turn light")
        case .off: String(localized: "As the site made it")
        }
    }
}
#endif
