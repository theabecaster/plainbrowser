#if canImport(UIKit)
import BrowserCore
import DesignSystem
import PerfSignposts
import TabGalleryUI
import UIKit
import WebEngine

// MARK: - Tab Layout: the sidebar (Left, Right) and the strip (Above)

extension BrowserViewController {
    func applySidebarLayout(_ layout: DuoLayout) {
        tabsUI.sidebarSwipe.updateEdge()
        guard layout.showsSidebar else {
            removeSidebar()
            return
        }
        let sidebar = installSidebarIfNeeded()
        placeSidebarRows(layout.chromeOnTop ? makeTopGeometry(stripHeight: layout.stripHeight) : nil, layout: layout)
        sidebar.floats = layout.sidebarFloats
        sidebar.isOnRight = layout.sidebarOnRight
        // The outgoing edge lets go first, so the two never pin the sidebar together.
        let (pin, unpin) = layout.sidebarOnRight
            ? (duo.sidebarTrailing, duo.sidebarLeading) : (duo.sidebarLeading, duo.sidebarTrailing)
        unpin?.isActive = false
        pin?.isActive = true
        sidebar.canShowTitles = layout.widestSidebar == .expanded
        guard !duo.isDraggingSidebar else { return }
        duo.sidebarWidth?.constant = layout.sidebar.width
        sidebar.visibleWidth = layout.sidebar.width
        sidebar.showsTitles = layout.sidebar == .expanded
        sidebar.view.isHidden = layout.sidebar == .hidden
        // Open over the bar (portrait): above the chrome before it widens, and back under it only
        // once it rests narrower, never mid-spring. Not over the switcher.
        let isDrawer = layout.sidebarFloats && layout.expandedSidebarCoversChrome && !isShowingGallery
        if isDrawer { raiseSidebarOverChrome(true) } else if duo.sidebarInterval == nil { raiseSidebarOverChrome(false) }
        duo.sidebarScrim?.alpha = isDrawer ? 1 : 0
    }

    @objc func sidebarScrimTapped() {
        collapseFloatingSidebar()
    }

    /// Expanded with no room beside the top bar, the sidebar sits above the chrome, so its rows take
    /// the touches there. Otherwise it sits just over the pages, under the strip and the chrome.
    func raiseSidebarOverChrome(_ raised: Bool) {
        guard let sidebar = duo.sidebar, duo.isSidebarOverChrome != raised else { return }
        duo.isSidebarOverChrome = raised
        if raised {
            let scrim = UIView(frame: view.bounds)
            scrim.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            scrim.backgroundColor = Palette.drawerScrim
            scrim.setPrivateAccent(pill.isPrivateTint)
            scrim.alpha = 0
            scrim.accessibilityIdentifier = "sideTabs.scrim"
            scrim.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(sidebarScrimTapped)))
            view.insertSubview(scrim, aboveSubview: chromeGlass)
            view.insertSubview(sidebar.view, aboveSubview: scrim)
            duo.sidebarScrim = scrim
            // VoiceOver stays in the drawer while it covers the page and the bar.
            sidebar.view.accessibilityViewIsModal = true
            UIAccessibility.post(notification: .screenChanged, argument: sidebar.view)
        } else {
            duo.sidebarScrim?.removeFromSuperview()
            duo.sidebarScrim = nil
            sidebar.view.accessibilityViewIsModal = false
            view.insertSubview(sidebar.view, aboveSubview: duo.top.band)
            UIAccessibility.post(notification: .screenChanged, argument: nil)
        }
    }

    func applyStripLayout(_ layout: DuoLayout) {
        guard layout.showsStrip else {
            if let strip = duo.strip {
                strip.willMove(toParent: nil)
                strip.view.removeFromSuperview()
                strip.removeFromParent()
                duo.strip = nil
                duo.top.stripTop = nil
                duo.top.stripEnds = []
                duo.top.stripWell?.removeFromSuperview()
                duo.top.stripWell = nil
                duo.top.stripWellTop = nil
                duo.top.stripWellBottom = nil
                endStripRelease()
                duo.top.tuck.reset()
                duo.top.stripProgress = 0
            }
            return
        }
        guard duo.strip == nil else { return }
        let source = duo.sideTabs ?? SideTabs(tabs: session.tabs)
        source.host = self
        duo.sideTabs = source
        let strip = TabStripViewController(dataSource: source)
        strip.shortTitles = session.shortTitles
        addChild(strip)
        strip.view.translatesAutoresizingMaskIntoConstraints = false
        // Over the pages and the sidebar, under the chrome and the search sheet, inside the clip
        // it tucks under while reading (`StripWell`).
        let geometry = makeTopGeometry(stripHeight: layout.stripHeight)
        let well = StripWell()
        well.translatesAutoresizingMaskIntoConstraints = false
        view.insertSubview(well, aboveSubview: (duo.isSidebarOverChrome ? nil : duo.sidebar?.view) ?? duo.top.band)
        well.addSubview(strip.view)
        let wellTop = well.topAnchor.constraint(equalTo: view.topAnchor, constant: geometry.stripClipTop)
        let wellBottom = well.bottomAnchor.constraint(equalTo: view.topAnchor, constant: Self.stripWellBottom(geometry))
        NSLayoutConstraint.activate([
            wellTop, wellBottom,
            well.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            well.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])
        // At its resting frame now, so a spring laying out the page around it never grows it from
        // nothing.
        well.frame = CGRect(
            x: 0, y: geometry.stripClipTop, width: view.bounds.width,
            height: Self.stripWellBottom(geometry) - geometry.stripClipTop
        )
        duo.top.stripWell = well
        duo.top.stripWellTop = wellTop
        duo.top.stripWellBottom = wellBottom
        // Under the row, from the root view's top (`applyTopBarPlacement` keeps it there).
        let top = strip.view.topAnchor.constraint(equalTo: view.topAnchor, constant: geometry.stripTop)
        // Across its whole lane, under the status items too: never stopping at the status corner or
        // the camera beside the row. Constants set by `placeStrip`.
        let ends = [
            strip.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            strip.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ]
        NSLayoutConstraint.activate(ends + [
            top,
            strip.view.heightAnchor.constraint(equalToConstant: layout.stripHeight),
        ])
        duo.top.stripEnds = ends
        strip.didMove(toParent: self)
        duo.strip = strip
        strip.setPrivate(pill.isPrivateTint)
        duo.top.stripTop = top
        placeStrip(layout)
        // It comes in at the bar's state: hidden while the bar is collapsed.
        if let geometry = duo.topGeometry { applyTopBarCollapse(collapseProgress, geometry: geometry) }
    }

    /// The clip's bottom: under the strip and its tabs' touch outset, so it never cuts them.
    static func stripWellBottom(_ geometry: TopChromeGeometry) -> CGFloat {
        geometry.stripTop + geometry.stripHeight + TabStripViewController.touchOutset + TopChromeGeometry.gap
    }

    func placeStrip(_ layout: DuoLayout) {
        guard duo.top.stripEnds.count == 2 else { return }
        let frame = stripRestFrame(layout)
        duo.top.stripEnds[0].constant = frame.minX
        duo.top.stripEnds[1].constant = frame.maxX - view.bounds.width
    }

    func stripRestFrame(_ layout: DuoLayout) -> CGRect {
        makeTopGeometry(stripHeight: layout.stripHeight).stripFrame(lane: layout.stripLane)
    }

    /// The topmost of the page area's views: the gallery goes above it.
    var pageAreaTopView: UIView {
        // A sidebar raised over the chrome is no part of the page area's stack.
        [panes.view, duo.top.band as UIView, duo.isSidebarOverChrome ? nil : duo.sidebar?.view, duo.top.stripWell]
            .compactMap { $0 }.last ?? panes.view
    }

    @discardableResult
    private func installSidebarIfNeeded() -> SideTabsViewController {
        if let sidebar = duo.sidebar { return sidebar }
        let source = duo.sideTabs ?? SideTabs(tabs: session.tabs)
        source.host = self
        let sidebar = SideTabsViewController(dataSource: source)
        sidebar.shortTitles = session.shortTitles
        sidebar.onResize = { [weak self] phase, travel, velocity in
            guard let self else { return }
            // `sidebarResized` reads travel left to right; in right-to-left the column is mirrored.
            let flip: CGFloat = view.effectiveUserInterfaceLayoutDirection == .rightToLeft ? -1 : 1
            sidebarResized(phase, travel: flip * travel, velocity: flip * velocity)
        }
        sidebar.onToggleTitles = { [weak self] in
            guard let self, let layout = duo.layout else { return }
            Haptic.selection.play()
            setSidebar(layout.sidebar == .expanded ? .rail : .expanded, flicked: false)
        }
        sidebar.onPressPrivate = { [weak self] in self?.modeFillUI.haptics.prepare(in: self?.view) }
        sidebar.onTogglePrivate = { [weak self] in self?.sidebarTogglePrivate() }
        sidebar.onShowAllTabs = { [weak self] in
            guard let self else { return }
            Signposts.signposter.emitEvent(Signposts.sidebarFooter, "all tabs")
            collapseFloatingSidebar()
            presentGallery(source: "sidebar")
        }
        sidebar.onMore = { [weak self] anchor in
            guard let self else { return }
            Signposts.signposter.emitEvent(Signposts.sidebarFooter, "more")
            collapseFloatingSidebar()
            showPageSheet(from: anchor)
        }
        sidebar.allTabsMenu = tabsMenu()
        addChild(sidebar)
        sidebar.view.translatesAutoresizingMaskIntoConstraints = false
        view.insertSubview(sidebar.view, aboveSubview: duo.top.band)
        let safe = view.safeAreaLayoutGuide
        let width = sidebar.view.widthAnchor.constraint(equalToConstant: 0)
        // Right sits inside the system's vertical bar, which is on the trailing edge too.
        duo.sidebarLeading = sidebar.view.leadingAnchor.constraint(equalTo: safe.leadingAnchor)
        duo.sidebarTrailing = sidebar.view.trailingAnchor.constraint(equalTo: safe.trailingAnchor)
        NSLayoutConstraint.activate([
            // From the top edge, so no strip of the root view's paper sits above the column.
            sidebar.view.topAnchor.constraint(equalTo: view.topAnchor),
            sidebar.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            width,
        ])
        sidebar.didMove(toParent: self)
        sidebar.setPrivate(pill.isPrivateTint)
        duo.sidebar = sidebar
        duo.sideTabs = source
        duo.sidebarWidth = width
        // Restored open, it never settles: it rests once this layout pass is done.
        DispatchQueue.main.async { [weak sidebar] in sidebar?.restShadow() }
        return sidebar
    }

    private func removeSidebar() {
        guard let sidebar = duo.sidebar else { return }
        sidebar.willMove(toParent: nil)
        sidebar.view.removeFromSuperview()
        sidebar.removeFromParent()
        duo.sidebar = nil
        duo.sidebarWidth = nil
        duo.sidebarLeading = nil
        duo.sidebarTrailing = nil
        duo.isDraggingSidebar = false
        duo.isSidebarOverChrome = false
        duo.sidebarScrim?.removeFromSuperview()
        duo.sidebarScrim = nil
    }

    var otherShownPaneTabID: TabID? {
        let panes = session.tabs.panes
        let focused = session.tabs.focusedPane
        return shownPanes.first { $0 != focused }.flatMap { panes[$0] }
    }

    // MARK: Private mode

    /// The window is in private mode: the tab on screen is private, or, on a split's empty pane, the
    /// other pane's is. The strip, the sidebar, New Tab and the chrome all follow it.
    /// While a close has taken the tab away and the next one does not show yet, it is the closing
    /// tab's mode (`TabsUIState.closingMode`), so nothing swaps to regular and back.
    var showsPrivateMode: Bool {
        if let currentTab { return currentTab.isPrivate }
        if let closing = tabsUI.closingMode { return closing }
        let panes = session.tabs.panes
        let focused = session.tabs.focusedPane
        return panes.indices.contains { index in
            index != focused && panes[index].map { session.tabs.store.tabs[$0]?.isPrivate == true } == true
        }
    }

    /// The close is done: with no tab on screen (the store's next one was refused) the chrome and the
    /// lock follow what the window shows now.
    func endClosingMode() {
        guard tabsUI.closingMode != nil else { return }
        tabsUI.closingMode = nil
        if currentTab == nil { setPrivateChrome(showsPrivateMode) }
    }

    /// A floating sidebar steps back to the rail so the page is in view.
    func sideTabsSelect(_ id: TabID) {
        if isEditingAddress { endAddressEditing() }
        let tab = session.tabs.tab(id)
        let focusBefore = session.tabs.focusedPane
        showPicked(tab)
        if session.tabs.focusedPane != focusBefore { updatePaneLooks() }
        collapseFloatingSidebar()
    }

    func sideTabsClose(_ id: TabID) {
        guard session.tabs.entry(id) != nil else { return }
        closeTab(session.tabs.tab(id), offer: .toast)
    }

    // MARK: The skinny bar and the sidebar's footer

    func applySidebarToggle() {
        // The sidebar may be new: its presses hold the bars' changes too (`BarItemGate`).
        installBarWatchers()
        barGate.apply(.sidebarToggle) { [weak self] in self?.applySidebarToggleNow() }
    }

    private func applySidebarToggleNow() {
        let skinny = rules.usesSkinnyBar
        let side: ButtonBar.SidebarToggleSide? = skinny ? (duo.layout?.sidebarOnRight == true ? .trailing : .leading) : nil
        let shown = duo.layout.map { $0.sidebar != .hidden } ?? false
        buttonBar.setSidebarToggle(side, sidebarShown: shown)
        pill.setCompact(skinny)
        arrangeTopBar()
    }

    /// The other mode, as the switcher's other side: its entry seen last, else a new empty tab of it
    /// with the field up. Nothing in the mode left changes.
    func sidebarTogglePrivate() {
        let toPrivate = !showsPrivateMode
        if toPrivate, unlocksFirst(then: { [weak self] in self?.sidebarTogglePrivate() }) { return }
        if toPrivate {
            Signposts.signposter.emitEvent(Signposts.privateMode, "sidebar in")
        } else {
            Signposts.signposter.emitEvent(Signposts.privateMode, "sidebar out")
        }
        // The fold is felt by itself, and so is Reduce Motion's crossfade; a locked page plays nothing.
        defer {
            if modeFillUI.ink == nil, !Motion.prefersCrossfade, !isUnderPrivateShield { Haptic.selection.play(in: view) }
        }
        collapseFloatingSidebar()
        if isEditingAddress { endAddressEditing() }
        if let id = session.tabs.mostRecent(private: toPrivate) {
            showPicked(session.tabs.tab(id))
        } else {
            openNewTab(private: toPrivate)
        }
    }

    // MARK: The edge swipe

    /// Left is the leading edge, Right the trailing one. None where no sidebar shows.
    var sidebarScreenEdge: UIRectEdge {
        guard let layout = duo.layout, layout.showsSidebar else { return [] }
        let rightToLeft = view.effectiveUserInterfaceLayoutDirection == .rightToLeft
        return layout.sidebarOnRight != rightToLeft ? .right : .left
    }

    /// The swipe in from the sidebar's edge may begin: the sidebar is hidden, nothing else holds the
    /// screen, and the page has no history that way (the edge is the page's history first).
    var sidebarEdgeSwipeMayBegin: Bool {
        guard let layout = duo.layout, layout.showsSidebar, layout.sidebar == .hidden else { return false }
        guard !isEditingAddress, !isShowingGallery, presentedViewController == nil, !duo.isDraggingSidebar,
              !framelessUI.ownsChrome, !sidePaneUI.isAnimating, !isMessagesSurfaceOpen, !isShowingPostViewer else { return false }
        return !sidebarEdgeHasHistory(onRight: layout.sidebarOnRight)
    }

    /// Back (or the opener) on the leading edge, Forward on the trailing one.
    private func sidebarEdgeHasHistory(onRight: Bool) -> Bool {
        guard let tab = currentTab else { return false }
        if onRight { return tab.canGoForward && !isShowingReader }
        // Reader first, as Back: the leading edge closes it (`OpenerEdgeSwipe`).
        return isShowingReader || tab.canGoBack || returnsToOpener(tab) || summaryUI.returnTab === tab
    }

    /// Drives the sidebar's own drag from Hidden: `widening` is the finger's travel toward the page.
    func sidebarEdgeSwiped(_ phase: SideTabsViewController.ResizePhase, widening: CGFloat, velocity: CGFloat) {
        guard let layout = duo.layout else { return }
        if phase == .began {
            Signposts.signposter.emitEvent(Signposts.sidebarFooter, "edge swipe")
            duo.sidebar?.view.isHidden = false
        }
        // `sidebarResized` reads travel toward the trailing edge for a Right sidebar as narrowing.
        let sign: CGFloat = layout.sidebarOnRight ? -1 : 1
        sidebarResized(phase, travel: sign * widening, velocity: sign * velocity)
    }

    // MARK: States

    /// Returns false where side tabs don't show (the button opens the gallery).
    func toggleSidebar() -> Bool {
        guard let layout = duo.layout, layout.showsSidebar else { return false }
        let target: SidebarState = layout.sidebar == .hidden ? duo.lastShownSidebar : .hidden
        setSidebar(target, flicked: false)
        return true
    }

    func collapseFloatingSidebar() {
        guard duo.layout?.sidebarFloats == true, !duo.isDraggingSidebar else { return }
        setSidebar(.rail, flicked: false)
    }

    /// The layout may limit `state`. The pages resize once, inside the spring.
    func setSidebar(_ state: SidebarState, flicked: Bool) {
        duo.sidebarRequest = state
        if state != .hidden { duo.lastShownSidebar = state }
        saveSidebarState()
        springSidebar(to: state, flicked: flicked)
    }

    /// - Parameter animated: false where nobody sees it: it is there in the next turn (the caller may
    ///   be inside a layout pass).
    func springSidebar(to state: SidebarState, flicked: Bool, animated: Bool = true) {
        let signposter = Signposts.signposter
        if let interval = duo.sidebarInterval { signposter.endInterval(Signposts.sidebarState, interval, "replaced") }
        guard animated else {
            duo.sidebarInterval = nil
            view.setNeedsLayout()
            return DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                UIView.performWithoutAnimation { self.view.layoutIfNeeded() }
                applySidebarToggle()
                duo.sidebar?.restShadow()
            }
        }
        let interval = signposter.beginInterval(Signposts.sidebarState, id: signposter.makeSignpostID(), "\(state.rawValue)")
        duo.sidebarInterval = interval
        duo.sidebar?.view.isHidden = false
        view.setNeedsLayout()
        Motion.animate(Motion.sidebarSettle(flicked: flicked), crossfading: view, changes: {
            self.updateDuoLayout()
            // Back to the resting width even when the state did not change (a short drag).
            if let layout = self.duo.layout { self.applySidebarLayout(layout) }
            self.duo.sidebar?.view.isHidden = false
            self.view.layoutIfNeeded()
        }, completion: Motion.ensured(Motion.sidebarSettleSpring(flicked: flicked)) { [weak self] in
            guard let self, duo.sidebarInterval === interval else { return }
            duo.sidebarInterval = nil
            duo.sidebar?.view.isHidden = duo.layout?.sidebar == .hidden
            applySidebarToggle()
            duo.sidebar?.restShadow()
            // At rest narrower than Expanded, it is back under the chrome.
            if duo.layout?.sidebarFloats != true { raiseSidebarOverChrome(false) }
            let rested = duo.layout?.sidebar.rawValue ?? "hidden"
            signposter.endInterval(Signposts.sidebarState, interval, "\(rested)")
        })
    }

    /// The edge follows the finger, then springs to the nearest state, flicks carrying it on. The
    /// pages keep their width while the finger moves.
    private func sidebarResized(_ phase: SideTabsViewController.ResizePhase, travel: CGFloat, velocity: CGFloat) {
        guard let layout = duo.layout, let widthConstraint = duo.sidebarWidth else { return }
        let drag = SidebarDrag(widest: layout.widestSidebar)
        switch phase {
        case .began:
            duo.isDraggingSidebar = true
            duo.sidebarDragStart = widthConstraint.constant
            duo.dragShowsTitles = layout.sidebar == .expanded
            Haptic.threshold.prepare(in: view)
            Haptic.selection.prepare(in: view)
            // Where it will open over the bar, it is over it from the first point of the drag.
            if layout.expandedSidebarCoversChrome, layout.widestSidebar == .expanded { raiseSidebarOverChrome(true) }
        case .changed:
            // A Right sidebar widens toward the page, to the left.
            let width = drag.trackedWidth(duo.sidebarDragStart + (layout.sidebarOnRight ? -travel : travel))
            widthConstraint.constant = width
            let rail = SidebarState.rail.width
            let open = min(max((width - rail) / (SidebarState.expanded.width - rail), 0), 1)
            // Two lines, `sidebarTitlesTick.on` and `.off`, so the tick does not chatter at the edge.
            let flips = duo.dragShowsTitles
                ? open < CGFloat(FixedChoices.sidebarTitlesTick.off) : open > CGFloat(FixedChoices.sidebarTitlesTick.on)
            if flips {
                duo.dragShowsTitles.toggle()
                (duo.dragShowsTitles ? Haptic.threshold : Haptic.selection).play(in: view)
            }
            UIView.animate(Motion.sidebarTrack) {
                self.duo.sidebarScrim?.alpha = open
                self.duo.sidebar?.visibleWidth = width
                self.view.layoutIfNeeded()
            }
        case .ended:
            duo.isDraggingSidebar = false
            let width = widthConstraint.constant
            let target = drag.restingState(width: width, velocity: layout.sidebarOnRight ? -velocity : velocity)
            let flicked = abs(velocity) > CGFloat(FixedChoices.sidePaneFlickVelocity)
            // A flick that carries the titles in or out past where the finger left them: one tap.
            if (target == .expanded) != duo.dragShowsTitles, target != .hidden || duo.dragShowsTitles {
                duo.dragShowsTitles = target == .expanded
                (duo.dragShowsTitles ? Haptic.tap : Haptic.selection).play(in: view)
            }
            setSidebar(target, flicked: flicked)
        }
    }

    // MARK: Settings and per-window state

    func settingsDidChange() {
        applyAppearance()
        applyDarkPagesSetting()
        let layout = data.tabLayout ?? FixedChoices.defaultTabLayout
        guard layout != duo.tabLayout else { return }
        duo.tabLayout = layout
        view.setNeedsLayout()
    }

    func restoreSidebarStateIfNeeded() {
        guard !duo.didRestoreSidebar, let scene = view.window?.windowScene else { return }
        duo.didRestoreSidebar = true
        if let raw = SceneState.string(forKey: Self.sidebarStateKey, in: scene.session),
           let state = SidebarState(rawValue: raw) {
            duo.sidebarRequest = state
            if state != .hidden { duo.lastShownSidebar = state }
        }
    }

    private func saveSidebarState() {
        guard let scene = view.window?.windowScene else { return }
        SceneState.set(duo.sidebarRequest.rawValue, forKey: Self.sidebarStateKey, in: scene.session)
    }

    private static let sidebarStateKey = "plain.sidebarState"

    #if DEBUG
    /// `-PlainSidebarWalk <seconds>` (Debug builds): after `delay`, walks the tab list through its
    /// motions with pauses, for a screen recording.
    /// `-PlainSidebarToggleAfter <seconds>`: the app presses the sidebar's toggle itself, then again
    /// 6 s later, so a UI test's screenshots run through the motion (XCUITest waits for the app to
    /// settle after its own taps).
    public func debugSidebarToggle(after delay: Double) {
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            // The window is up now: its animations run at the strips' speed too.
            if let speed = Self.debugAnimationSpeed { self?.view.window?.layer.speed = speed }
            _ = self?.toggleSidebar()
            try? await Task.sleep(for: .seconds(6))
            _ = self?.toggleSidebar()
        }
    }

    /// `-PlainMessagesGlyphAfter <seconds>`: the same with the pill's Messages glyph.
    public func debugMessagesGlyph(after delay: Double) {
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            if let speed = Self.debugAnimationSpeed { self?.view.window?.layer.speed = speed }
            self?.pill.onMessages()
            try? await Task.sleep(for: .seconds(6))
            self?.pill.onMessages()
        }
    }

    public func debugSidebarWalk(after delay: Double) {
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            func pause() async { try? await Task.sleep(for: .seconds(1.6)) }
            guard let self else { return }
            // With one tab: the list comes in with the second and leaves with it, twice.
            if session.tabs.otherTabCount(besides: nil) == 1 {
                for _ in 0..<2 {
                    let added = session.tabs.newTab()
                    show(added)
                    added.load(URL(string: "https://example.org")!)
                    tabsDidChange()
                    await pause()
                    await pause()
                    galleryCloseTab(added.id)
                    tabsDidChange()
                    await pause()
                }
                return
            }
            if duo.layout?.showsSidebar == true {
                setSidebar(.expanded, flicked: false)
                await pause()
                setSidebar(.rail, flicked: false)
                await pause()
            }
            let tabs = session.tabs.galleryItems(private: false)
            if tabs.count > 1 {
                sideTabsSelect(tabs[1].id)
                tabsDidChange()
                await pause()
                sideTabsSelect(tabs[0].id)
                tabsDidChange()
                await pause()
            }
            let added = session.tabs.newTab()
            show(added)
            added.load(URL(string: "https://example.org")!)
            await pause()
            await pause()
            galleryCloseTab(added.id)
            tabsDidChange()
            await pause()
            if toggleSidebar() {
                await pause()
                _ = toggleSidebar()
            }
        }
    }

    /// Debug builds (`-PlainOpen`, `-PlainOpenPrivate`, `-PlainSplit`, `-PlainTabLayout`,
    /// `-PlainSidebar`): opens pages once the session is up, optionally in a split, and sets Tab Layout
    /// and the sidebar's state (not saved). More than four pages open one at a time, so every tab has
    /// its title and its site's icon.
    public func debugSetUp(open pages: [URL], privatePages: [URL] = [], split: Bool, tabLayout: String?, sidebar: String?) {
        guard !pages.isEmpty || !privatePages.isEmpty || sidebar != nil || tabLayout != nil else { return }
        Task { [weak self] in
            // After launch's restore, so the pages are not merged into it.
            try? await Task.sleep(for: .seconds(1.5))
            // And after the saved settings, so Tab Layout does not undo the sidebar below.
            for _ in 0..<50 where self?.data.tabLayout == nil {
                try? await Task.sleep(for: .milliseconds(100))
            }
            guard let self else { return }
            if let tabLayout, let layout = TabLayout(rawValue: tabLayout) {
                duo.tabLayout = layout
                view.setNeedsLayout()
            }
            if let sidebar, let state = SidebarState(rawValue: sidebar) {
                duo.sidebarRequest = state
                if state != .hidden { duo.lastShownSidebar = state }
                view.setNeedsLayout()
            }
            if PlaceMark.leavesProbe { Self.traceHelpPlace("setUp ends editing \(isEditingAddress)") }
            endAddressEditing()
            guard !pages.isEmpty || !privatePages.isEmpty else { return }
            let paced = pages.count + privatePages.count > 4
            // The window's fallback takes the first page, and one left untouched goes.
            let fallback = currentTab.flatMap { session.tabs.isFallback($0.id) ? $0 : nil }
            defer { if let fallback { dropEmptyTab(fallback) } }
            for (page, isPrivate) in pages.map({ ($0, false) }) + privatePages.map({ ($0, true) }) {
                let tab = tabForArrivingContent(private: isPrivate)
                tab.load(page)
                guard paced else { continue }
                try? await Task.sleep(for: .milliseconds(400))
                for _ in 0..<50 where tab.isLoading {
                    try? await Task.sleep(for: .milliseconds(100))
                }
            }
            guard split else { return }
            // A window made wide after launch splits once it can.
            for _ in 0..<300 where !canSplit {
                try? await Task.sleep(for: .milliseconds(100))
            }
            if let current = currentTab { openInOtherPane(current, cause: .late(sidePaneUI.ticket(), door: "debug.split")) }
        }
    }

    /// `-PlainPrivate` (Debug builds): an empty private tab once the session is up, or `pages` in
    /// private tabs.
    public func debugOpenPrivate(_ pages: [URL]) {
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            guard let self else { return }
            endAddressEditing()
            let fallback = currentTab.flatMap { session.tabs.isFallback($0.id) ? $0 : nil }
            if pages.isEmpty { show(session.tabs.newTab(isPrivate: true)) }
            for page in pages {
                let tab = session.tabs.newTab(isPrivate: true)
                show(tab)
                tab.load(page)
            }
            if let fallback { dropEmptyTab(fallback) }
        }
    }
    #endif
}
#endif
