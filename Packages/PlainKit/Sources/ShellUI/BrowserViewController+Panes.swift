#if canImport(UIKit)
import BrowserCore
import DesignSystem
import os
import PerfSignposts
import TabGalleryUI
import UIKit
import WebEngine
import WebKit

/// The Duo layout: the last layout, the constraints it drives, the sidebar and the running fold.
final class DuoUIState {
    var layout: DuoLayout?
    /// The chrome's lane (pill, search field, toast): the focused pane, off a fold and the camera.
    let chromeLane = UILayoutGuide()
    var laneLeading: NSLayoutConstraint!
    var laneWidth: NSLayoutConstraint!
    /// Beside the sidebar's docked width. The strip floats.
    var panesLeading: NSLayoutConstraint!
    var panesTrailing: NSLayoutConstraint!
    var panesTop: NSLayoutConstraint!
    /// So a pane change attaches or detaches only what moved.
    var slotTabs: [Int: TabID] = [:]
    /// Each split pane's page background, for the gutter's part behind the top bar.
    var pageColorWatches: [Int: (webView: WKWebView, observation: NSKeyValueObservation)] = [:]
    /// How far the pages run past the safe area (`pageSideBleed`), as applied to the panes' edges.
    var pageBleed: (leading: CGFloat, trailing: CGFloat) = (0, 0)
    /// A fold, unfold or rotation is running: page insets wait for its completion.
    var isResizing = false
    var resizeGeneration = 0
    var resizeInterval: OSSignpostIntervalState?
    var sidebar: SideTabsViewController?
    var sideTabs: SideTabs?
    var sidebarWidth: NSLayoutConstraint?
    var sidebarLeading: NSLayoutConstraint?
    var sidebarTrailing: NSLayoutConstraint?
    var strip: TabStripViewController?
    /// As the user left it; the layout limits it (Rail during a split or fold).
    var sidebarRequest: SidebarState = .rail
    /// What the Tabs button brings the sidebar back to after hiding it.
    var lastShownSidebar: SidebarState = .rail
    var isDraggingSidebar = false
    var leavingTabLists: [UIView] = []
    var isChangingTabListPresence = false
    var isSidebarOverChrome = false
    var sidebarScrim: UIView?
    var sidebarDragStart: CGFloat = 0
    /// For the drag's one tick.
    var dragShowsTitles = false
    var sidebarInterval: OSSignpostIntervalState?
    var tabLayout: TabLayout = FixedChoices.defaultTabLayout
    var didRestoreSidebar = false
    let top = TopBarLayout()
    var topGeometry: TopChromeGeometry?
    /// Read before each layout pass (`readStatusCorner`).
    var statusCorner: CGRect?
    /// For the log.
    var statusCornerSource = "none"
    var lastStatusReading: StatusZoneReading?
    /// Page tabs of the shown mode. 1 until the saved tabs are in, so the row does not arrive after the launch.
    var pageTabCount = 1
    var hasCountedTabs = false
    var pageTabCountIsPrivate = false
    /// The lists (a profile's regular tabs by its id, the private tabs by nil) that have shown in this window: such a
    /// list stays with one tab (`FixedChoices.tabListStaysOnceShown`).
    var tabListHeld: Set<UUID?> = []
    /// A profile's id, or nil for the private tabs.
    var pageTabList: UUID??
    /// The store's panes the last layout pass read (`needsPaneLayout`).
    var laidOutPanes: (count: Int, focused: Int)?
    /// Two or more page tabs, or one in a list that has shown.
    var listsTabs: Bool {
        pageTabCount > 1 || (pageTabCount == 1 && pageTabList.map(tabListHeld.contains) == true)
    }

    nonisolated static let logger = Logger(subsystem: Signposts.subsystem, category: "duo")
}

// MARK: - Panes and the Duo layout

extension BrowserViewController {
    func installPanes() {
        for (index, slot) in panes.slots.enumerated() {
            slot.loadViewIfNeeded()
            slot.view.backgroundColor = .clear
            slot.onTouch = { [weak self] onControl in self?.paneTouched(index, onControl: onControl) }
            // In the same pass as the web view's frame: the old frame with the new insets, or the reverse, lays the
            // page out at a width no screen has, and the reader loses their place.
            slot.onContainerResize = { [weak self] in
                guard let self, duo.isResizing else { return }
                applyInsetsDuringResize()
            }
        }
        panes.show([0], primaryWidth: nil)
        panes.dropTarget.destination = { [weak self] id, point in self?.paneDropDestination(for: id, at: point) }
        panes.dropTarget.onDrop = { [weak self] id, pane in self?.dropTab(id, inPane: pane) }
        NotificationCenter.default.addObserver(self, selector: #selector(tabDragDidBegin(_:)), name: TabDrag.didBegin, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(tabDragDidEnd(_:)), name: TabDrag.didEnd, object: nil)
        #if DEBUG
        installPaneProbe()
        installChromeProbe()
        #endif
    }

    /// Shown side by side or not.
    var isSplit: Bool { session.tabs.panes.count > 1 }

    var canSplit: Bool { duo.layout?.splitAvailable ?? false }

    /// Both in a shown split, else the focused one.
    var shownPanes: [Int] {
        let panes = session.tabs.panes
        return canSplit && panes.count > 1 ? Array(panes.indices) : [session.tabs.focusedPane]
    }

    func isShownInOtherPane(_ id: TabID) -> Bool {
        let panes = session.tabs.panes
        let focused = session.tabs.focusedPane
        return shownPanes.contains { $0 != focused && panes.indices.contains($0) && panes[$0] == id }
    }

    // MARK: Layout

    /// Never the device, the screen or the orientation.
    func layoutInput() -> DuoLayoutInput {
        let bounds = view.bounds
        var safe = view.safeAreaInsets
        safe.top = layoutSafeTop
        let pageArea = CGRect(
            x: safe.left, y: safe.top,
            width: max(0, bounds.width - safe.left - safe.right), height: max(0, bounds.height - safe.top)
        )
        let division = view.reservedRegions(kind: .division, options: .includeInactive).first
        var occlusions = view.occlusions
        #if DEBUG
        // The simulator's resizable window reports the outer screen's sensor regions.
        if ProcessInfo.processInfo.arguments.contains("-PlainIgnoreOcclusions") { occlusions = [] }
        if let region = Self.debugStatusRegion { occlusions = [region] }
        let regularWidth = traitCollection.horizontalSizeClass == .regular && !Self.debugNarrowLayout
        #else
        let regularWidth = traitCollection.horizontalSizeClass == .regular
        #endif
        let pillFrame = pill.frame
        let row = makeTopGeometry(stripHeight: 0)
        let stripHeight = CGFloat(FixedChoices.tabStripHeight)
        return DuoLayoutInput(
            pageArea: pageArea,
            isRegularWidth: regularWidth,
            isRegularHeight: traitCollection.verticalSizeClass == .regular,
            tabLayout: duo.tabLayout,
            // Frameless holds the sidebar away without touching what the person chose.
            requestedSidebar: framelessUI.isOn ? .hidden : duo.sidebarRequest,
            paneCount: session.tabs.panes.count,
            tabCount: duo.listsTabs ? max(2, duo.pageTabCount) : duo.pageTabCount,
            focusedPane: session.tabs.focusedPane,
            division: division?.frame,
            isDivisionActive: division?.isActive ?? false,
            occlusions: occlusions.map(onLayoutSide),
            chromeBand: chromeOnTop
                ? row.rowTop...row.rowBottom
                : min(pillFrame.minY, bounds.maxY - ChromeGeometry.pillHeight * 2)...bounds.maxY,
            stripBand: chromeOnTop ? row.stripTop...(row.stripTop + stripHeight) : nil,
            statusCorner: duo.statusCorner.map(onLayoutSide),
            sidePaneOpen: sidePaneUI.isRequested, sidePaneWidth: sidePaneUI.restWidth, sidePaneTakesOver: sidePaneUI.takesOver
        )
    }

    /// Where the layout counts from: its lanes run from the leading edge, the right one in a right-to-left app.
    private func onLayoutSide(_ rect: CGRect) -> CGRect {
        guard view.effectiveUserInterfaceLayoutDirection == .rightToLeft else { return rect }
        return CGRect(x: view.bounds.width - rect.maxX, y: rect.minY, width: rect.width, height: rect.height)
    }

    func layoutInput(sidePaneOpen: Bool) -> DuoLayoutInput {
        var input = layoutInput()
        input.sidePaneOpen = sidePaneOpen
        return input
    }

    /// The store's panes changed since the last layout pass in what the layout reads.
    var needsPaneLayout: Bool {
        duo.laidOutPanes.map { $0.count != session.tabs.panes.count || $0.focused != session.tabs.focusedPane } ?? true
    }

    /// Decides the layout for the current geometry and applies what changed. Called before every layout pass.
    func updateDuoLayout() {
        applyDuoLayout(noteSizes: true)
    }

    /// Before a close slide starts, without moving the sidebar or bar, so the growing page never lags the pane.
    func widenPanesForSidePaneClose() -> Bool {
        guard let layout = duo.layout, layout.sidePaneDockWidth > 0, !layout.sidePaneCoversSecondPane else { return false }
        let bleed = pageSideBleed(chromeOnTop: layout.chromeOnTop)
        let wideTrailing = (layout.sidebarOnRight ? -layout.sidebarDockWidth : 0) + bleed.trailing
        guard duo.panesTrailing.constant != wideTrailing else { return false }
        notePaneSizes()
        UIView.performWithoutAnimation {
            duo.panesTrailing.constant = wideTrailing
            view.layoutIfNeeded()
        }
        return true
    }

    func applyDuoLayout(noteSizes: Bool) {
        guard view.bounds.width > 0 else { return }
        if sidePaneUI.slideLane != nil, view.bounds.size != sidePaneUI.slideBoundsSize {
            settleSidePane()
        }
        restoreSidebarStateIfNeeded()
        restoreSidePaneIfNeeded()
        duo.statusCorner = readStatusCorner()
        let input = layoutInput()
        duo.laidOutPanes = (input.paneCount, input.focusedPane)
        let layout = DuoLayout(input)
        // A fold's regions, the sidebar or a width request moved the column or lane under a running slide.
        if sidePaneUI.slideLane != nil, let start = sidePaneUI.slideStartLayout,
           Self.slideGeometryChanged(from: start, to: layout) {
            settleSidePane()
        }
        let previous = duo.layout
        // Before anything is applied: the pages still have the layout the reader sees.
        if noteSizes { notePaneSizes(layout) }
        applyTopBarPlacement(layout.chromeOnTop ? makeTopGeometry(stripHeight: layout.stripHeight) : nil, layout: layout)
        // A slide that just ended deferred the lane and the page's trailing edge while `duo.layout` already
        // matched the rest: apply both even when `layout == previous`.
        let flushSlide = sidePaneUI.slideDeferredLayout
            && sidePaneUI.slideLane == nil && sidePaneUI.heldPanesTrailing == nil
        if flushSlide {
            sidePaneUI.slideDeferredLayout = false
            if sidePaneUI.divider?.isActive != true {
                duo.laneLeading.constant = layout.chromeLane.lowerBound
                duo.laneWidth.constant = layout.chromeLane.upperBound - layout.chromeLane.lowerBound
                if layout == previous { placeStrip(layout) }
            }
        }
        applySidePaneLayout(layout)
        // The bar's mode may change without the layout changing.
        applyPaneEdges(layout, force: flushSlide && sidePaneUI.divider?.isActive != true)
        let shown = layout.splitShown ? [0, 1] : [session.tabs.focusedPane]
        if layout == previous, sidePaneUI.slideLane == nil, !sidePaneUI.slideDeferredLayout,
           sidePaneUI.divider?.isActive != true {
            setChromeLane(layout.chromeLane)
        }
        guard layout != previous || shown != panes.shown else { return }
        duo.layout = layout
        updateWhichMessagesShows()
        // Messages moves between its full-screen surface and the side pane, after this layout pass.
        if layout.sidePaneAvailable != previous?.sidePaneAvailable {
            DispatchQueue.main.async { [weak self] in self?.messagesFollowLayout() }
        }
        DuoUIState.logger.debug("""
            layout: area \(String(describing: input.pageArea)) fold \(String(describing: input.division)) \
            active \(input.isDivisionActive) occlusions \(String(describing: input.occlusions)) band \(String(describing: input.chromeBand)) split \(layout.splitShown) sidebar \(layout.sidebar.rawValue) \
            panes \(String(describing: layout.paneFrames)) lane \(String(describing: layout.chromeLane))
            """)
        applyPaneEdges(layout, force: true)
        if previous?.chromeOnTop != layout.chromeOnTop { topBarModeDidChange() }
        pill.shortensWarning = layout.chromeOnTop
        if !duo.isChangingTabListPresence { removeLeavingTabLists() }
        applyStripLayout(layout)
        if sidePaneUI.slideLane == nil {
            setChromeLane(layout.chromeLane)
        } else {
            sidePaneUI.slideDeferredLayout = true
        }
        placeStrip(layout)
        applySidebarLayout(layout)

        // Flat, the primary pane's exact width puts the split on the crease. Partly folded, a fixed width across
        // the fold makes the arrangement hide both panes.
        let primaryWidth = layout.splitShown && !input.isDivisionActive ? layout.paneFrames[0].width : nil
        panes.show(shown, primaryWidth: primaryWidth)
        updatePaneLooks()
        session.pool.defaultPaneSize = layout.focusedPaneFrame.size
        // The page may switch between desktop and mobile once it settles. A resize, a divider drag and an opening
        // slide say so themselves.
        if let previous, !duo.isResizing, sidePaneUI.divider?.activeSpan == nil,
           previous.paneFrames.map(\.size) != layout.paneFrames.map(\.size) {
            if sidePaneUI.heldPanesTrailing != nil {
                sidePaneUI.slideOwesPanesDidChange = true
            } else {
                sidePaneUI.slideOwesPanesDidChange = false
                session.pool.panesDidChange()
            }
        }
        if previous?.splitShown != layout.splitShown || previous == nil { syncPanes() }
        // The Tabs button and the swipe up follow whether the sidebar is on screen.
        if let previous, previous.showsSidebar != layout.showsSidebar || previous.sidebarOnRight != layout.sidebarOnRight {
            updateButtons()
        }
        if previous?.sidePaneColumn != nil, layout.sidePaneColumn == nil {
            sidePaneUI.controller?.paneWillHide(underSwitcher: isShowingGallery)
        }
        // Back with the layout (an unfold): the pane's section reads the page that shows now.
        if let previous, !previous.sidePaneAvailable, layout.sidePaneColumn != nil {
            sidePaneUI.controller?.pageDidChange()
        }
        if isShowingGallery, chromeGlass.isHidden { placeSwitcherGround(1) }
    }

    /// Touches only the constants that differ.
    private func setChromeLane(_ lane: ClosedRange<CGFloat>) {
        let width = lane.upperBound - lane.lowerBound
        if duo.laneLeading.constant != lane.lowerBound { duo.laneLeading.constant = lane.lowerBound }
        if duo.laneWidth.constant != width { duo.laneWidth.constant = width }
    }

    /// Worked out again whatever changed while the scene was away (a turn, a fold, the system's snapshots at other
    /// sizes).
    func relayOutOnReturn() {
        guard isViewLoaded, view.window != nil else { return }
        if barModeIsStale { updateBarMode() }
        finishFramelessMotion()
        view.setNeedsLayout()
        view.layoutIfNeeded()
        readFramelessHint()
    }

    private static func slideGeometryChanged(
        from start: (column: CGRect?, lane: ClosedRange<CGFloat>),
        to layout: DuoLayout
    ) -> Bool {
        if abs(start.lane.lowerBound - layout.chromeLane.lowerBound) > 0.5
            || abs(start.lane.upperBound - layout.chromeLane.upperBound) > 0.5 {
            return true
        }
        switch (start.column, layout.sidePaneColumn) {
        case (nil, nil):
            return false
        case let (a?, b?):
            return abs(a.minX - b.minX) > 0.5 || abs(a.minY - b.minY) > 0.5
                || abs(a.width - b.width) > 0.5 || abs(a.height - b.height) > 0.5
        default:
            return true
        }
    }

    /// `force`: the layout changed; otherwise only a change of the bleed is applied.
    private func applyPaneEdges(_ layout: DuoLayout, force: Bool) {
        let bleed = pageSideBleed(chromeOnTop: layout.chromeOnTop)
        guard force || bleed != duo.pageBleed else { return }
        duo.pageBleed = bleed
        duo.panesLeading.constant = (layout.sidebarOnRight ? 0 : layout.sidebarDockWidth) - bleed.leading
        if let held = sidePaneUI.heldPanesTrailing {
            duo.panesTrailing.constant = held
            sidePaneUI.slideDeferredLayout = true
        } else {
            duo.panesTrailing.constant = (layout.sidebarOnRight ? -layout.sidebarDockWidth : 0) - layout.sidePaneDockWidth
                + bleed.trailing
        }
    }

    /// Before any web view has another size, so the pool reads where each reader is from the layout they still see.
    /// Called with the layout about to be applied, and with none when the safe area changed: a fold changes that
    /// first, which alone makes the page wider.
    func notePaneSizes(_ next: DuoLayout? = nil) {
        // A window resize and a divider drag say so themselves.
        guard let previous = duo.layout, view.bounds.width > 0, !duo.isResizing, sidePaneUI.divider?.activeSpan == nil
        else { return }
        let layout = next ?? DuoLayout(layoutInput())
        let barMoves = previous.chromeOnTop != layout.chromeOnTop
        guard barMoves || previous.paneFrames.map(\.size) != layout.paneFrames.map(\.size) else { return }
        let sizes = { (frames: [CGRect]) in frames.map { "\(Int($0.width))x\(Int($0.height))" }.joined(separator: ",") }
        let cause = next == nil ? "safe area" : "layout"
        DuoUIState.logger.notice("""
            panes \(sizes(previous.paneFrames), privacy: .public) to \(sizes(layout.paneFrames), privacy: .public) \
            (\(cause, privacy: .public)\(barMoves ? ", top bar \(layout.chromeOnTop ? "comes" : "goes")" : "", privacy: .public))
            """)
        session.pool.panesMayChange()
    }

    /// Only while a split shows.
    func updatePaneLooks() {
        let split = duo.layout?.splitShown ?? false
        // With the side pane over the second pane, one page shows.
        let looksSplit = split && !(duo.layout?.sidePaneCoversSecondPane ?? false)
        let focused = session.tabs.focusedPane
        for (index, slot) in panes.slots.enumerated() {
            slot.setSplit(looksSplit, focused: index == focused, gutterOnLeading: index == 1, gutterOnTrailing: index == 0)
        }
        let panes = session.tabs.panes
        session.tabs.excludedFromNeighbours = split
            ? Set(panes.indices.filter { $0 != focused }.compactMap { panes[$0] })
            : []
        watchPaneBackgrounds(looksSplit: looksSplit)
        updateSplitGutterTop()
    }

    /// One observation per pane, only while the split look shows.
    private func watchPaneBackgrounds(looksSplit: Bool) {
        for (index, slot) in panes.slots.enumerated() {
            let webView = looksSplit ? duo.slotTabs[index].flatMap { session.tabs.existingTab($0) }
                .flatMap { session.pool.webView(for: $0) } : nil
            if duo.pageColorWatches[index]?.webView === webView { continue }
            duo.pageColorWatches[index]?.observation.invalidate()
            duo.pageColorWatches[index] = nil
            guard let webView else {
                slot.setPageBackground(nil)
                continue
            }
            slot.setPageBackground(webView.underPageBackgroundColor)
            let observation = webView.observe(\.underPageBackgroundColor) { [weak slot] webView, _ in
                Task { @MainActor in slot?.setPageBackground(webView.underPageBackgroundColor) }
            }
            duo.pageColorWatches[index] = (webView, observation)
        }
    }

    /// Attaches the other pane's tab when the split shows, detaches it when it doesn't. The focused pane is
    /// `show(_:)`'s.
    func syncPanes() {
        let panes = session.tabs.panes
        let focused = session.tabs.focusedPane
        let shown = shownPanes

        for index in panes.indices where index != focused {
            let wanted = shown.contains(index) ? panes[index] : nil
            guard duo.slotTabs[index] != wanted else { continue }
            if let old = duo.slotTabs[index], old != currentTab?.id, !isShownInOtherPane(old),
               let tab = session.tabs.existingTab(old) {
                session.pool.detach(tab)
            }
            duo.slotTabs[index] = nil
            guard let wanted else { continue }
            let tab = session.tabs.tab(wanted)
            session.pool.attach(tab, to: self.panes.slots[index].container)
            if let scrollView = session.pool.scrollView(for: tab) {
                // Only for `keepPageTopUnderBar`.
                scrollView.delegate = self
                scrollView.hideChromeEdgeEffects()
            }
            record(wanted, inSlot: index)
            applyOtherPaneInsets(to: tab)
        }
        for index in duo.slotTabs.keys where index >= panes.count {
            if let old = duo.slotTabs[index], old != currentTab?.id, !isShownInOtherPane(old),
               let tab = session.tabs.existingTab(old) {
                session.pool.detach(tab)
            }
            duo.slotTabs[index] = nil
        }
        placePaneStartPictures()
        updatePaneLooks()
    }

    /// A picture of the start screen: the live one is the focused pane's.
    private func placePaneStartPictures() {
        let panes = session.tabs.panes
        let focused = session.tabs.focusedPane
        let shown = shownPanes
        for index in self.panes.slots.indices {
            let container = self.panes.slots[index].container
            let old = container.subviews.first { $0.accessibilityIdentifier == "paneStartPicture" }
            let wanted = index != focused && shown.contains(index) && panes.indices.contains(index)
                ? panes[index].flatMap { session.tabs.isEmpty($0) ? $0 : nil } : nil
            if let old, let wanted, old.accessibilityLabel == wanted.uuidString, old.bounds.size == container.bounds.size { continue }
            old?.removeFromSuperview()
            guard let wanted else { continue }
            let picture = tabPicture(for: wanted, size: container.bounds.size)
            picture.accessibilityIdentifier = "paneStartPicture"
            picture.accessibilityLabel = wanted.uuidString
            picture.isAccessibilityElement = false
            picture.isUserInteractionEnabled = false
            picture.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            container.addSubview(picture)
        }
    }

    /// A tab it displaced there, on screen nowhere else, is detached, so the pool's tiers can reclaim it.
    func record(_ id: TabID, inSlot slot: Int) {
        defer { placeCardFaces() }
        if let displaced = duo.slotTabs[slot], displaced != id, displaced != currentTab?.id,
           !isShownInOtherPane(displaced), let tab = session.tabs.existingTab(displaced) {
            session.pool.detach(tab)
        }
        for (index, tab) in duo.slotTabs where tab == id && index != slot { duo.slotTabs[index] = nil }
        duo.slotTabs[slot] = id
        if !duo.pageColorWatches.isEmpty || duo.layout?.splitShown == true { updatePaneLooks() }
    }

    func forgetAttachment(of id: TabID) {
        for (index, tab) in duo.slotTabs where tab == id { duo.slotTabs[index] = nil }
    }

    /// Called from the layout pass that resized a pane's container during a fold or rotation.
    func applyInsetsDuringResize() {
        updatePageInsets(duringResize: true)
        for index in shownPanes where index != session.tabs.focusedPane {
            if let id = session.tabs.panes[index], let tab = session.tabs.existingTab(id) {
                applyOtherPaneInsets(to: tab, duringResize: true)
            }
        }
    }

    /// The other pane keeps the expanded bar's inset, so switching focus never relayouts either page. Under a top bar
    /// it follows the bar's insets instead.
    func applyOtherPaneInsets(to tab: Tab, duringResize: Bool = false) {
        guard view.bounds.height > 0, duringResize || !duo.isResizing else { return }
        if let top = duo.topGeometry {
            applyTopBarInsets(top, to: tab)
            return
        }
        setPageTopStart(0, for: session.pool.scrollView(for: tab))
        let bottom = panes.view.frame.maxY
        let geometry = ChromeGeometry(
            viewHeight: view.bounds.height, safeBottom: view.safeAreaInsets.bottom,
            hasButtonBar: !usesVerticalBar && !usesSingleRow
        )
        let expanded = geometry.expandedInset(pageBottom: bottom)
        let hidden = geometry.hiddenInset(pageBottom: bottom)
        let top = pageStatusInset
        session.pool.setInsets(
            for: tab,
            obscured: UIEdgeInsets(top: top, left: 0, bottom: expanded, right: 0),
            minimumViewport: UIEdgeInsets(top: top, left: 0, bottom: hidden, right: 0),
            maximumViewport: UIEdgeInsets(top: top, left: 0, bottom: expanded, right: 0)
        )
        session.pool.scrollView(for: tab)?.followObscuredBottom(expanded)
    }

    // MARK: Focus

    /// A touch on an empty pane's paper opens the search field; one on its own controls is theirs.
    func paneTouched(_ index: Int, onControl: Bool = false) {
        guard !isShowingGallery, presentedViewController == nil, shownPanes.contains(index) else { return }
        collapseFloatingSidebar()
        if index != session.tabs.focusedPane { focusPane(index) }
        guard !onControl, session.tabs.panes.indices.contains(index), !isEditingAddress else { return }
        let paneTab = session.tabs.panes[index]
        if paneTab.map({ session.tabs.store.emptyHalfTabIDs.contains($0) && session.tabs.isEmpty($0) }) ?? true {
            beginAddressEditing()
        }
    }

    /// - Parameter keepingPostViewer: the layout moved the focus, not a person: a post open beside the chat stays.
    func focusPane(_ index: Int, keepingPostViewer: Bool = false) {
        guard session.tabs.panes.indices.contains(index), index != session.tabs.focusedPane else { return }
        if isEditingAddress { endAddressEditing() }
        let outgoing = currentTab
        session.tabs.focusPane(index)
        if let id = session.tabs.panes[index] {
            show(session.tabs.tab(id), keepingPostViewer: keepingPostViewer)
        } else {
            clearPage()
        }
        focusDidChange()
        // The pane it leaves may have the pill's or the hidden bar's inset.
        if let outgoing, outgoing !== currentTab, isShownInOtherPane(outgoing.id) { applyOtherPaneInsets(to: outgoing) }
    }

    /// The bar comes back expanded for the new page.
    func focusDidChange() {
        let focused = session.tabs.focusedPane
        Signposts.signposter.emitEvent(Signposts.paneFocus, "\(focused)")
        updatePaneLooks()
        reloadTabLists()
        view.setNeedsLayout()
        Motion.animate(Motion.even(Motion.urlFocusSpring), changes: { self.view.layoutIfNeeded() })
        expandChrome(animated: true)
        session.pool.defaultPaneSize = webContainer.bounds.size
    }

    func reconcilePanes(focusBefore: Int) {
        updateDuoLayout()
        view.layoutIfNeeded()
        if let id = session.tabs.selectedID {
            let tab = session.tabs.tab(id)
            if tab !== currentTab {
                show(tab)
            } else if duo.slotTabs[session.tabs.focusedPane] != id {
                // The web view changes parent, no reload.
                session.pool.attach(tab, to: webContainer)
                record(id, inSlot: session.tabs.focusedPane)
                updatePageState()
                updatePageInsets()
            }
        } else if currentTab != nil {
            clearPage()
        }
        syncPanes()
        if session.tabs.focusedPane != focusBefore { focusDidChange() }
        updateButtons()
        tabsDidChange()
    }

    // MARK: Split

    func openInOtherPane(_ tab: Tab, cause: PaneCause) {
        guard canSplit else { return }
        // A split shows one mode: a tab of the other kind takes the focused pane instead.
        guard tab.isPrivate == showsPrivateMode else { return show(tab) }
        // Opening never moves the window to another profile, and a split pairs one profile's tabs.
        guard !session.tabs.isOfOtherProfile(tab) else {
            Signposts.signposter.emitEvent(Signposts.profileKept)
            return Haptic.nothingThere.play(in: view)
        }
        givePageItsRoom(for: .otherPane, cause: cause)
        let signposter = Signposts.signposter
        let interval = signposter.beginInterval(Signposts.splitOpen, id: signposter.makeSignpostID(), "tab")
        defer { signposter.endInterval(Signposts.splitOpen, interval) }
        let focusBefore = session.tabs.focusedPane
        if isSplit {
            session.tabs.show(tab.id, inPane: 1 - focusBefore)
        } else {
            session.tabs.split(showing: tab.id)
        }
        reconcilePanes(focusBefore: focusBefore)
    }

    /// The tab is attached before it loads, so desktop or mobile is chosen from the pane it lands in.
    func openInOtherPane(_ url: URL, opener: Tab, cause: PaneCause) {
        guard canSplit else { return }
        givePageItsRoom(for: .otherPane, cause: cause)
        let signposter = Signposts.signposter
        let interval = signposter.beginInterval(Signposts.splitOpen, id: signposter.makeSignpostID(), "link")
        defer { signposter.endInterval(Signposts.splitOpen, interval) }
        let focusBefore = session.tabs.focusedPane
        let new = session.tabs.newTab(opener: opener, inBackground: true)
        if isSplit {
            session.tabs.show(new.id, inPane: 1 - focusBefore)
        } else {
            session.tabs.split(showing: new.id)
        }
        reconcilePanes(focusBefore: focusBefore)
        new.load(url)
    }

    /// The tab stays open. The other page fills the window.
    func closeFocusedPane() {
        guard isSplit else { return }
        let signposter = Signposts.signposter
        let interval = signposter.beginInterval(Signposts.splitClose, id: signposter.makeSignpostID())
        defer { signposter.endInterval(Signposts.splitClose, interval) }
        Haptic.close.play(in: view)
        let collapse = beginPaneCollapse()
        let focusBefore = session.tabs.focusedPane
        session.tabs.closePane(focusBefore)
        reconcilePanes(focusBefore: focusBefore)
        updatePageInsets()
        collapse?()
    }

    func swapPanes() {
        guard isSplit else { return }
        Signposts.signposter.emitEvent(Signposts.splitSwap)
        let focusBefore = session.tabs.focusedPane
        session.tabs.swapPanes()
        // Both pages change slots: both are attached again.
        duo.slotTabs = [:]
        reconcilePanes(focusBefore: focusBefore)
        if let current = currentTab, duo.slotTabs[session.tabs.focusedPane] != current.id {
            session.pool.attach(current, to: webContainer)
            record(current.id, inSlot: session.tabs.focusedPane)
            updatePageState()
        }
        syncPanes()
        updatePageInsets()
        pagesChangedParents()
    }

    /// A move between two slots of the same size leaves WebKit's accessibility frames where the pages were. Once the
    /// move has laid out, each page tells its place again (`WebViewPool.webViewDidMove`).
    private func pagesChangedParents() {
        let tabs = shownPanes.compactMap { index -> Tab? in
            guard session.tabs.panes.indices.contains(index), let id = session.tabs.panes[index] else { return nil }
            return session.tabs.existingTab(id)
        }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            for tab in tabs { session.pool.webViewDidMove(tab) }
        }
    }

    // MARK: A tab dropped on the pages

    @objc func tabDragDidBegin(_ note: Notification) {
        // In another window the drag is a link, and the pages keep WebKit's own drops.
        guard let id = note.userInfo?[TabDrag.tabKey] as? TabID, let drag = note.userInfo?[TabDrag.dragKey] as? UUID,
              isTabInThisWindow(id) else { return }
        panes.dropTarget.arm(for: drag)
    }

    @objc func tabDragDidEnd(_ note: Notification) {
        guard let drag = note.userInfo?[TabDrag.dragKey] as? UUID else { return }
        panes.dropTarget.disarm(for: drag)
    }

    /// One dictionary read: it runs on every move of a drag.
    private func isTabInThisWindow(_ id: TabID) -> Bool {
        session.tabs.store.windowID(of: id) == session.tabs.windowID
    }

    /// The pane under the finger in a split, else the second pane the drop opens (`point` in the panes' view). Nil
    /// where a drop does nothing.
    func paneDropDestination(for id: TabID, at point: CGPoint) -> (pane: Int, frame: CGRect)? {
        guard canSplit, !isShowingGallery, presentedViewController == nil, !isEditingAddress, !sidePaneUI.isRequested,
              let entry = session.tabs.entry(id), entry.isPrivate == showsPrivateMode, isTabInThisWindow(id),
              entry.isPrivate || entry.profileID == session.tabs.activeProfile else { return nil }
        let frames: [CGRect]
        if isSplit {
            guard let layout = duo.layout, layout.splitShown else { return nil }
            frames = layout.paneFrames
        } else {
            var input = layoutInput()
            input.paneCount = 2
            let layout = DuoLayout(input)
            guard layout.splitShown else { return nil }
            frames = layout.paneFrames
        }
        guard frames.count == 2 else { return nil }
        let top = duo.topGeometry?.expandedInset ?? pageStatusInset
        let local = frames.map { frame -> CGRect in
            var frame = panes.view.convert(frame, from: view)
            let bottom = panes.view.bounds.maxY
            frame.origin.y = top
            frame.size.height = max(0, bottom - top)
            return frame
        }
        let pane = isSplit ? (point.x < local[1].minX ? 0 : 1) : 1
        if isSplit, session.tabs.panes.indices.contains(pane), session.tabs.panes[pane] == id { return nil }
        return (pane, local[pane])
    }

    func dropTab(_ id: TabID, inPane pane: Int) {
        guard paneDropDestination(for: id, at: CGPoint(x: pane == 0 ? 0 : panes.view.bounds.maxX, y: 0))?.pane == pane else { return }
        Haptic.drop.play(in: panes.view)
        guard isSplit else { return openInOtherPane(session.tabs.tab(id), cause: .user) }
        if session.tabs.panes.contains(id) { return swapPanes() }
        let signposter = Signposts.signposter
        let interval = signposter.beginInterval(Signposts.splitOpen, id: signposter.makeSignpostID(), "drop")
        defer { signposter.endInterval(Signposts.splitOpen, interval) }
        let focusBefore = session.tabs.focusedPane
        session.tabs.show(id, inPane: pane)
        reconcilePanes(focusBefore: focusBefore)
    }

    func paneMenuItems(for tab: Tab?, rules: ControlRules) -> [UIMenuElement] {
        if rules.paneItems {
            let swap = UIAction(title: String(localized: "Swap Panes"), image: UIImage(systemName: "arrow.left.arrow.right")) { [weak self] _ in
                self?.swapPanes()
            }
            swap.accessibilityIdentifier = "menu.swapPanes"
            let close = UIAction(title: String(localized: "Close Pane"), image: UIImage(systemName: "rectangle.portrait.badge.xmark")) { [weak self] _ in
                self?.closeFocusedPane()
            }
            close.accessibilityIdentifier = "menu.closePane"
            return [swap, close]
        }
        guard rules.openInOtherPane, let tab else { return [] }
        let open = UIAction(title: String(localized: "Open in Other Pane"), image: UIImage(systemName: "rectangle.split.2x1")) { [weak self, weak tab] _ in
            guard let self, let tab else { return }
            openInOtherPane(tab, cause: .user)
        }
        open.accessibilityIdentifier = "menu.otherPane"
        return [open]
    }

    // MARK: Fold, unfold, rotation

    /// The window is about to change size (fold, unfold, rotation). Each web view gets its final frame once, in one
    /// layout pass inside the transition; the page insets wait for the completion. No snapshot cover: WebKit scales
    /// its tiles, then reflows.
    func windowWillResize(to size: CGSize, with coordinator: any UIViewControllerTransitionCoordinator) {
        let generation = beginWindowResize(to: size)
        // UIKit may never call the completion (a size change in the background, a transition cut short), and
        // `isResizing` must not outlive the resize. The extra second keeps a slow frame from ending it early.
        let end = Motion.ensured(within: coordinator.transitionDuration + 1) { [weak self] in
            self?.endWindowResize(generation: generation)
        }
        let scheduled = coordinator.animate(alongsideTransition: { [weak self] _ in
            guard let self else { return }
            DuoUIState.logger.notice("fold layout pass \(Int(self.view.bounds.width))x\(Int(self.view.bounds.height))")
            updateDuoLayout()
            view.layoutIfNeeded()
        }, completion: { _ in end() })
        if !scheduled { end() }
    }

    @discardableResult
    func beginWindowResize(to size: CGSize) -> Int {
        let signposter = Signposts.signposter
        if let interval = duo.resizeInterval { signposter.endInterval(Signposts.foldTransition, interval, "replaced") }
        duo.resizeInterval = signposter.beginInterval(
            Signposts.foldTransition, id: signposter.makeSignpostID(), "\(Int(size.width))x\(Int(size.height))"
        )
        DuoUIState.logger.notice(
            "viewWillTransition to \(Int(size.width))x\(Int(size.height)) from \(Int(self.view.bounds.width))x\(Int(self.view.bounds.height))"
        )
        setTurnAnchors()
        duo.isResizing = true
        duo.resizeGeneration += 1
        // Queued presses are kept: they resume from `endWindowResize(generation:)`.
        tabsUI.swipe.cancelSlide(resume: false)
        cancelFramelessPush()
        endFramelessTip()
        // The window's width rides the transition, mapped to the new bounds.
        sidePaneUI.divider?.cancel()
        session.pool.panesWillChange()
        return duo.resizeGeneration
    }

    func endWindowResize(generation: Int) {
        guard duo.isResizing, generation == duo.resizeGeneration else { return }
        duo.isResizing = false
        updateDuoLayout()
        syncPanes()
        updatePageInsets()
        for index in shownPanes where index != session.tabs.focusedPane {
            if let id = session.tabs.panes[index], let tab = session.tabs.existingTab(id) { applyOtherPaneInsets(to: tab) }
        }
        if let interval = duo.resizeInterval {
            Signposts.signposter.endInterval(Signposts.foldTransition, interval)
            duo.resizeInterval = nil
        }
        noteVerticalBarColumn()
        framelessWindowResized()
        keepTurnAnchors()
        session.pool.panesDidChange()
        tabsUI.swipe.resumeQueuedSteps()
        showWaitingMicrophone()
    }
}

#if DEBUG
// MARK: - The panes as a UI test reads them (`-PlainPaneProbe`)

/// What no screenshot can show. Debug builds, on request only.
final class PaneProbe: UIView {
    var read: (@MainActor () -> String)?

    override var accessibilityValue: String? {
        get { read?() }
        set {}
    }
}

extension BrowserViewController {
    /// `-PlainPaneProbe`: the value of `duo.paneProbe` lists, per shown pane ("0*" is the focused one), the page's
    /// obscured insets, where its top rests, its edge effects and the web view's frame in the window.
    func installPaneProbe() {
        guard ProcessInfo.processInfo.arguments.contains("-PlainPaneProbe") else { return }
        let probe = PaneProbe(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
        probe.isAccessibilityElement = true
        probe.accessibilityIdentifier = "duo.paneProbe"
        probe.isUserInteractionEnabled = false
        probe.read = { [weak self] in self?.paneProbeValue() ?? "" }
        view.addSubview(probe)
    }

    private func paneProbeValue() -> String {
        let panes = session.tabs.panes
        let focused = session.tabs.focusedPane
        let drops = "drops:trace=" + self.panes.dropTarget.trace.joined(separator: ">")
        let wanted = DuoLayout(layoutInput()).chromeLane
        let safe = "safe:left=\(Int(view.safeAreaInsets.left.rounded())),right=\(Int(view.safeAreaInsets.right.rounded()))"
        let bar = "bar:"
            // As laid out and as the layout has them now (`DuoReturnLayoutTests`).
            + "width=\(Int(view.bounds.width.rounded()))"
            + ",edge=\(traitCollection.verticalBarEdge == .unspecified ? "none" : String(describing: traitCollection.verticalBarEdge))"
            + ",vbar=\(usesVerticalBar),glassBar=\(buttonBar.superview != nil)"
            + ",lane=\(Int(duo.laneLeading.constant.rounded()))+\(Int(duo.laneWidth.constant.rounded()))"
            + ",wants=\(Int(wanted.lowerBound.rounded()))+\(Int((wanted.upperBound - wanted.lowerBound).rounded()))"
            + ",pill=\(Int(pill.frame.minX.rounded()))...\(Int(pill.frame.maxX.rounded()))"
            + ",resizing=\(duo.isResizing),slide=\(sidePaneUI.slideLane != nil)"
            + ",collapse=\(collapseProgress),rest=\(chromeRestProgress),snapping=\(isChromeSnapping)"
            + ",editing=\(isEditingAddress),mayHide=\(currentRules().chromeMayHide),frameless=\(framelessUI.phase),paper=\(framelessUI.showsMotion)"
        return (shownPanes.map { index -> String in
            let name = "\(index)\(index == focused ? "*" : "")"
            guard panes.indices.contains(index), let id = panes[index], let tab = session.tabs.existingTab(id),
                  let webView = session.pool.webView(for: tab) else { return "\(name):empty" }
            let obscured = webView.obscuredContentInsets
            let scrollView = webView.scrollView
            let frame = webView.convert(webView.bounds, to: view)
            return "\(name):top=\(Int(obscured.top.rounded())),bottom=\(Int(obscured.bottom.rounded()))"
                + ",left=\(Int(obscured.left.rounded())),right=\(Int(obscured.right.rounded()))"
                + ",start=\(Int(scrollView.adjustedContentInset.top.rounded()))"
                + ",y=\(Int((scrollView.contentOffset.y * 10).rounded()))"
                + ",topEdge=\(scrollView.topEdgeEffect.isHidden ? "hidden" : "shown")"
                + ",bottomEdge=\(scrollView.bottomEdgeEffect.isHidden ? "hidden" : "shown")"
                + ",x=\(Int(frame.minX.rounded())),width=\(Int(frame.width.rounded()))"
                + ",contentWidth=\(Int(scrollView.contentSize.width.rounded()))"
                + ",switching=\(session.pool.isSwitchingContentMode(tab))"
                + ",page=\(webView.url?.lastPathComponent ?? "none")"
        } + [drops, safe, bar]).joined(separator: ";")
    }
}
#endif
#endif
