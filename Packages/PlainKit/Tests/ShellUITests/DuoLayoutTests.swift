import BrowserCore
import CoreGraphics
@testable import ShellUI
import TabGalleryUI
import Testing

/// Every Duo state from docs/plan.md, section 6, on the layout model. Geometry is the real Duo's:
/// outer 466x678 portrait with the system's vertical bar (about 84 pt) on the trailing edge, inner
/// 951x669 landscape with the crease at the center. On the inner screen Plain turns the vertical
/// bar off and shows a top bar, as Safari does, so the page area is the full width under the
/// status bar.
@MainActor
struct DuoLayoutTests {
    static let bar: CGFloat = 84
    static let statusBar: CGFloat = 24
    static let rail = SidebarState.rail.width
    /// Inner landscape: the full width under the status bar.
    static let innerLandscape = CGRect(x: 0, y: statusBar, width: 951, height: 669 - statusBar)
    /// Inner portrait.
    static let innerPortrait = CGRect(x: 0, y: statusBar, width: 669, height: 951 - statusBar)
    /// Inner landscape with the vertical bar left on (as before the top bar): 867 pt of page.
    static let besideBar = CGRect(x: 0, y: 0, width: 951 - bar, height: 669)
    /// The crease of the inner screen as the simulator reports it (`.includeInactive`), the same
    /// rect flat (inactive) and partly folded (active).
    static let flatFold = CGRect(x: 455.5, y: 0, width: 40, height: 669)
    static let bookFold = flatFold

    func inner(
        layout: TabLayout = .above, sidebar: SidebarState = .rail, panes: Int = 1, tabs: Int = 3, focused: Int = 0,
        fold: CGRect? = flatFold, active: Bool = false, area: CGRect = innerLandscape
    ) -> DuoLayout {
        DuoLayout(DuoLayoutInput(
            pageArea: area, isRegularWidth: true, isRegularHeight: true, tabLayout: layout,
            requestedSidebar: sidebar, paneCount: panes, tabCount: tabs, focusedPane: focused, division: fold,
            isDivisionActive: active
        ))
    }

    @Test func outerScreenShowsOnePaneAndNoSideTabs() {
        let outer = DuoLayout(DuoLayoutInput(
            pageArea: CGRect(x: 0, y: 24, width: 466 - Self.bar, height: 654), isRegularWidth: false, isRegularHeight: true,
            tabLayout: .left, paneCount: 2, focusedPane: 1
        ))
        #expect(!outer.tabLayoutAvailable)
        #expect(!outer.chromeOnTop, "the outer screen keeps the bottom pill and the vertical bar")
        #expect(outer.tabLayout == nil, "the app switcher is the only tab list")
        #expect(!outer.showsStrip)
        #expect(!outer.showsSidebar)
        #expect(!outer.splitAvailable)
        #expect(!outer.splitShown)
        #expect(outer.paneFrames.count == 1)
        #expect(outer.chromeLane == 0...(466 - Self.bar))
    }

    @Test func innerScreenHasATopBarInBothOrientations() {
        #expect(inner().chromeOnTop)
        #expect(inner(area: Self.innerPortrait).chromeOnTop)
        // The page keeps the full width and height: the bar and the strip float over it.
        let above = inner(layout: .above)
        #expect(above.paneFrames == [Self.innerLandscape])
    }

    @Test func innerPortraitKeepsTheSidebarAsARail() {
        // 669 pt wide: the rail leaves a 617 pt page, so Left and Right stay what they are in
        // landscape (the owner: "in portrait the sidebar disappears"). Two panes would be 334 pt
        // each, so no split.
        for (setting, onRight) in [(TabLayout.left, false), (.right, true)] {
            let portrait = inner(layout: setting, panes: 2, area: Self.innerPortrait)
            #expect(portrait.tabLayoutAvailable)
            #expect(portrait.tabLayout == setting)
            #expect(portrait.showsSidebar && !portrait.showsStrip)
            #expect(portrait.sidebarOnRight == onRight)
            #expect(portrait.sidebar == .rail)
            #expect(portrait.sidebarDockWidth == Self.rail)
            #expect(portrait.paneFrames == [CGRect(
                x: onRight ? 0 : Self.rail, y: Self.statusBar, width: 669 - Self.rail, height: 951 - Self.statusBar
            )])
            #expect(portrait.paneFrames[0].width >= CGFloat(FixedChoices.sidebarRailMinimumPageWidth))
            #expect(!portrait.splitAvailable)
        }
        let above = inner(layout: .above, panes: 2, area: Self.innerPortrait)
        #expect(above.tabLayout == .above)
        #expect(above.showsStrip && !above.showsSidebar)
        #expect(above.paneFrames.count == 1)
    }

    @Test func portraitExpandedOpensOverThePageAndTheBar() {
        // 669 - 260 = 409 pt: no page fits beside Expanded and no bar either, so it floats over
        // both; the page keeps the rail's width and the bar its lane.
        for (setting, onRight) in [(TabLayout.left, false), (.right, true)] {
            let rail = inner(layout: setting, sidebar: .rail, area: Self.innerPortrait)
            #expect(rail.widestSidebar == .expanded)
            #expect(!rail.sidebarFloats)
            #expect(rail.expandedSidebarCoversChrome, "known before it widens, so the host can raise it first")
            let expanded = inner(layout: setting, sidebar: .expanded, area: Self.innerPortrait)
            #expect(expanded.sidebar == .expanded)
            #expect(expanded.sidebarFloats)
            #expect(expanded.expandedSidebarCoversChrome)
            #expect(expanded.sidebarDockWidth == Self.rail)
            #expect(expanded.paneFrames == rail.paneFrames, "the page never resizes for the drawer")
            #expect(expanded.chromeLane == rail.chromeLane, "the bar keeps its lane under the drawer")
            #expect(expanded.chromeLane == (onRight ? 0...(669 - Self.rail) : Self.rail...669))
        }
        // Landscape docks Expanded: nothing is covered.
        #expect(!inner(layout: .left, sidebar: .expanded).expandedSidebarCoversChrome)
        #expect(!inner(layout: .above, area: Self.innerPortrait).expandedSidebarCoversChrome)
    }

    @Test func aWindowTooNarrowForTheRailShowsTheStrip() {
        // 640 pt: Tab Layout applies, but the rail would leave 588 pt.
        let narrow = inner(layout: .left, area: CGRect(x: 0, y: 24, width: 640, height: 900))
        #expect(narrow.tabLayoutAvailable)
        #expect(narrow.tabLayout == .above)
        #expect(narrow.showsStrip && !narrow.showsSidebar)
    }

    /// D7 A (owner, 2026-11-30): the tab row is part of the bar, so it shows with one tab too,
    /// and nothing under the bar moves when the second tab opens.
    @Test func theTabRowShowsWithOneTab() {
        let one = inner(layout: .above, tabs: 1)
        #expect(one.tabLayout == .above)
        #expect(one.showsStrip == FixedChoices.tabRowShowsWithOneTab)
        let two = inner(layout: .above, tabs: 2)
        #expect(two.showsStrip)
        #expect(two.stripHeight == CGFloat(FixedChoices.tabStripHeight))
        if FixedChoices.tabRowShowsWithOneTab {
            #expect(one.stripHeight == two.stripHeight)
            #expect(one.paneFrames == two.paneFrames && one.stripLane == two.stripLane)
        }
    }

    /// With no tabs the row has nothing to list and leaves no empty band (owner, 2026-12-22).
    @Test func theTabRowGoesWithTheLastTab() {
        let none = inner(layout: .above, tabs: 0)
        #expect(none.chromeOnTop && !none.showsStrip)
        #expect(none.stripHeight == 0)
    }

    /// The sidebar holds New Tab and the tab controls the skinny bar gave up (owner, 2026-12-01),
    /// so it shows from the first tab and nothing moves when the second opens
    /// (`FixedChoices.sidebarShowsWithOneTab`).
    @Test func theSidebarShowsFromTheFirstTab() {
        for side in [TabLayout.left, .right] {
            for area in [Self.innerLandscape, Self.innerPortrait] {
                let one = inner(layout: side, sidebar: .rail, tabs: 1, area: area)
                let two = inner(layout: side, sidebar: .rail, tabs: 2, area: area)
                #expect(one.tabLayout == side)
                #expect(one.showsSidebar == FixedChoices.sidebarShowsWithOneTab)
                #expect(two.showsSidebar)
                if FixedChoices.sidebarShowsWithOneTab {
                    #expect(one.paneFrames == two.paneFrames, "the second tab moves nothing")
                    #expect(one.chromeLane == two.chromeLane)
                }
                #expect(two.paneFrames[0].width == area.width - SidebarState.rail.width)
                // Hidden by its toggle: the page has the whole width.
                let hidden = inner(layout: side, sidebar: .hidden, tabs: 1, area: area)
                #expect(hidden.showsSidebar == FixedChoices.sidebarShowsWithOneTab)
                #expect(hidden.sidebar == .hidden && hidden.sidebarDockWidth == 0)
                #expect(hidden.paneFrames == [area])
            }
        }
    }

    @Test func aSplitCountsTheRailTheSecondTabBrings() {
        // Wide enough for two panes alone, not beside the rail: with one tab the rail is not on
        // screen, but the split's second page would bring it, so the split is not offered.
        let width = 2 * CGFloat(FixedChoices.splitMinimumPaneWidth) + Self.rail - 10
        let area = CGRect(x: 0, y: 24, width: width, height: 900)
        let one = inner(layout: .left, tabs: 1, area: area)
        #expect(one.showsSidebar == FixedChoices.sidebarShowsWithOneTab)
        #expect(!one.splitAvailable)
        #expect(one.splitAvailable == inner(layout: .left, tabs: 2, area: area).splitAvailable)
        #expect(inner(layout: .above, tabs: 1, area: area).splitAvailable)
    }

    @Test func compactHeightIsNeverWideEnough() {
        // A Pro Max in landscape: regular width, compact height.
        let phone = DuoLayout(DuoLayoutInput(
            pageArea: CGRect(x: 59, y: 0, width: 838, height: 440), isRegularWidth: true, isRegularHeight: false,
            tabLayout: .left, paneCount: 2
        ))
        #expect(!phone.tabLayoutAvailable)
        #expect(!phone.chromeOnTop)
        #expect(!phone.splitShown)
    }

    @Test func innerLandscapeSplitsOnTheCrease() {
        let split = inner(panes: 2, focused: 1)
        #expect(split.splitShown)
        #expect(split.paneFrames.count == 2)
        #expect(split.paneFrames[0].maxX == 475.5)
        #expect(split.paneFrames[1].minX == 475.5)
        #expect(split.paneFrames[1].maxX == Self.innerLandscape.maxX)
        // The top bar spans both panes and acts on the focused one.
        #expect(split.chromeLane == Self.innerLandscape.minX...Self.innerLandscape.maxX)
    }

    @Test func bookPosePutsOnePaneEachSideOfTheFold() {
        let book = inner(panes: 2, focused: 0, fold: Self.bookFold, active: true)
        #expect(book.paneFrames[0].maxX == Self.bookFold.minX)
        #expect(book.paneFrames[1].minX == Self.bookFold.maxX)
        // Partly folded, the bar keeps to the focused pane, off the fold, with the crease's extra
        // room on the side that faces it.
        let clearance = CGFloat(FixedChoices.chromeCreaseClearance)
        #expect(book.chromeLane == 0...(Self.bookFold.minX - clearance))
        let other = inner(panes: 2, focused: 1, fold: Self.bookFold, active: true)
        #expect(other.chromeLane == (Self.bookFold.maxX + clearance)...Self.innerLandscape.maxX)
    }

    @Test func splitFallsBackToHalvesWhenTheCreaseLeavesAPaneTooNarrow() {
        let off = CGRect(x: 820, y: 0, width: 0, height: 669)
        let split = inner(panes: 2, fold: off)
        #expect(split.paneFrames[0].width == split.paneFrames[1].width)
    }

    @Test func leftRailDocksAndExpandedDocksBesideAFullWidthPage() {
        let rail = inner(layout: .left, sidebar: .rail)
        #expect(rail.tabLayoutAvailable)
        #expect(!rail.sidebarOnRight)
        #expect(rail.showsSidebar)
        #expect(rail.sidebar == .rail)
        #expect(rail.sidebarDockWidth == Self.rail)
        #expect(rail.paneFrames[0].minX == Self.rail)
        #expect(rail.paneFrames[0].width >= 640)
        // The top bar sits over the pages, beside the sidebar.
        #expect(rail.chromeLane == Self.rail...Self.innerLandscape.maxX)

        // 951 - 260 = 691 pt of page: Expanded docks.
        let expanded = inner(layout: .left, sidebar: .expanded)
        #expect(expanded.sidebar == .expanded)
        #expect(!expanded.sidebarFloats)
        #expect(expanded.sidebarDockWidth == 260)
    }

    @Test func expandedFloatsWhereThePageWouldBeTooNarrow() {
        // 867 - 260 = 607 pt of page: Expanded floats over it, the page keeps the rail's width.
        let expanded = inner(layout: .left, sidebar: .expanded, area: Self.besideBar)
        #expect(expanded.sidebarFloats)
        #expect(expanded.sidebarDockWidth == Self.rail)
        #expect(expanded.chromeLane == 260...Self.besideBar.maxX, "the bar stays clear of the floating sidebar")

        let right = inner(layout: .right, sidebar: .expanded, area: Self.besideBar)
        #expect(right.sidebarFloats)
        #expect(right.chromeLane == Self.besideBar.minX...(Self.besideBar.maxX - 260))
    }

    @Test func splitAndFoldForceTheRail() {
        let split = inner(layout: .left, sidebar: .expanded, panes: 2)
        #expect(split.sidebar == .rail)
        #expect(split.widestSidebar == .rail)
        #expect(split.splitShown)
        #expect(split.paneFrames.allSatisfy { $0.width >= CGFloat(FixedChoices.splitMinimumPaneWidth) })

        let book = inner(layout: .left, sidebar: .expanded, fold: Self.bookFold, active: true)
        #expect(book.sidebar == .rail)

        let hidden = inner(layout: .left, sidebar: .hidden, panes: 2)
        #expect(hidden.sidebar == .hidden)
        #expect(hidden.sidebarDockWidth == 0)
    }

    @Test func aboveFloatsTheStripOverThePages() {
        let above = inner(layout: .above, sidebar: .expanded, panes: 2)
        #expect(above.showsStrip)
        #expect(!above.showsSidebar)
        #expect(above.sidebarDockWidth == 0)
        #expect(above.stripHeight == CGFloat(FixedChoices.tabStripHeight))
        #expect(above.paneFrames.allSatisfy { $0.minY == Self.innerLandscape.minY }, "the strip floats, the pages keep their height")
        #expect(above.paneFrames[0].maxX == 475.5, "the split stays on the crease")
    }

    @Test func rightDocksTheSidebarOnTheTrailingSide() {
        let rail = inner(layout: .right, sidebar: .rail)
        #expect(rail.sidebarOnRight)
        #expect(rail.paneFrames[0].minX == Self.innerLandscape.minX)
        #expect(rail.paneFrames[0].maxX == Self.innerLandscape.maxX - Self.rail)
        #expect(rail.chromeLane == Self.innerLandscape.minX...(Self.innerLandscape.maxX - Self.rail))
    }

    @Test func bookPoseMovesTheBarOffTheFold() {
        let book = inner(fold: Self.bookFold, active: true)
        #expect(book.chromeLane.upperBound <= Self.bookFold.minX || book.chromeLane.lowerBound >= Self.bookFold.maxX)
        // Flat, the crease is only a position and the bar spans the page.
        let flat = inner()
        #expect(flat.chromeLane == Self.innerLandscape.minX...Self.innerLandscape.maxX)
    }

    @Test func tabletopFoldNeedsNoLayout() {
        let tabletop = CGRect(x: 0, y: 470, width: 669, height: 30)
        let layout = DuoLayout(DuoLayoutInput(
            pageArea: Self.innerPortrait, isRegularWidth: true, isRegularHeight: true,
            division: tabletop, isDivisionActive: true
        ))
        #expect(layout.chromeLane == 0...669)
    }

    @Test func barAvoidsTheCameraOnlyWhereItSits() {
        let camera = CGRect(x: 400, y: 30, width: 60, height: 30)
        var input = DuoLayoutInput(
            pageArea: Self.innerLandscape, isRegularWidth: true, isRegularHeight: true, tabLayout: .above, occlusions: [camera],
            chromeBand: 24...70
        )
        #expect(DuoLayout(input).chromeLane == 460...Self.innerLandscape.maxX)
        input.chromeBand = 600...669
        #expect(DuoLayout(input).chromeLane == Self.innerLandscape.minX...Self.innerLandscape.maxX)
    }

    /// Shifted off the crease, the pill's end facing it keeps a wider margin than a phone-width
    /// lane's: the lane ends `chromeCreaseClearance` short of the fold on that side only, and its
    /// outer end stays at the screen's edge.
    @Test func bookPoseGivesTheCreaseSideAWiderMargin() {
        let clearance = CGFloat(FixedChoices.chromeCreaseClearance)
        #expect(clearance > 0)
        let book = inner(fold: Self.bookFold, active: true)
        let lane = book.chromeLane
        if lane.upperBound <= Self.bookFold.minX {
            #expect(lane.upperBound == Self.bookFold.minX - clearance)
            #expect(lane.lowerBound == Self.innerLandscape.minX)
        } else {
            #expect(lane.lowerBound == Self.bookFold.maxX + clearance)
            #expect(lane.upperBound == Self.innerLandscape.maxX)
        }
        // A lane the fold doesn't cut keeps its ends.
        #expect(DuoLayout.lane(0...300, clearing: Self.bookFold) == 0...300)
        #expect(DuoLayout.lane(0...951, clearing: Self.bookFold) == 0...(Self.bookFold.minX - clearance))
        #expect(DuoLayout.lane(500...951, clearing: Self.bookFold) == 500...951)
        #expect(DuoLayout.lane(400...951, clearing: Self.bookFold) == (Self.bookFold.maxX + clearance)...951)
        // Flat, nothing changes.
        #expect(inner().chromeLane == Self.innerLandscape.minX...Self.innerLandscape.maxX)
    }

    @Test func laneAvoidanceKeepsTheLargerSide() {
        #expect(DuoLayout.lane(0...100, avoiding: 40...50) == 50...100)
        #expect(DuoLayout.lane(0...100, avoiding: 60...70) == 0...60)
        #expect(DuoLayout.lane(0...100, avoiding: 200...210) == 0...100)
    }
}

/// The top bar's geometry from the root view's width, safe area and status corner. The device's
/// numbers come from the owner's screenshot of the Duo's inner screen (landscape, 951x669 pt): an
/// 81 pt top safe area with the clock and battery only in the top-trailing corner (x 828–928,
/// y 24–69). The simulator's status bar spans the width (24 pt). Decision: docs/decisions.md,
/// "Duo inner screen: the bar in the status row".
@MainActor
struct TopChromeGeometryTests {
    static let landscape = CGSize(width: 951, height: 669)
    static let portrait = CGSize(width: 669, height: 951)
    static let strip = CGFloat(FixedChoices.tabStripHeight)
    /// The collapsed band with the status items hidden (Safari's 45 pt).
    static let slim = CGFloat(FixedChoices.topBandCollapsedWithoutStatus)
    /// The device's status items, as measured.
    static let deviceCluster = CGRect(x: 828, y: 24, width: 100, height: 45)

    static func device(strip: CGFloat = 0) -> TopChromeGeometry {
        TopChromeGeometry(width: 951, safeTop: 81, corner: deviceCluster, stripHeight: strip)
    }

    static func simulator(strip: CGFloat = 0) -> TopChromeGeometry {
        TopChromeGeometry(width: 951, safeTop: 24, corner: nil, stripHeight: strip)
    }

    // MARK: Finding the corner

    @Test func cornerAdaptedGuideFindsATrailingCorner() throws {
        // The horizontal guide is shorter than the safe area and reaches in from the trailing edge.
        let corner = try #require(StatusCorner.rect(
            width: 951, safeTop: 81, safeLeft: 0, safeRight: 0, adaptedTop: 0, adaptedLeft: 0, adaptedRight: 135
        ))
        #expect(corner == CGRect(x: 816, y: 0, width: 135, height: 81))
        // Inset on both sides, the side it grew on more holds the corner.
        let both = try #require(StatusCorner.rect(
            width: 951, safeTop: 81, safeLeft: 10, safeRight: 10, adaptedTop: 20, adaptedLeft: 12, adaptedRight: 140
        ))
        #expect(both.minX == 811 && both.maxX == 941 && both.minY == 20 && both.maxY == 81)
    }

    @Test func cornerAdaptedGuideFindsALeadingCorner() throws {
        let corner = try #require(StatusCorner.rect(
            width: 669, safeTop: 70, safeLeft: 0, safeRight: 0, adaptedTop: 10, adaptedLeft: 120, adaptedRight: 0
        ))
        #expect(corner == CGRect(x: 0, y: 10, width: 120, height: 60))
    }

    @Test func cameraInTheSafeAreaGivesTheCornerWhenTheGuideDoesNot() throws {
        // The Duo's inner camera as UIKit reports it (simulator, landscape and portrait): the
        // device's battery ring wraps it, its safe area's top (81) clears it.
        let camera = CGRect(x: 884.67, y: 29.33, width: 37, height: 37)
        let corner = try #require(StatusCorner.rect(aroundOcclusions: [camera], width: 951, safeTop: 81))
        #expect(abs(corner.midY - camera.midY) < 0.001, "the row centers on the camera's row")
        #expect(corner.maxX == 951)
        #expect(abs(corner.minX - (camera.minX - CGFloat(FixedChoices.statusItemsReach))) < 0.001)
        let bar = TopChromeGeometry(width: 951, safeTop: 81, corner: corner, stripHeight: 0)
        // Row 25.8–69.8 around the camera's 47.8; it ends 8 pt before the clock's reach (819.7),
        // 12 pt left of the device's clock (831.7). Page at 73.8 pt.
        #expect(abs(bar.rowTop - 25.83) < 0.01)
        #expect(abs(bar.expandedInset - 73.83) < 0.01)
        #expect(951 - bar.rowClearance.trailing < 828)
        let portrait = try #require(StatusCorner.rect(
            aroundOcclusions: [CGRect(x: 266, y: 0, width: 200, height: 82), CGRect(x: 602.67, y: 29.33, width: 37, height: 37)],
            width: 669, safeTop: 82
        ))
        #expect(portrait.maxX == 669 && abs(portrait.midY - 47.83) < 0.01)
    }

    @Test func occlusionsElsewhereGiveNoCorner() {
        // Below the safe area's top (the simulator's landscape window: 20 pt) the system has not
        // made room for it: the row stays under the status bar, and the lane avoids it when active.
        #expect(StatusCorner.rect(aroundOcclusions: [CGRect(x: 884.67, y: 29.33, width: 37, height: 37)], width: 951, safeTop: 20) == nil)
        // A region across the middle (the outer screen's island) is not a corner.
        #expect(StatusCorner.rect(aroundOcclusions: [CGRect(x: 266, y: 0, width: 200, height: 82)], width: 669, safeTop: 82) == nil)
        #expect(StatusCorner.rect(aroundOcclusions: [], width: 951, safeTop: 81) == nil)
    }

    @Test func fullWidthStatusBarHasNoCorner() {
        // The guide equals the safe area: a phone, the simulator, a wide window.
        #expect(StatusCorner.rect(
            width: 951, safeTop: 24, safeLeft: 0, safeRight: 0, adaptedTop: 24, adaptedLeft: 0, adaptedRight: 0
        ) == nil)
        // Shorter but no wider at either side: still no corner to keep clear of.
        #expect(StatusCorner.rect(
            width: 951, safeTop: 81, safeLeft: 0, safeRight: 0, adaptedTop: 24, adaptedLeft: 0, adaptedRight: 0
        ) == nil)
        // Rounding is not a corner.
        #expect(StatusCorner.rect(
            width: 951, safeTop: 24.3, safeLeft: 0, safeRight: 0, adaptedTop: 24, adaptedLeft: 0, adaptedRight: 0.3
        ) == nil)
        // A corner as wide as the view is a band.
        #expect(TopChromeGeometry(width: 951, safeTop: 81, corner: CGRect(x: 0, y: 0, width: 951, height: 81), stripHeight: 0)
            .isInStatusZone == false)
    }

    // MARK: The device: the row on the status row

    @Test func deviceRowSitsOnTheStatusRowClearOfTheCorner() {
        let bar = Self.device()
        #expect(bar.isInStatusZone)
        // Centered on the clock and battery: 46.5 - 22.
        #expect(bar.rowTop == 24.5)
        #expect(bar.rowBottom == 68.5)
        #expect(abs((bar.rowTop + bar.rowBottom) / 2 - Self.deviceCluster.midY) < 0.001)
        // The trailing capsule stops 8 pt before the status items.
        #expect(bar.rowClearance.leading == 0)
        #expect(bar.rowClearance.trailing == 951 - 828 + TopChromeGeometry.cornerGap)
        #expect(951 - bar.rowClearance.trailing == 820)
    }

    @Test func devicePageStartsUnderTheBand() {
        let bar = Self.device()
        // Was 132 pt (81 pt band + 51 pt row), then 72.5 with the page under the controls.
        // Safari: 132 pt at rest with its strip, 45 pt collapsed (its status bar hidden).
        #expect(bar.expandedInset == 73)
        #expect(bar.expandedInset <= 84)
        // The strip starts under the status items (69), not beside them.
        let strip = Self.device(strip: Self.strip)
        #expect(strip.stripTop == 79, "10 pt under the items")
        #expect(strip.expandedInset == 79 + Self.strip + 4)
        for bar in [bar, strip] {
            #expect(bar.obscuredInset < bar.maximumViewportInset, "WebKit wants the largest viewport inset strictly larger")
        }
        // 10.9% of the screen at rest, 17.5% with the strip, 10.9% while reading.
        #expect(bar.chromeShare(of: Self.landscape, collapsed: false) < 0.11)
        #expect(strip.chromeShare(of: Self.landscape, collapsed: false) < 0.18)
        #expect(strip.chromeShare(of: Self.landscape, collapsed: true) < 0.11)
    }

    @Test func pageTopBoundaryIsTheCollapsedBandInEveryState() {
        // Owner, on the device: "now the top of pages goes under the text field … I like that
        // Safari leaves the URL text field there in a smaller version, with just the shrunken
        // base URL, and that sets a boundary there." The page's obscured top is the collapsed
        // glass band's bottom (the status row's, + 4), in every state, with or without the strip:
        // a fixed header rests under the band, a collapse or a reveal changes nothing in the page
        // (no jump), and whatever WebKit paints above such a header is behind the band's glass.
        let portrait = TopChromeGeometry(
            width: 669, safeTop: 81, corner: CGRect(x: 546, y: 24, width: 100, height: 45), stripHeight: 0
        )
        for bar in [Self.device(), Self.device(strip: Self.strip), portrait] {
            // The status items fade out with the collapse (owner, 2026-12-01), so the slim band
            // is Safari's 45 pt; with them showing it was the status row's, 69 + 4.
            #expect(bar.obscuredInset == Self.slim)
            #expect(bar.statusRowBandBottom == 73, "the status items' bottom (69) + 4")
            #expect(bar.obscuredInset == bar.collapsedBandBottom)
            #expect(bar.expandedInset == bar.expandedBandBottom)
            #expect(bar.expandedInset >= bar.obscuredInset)
            #expect(bar.bandTranslation(progress: 1) == bar.collapsedBandBottom - bar.expandedBandBottom)
            #expect(bar.bandTranslation(progress: 2) == bar.bandTranslation(progress: 1), "the band never goes")
        }
        // Without the strip the band's bottom rises from the status row's (73) to the slim
        // band's on the collapse's own progress, one motion.
        #expect(Self.device().bandTranslation(progress: 1) == Self.slim - 73)
        #expect(Self.device().bandTranslation(progress: 0.5) == (Self.slim - 73) / 2)
        // With the strip it rises 44 pt more: from under the strip (10 pt under the status items,
        // then the strip, then 4).
        #expect(Self.device(strip: Self.strip).bandTranslation(progress: 1) == -(Self.strip + 10) + Self.slim - 73)
        // Under a full-width status bar the band is the host's row under it.
        let simulator = Self.simulator()
        #expect(simulator.obscuredInset == simulator.safeTop + CGFloat(FixedChoices.topBandHostRow))
        #expect(simulator.obscuredInset < simulator.expandedInset)
        // There the row reaches below the collapsed band: the strip going mid-page (the bar
        // expanded) takes away only the strip's part, so the row stays on glass.
        let simulatorStrip = Self.simulator(strip: Self.strip)
        let midPage = simulatorStrip.expandedBandBottom + simulatorStrip.bandTranslation(reading: 0, strip: 1)
        #expect(midPage >= simulatorStrip.rowBottom)
        #expect(simulatorStrip.bandTranslation(reading: 1, strip: 1) == simulatorStrip.bandTranslation(progress: 1))
        #expect(simulatorStrip.expandedBandBottom + simulatorStrip.bandTranslation(progress: 1) == simulatorStrip.collapsedBandBottom)
    }

    @Test func deviceCollapseShrinksTheAddressIntoTheHostOnTheStatusRow() {
        let bar = Self.device(strip: Self.strip)
        let collapsed = bar.pillTransform(progress: 1)
        // The host rises into the slim band the hidden status items leave.
        #expect(collapsed.translationY == bar.hostCenterY - (bar.rowTop + TopChromeGeometry.rowHeight / 2))
        #expect(collapsed.scale == TopChromeGeometry.compactScale)
        #expect(bar.hostCenterY == Self.slim - TopChromeGeometry.gap - CGFloat(FixedChoices.topBandHostRow) / 2)
        #expect(bar.hostCenterY < bar.collapsedBandBottom, "the host is inside the band")
        // Past the pill nothing changes: under a top bar the chrome never hides.
        #expect(bar.pillTransform(progress: 2) == collapsed)
        #expect(bar.stripTranslation(progress: 1) < 0)
        // The buttons ride with the pill: the pill's center moves exactly as the pill does, a
        // button beside it keeps its gap to the pill's shrinking edge, and all are gone with it.
        let offset = CGPoint(x: -120, y: 4)
        for p in [CGFloat(0.1), 0.25, 0.4] {
            let move = bar.pillTransform(progress: p)
            let t = bar.buttonsTransform(progress: p, pillOffset: offset)
            let center = offset.applying(t)
            #expect(abs(center.x - offset.x) < 0.0001 && abs(center.y - (offset.y + move.translationY)) < 0.0001)
            let edge = CGPoint(x: offset.x + 200, y: offset.y).applying(t)
            #expect(abs(edge.x - (offset.x + 200 * move.scale)) < 0.0001)
        }
        #expect(TopChromeGeometry.buttonsAlpha(progress: 0) == 1 && TopChromeGeometry.buttonsAlpha(progress: TopChromeGeometry.handoffEnd) == 0)
        // The pill fades off a host already whole under it, gone by 40% as before.
        #expect(TopChromeGeometry.pillAlpha(progress: 0) == 1 && TopChromeGeometry.pillAlpha(progress: 0.4) == 0)
        #expect(TopChromeGeometry.hostAlpha(progress: 0) == 0 && TopChromeGeometry.hostAlpha(progress: 0.2) == 1)
        // A short fade at the end: the fading glass hides the host under it.
        #expect(TopChromeGeometry.pillAlpha(progress: 0.39) == 1)
        #expect(abs(TopChromeGeometry.pillAlpha(progress: 0.395) - 0.5) < 0.01)
        // One pill shrinking: the host's capsule starts at the pill's size and ends at its own,
        // the text at the pill's text size, and the two crossfade at the same place.
        let pill = CGSize(width: 560, height: 44)
        let host = CGSize(width: 150, height: 29)
        #expect(TopChromeGeometry.hostShellSize(progress: 0, pill: pill, host: host) == pill)
        #expect(TopChromeGeometry.hostShellSize(progress: 1, pill: pill, host: host) == host)
        // Until the pill is gone the capsule is exactly the pill's shell: the swap changes no shape.
        for step in 0...40 {
            let p = CGFloat(step) / 100
            let shell = TopChromeGeometry.hostShellSize(progress: p, pill: pill, host: host)
            let s = bar.pillTransform(progress: p).scale
            #expect(abs(shell.width - pill.width * s) < 0.0001 && abs(shell.height - pill.height * s) < 0.0001)
        }
        // With a host font rounded off the pill's times the scale, the text still has the pill's size.
        let ratio: CGFloat = 17 / 13.5
        #expect(abs(TopChromeGeometry.hostScale(progress: 0.4, textRatio: ratio) * 13.5 - 17 * bar.pillTransform(progress: 0.4).scale) < 0.0001)
        for step in 0...10 {
            let p = CGFloat(step) / 10
            let pillTextScale = bar.pillTransform(progress: p).scale
            #expect(abs(TopChromeGeometry.hostScale(progress: p) * TopChromeGeometry.compactScale - pillTextScale) < 0.0001)
        }
        #expect(TopChromeGeometry.hostScale(progress: 1) == 1)
        // The pill starts to fade only once the host under it is whole: the address is all there
        // at every step of the collapse and of the way back.
        for step in 0...40 {
            let p = CGFloat(step) / 100
            if TopChromeGeometry.pillAlpha(progress: p) < 1 { #expect(TopChromeGeometry.hostAlpha(progress: p) == 1, "at \(p)") }
        }
    }

    @Test func stripShowsOnlyWhileThePageTopIsInView() {
        // Mid-page a fixed header rests at the slim band's bottom (73): the strip (79–113) would
        // cover it, so it follows the page's top in and out (design review, round 1).
        let bar = Self.device(strip: Self.strip)
        #expect(bar.stripReveal(offset: -bar.expandedInset) == 1, "at the page's top")
        #expect(bar.stripReveal(offset: -bar.stripRevealFloor) == 0, "scrolled the strip's height")
        #expect(bar.stripReveal(offset: 900) == 0, "mid-page")
        #expect(abs(bar.stripReveal(offset: -(bar.stripRevealFloor + bar.expandedInset) / 2) - 0.5) < 0.0001)
        // Measured from the scroll view's own rest: a page whose inset is not the bar's yet (a
        // fold, the strip coming) at its rest allows all of it.
        #expect(bar.stripReveal(offset: -bar.stripRevealFloor, rest: -bar.stripRevealFloor) == 1, "at its own rest")
        #expect(bar.stripReveal(offset: 0, rest: -bar.stripRevealFloor) == 0, "the strip's height past it")
        // Latched (the field collapsed mid-page), the band's bottom follows the page's top 1:1
        // over that travel as the bar comes back.
        var tuck = StripTuck()
        _ = tuck.update(collapse: 1, reveal: 0)
        #expect(tuck.isLatched)
        let offset: CGFloat = -100
        let q = tuck.update(collapse: 0, reveal: bar.stripReveal(offset: offset))
        #expect(abs(bar.expandedBandBottom + bar.bandTranslation(reading: 0, strip: q) - (-offset)) < 0.0001)
        // Expanded mid-page, it stays tucked; at the page's top it is out and unlatched.
        #expect(tuck.update(collapse: 0, reveal: 0) == 1)
        #expect(tuck.update(collapse: 0, reveal: 1) == 0 && !tuck.isLatched)
        // Without a strip there is nothing to reveal.
        #expect(Self.device().stripReveal(offset: 900) == 1)
    }

    @Test func bandShowsTheBaseDomain() {
        #expect(TopBandHost.baseDomain("www.apple.com") == "apple.com")
        #expect(TopBandHost.baseDomain("WWW.Apple.com.") == "apple.com")
        #expect(TopBandHost.baseDomain("apple.com") == "apple.com")
        // The site, never the hosting service or a guessed registrable domain.
        #expect(TopBandHost.baseDomain("alice.github.io") == "alice.github.io")
        #expect(TopBandHost.baseDomain("developer.apple.com") == "developer.apple.com")
        #expect(TopBandHost.baseDomain("news.bbc.co.uk") == "news.bbc.co.uk")
        #expect(TopBandHost.baseDomain("127.0.0.1") == "127.0.0.1")
        #expect(TopBandHost.baseDomain("localhost") == "localhost")
        #expect(TopBandHost.baseDomain("www.") == "www")
    }

    @Test func stripNeverRisesOverTheStatusCorner() {
        // The strip spans under the corner (72.5 > 69): on its way out it rises only to the
        // corner's bottom, at every step of the collapse.
        let bar = Self.device(strip: Self.strip)
        for step in 0...20 {
            let progress = CGFloat(step) / 10
            #expect(bar.stripVisibleTop(reading: progress, strip: progress) >= Self.deviceCluster.maxY)
        }
        // A guide corner down to the safe area (0–81): the strip starts under it (85), keeps the
        // row's gap from it and so does not rise.
        let corner = CGRect(x: 816, y: 0, width: 135, height: 81)
        let beside = TopChromeGeometry(width: 951, safeTop: 81, corner: corner, stripHeight: Self.strip)
        #expect(beside.stripTop == 85)
        #expect(beside.stripVisibleTop(reading: 1, strip: 1) >= corner.maxY)
        #expect(beside.stripVisibleFraction(reading: 1, strip: 1) == 0, "all of it under the line")
    }

    @Test func cornerFromTheScreensTopStillBeatsSafari() throws {
        // If the guide's corner runs from the top edge to the safe area (0–81), the row centers on
        // that band (18.5–62.5), and the page never starts above the corner's bottom at rest: 81 pt.
        let corner = try #require(StatusCorner.rect(
            width: 951, safeTop: 81, safeLeft: 0, safeRight: 0, adaptedTop: 0, adaptedLeft: 0, adaptedRight: 135
        ))
        let bar = TopChromeGeometry(width: 951, safeTop: 81, corner: corner, stripHeight: 0)
        #expect(bar.rowTop == 18.5)
        #expect(bar.statusRowBandBottom == 85, "the band reaches under the corner")
        #expect(bar.obscuredInset == Self.slim, "collapsed, the status items are gone")
        #expect(bar.expandedInset == 85)
        #expect(951 - bar.rowClearance.trailing == 816 - TopChromeGeometry.cornerGap)
        // The strip starts under that corner (85), never beside it, and so spans the lane: a strip
        // cut short where the status items begin read as broken on the device.
        let strip = TopChromeGeometry(width: 951, safeTop: 81, corner: corner, stripHeight: Self.strip)
        #expect(strip.stripTop == 85)
        #expect(strip.stripFrame(lane: 0...951).maxX == 951 - TopChromeGeometry.edgeMargin)
        #expect(strip.expandedInset == 85 + Self.strip + 4)
    }

    @Test func rowNeverStartsAboveTheCorner() {
        // A short corner (a status bar's height): the row may run below it, never above.
        let bar = TopChromeGeometry(width: 951, safeTop: 30, corner: CGRect(x: 850, y: 6, width: 101, height: 24), stripHeight: 0)
        #expect(bar.rowTop == 6)
        #expect(bar.expandedInset == 54)
    }

    // MARK: The simulator and phones: under a full-width status bar

    @Test func fullWidthStatusBarKeepsTheRowUnderIt() {
        let bar = Self.simulator()
        #expect(!bar.isInStatusZone)
        #expect(bar.rowTop == 26)
        // 2 above the row, 44 row, 4 under, from the top edge (the page runs under the status bar).
        #expect(bar.expandedInset == 74)
        #expect(bar.rowClearance.leading == 0 && bar.rowClearance.trailing == 0)
        let strip = Self.simulator(strip: Self.strip)
        #expect(strip.stripTop == 74)
        #expect(strip.expandedInset == 74 + Self.strip + 4)
    }

    @Test func fullWidthStatusBarTucksTheHostUnderIt() {
        let bar = Self.simulator(strip: Self.strip)
        let collapsed = bar.pillTransform(progress: 1)
        let center = bar.rowTop + TopChromeGeometry.rowHeight / 2 + collapsed.translationY
        #expect(center == bar.hostCenterY)
        #expect(bar.hostCenterY == 24 + CGFloat(FixedChoices.topBandHostRow) / 2, "in the host's row under the status bar")
        // The page's boundary is the slim band under the status bar in every state.
        #expect(bar.obscuredInset == 54)
        #expect(bar.obscuredInset < bar.expandedInset)
        #expect(bar.bandTranslation(progress: 1) == 54 - bar.expandedInset)
    }

    @Test func portraitUsesTheSameRules() {
        // A tall status bar across the width (the simulator's portrait window, ~80 pt).
        let band = TopChromeGeometry(width: 669, safeTop: 80, corner: nil, stripHeight: 0)
        #expect(band.expandedInset == 130)
        // A corner there: on its row, clear of it.
        let corner = TopChromeGeometry(width: 669, safeTop: 81, corner: CGRect(x: 546, y: 24, width: 100, height: 45), stripHeight: 0)
        #expect(corner.rowTop == 24.5 && corner.expandedInset == 73)
        #expect(669 - corner.rowClearance.trailing == 538)
        #expect(corner.chromeShare(of: Self.portrait, collapsed: false) < 0.08)
    }

    /// Owner, 2026-12-02 (Duo inner upright): "the address bar is too tall make it way shorter
    /// elegant to fit its content only". Before the status region arrives (the first layout pass
    /// at launch, a rotation's passes while the regions are still the last orientation's, read in
    /// its axes), the bar dropped its row under the 82 pt safe area: a 132 pt top area against
    /// Safari's 84. The region is now assumed where the safe area is that tall, and it gives the
    /// same row as the reported one, in both orientations; under a status bar across the width
    /// (iPad) nothing is assumed.
    @Test func aTallSafeAreaWithoutARegionKeepsTheRowBesideTheStatusItems() throws {
        for (width, reported) in [(CGFloat(669), CGRect(x: 525, y: 0, width: 144, height: 82)), (951, CGRect(x: 807, y: 0, width: 144, height: 82))] {
            func read(_ occlusions: [CGRect]) -> (rect: CGRect, source: StatusCorner.Source)? {
                StatusCorner.read(
                    width: width, safeTop: 82, safeLeft: 0, safeRight: 0, adaptedTop: 82, adaptedLeft: 16, adaptedRight: 16,
                    occlusions: occlusions
                )
            }
            let real = try #require(read([reported]))
            #expect(real.source == .statusRegion)
            // Nothing yet, or the last orientation's region in these axes (Device Hub: 0,0 82x144).
            for early in [[CGRect](), [CGRect(x: 0, y: 0, width: 82, height: 144)]] {
                let assumed = try #require(read(early))
                #expect(assumed.source == .assumed)
                #expect(assumed.rect == real.rect, "the same row before and after the region arrives")
            }
            let bar = TopChromeGeometry(width: width, safeTop: 82, corner: real.rect, stripHeight: 0)
            #expect(bar.rowTop == 26 && bar.rowBottom == 70)
            // The whole top area, the screen's edge to the page: under Safari's 84 pt there.
            #expect(bar.expandedInset == 74)
            #expect(bar.expandedInset < 84)
        }
        // iPad: a status bar across the width is never taken for a corner.
        #expect(StatusCorner.read(
            width: 1032, safeTop: 32, safeLeft: 0, safeRight: 0, adaptedTop: 32, adaptedLeft: 0, adaptedRight: 0, occlusions: [CGRect]()
        ) == nil)
    }
}

/// The Duo's inner screen as the system reports it, both orientations. Device Hub's iPhone Duo
/// simulator, unfolded, landscape (951x669, safe area top 82): one active occlusion region for
/// the status items, x 807–951, y 0–82; the items themselves drawn at x 831–924, y 27–69 (time,
/// indicators, battery ring), as on the owner's device screenshot (time at 831.7, ring 883–924).
/// The region's margins were not read (UI scripting was unavailable on the test Macs), so both
/// readings are checked: margins of zero (the frame is the rect) and margins that hug the items.
/// Portrait (669x951) is taken as the same region at the same distance from the trailing edge.
/// Owner: "the tabs are getting cut. The tabs should go all the way to under the status bar
/// icons. The tabs, share and options buttons can go all the way to the right as much as they
/// can, spaced properly next to the status bar Wi-Fi and all the other indicators."
@MainActor
struct DuoInnerStatusRowTests {
    struct Screen: Sendable, CustomTestStringConvertible {
        var name: String
        var size: CGSize
        var safeTop: CGFloat
        /// The status items' occlusion region (frame, with its margins).
        var region: CGRect
        /// The status items' extent: time, indicators and battery ring.
        var items: CGRect
        /// The region's margins hug the items (its reserved rect is `items`), else they are zero.
        var hugging: Bool
        var testDescription: String { "\(name)\(hugging ? ", margins hug the items" : ", no margins")" }

        func with(hugging: Bool) -> Screen {
            var copy = self
            copy.hugging = hugging
            return copy
        }
    }

    nonisolated static let landscape = Screen(
        name: "landscape", size: CGSize(width: 951, height: 669), safeTop: 82,
        region: CGRect(x: 807, y: 0, width: 144, height: 82),
        items: CGRect(x: 831, y: 27, width: 93, height: 42), hugging: false
    )
    nonisolated static let portrait = Screen(
        name: "portrait", size: CGSize(width: 669, height: 951), safeTop: 82,
        region: CGRect(x: 525, y: 0, width: 144, height: 82),
        items: CGRect(x: 549, y: 27, width: 93, height: 42), hugging: false
    )
    nonisolated static let screens = [
        landscape, portrait, landscape.with(hugging: true), portrait.with(hugging: true),
    ]
    static let strip = CGFloat(FixedChoices.tabStripHeight)
    /// Back and Forward; Tabs, Share and More (`ButtonBar.splitLeadingWidth`, `splitTrailingWidth`).
    static let capsules = (leading: CGFloat(88), trailing: CGFloat(132))

    /// The corner as `readStatusCorner` finds it: the guide equal to the safe area (no corner of
    /// its own, as the simulator reports), the status items' region in the occlusions.
    static func geometry(_ screen: Screen, strip: CGFloat = strip) throws -> TopChromeGeometry {
        let region = StatusCorner.Region(frame: screen.region, reserved: screen.hugging ? screen.items : nil)
        let found = try #require(StatusCorner.read(
            width: screen.size.width, safeTop: screen.safeTop, safeLeft: 0, safeRight: 0,
            adaptedTop: screen.safeTop, adaptedLeft: 16, adaptedRight: 16, occlusions: [region]
        ))
        #expect(found.source == .statusRegion)
        return TopChromeGeometry(width: screen.size.width, safeTop: screen.safeTop, corner: found.rect, stripHeight: strip)
    }

    /// The layout with the region active, as the shell passes it (`layoutInput`).
    static func layout(_ screen: Screen, geometry: TopChromeGeometry) -> DuoLayout {
        DuoLayout(DuoLayoutInput(
            pageArea: CGRect(x: 0, y: screen.safeTop, width: screen.size.width, height: screen.size.height - screen.safeTop),
            isRegularWidth: true, isRegularHeight: true, tabLayout: .above, tabCount: 3,
            division: CGRect(x: screen.size.width / 2 - 20, y: 0, width: 40, height: screen.size.height),
            occlusions: [screen.region], chromeBand: geometry.rowTop...geometry.rowBottom,
            stripBand: geometry.stripTop...(geometry.stripTop + strip), statusCorner: geometry.corner
        ))
    }

    @Test(arguments: screens)
    func stripSpansTheFullWidthUnderTheStatusItems(_ screen: Screen) throws {
        let bar = try Self.geometry(screen)
        let layout = Self.layout(screen, geometry: bar)
        #expect(layout.showsStrip)
        // The status region cuts neither lane: the bar keeps clear of the corner itself.
        #expect(layout.chromeLane == 0...screen.size.width)
        #expect(layout.stripLane == 0...screen.size.width)
        let strip = bar.stripFrame(lane: layout.stripLane)
        #expect(strip.maxX == screen.size.width - TopChromeGeometry.edgeMargin, "to the screen's trailing margin")
        #expect(strip.minX == TopChromeGeometry.edgeMargin)
        #expect(strip.minY > screen.items.maxY, "under the status icons, never beside them")
        // On its way out it never rises over them either.
        for step in 0...20 {
            let p = CGFloat(step) / 10
            #expect(bar.stripVisibleFraction(reading: p, strip: p) == 0
                || bar.stripVisibleTop(reading: p, strip: p) > screen.items.maxY)
        }
    }

    @Test(arguments: screens)
    func trailingCapsuleSitsSnugBesideTheStatusItems(_ screen: Screen) throws {
        let bar = try Self.geometry(screen)
        let layout = Self.layout(screen, geometry: bar)
        let row = bar.rowFrames(lane: layout.chromeLane, leadingCapsule: Self.capsules.leading, trailingCapsule: Self.capsules.trailing)
        let corner = try #require(bar.corner)
        // Its end: the status items' left edge less the gap.
        #expect(row.trailingCapsule.maxX == corner.minX - TopChromeGeometry.cornerGap)
        let spacing = screen.items.minX - row.trailingCapsule.maxX
        #expect(spacing >= 8 && spacing <= 12, "spaced like the bar's own gaps: \(spacing)")
        // Nothing in the row overlaps the status items.
        for piece in [row.leadingCapsule, row.pill, row.trailingCapsule] {
            #expect(!piece.intersects(screen.items))
        }
        // The address fills the room between the capsules (up to its cap), 6 pt from each, as
        // near the lane's center as that leaves it.
        #expect(abs(row.pill.maxX - (row.trailingCapsule.minX - ChromeGeometry.gap)) < 0.01)
        #expect(row.pill.minX >= row.leadingCapsule.maxX + ChromeGeometry.gap)
        #expect(row.pill.width <= CGFloat(FixedChoices.topBarPillMaxWidth))
    }

    @Test func landscapeNumbers() throws {
        // No margins: the items' edge 20 pt inside the region (827); the capsule ends at 819,
        // 12 pt before the time (was 731: the region read as a camera, 64 + 12 pt past it).
        let bar = try Self.geometry(Self.landscape)
        let row = bar.rowFrames(lane: 0...951, leadingCapsule: Self.capsules.leading, trailingCapsule: Self.capsules.trailing)
        #expect(row.trailingCapsule.maxX == 819)
        #expect(bar.rowTop == 26, "centered on the items (27–69), 12 pt above the region's bottom")
        #expect(abs(row.trailingCapsule.midY - Self.landscape.items.midY) <= 0.5)
        // The address takes its full 560 pt (121–681), its end 6 pt before the capsule.
        #expect(row.pill.width == 560 && row.pill.minX == 121)
        // The strip from 12 at 80, 10 pt under the items' row; the page's first line at 118.
        #expect(bar.stripTop == 80)
        #expect(bar.expandedInset == 118)
        // Margins that hug the items: the capsule at 823 (8 pt), the row on the items' row.
        let hugging = try Self.geometry(Self.landscape.with(hugging: true))
        let tight = hugging.rowFrames(lane: 0...951, leadingCapsule: Self.capsules.leading, trailingCapsule: Self.capsules.trailing)
        #expect(tight.trailingCapsule.maxX == 823)
        #expect(hugging.rowTop == 26 && hugging.stripTop == 80 && hugging.expandedInset == 118)
    }

    @Test func portraitNumbers() throws {
        let bar = try Self.geometry(Self.portrait)
        let row = bar.rowFrames(lane: 0...669, leadingCapsule: Self.capsules.leading, trailingCapsule: Self.capsules.trailing)
        // The capsule 405–537; the address fills between the capsules (106–399).
        #expect(row.trailingCapsule.maxX == 537)
        #expect(row.pill.minX == 106 && row.pill.maxX == 399)
        #expect(bar.stripFrame(lane: 0...669).maxX == 657)
    }

    /// Owner, on the device: "The tabs bar should be below the status indicators; right now
    /// it's slightly under them."
    @Test(arguments: screens) func theStripStartsBelowTheStatusItemsWithAGap(_ screen: Screen) throws {
        let bar = try Self.geometry(screen)
        let gap = CGFloat(FixedChoices.tabStripStatusGap)
        #expect(bar.stripTop >= screen.items.maxY + gap, "the clock, the indicators and the battery ring end at 69")
        #expect(bar.stripTop >= bar.rowBottom + TopChromeGeometry.gap, "and under the row")
        #expect(bar.stripTop + Self.strip <= screen.safeTop + Self.strip, "no lower than a strip under the whole status zone")
        // Leaving with the bar, it keeps the row's gap from them.
        for step in 0...20 {
            let p = CGFloat(step) / 10
            let top = bar.stripVisibleTop(reading: p, strip: p)
            #expect(top >= screen.items.maxY + TopChromeGeometry.gap)
        }
    }

    /// The tab row spans its lane less the band's side insets, whatever the number of tabs: the
    /// tabs share it (docs/research/tab-model-2026-11-30.md, 1.3.3).
    @Test(arguments: screens) func theTabRowSpansItsLane(_ screen: Screen) throws {
        let bar = try Self.geometry(screen)
        let margin = TopChromeGeometry.edgeMargin
        let row = bar.stripFrame(lane: 0...screen.size.width)
        #expect(row.minX == margin && row.maxX == screen.size.width - margin)
        #expect(row.minY == bar.stripTop && row.height == bar.stripHeight)
        let cut = bar.stripFrame(lane: 100...700)
        #expect(cut.minX == 100 + margin && cut.maxX == 700 - margin, "a side pane or a fold cuts it")
    }

    /// Tabs on the band moved no geometry (lane `strip-on-band`, 1.6 step 4): the band's expanded
    /// bottom, the clip line the row tucks under and the row's top are the values the strip had on
    /// its own glass (docs/state-rules.md: the band reaches 117 pt under the strip on the device),
    /// on the Duo's inner screen (device and simulator) and on iPad.
    @Test func tabsOnTheBandKeepTheBandAndClipLines() {
        let cases: [(bar: TopChromeGeometry, band: CGFloat, clip: CGFloat, row: CGFloat)] = [
            (TopChromeGeometryTests.device(strip: Self.strip), 117, 73, 79),
            (TopChromeGeometryTests.simulator(strip: Self.strip), 112, 74, 74),
            (TopChromeGeometry(width: 1376, safeTop: 24, stripHeight: Self.strip), 112, 74, 74),
        ]
        for item in cases {
            #expect(item.bar.expandedBandBottom == item.band)
            #expect(item.bar.stripClipTop == item.clip)
            #expect(item.bar.stripTop == item.row)
        }
    }

    @Test func aCameraStillGivesTheCornerWhereNoStatusRegionIs() throws {
        // The simulator's resizable window reports only the camera (37 pt, clear of the edge):
        // the items reach `statusItemsReach` past it, the row centers on it.
        let camera = CGRect(x: 884.67, y: 29.33, width: 37, height: 37)
        let found = try #require(StatusCorner.read(
            width: 951, safeTop: 81, safeLeft: 0, safeRight: 0, adaptedTop: 81, adaptedLeft: 0, adaptedRight: 0,
            occlusions: [camera]
        ))
        #expect(found.source == .camera)
        let bar = TopChromeGeometry(width: 951, safeTop: 81, corner: found.rect, stripHeight: Self.strip)
        #expect(abs(951 - bar.rowClearance.trailing - 819.67) < 0.01, "12 pt before the time at 831.7")
        #expect(abs(bar.stripTop - 79.83) < 0.01)
        // With the status region too, the region wins.
        let both = try #require(StatusCorner.read(
            width: 951, safeTop: 82, safeLeft: 0, safeRight: 0, adaptedTop: 82, adaptedLeft: 0, adaptedRight: 0,
            occlusions: [camera, Self.landscape.region]
        ))
        #expect(both.source == .statusRegion && both.rect.minX == 827)
    }

    @Test func guideAndCameraTogether() throws {
        // A guide that reaches in from the trailing edge, down from the top edge (0–81), and the
        // camera: across from the guide, up and down from the camera.
        let camera = CGRect(x: 884.67, y: 29.33, width: 37, height: 37)
        let found = try #require(StatusCorner.read(
            width: 951, safeTop: 81, safeLeft: 0, safeRight: 0, adaptedTop: 0, adaptedLeft: 0, adaptedRight: 120,
            occlusions: [camera]
        ))
        #expect(found.source == .guideAndCamera)
        #expect(found.rect.minX == 831 && found.rect.maxX == 951)
        #expect(abs(found.rect.midY - camera.midY) < 0.001)
        // The guide alone: its band.
        let guide = try #require(StatusCorner.read(
            width: 951, safeTop: 81, safeLeft: 0, safeRight: 0, adaptedTop: 0, adaptedLeft: 0, adaptedRight: 120, occlusions: [CGRect]()
        ))
        #expect(guide.source == .guide && guide.rect == CGRect(x: 831, y: 0, width: 120, height: 81))
        // A camera on the other side from the guide's corner is not combined.
        let apart = try #require(StatusCorner.read(
            width: 951, safeTop: 81, safeLeft: 0, safeRight: 0, adaptedTop: 0, adaptedLeft: 0, adaptedRight: 120,
            occlusions: [CGRect(x: 30, y: 29, width: 37, height: 37)]
        ))
        #expect(apart.source == .guide)
    }

    @Test func aSafeAreaAPointShortOfTheRegionStillFindsIt() throws {
        // The device's safe area may read 81 against the region's 82: still the status region,
        // and still not in the lanes' way.
        let found = try #require(StatusCorner.read(
            width: 951, safeTop: 81, safeLeft: 0, safeRight: 0, adaptedTop: 81, adaptedLeft: 0, adaptedRight: 0,
            occlusions: [Self.landscape.region]
        ))
        #expect(found.source == .statusRegion && found.rect.minX == 827)
        let layout = DuoLayout(DuoLayoutInput(
            pageArea: CGRect(x: 0, y: 81, width: 951, height: 588), isRegularWidth: true, isRegularHeight: true,
            tabLayout: .above, tabCount: 3, occlusions: [Self.landscape.region],
            chromeBand: 19...63, stripBand: 86...120, statusCorner: found.rect
        ))
        #expect(layout.chromeLane == 0...951 && layout.stripLane == 0...951)
    }

    @Test func otherOcclusionsStillCutTheLane() {
        // Only regions inside the status corner are the top bar's to clear; anything else in the
        // row's band still moves the lane, as before.
        let layout = DuoLayout(DuoLayoutInput(
            pageArea: CGRect(x: 0, y: 82, width: 951, height: 587), isRegularWidth: true, isRegularHeight: true,
            tabLayout: .above, tabCount: 3, occlusions: [CGRect(x: 0, y: 0, width: 60, height: 82)],
            chromeBand: 19...63, stripBand: 86...120, statusCorner: CGRect(x: 827, y: 0, width: 124, height: 82)
        ))
        #expect(layout.chromeLane == 60...951)
        // The strip, under that region (86 > 82), is not in its way.
        #expect(layout.stripLane == 0...951)
        // A region that meets the corner but reaches below the status zone into the strip's
        // band still cuts the strip's lane (Codex review, round 1).
        let below = DuoLayout(DuoLayoutInput(
            pageArea: CGRect(x: 0, y: 82, width: 951, height: 587), isRegularWidth: true, isRegularHeight: true,
            tabLayout: .above, tabCount: 3, occlusions: [CGRect(x: 800, y: 60, width: 151, height: 64)],
            chromeBand: 19...63, stripBand: 86...120, statusCorner: CGRect(x: 827, y: 0, width: 124, height: 82)
        ))
        #expect(below.stripLane == 0...800)
        #expect(below.chromeLane == 0...800)
    }

    /// An iPad window that does not fill its screen (iPad mini, 756 x 705 pt, from the log): the
    /// status bar reported across the whole width over the bar's row, the window controls at a side.
    private func floatingWindow(width: CGFloat = 756, _ occlusions: [CGRect]) -> DuoLayout {
        DuoLayout(DuoLayoutInput(
            pageArea: CGRect(x: 0, y: 10, width: width, height: 695), isRegularWidth: true, isRegularHeight: true,
            tabLayout: .above, tabCount: 3, occlusions: occlusions, chromeBand: 12...56, stripBand: 60...94
        ))
    }

    @Test func aRegionAcrossTheWholeWindowLeavesTheBarItsWidth() {
        let across = CGRect(x: 0, y: 0, width: 756, height: 32)
        let leading = CGRect(x: 21, y: 21, width: 41, height: 22), trailing = CGRect(x: 694, y: 21, width: 41, height: 22)
        #expect(floatingWindow([across]).chromeLane == 0...756)
        #expect(floatingWindow([leading]).chromeLane == 62...756)
        #expect(floatingWindow([trailing]).chromeLane == 0...694)
        // Both, as reported: clear of the window controls, to the far edge.
        #expect(floatingWindow([across, leading]).chromeLane == 62...756)
        #expect(floatingWindow([across, trailing]).chromeLane == 0...694)
        #expect(floatingWindow([across, leading, trailing]).chromeLane == 62...694)
        #expect(floatingWindow([across, leading]).stripLane == 0...756)
        // Mid-drag the region still has the width the window is leaving or going to.
        #expect(floatingWindow(width: 700, [across, leading]).chromeLane == 62...700)
    }

    /// Down, the row clears a status bar by the safe area: 32 pt in a window at the screen's top
    /// (the bar is over it), 10 pt in one lower down (reported all the same, but not over it).
    @Test func theRowClearsAStatusBarOverTheWindowByItsSafeArea() {
        #expect(TopChromeGeometry(width: 690, safeTop: 32, corner: nil, stripHeight: 34).rowTop >= 32)
        #expect(TopChromeGeometry(width: 756, safeTop: 10, corner: nil, stripHeight: 34).rowTop == 12)
    }

    @Test func aStatusRegionWidenedForACallIsStillTheCorner() throws {
        let padding = CGFloat(FixedChoices.statusRegionPadding)
        let restingRegion = CGRect(x: 525, y: 0, width: 144, height: 82)
        let widenedRegion = CGRect(x: 470, y: 0, width: 199, height: 82)

        // 1. Portrait resting region: unchanged from the quarter rule.
        let resting = try #require(StatusCorner.read(
            width: 669, safeTop: 82, safeLeft: 0, safeRight: 0, adaptedTop: 82, adaptedLeft: 0, adaptedRight: 0,
            occlusions: [restingRegion]
        ))
        #expect(resting.source == .statusRegion)
        #expect(resting.rect.minX == 525 + CGFloat(FixedChoices.statusRegionPadding))

        // 2. Portrait widened for an incoming call or Live Activity (470 < 0.75 * 669 = 501.75).
        let widened = try #require(StatusCorner.read(
            width: 669, safeTop: 82, safeLeft: 0, safeRight: 0, adaptedTop: 82, adaptedLeft: 0, adaptedRight: 0,
            occlusions: [widenedRegion]
        ))
        #expect(widened.source == .statusRegion)
        #expect(widened.rect.minX == 470 + padding)

        // 3. The call ends: back to the resting region (the reading follows both ways).
        let back = try #require(StatusCorner.read(
            width: 669, safeTop: 82, safeLeft: 0, safeRight: 0, adaptedTop: 82, adaptedLeft: 0, adaptedRight: 0,
            occlusions: [restingRegion]
        ))
        #expect(back.source == resting.source && back.rect == resting.rect)

        // 4. Landscape widened region (width 951, safeTop 82).
        let landscapeWidened = try #require(StatusCorner.read(
            width: 951, safeTop: 82, safeLeft: 0, safeRight: 0, adaptedTop: 82, adaptedLeft: 0, adaptedRight: 0,
            occlusions: [CGRect(x: 752, y: 0, width: 199, height: 82)]
        ))
        #expect(landscapeWidened.source == .statusRegion)
        #expect(landscapeWidened.rect.minX == 752 + padding)
    }

    @Test func aSensorNearTheMiddleIsNotTheCamera() {
        let sensor = CGRect(x: 400, y: 29, width: 37, height: 37)
        #expect(StatusCorner.rect(aroundOcclusions: [sensor], width: 669, safeTop: 82) == nil)
    }
}

/// Phones and the Duo's outer screen keep the bottom pill: nothing of the inner screen's status
/// row reaches them (owner: "ensure the experience is just as good on all other screens and
/// devices we support"). Their numbers are pinned as they were before the status row change.
@MainActor
struct PhonesAndOuterScreenUnchangedTests {
    @Test func phonesAndTheOuterScreenHaveNoTopBarCornerOrStripLane() {
        // iPhone SE (3rd generation), iPhone 17 Pro Max, the Duo's outer screen (vertical bar).
        let areas = [
            CGRect(x: 0, y: 20, width: 375, height: 647),
            CGRect(x: 0, y: 62, width: 440, height: 894),
            CGRect(x: 0, y: 24, width: 466 - 84, height: 654),
        ]
        for area in areas {
            let layout = DuoLayout(DuoLayoutInput(
                pageArea: area, isRegularWidth: false, isRegularHeight: true, tabLayout: .above, tabCount: 3
            ))
            #expect(!layout.chromeOnTop)
            #expect(!layout.showsStrip)
            #expect(layout.chromeLane == area.minX...area.maxX)
            #expect(layout.stripLane == layout.chromeLane)
        }
        // The Dynamic Island (a band across the middle) and the outer screen's sensor region are
        // never a status corner; with no occlusion and a full-width status bar there is none.
        #expect(StatusCorner.read(
            width: 440, safeTop: 62, safeLeft: 0, safeRight: 0, adaptedTop: 62, adaptedLeft: 0, adaptedRight: 0,
            occlusions: [CGRect(x: 157, y: 11, width: 126, height: 37)]
        ) == nil)
        #expect(StatusCorner.read(
            width: 466, safeTop: 62, safeLeft: 0, safeRight: 0, adaptedTop: 62, adaptedLeft: 0, adaptedRight: 0,
            occlusions: [CGRect(x: 133, y: 0, width: 200, height: 62)]
        ) == nil)
        #expect(StatusCorner.read(
            width: 375, safeTop: 20, safeLeft: 0, safeRight: 0, adaptedTop: 20, adaptedLeft: 0, adaptedRight: 0, occlusions: [CGRect]()
        ) == nil)
    }

    @Test func bottomPillNumbersArePinned() {
        // iPhone SE: no home indicator, the button bar under the pill.
        let se = ChromeGeometry(viewHeight: 667, safeBottom: 0, hasButtonBar: true)
        #expect(se.restBottom == 659 && se.pillRestBottom == 605 && se.expandedTop == 557 && se.collapsedBottom == 659)
        // iPhone 17 Pro Max.
        let max = ChromeGeometry(viewHeight: 956, safeBottom: 34, hasButtonBar: true)
        #expect(max.restBottom == 922 && max.pillRestBottom == 868 && max.expandedTop == 820 && max.collapsedBottom == 938)
        #expect(max.expandedInset(pageBottom: 956) == 136)
        // The Duo's outer screen: the vertical bar holds the buttons, the pill alone at the bottom.
        let outer = ChromeGeometry(viewHeight: 678, safeBottom: 20, hasButtonBar: false)
        #expect(outer.restBottom == 658 && outer.pillRestBottom == 658 && outer.expandedTop == 610)
    }
}

@MainActor
struct SidebarDragTests {
    static let rail = SidebarState.rail.width

    @Test func releaseSnapsToTheNearestAllowedState() {
        let drag = SidebarDrag(widest: .expanded)
        #expect(drag.restingState(width: Self.rail + 6, velocity: 0) == .rail)
        #expect(drag.restingState(width: 20, velocity: 0) == .hidden)
        #expect(drag.restingState(width: 200, velocity: 0) == .expanded)
        // A flick carries it on.
        #expect(drag.restingState(width: 80, velocity: 1_200) == .expanded)
        #expect(drag.restingState(width: Self.rail, velocity: -800) == .hidden)
    }

    @Test func railIsTheWidestDuringASplit() {
        let drag = SidebarDrag(widest: .rail)
        #expect(drag.restingState(width: 250, velocity: 900) == .rail)
        #expect(drag.trackedWidth(Self.rail) == Self.rail)
        #expect(drag.trackedWidth(Self.rail + 100) == Self.rail + 25)
        #expect(drag.trackedWidth(-20) == 0)
    }
}
