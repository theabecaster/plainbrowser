import BrowserCore
import CoreGraphics
import Foundation
import TabGalleryUI

// Plain values, free of UIKit so `swift test` checks every state on macOS.

/// Rects are in the root view's coordinates.
struct DuoLayoutInput: Equatable {
    /// Below the status bar, beside the system's vertical bar, down to the bottom edge (the chrome floats over it).
    var pageArea: CGRect
    /// Both size classes are regular.
    var isRegularWidth: Bool
    var isRegularHeight: Bool
    var tabLayout: TabLayout
    /// As the user left it.
    var requestedSidebar: SidebarState
    /// Two for a split.
    var paneCount: Int
    /// Regular and private.
    var tabCount: Int
    var focusedPane: Int
    /// The fold's region, even when the screen is flat, where its width is zero.
    var division: CGRect?
    /// Partly folded (book pose).
    var isDivisionActive: Bool
    /// `.occlusion` regions: the inner camera.
    var occlusions: [CGRect] = []
    /// Of the floating pill and toast, to test against occlusions.
    var chromeBand: ClosedRange<CGFloat> = 0...0
    /// Of the tab strip under a top bar; nil to use `chromeBand`. The strip sits under the status items, so the camera is not in its way.
    var stripBand: ClosedRange<CGFloat>?
    /// The status items' corner under a top bar (`StatusCorner`). The top bar keeps clear of it itself (`TopChromeGeometry.rowClearance`), so the
    /// occlusion regions inside it cut neither lane.
    var statusCorner: CGRect?
    var sidePaneOpen = false
    /// Where the user left the pane's divider in this window, and whether the pane has the whole width.
    var sidePaneWidth: SidePaneWidth = .narrow
    var sidePaneTakesOver = false

    init(
        pageArea: CGRect, isRegularWidth: Bool, isRegularHeight: Bool, tabLayout: TabLayout = FixedChoices.defaultTabLayout,
        requestedSidebar: SidebarState = .rail, paneCount: Int = 1, tabCount: Int = 2, focusedPane: Int = 0,
        division: CGRect? = nil, isDivisionActive: Bool = false, occlusions: [CGRect] = [],
        chromeBand: ClosedRange<CGFloat> = 0...0, stripBand: ClosedRange<CGFloat>? = nil,
        statusCorner: CGRect? = nil, sidePaneOpen: Bool = false, sidePaneWidth: SidePaneWidth = .narrow,
        sidePaneTakesOver: Bool = false
    ) {
        self.sidePaneWidth = sidePaneWidth
        self.sidePaneTakesOver = sidePaneTakesOver
        self.stripBand = stripBand
        self.statusCorner = statusCorner
        self.sidePaneOpen = sidePaneOpen
        self.pageArea = pageArea
        self.isRegularWidth = isRegularWidth
        self.isRegularHeight = isRegularHeight
        self.tabLayout = tabLayout
        self.requestedSidebar = requestedSidebar
        self.paneCount = paneCount
        self.tabCount = tabCount
        self.focusedPane = focusedPane
        self.division = division
        self.isDivisionActive = isDivisionActive
        self.occlusions = occlusions
        self.chromeBand = chromeBand
    }
}

struct DuoLayout: Equatable {
    /// Regular in both size classes and a page at least `FixedChoices.sideTabsMinimumPageWidth` wide. Elsewhere the app switcher is the only tab list.
    var tabLayoutAvailable: Bool
    /// The setting, or Above where even the sidebar's rail would leave the page too narrow; nil where Tab Layout does not apply.
    var tabLayout: TabLayout?
    /// In effect (Left or Right); it may rest Hidden.
    var showsSidebar: Bool
    var sidebarOnRight: Bool
    /// Elsewhere it is the bottom pill.
    var chromeOnTop: Bool
    /// The tab row under the top bar's controls.
    var showsStrip: Bool
    /// The request, limited by split and fold.
    var sidebar: SidebarState
    /// Rail while a split shows or the screen is partly folded.
    var widestSidebar: SidebarState
    /// The rail's width when Expanded floats over the page.
    var sidebarDockWidth: CGFloat
    /// Docked, Expanded would leave the page under the minimum width.
    var sidebarFloats: Bool
    /// Expanded, the sidebar opens over the top bar's leading end too. True whatever state the sidebar is in now, so the host can raise it before it
    /// widens.
    var expandedSidebarCoversChrome: Bool
    /// It floats under the top bar, over the pages, and hides with the bar.
    var stripHeight: CGFloat
    var splitAvailable: Bool
    /// Where a split can't show, only the focused pane does.
    var splitShown: Bool
    /// One, or two side by side (primary, then secondary).
    var paneFrames: [CGRect]
    /// For the pill, the search field and toasts: the focused pane (all the pages under a top bar), off a floating sidebar, an active fold and the
    /// camera.
    var chromeLane: ClosedRange<CGFloat>
    /// `chromeLane`, cut only by occlusions in the strip's own band.
    var stripLane: ClosedRange<CGFloat>

    var focusedPaneFrame: CGRect

    /// Wherever the top bar is. Elsewhere Reader, Find and History keep their full-screen forms.
    var sidePaneAvailable: Bool
    /// Nil while the pane is closed or can't show. In a split, the second pane's place; partly folded, the half after the fold, so neither the page
    /// nor the pane crosses it.
    var sidePaneColumn: CGRect?
    /// 0 when the pane covers a split's second pane.
    var sidePaneDockWidth: CGFloat
    var sidePaneCoversSecondPane: Bool
    /// Nil where the divider can't be dragged (the pane closed or out of sight, or partly folded, where the fold is the divider).
    var sidePaneDivider: SidePaneDividerGeometry?
    /// The pages keep their frames out of sight, so giving the width back relayouts nothing.
    var sidePaneTakesOver: Bool

    init(_ input: DuoLayoutInput) {
        let area = input.pageArea
        let regular = input.isRegularWidth && input.isRegularHeight
        let rail = SidebarState.rail.width
        let minimumPage = CGFloat(FixedChoices.sideTabsMinimumPageWidth)
        tabLayoutAvailable = regular && area.width >= minimumPage
        let sidebarFits = regular && area.width - rail >= CGFloat(FixedChoices.sidebarRailMinimumPageWidth)
        if !tabLayoutAvailable {
            tabLayout = nil
        } else if input.tabLayout.isSidebar && !sidebarFits {
            tabLayout = .above
        } else {
            tabLayout = input.tabLayout
        }
        chromeOnTop = tabLayoutAvailable
        let listsTabs = input.tabCount > 1
        showsSidebar = (tabLayout?.isSidebar ?? false) && (FixedChoices.sidebarShowsWithOneTab || listsTabs)
        sidebarOnRight = tabLayout == .right
        // The row is part of the bar, so it shows with one tab too.
        showsStrip = tabLayout == .above && input.tabCount > 0 && (FixedChoices.tabRowShowsWithOneTab || listsTabs)
        stripHeight = showsStrip ? CGFloat(FixedChoices.tabStripHeight) : 0

        let vertical = input.division.flatMap { Self.verticalFold($0) }
        let minimumPane = CGFloat(FixedChoices.splitMinimumPaneWidth)
        // The rail counts even while it is not on screen: the split's second page brings it.
        let widthForPanes = area.width - ((tabLayout?.isSidebar ?? false) ? rail : 0)
        splitAvailable = regular && widthForPanes >= 2 * minimumPane
        splitShown = splitAvailable && input.paneCount > 1

        let expandedWidth = SidebarState.expanded.width
        if showsSidebar {
            widestSidebar = splitShown || input.isDivisionActive || (chromeOnTop && input.sidePaneOpen) ? .rail : .expanded
            sidebar = min(input.requestedSidebar, widestSidebar)
            let expandedLeavesRoom = area.width - expandedWidth >= minimumPage
            sidebarFloats = sidebar == .expanded && !expandedLeavesRoom
            sidebarDockWidth = sidebarFloats ? rail : sidebar.width
            // Floating, it takes its width from the bar's lane; where that leaves the bar too little it opens over the bar.
            expandedSidebarCoversChrome = chromeOnTop && !expandedLeavesRoom
                && area.width - expandedWidth < CGFloat(FixedChoices.topBarMinimumLane)
        } else {
            widestSidebar = .hidden
            sidebar = .hidden
            sidebarFloats = false
            sidebarDockWidth = 0
            expandedSidebarCoversChrome = false
        }

        // Only a docked sidebar and the side pane move the pages.
        let allPanes = CGRect(
            x: area.minX + (sidebarOnRight ? 0 : sidebarDockWidth), y: area.minY,
            width: max(0, area.width - sidebarDockWidth), height: area.height
        )
        sidePaneAvailable = chromeOnTop
        sidePaneCoversSecondPane = sidePaneAvailable && input.sidePaneOpen && splitShown
        let span = allPanes.minX...allPanes.maxX
        // Partly folded, the page and the pane each take one side of the fold.
        let minimum = CGFloat(FixedChoices.sidePaneMinimumWidth)
        let foldDivides = input.isDivisionActive && vertical.map {
            $0.minX - allPanes.minX >= minimum && allPanes.maxX - $0.maxX >= minimum
        } == true
        var panes = allPanes
        var divider: SidePaneDividerGeometry?
        if sidePaneAvailable, input.sidePaneOpen, !splitShown {
            var pageEnd: CGFloat
            var column: CGRect
            if foldDivides, let fold = vertical {
                pageEnd = fold.minX
                column = CGRect(x: fold.maxX, y: allPanes.minY, width: allPanes.maxX - fold.maxX, height: allPanes.height)
            } else {
                let geometry = SidePaneDividerGeometry(span: span)
                let width = geometry.rest(for: input.sidePaneWidth).paneWidth
                pageEnd = allPanes.maxX - width
                column = CGRect(x: pageEnd, y: allPanes.minY, width: width, height: allPanes.height)
                divider = geometry
            }
            panes.size.width = max(0, pageEnd - allPanes.minX)
            sidePaneColumn = column
            sidePaneDockWidth = allPanes.maxX - pageEnd
        } else {
            sidePaneColumn = nil
            sidePaneDockWidth = 0
        }
        if splitShown {
            // Flat: on the crease when it leaves both panes their minimum, else halves. Partly folded: one pane each side, as
            // UIArrangementViewController places them.
            var splitX = panes.midX
            var gap: CGFloat = 0
            if let fold = vertical, fold.midX - panes.minX >= minimumPane, panes.maxX - fold.midX >= minimumPane {
                splitX = fold.midX
                if input.isDivisionActive { gap = fold.width }
            }
            let first = CGRect(x: panes.minX, y: panes.minY, width: splitX - gap / 2 - panes.minX, height: panes.height)
            let second = CGRect(x: splitX + gap / 2, y: panes.minY, width: panes.maxX - splitX - gap / 2, height: panes.height)
            paneFrames = [first, second]
            focusedPaneFrame = input.focusedPane == 1 ? second : first
            if sidePaneCoversSecondPane {
                // Its divider rests on the split line only: the split's width is the user's.
                sidePaneColumn = second
                focusedPaneFrame = first
                if !input.isDivisionActive {
                    divider = SidePaneDividerGeometry(span: span, onlyRest: allPanes.maxX - second.minX)
                }
            }
        } else {
            paneFrames = [panes]
            focusedPaneFrame = panes
        }

        sidePaneDivider = divider
        sidePaneTakesOver = divider != nil && input.sidePaneTakesOver
        if sidePaneTakesOver { sidePaneColumn = allPanes }

        // A pane of a split is too narrow for a bar of its own. Partly folded, the bar keeps to the focused pane.
        let spansPanes = chromeOnTop && !(splitShown && input.isDivisionActive) && !sidePaneCoversSecondPane
        var lane = spansPanes ? panes.minX...panes.maxX : focusedPaneFrame.minX...focusedPaneFrame.maxX
        if sidePaneTakesOver { lane = allPanes.minX...allPanes.maxX }
        // The pill stays clear of a floating sidebar, unless that opens over the bar.
        if sidebarFloats, !expandedSidebarCoversChrome {
            let width = expandedWidth
            let covered = sidebarOnRight ? (area.maxX - width)...area.maxX : area.minX...(area.minX + width)
            lane = Self.lane(lane, avoiding: covered)
        }
        // Book pose: the pill and toasts keep off the fold. A flat fold has no width.
        if input.isDivisionActive, let fold = vertical {
            lane = Self.lane(lane, clearing: fold)
        }
        var strip = lane
        let corner = chromeOnTop ? input.statusCorner : nil
        // Only regions within the status zone that meet the corner are the bar's own to clear; anything reaching below it still moves the lanes
        // (`FixedChoices.statusZoneRounding`: the region ends at the safe area's top, 81 or 82 pt).
        let statusZoneBottom = input.pageArea.minY + CGFloat(FixedChoices.statusZoneRounding)
        let occlusions = input.occlusions.filter { region in
            // A region as wide as the pages leaves no side to keep to: an iPad window short of its screen reports the status bar so, over the top bar's
            // row.
            if region.minX <= area.minX + 0.5, region.maxX >= area.maxX - 0.5 { return false }
            guard let corner, region.maxY <= statusZoneBottom else { return true }
            return !region.intersects(corner)
        }
        for region in occlusions where region.minY < input.chromeBand.upperBound
            && region.maxY > input.chromeBand.lowerBound {
            lane = Self.lane(lane, avoiding: region.minX...region.maxX)
        }
        let stripBand = input.stripBand ?? input.chromeBand
        for region in occlusions where region.minY < stripBand.upperBound && region.maxY > stripBand.lowerBound {
            strip = Self.lane(strip, avoiding: region.minX...region.maxX)
        }
        chromeLane = lane
        stripLane = strip
    }

    /// Nil for a horizontal fold (tabletop), where the page keeps spanning the screen.
    static func verticalFold(_ division: CGRect) -> CGRect? {
        division.height > division.width ? division : nil
    }

    /// With `FixedChoices.chromeCreaseClearance` more room on the side that faces the fold. A lane that doesn't reach it is left as it is.
    static func lane(_ lane: ClosedRange<CGFloat>, clearing fold: CGRect) -> ClosedRange<CGFloat> {
        let off = Self.lane(lane, avoiding: fold.minX...fold.maxX)
        let clearance = CGFloat(FixedChoices.chromeCreaseClearance)
        var lower = off.lowerBound
        var upper = off.upperBound
        // Whether the fold cut the lane there or a pane already ended at it.
        if abs(upper - fold.minX) <= 0.5 { upper = max(lower, upper - clearance) }
        if abs(lower - fold.maxX) <= 0.5 { lower = min(upper, lower + clearance) }
        return lower...upper
    }

    /// The larger side left, or `lane` when they don't meet.
    static func lane(_ lane: ClosedRange<CGFloat>, avoiding obstacle: ClosedRange<CGFloat>) -> ClosedRange<CGFloat> {
        guard obstacle.lowerBound < lane.upperBound, obstacle.upperBound > lane.lowerBound else { return lane }
        let leading = lane.lowerBound...max(lane.lowerBound, obstacle.lowerBound)
        let trailing = min(lane.upperBound, obstacle.upperBound)...lane.upperBound
        let leadingWidth = leading.upperBound - leading.lowerBound
        let trailingWidth = trailing.upperBound - trailing.lowerBound
        return leadingWidth >= trailingWidth ? leading : trailing
    }
}
