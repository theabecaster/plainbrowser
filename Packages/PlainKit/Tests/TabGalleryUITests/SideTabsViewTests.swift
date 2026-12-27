#if canImport(UIKit)
import BrowserCore
import DesignSystem
import UIKit
import WebEngine
import PlainTestSupport
import XCTest
@testable import TabGalleryUI

/// The sidebar's and the strip's rows: site icons, the rail widening to titles, and the scroll
/// cost with 50 tabs. iOS simulator only:
/// `xcodebuild test -scheme PlainKit-Package -destination id=<udid> -only-testing:TabGalleryUITests`.
@MainActor
final class SideTabsViewTests: XCTestCase {
    private var window: UIWindow!

    override func setUp() async throws {
        window = UIWindow(frame: CGRect(x: 0, y: 0, width: 951, height: 669))
    }

    override func tearDown() async throws {
        window.isHidden = true
        window = nil
    }

    private func showSidebar(_ data: FakeSideTabs, width: CGFloat) -> SideTabsViewController {
        let sidebar = SideTabsViewController(dataSource: data)
        let host = UIViewController()
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.addChild(sidebar)
        sidebar.view.frame = CGRect(x: 0, y: 0, width: width, height: 669)
        host.view.addSubview(sidebar.view)
        sidebar.didMove(toParent: host)
        sidebar.visibleWidth = width
        sidebar.view.layoutIfNeeded()
        sidebar.collectionView.layoutIfNeeded()
        return sidebar
    }

    private func cells(_ sidebar: SideTabsViewController) -> [SideTabCell] {
        sidebar.collectionView.visibleCells.compactMap { $0 as? SideTabCell }
            .sorted { $0.frame.minY < $1.frame.minY }
    }

    private func subview<View: UIView>(_ type: View.Type, in view: UIView) -> View? {
        for child in view.subviews {
            if let match = child as? View { return match }
            if let match = subview(type, in: child) { return match }
        }
        return nil
    }

    /// In the dark app going private changes neither light nor dark: the ring round the tab on
    /// screen still turns from Lagoon to mint, and back.
    func testTheRingFollowsThePrivateLookInTheDarkApp() throws {
        let mint = Palette.privateAccent.cgColor
        let strip = TabStripCell(frame: CGRect(x: 0, y: 0, width: 200, height: TabStripViewController.touchHeight))
        let row = SideTabCell(frame: CGRect(x: 0, y: 0, width: 200, height: 48))
        window.overrideUserInterfaceStyle = .dark
        window.makeKeyAndVisible()
        let data = FakeSideTabs(count: 1, cached: true)
        let item = TabGalleryItem(id: UUID(), title: "New Tab", url: nil, isPrivate: true)
        strip.configure(item: item, isFocused: true, isInOtherPane: false, icons: data)
        row.configure(item: item, isFocused: true, isInOtherPane: false, visibleWidth: 200, icons: data)
        for cell in [strip, row] as [UIView] {
            window.addSubview(cell)
            window.layoutIfNeeded()
            XCTAssertFalse(rings(in: cell).contains(mint), "\(type(of: cell))")
            cell.setPrivateLook(true)
            cell.updateTraitsIfNeeded()
            XCTAssertTrue(rings(in: cell).contains(mint), "\(type(of: cell))")
            cell.setPrivateLook(false)
            cell.updateTraitsIfNeeded()
            XCTAssertFalse(rings(in: cell).contains(mint), "\(type(of: cell))")
        }
    }

    private func rings(in view: UIView) -> [CGColor] {
        (view.layer.borderWidth > 0 ? [view.layer.borderColor].compactMap { $0 } : []) + view.subviews.flatMap { rings(in: $0) }
    }

    func testARowShowsItsIconAtOnceWhenItIsInMemory() throws {
        let data = FakeSideTabs(count: 3, cached: true)
        let sidebar = showSidebar(data, width: SidebarState.rail.width)
        let row = try XCTUnwrap(cells(sidebar).first)
        let tile = try XCTUnwrap(subview(SiteIconView.self, in: row))
        let image = try XCTUnwrap(subview(UIImageView.self, in: tile))
        XCTAssertNotNil(image.image, "assigned in the same pass as the row: no letter first")
        XCTAssertEqual(image.alpha, 1)
        XCTAssertEqual(data.loads, 0, "nothing read for an icon already decoded")
        // 20 pt at the window's scale, the size the row shows it at.
        XCTAssertEqual(data.askedPixelSizes, [Int(SideTabMetrics.iconSize * window.traitCollection.displayScale)])
    }

    func testAnIconThatHasToBeReadReplacesTheLetter() async throws {
        let data = FakeSideTabs(count: 2, cached: false)
        let sidebar = showSidebar(data, width: SidebarState.rail.width)
        let row = try XCTUnwrap(cells(sidebar).first)
        let tile = try XCTUnwrap(subview(SiteIconView.self, in: row))
        let image = try XCTUnwrap(subview(UIImageView.self, in: tile))
        let letter = try XCTUnwrap(subview(UILabel.self, in: tile))
        XCTAssertNil(image.image)
        XCTAssertEqual(letter.text, "S", "the site's letter until the icon is decoded")
        for _ in 0..<50 where image.image == nil { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertNotNil(image.image)
        XCTAssertEqual(data.loads, 2, "one read a row")
        // The same rows again (a title changed): nothing is read twice.
        sidebar.reloadTabs()
        sidebar.collectionView.layoutIfNeeded()
        XCTAssertEqual(data.loads, 2)
    }

    func testTheRailWidensToTitlesWithoutLayingRowsOutAgain() throws {
        let data = FakeSideTabs(count: 5, cached: true)
        let rail = SidebarState.rail.width
        let expanded = SidebarState.expanded.width
        let sidebar = showSidebar(data, width: rail)
        let row = try XCTUnwrap(cells(sidebar).first)
        XCTAssertEqual(row.frame.width, expanded, "rows are laid out at the expanded width and clipped")
        let title = try XCTUnwrap(row.contentView.subviews.compactMap { $0 as? UILabel }.first)
        XCTAssertEqual(title.alpha, 0, "the rail shows tiles only")
        let frameBefore = row.frame
        sidebar.visibleWidth = expanded
        XCTAssertEqual(title.alpha, 1)
        XCTAssertEqual(row.frame, frameBefore, "no row moved or resized")
        sidebar.visibleWidth = rail + (expanded - rail) * 0.2
        XCTAssertEqual(title.alpha, 0, "no clipped fragments while there is no room for words")
        sidebar.visibleWidth = rail + (expanded - rail) * 0.85
        XCTAssertEqual(title.alpha, 1, "titles are in before the edge rests")
    }

    func testTheSelectionMarkSpansWhatShows() {
        let rail = SidebarState.rail.width
        let expanded = SidebarState.expanded.width
        let inRail = SideTabMetrics.markFrame(rowHeight: 44, visibleWidth: rail)
        XCTAssertEqual(inRail, CGRect(x: 4, y: 2, width: rail - 8, height: 40))
        XCTAssertTrue(inRail.contains(SideTabMetrics.tileFrame(rowHeight: 44)), "the mark wraps the tile")
        XCTAssertEqual(SideTabMetrics.markFrame(rowHeight: 44, visibleWidth: expanded).maxX, expanded - 4)
        // Never past the rows, never narrower than the rail (a rubber-banded or closing sidebar).
        XCTAssertEqual(SideTabMetrics.markFrame(rowHeight: 44, visibleWidth: expanded + 40).maxX, expanded - 4)
        XCTAssertEqual(SideTabMetrics.markFrame(rowHeight: 44, visibleWidth: 10), inRail)
        XCTAssertEqual(SideTabMetrics.titleAlpha(visibleWidth: rail), 0)
        XCTAssertEqual(SideTabMetrics.titleAlpha(visibleWidth: expanded), 1)
    }

    /// Scrolls the rail (and then the strip) of 50 tabs at 4000 pt/s in 120 Hz steps and measures
    /// what each step costs the main thread: every row entering configures its title, its mark and
    /// its icon. The icons are in memory, as after the first pass on the device; a decode on the
    /// main thread would show as tens of milliseconds.
    func testScrollingFiftyTabsFitsTheFrameBudget() async throws {
        // Wall-clock and CPU budgets in a Debug build on a shared simulator, with no perf gate
        // behind them (perf/budgets.json has none): PLAIN_SLOW_TESTS=1 (TEST_RUNNER_ for xcodebuild).
        try XCTSkipUnless(SlowTests.enabled, SlowTests.reason)
        let data = FakeSideTabs(count: 50, cached: true)
        let sidebar = showSidebar(data, width: SidebarState.rail.width)
        let rail = try await scrollCost(of: sidebar.collectionView, vertical: true)

        let strip = TabStripViewController(dataSource: data)
        let host = try XCTUnwrap(window.rootViewController)
        host.addChild(strip)
        strip.view.frame = CGRect(x: 60, y: 80, width: 880, height: 34)
        host.view.addSubview(strip.view)
        strip.didMove(toParent: host)
        strip.view.layoutIfNeeded()
        let above = try await scrollCost(of: strip.collectionView, vertical: false)

        let ms = { (d: Duration) in String(format: "%.2f", Double(d.components.attoseconds) / 1e15 + Double(d.components.seconds) * 1000) }
        print("[plain-measure] sidebar.scroll50 rail frames=\(rail.count) work cpu p95=\(ms(rail.p95))ms max=\(ms(rail.max))ms wall p95=\(ms(rail.wallP95))ms; strip frames=\(above.count) work cpu p95=\(ms(above.p95))ms max=\(ms(above.max))ms wall p95=\(ms(above.wallP95))ms; icon reads on the main thread=\(data.loads)")
        XCTAssertLessThan(rail.p95, .milliseconds(4), "a frame of the rail's scroll leaves room in 8.3 ms")
        XCTAssertLessThan(above.p95, .milliseconds(4), "a frame of the strip's scroll leaves room in 8.3 ms")
        // Wall time, waits included, inside one 120 Hz frame: host load stretches it a few
        // milliseconds at most; a wait or a decode on the main thread takes tens.
        XCTAssertLessThan(rail.wallP95, .nanoseconds(8_333_333), "a rail step, waits included, fits a frame")
        XCTAssertLessThan(above.wallP95, .nanoseconds(8_333_333), "a strip step, waits included, fits a frame")
        XCTAssertEqual(data.loads, 0, "icons in memory are assigned, never read, during a scroll")
    }

    /// New Tab and Show Titles are plain controls: a touch that ends inside is their action.
    func testTheSidebarsOwnRowsAnswerATouch() throws {
        let data = FakeSideTabs(count: 3, cached: true)
        let sidebar = showSidebar(data, width: SidebarState.rail.width)
        sidebar.canShowTitles = true
        var toggles = 0
        sidebar.onToggleTitles = { toggles += 1 }
        func control(_ identifier: String, in view: UIView) -> UIControl? {
            if let control = view as? UIControl, control.accessibilityIdentifier == identifier { return control }
            for child in view.subviews { if let found = control(identifier, in: child) { return found } }
            return nil
        }
        let titles = try XCTUnwrap(control("sideTabs.titles", in: sidebar.view))
        titles.sendActions(for: .touchUpInside)
        XCTAssertEqual(toggles, 1, "Show Titles answers a tap")
        let newTab = try XCTUnwrap(control("sideTabs.newTab", in: sidebar.view))
        newTab.sendActions(for: .touchUpInside)
        XCTAssertEqual(data.newTabs, 1, "New Tab answers a tap")
        // VoiceOver and UI tests touch a row on its tile, which shows in the rail too.
        let point = sidebar.view.convert(titles.accessibilityActivationPoint, from: nil)
        XCTAssertLessThan(point.x, SidebarState.rail.width)
    }

    private func tabWidths(_ strip: TabStripViewController) -> [CGFloat] {
        strip.collectionView.layoutIfNeeded()
        return strip.collectionView.visibleCells.map(\.frame.width)
    }

    /// The tabs share the row's whole width equally, one tab spanning it, with no widest; past
    /// the narrowest the row scrolls (docs/research/tab-model-2026-11-30.md, 1.3.3).
    func testTheTabsShareTheWholeRow() {
        // The row's springs end at once here: the test reads the frames they end at.
        UIView.setAnimationsEnabled(false)
        defer { UIView.setAnimationsEnabled(true) }
        let data = FakeSideTabs(count: 1, cached: true)
        let strip = showStrip(data, width: 927)
        XCTAssertEqual(tabWidths(strip), [923], "one tab spans the row less 2 pt at each end")
        data.regularTabs.append(TabGalleryItem(id: UUID(), title: "Second", url: URL(string: "https://second.example")))
        strip.reloadTabs()
        strip.view.layoutIfNeeded()
        for width in tabWidths(strip) { XCTAssertEqual(width, floor((923 - 6) / 2), accuracy: 0.5) }
        data.regularTabs.append(TabGalleryItem(id: UUID(), title: "Third", url: URL(string: "https://third.example")))
        strip.reloadTabs()
        strip.view.layoutIfNeeded()
        for width in tabWidths(strip) { XCTAssertEqual(width, floor((923 - 12) / 3), accuracy: 0.5) }
        // A narrower row: the tabs share what there is, down to the narrowest, then scroll.
        strip.view.frame.size.width = 400
        strip.view.layoutIfNeeded()
        for width in tabWidths(strip) { XCTAssertEqual(width, CGFloat(FixedChoices.tabStripItemWidth), accuracy: 0.5) }
        XCTAssertGreaterThan(strip.collectionView.contentSize.width, strip.collectionView.bounds.width)
        XCTAssertEqual(TabStripViewController.itemWidth(lane: 5000, tabs: 2), floor((5000 - 6) / 2), "no widest")
    }

    /// A close by × keeps the tabs' width, so the next tab slides under the finger; a close from
    /// the menu, or of the trailing tab, shares the row at once (1.3.4).
    func testACloseByTheButtonHoldsTheWidths() throws {
        UIView.setAnimationsEnabled(false)
        defer { UIView.setAnimationsEnabled(true) }
        let data = FakeSideTabs(count: 4, cached: true)
        data.focusedTabID = data.regularTabs[1].id
        let strip = showStrip(data, width: 927)
        let before = try XCTUnwrap(tabWidths(strip).first)
        func closeButtonOfFocused() throws -> UIButton {
            let cell = try XCTUnwrap(strip.collectionView.visibleCells.compactMap { $0 as? TabStripCell }.first { $0.showsOpaquePlate })
            return try XCTUnwrap(cell.closeControls.first as? UIButton)
        }
        try closeButtonOfFocused().sendActions(for: .primaryActionTriggered)
        XCTAssertEqual(data.focusedTabID, data.regularTabs[1].id, "the neighbour took the closed tab's place")
        strip.view.layoutIfNeeded()
        XCTAssertEqual(strip.heldItemWidth, before)
        for width in tabWidths(strip) { XCTAssertEqual(width, before, accuracy: 0.5, "held: the next tab is where the closed one was") }
        strip.releaseHold(animated: false)
        strip.view.layoutIfNeeded()
        XCTAssertNil(strip.heldItemWidth)
        for width in tabWidths(strip) { XCTAssertEqual(width, floor((923 - 12) / 3), accuracy: 0.5, "then they share the row") }
        // The trailing tab: no hold.
        data.focusedTabID = data.regularTabs[2].id
        strip.reloadTabs()
        try closeButtonOfFocused().sendActions(for: .primaryActionTriggered)
        XCTAssertNil(strip.heldItemWidth, "the trailing tab's × keeps nothing under the finger")
    }

    /// A cut tab's icon is gone under the "+N" chip's clear room and whole a fade's length past
    /// it, at a faded edge only.
    func testACutTabsIconFadesUnderTheCountChip() {
        func fade(_ x: CGFloat, left: Bool = true, right: Bool = false) -> CGFloat {
            TabStripViewController.edgeFade(icon: CGRect(x: x, y: 0, width: 22, height: 22), width: 900, left: left, right: right)
        }
        XCTAssertEqual(fade(10), 0, "a sliver under the chip")
        XCTAssertEqual(fade(52), 0.5, accuracy: 0.001, "half way along the fade")
        XCTAssertEqual(fade(80), 1, "clear of the fade")
        XCTAssertEqual(fade(10, left: false), 1, "no fade at an edge with nothing past it")
        XCTAssertEqual(fade(900 - 32 - 22, left: false, right: true), 0, "the trailing edge alike")
    }

    /// A hairline between two flat tabs, none beside the tab on screen.
    func testDividersSitBetweenFlatTabsOnly() {
        let data = FakeSideTabs(count: 4, cached: true)
        data.focusedTabID = data.regularTabs[1].id
        let strip = showStrip(data, width: 927)
        strip.view.layoutIfNeeded()
        let cells = strip.collectionView.visibleCells.compactMap { $0 as? TabStripCell }.sorted { $0.frame.minX < $1.frame.minX }
        XCTAssertEqual(cells.map(\.showsLeadingDivider), [false, false, false, true], "none at the start or beside the plate")
    }

    /// At the largest text size a tab's title, a split's, the × and "+N" stay as large as at the
    /// largest ordinary size: the strip's height is fixed (duo-ax-layout). The titles take the
    /// app's own text size, which a unit test cannot set, so their fonts are asked for one;
    /// `StripEdgeTests/testCaptureTheStripAtTheLargestText` shows them drawn.
    func testTheStripsTextStopsAtTheLargestOrdinarySize() throws {
        let largest = UITraitCollection(preferredContentSizeCategory: .accessibilityExtraExtraExtraLarge)
        let ordinary = UITraitCollection(preferredContentSizeCategory: .extraExtraExtraLarge)
        let title = UIFont.preferredFont(forTextStyle: .footnote, compatibleWith: ordinary)
        XCTAssertLessThanOrEqual(title.lineHeight, TabStripViewController.tabHeight, "a title fits its tab")
        XCTAssertEqual(TabStripCell.titleFont(focused: true, compatibleWith: largest).pointSize, title.pointSize, "a tab's title")
        XCTAssertEqual(SplitStripCell.titleFont(onScreen: true, compatibleWith: largest).pointSize, title.pointSize, "a split's title")
        // Enough tabs to run past the row's end, where "+N" counts the rest.
        window.traitOverrides.preferredContentSizeCategory = largest.preferredContentSizeCategory
        let strip = showStrip(FakeSideTabs(count: 40, cached: true))
        let count = try XCTUnwrap(strip.view.subviews.compactMap { $0 as? UILabel }.first { $0.text?.hasPrefix("+") == true })
        XCTAssertEqual(count.font.pointSize, UIFont.preferredFont(forTextStyle: .caption2, compatibleWith: ordinary).pointSize, "+N")
        let shown = try XCTUnwrap(strip.collectionView.visibleCells.compactMap { $0 as? TabStripCell }.first { $0.showsOpaquePlate })
        let close = try XCTUnwrap(shown.closeControls.first as? UIButton)
        XCTAssertEqual(close.traitCollection.preferredContentSizeCategory, ordinary.preferredContentSizeCategory, "the ×")
    }

    /// Up to that size the strip's titles still follow the text size.
    func testTheStripsTitlesGrowAtTheOrdinaryTextSizes() {
        let sizes = [UIContentSizeCategory.small, .large, .extraExtraExtraLarge].map {
            TabStripCell.titleFont(focused: true, compatibleWith: UITraitCollection(preferredContentSizeCategory: $0)).pointSize
        }
        XCTAssertLessThan(sizes[0], sizes[1])
        XCTAssertLessThan(sizes[1], sizes[2])
    }

    private func showStrip(_ data: FakeSideTabs, width: CGFloat = 927) -> TabStripViewController {
        let strip = TabStripViewController(dataSource: data)
        let host = UIViewController()
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.addChild(strip)
        host.view.addSubview(strip.view)
        strip.didMove(toParent: host)
        strip.view.frame = CGRect(x: 12, y: 80, width: width, height: 34)
        strip.view.layoutIfNeeded()
        strip.collectionView.layoutIfNeeded()
        return strip
    }

    /// One action reaches the strip twice (its own handler, then the shell's tabs-changed pass):
    /// the second, with nothing new, applies nothing.
    func testTheStripSkipsAReloadThatChangesNothing() {
        let data = FakeSideTabs(count: 3, cached: true)
        let strip = showStrip(data)
        let applied = strip.reloadApplies
        strip.reloadTabs()
        XCTAssertEqual(strip.reloadApplies, applied, "the same tabs, focus and mode: skipped")
        // A tap on another tab: the strip's handler, then the shell's pass.
        data.selectTab(data.regularTabs[1].id)
        strip.reloadTabs()
        strip.reloadTabs()
        XCTAssertEqual(strip.reloadApplies, applied + 1, "one apply per action")
        // The tab left gets a new thumbnail: the strip draws none.
        data.regularTabs[0].thumbnailRevision += 1
        strip.reloadTabs()
        XCTAssertEqual(strip.reloadApplies, applied + 1, "a thumbnail is no change for the strip")
        data.regularTabs[2].title = "Renamed"
        strip.reloadTabs()
        XCTAssertEqual(strip.reloadApplies, applied + 2, "a title change still shows")
        data.otherPaneTabID = data.regularTabs[0].id
        strip.reloadTabs()
        strip.reloadTabs()
        XCTAssertEqual(strip.reloadApplies, applied + 3, "the other pane's tab still shows, once")
        data.showsPrivate = true
        strip.reloadTabs()
        XCTAssertEqual(strip.reloadApplies, applied + 4, "a mode change still shows")
    }

    /// With more tabs than fit, the edges the tabs continue past say how many: "+N" at the trailing
    /// edge at the start, at both edges in the middle.
    func testTheStripCountsTheTabsPastItsEdges() {
        let data = FakeSideTabs(count: 12, cached: true)
        let strip = showStrip(data, width: 500)
        XCTAssertEqual(strip.hiddenCounts.leading, 0)
        // 140 pt tabs in 500 pt: three whole, the fourth cut by the edge.
        XCTAssertEqual(strip.hiddenCounts.trailing, 9)
        strip.collectionView.contentOffset.x = 146 * 4
        strip.collectionView.layoutIfNeeded()
        XCTAssertEqual(strip.hiddenCounts.leading, 4)
        XCTAssertEqual(strip.hiddenCounts.trailing, 5)
        // All in view: no count.
        strip.view.frame.size.width = 12 * 140 + 11 * 6 + 4
        strip.collectionView.contentOffset.x = 0
        strip.view.layoutIfNeeded()
        XCTAssertEqual(strip.hiddenCounts.leading, 0)
        XCTAssertEqual(strip.hiddenCounts.trailing, 0)
    }

    /// Each step's cost as main-thread CPU time (the work done; a loaded host stretches wall time,
    /// not work) and as wall time (which also counts a step that waits on something).
    private func scrollCost(of scroll: UIScrollView, vertical: Bool) async throws -> (count: Int, p95: Duration, max: Duration, wallP95: Duration) {
        scroll.layoutIfNeeded()
        let end = vertical
            ? scroll.contentSize.height - scroll.bounds.height
            : scroll.contentSize.width - scroll.bounds.width
        XCTAssertGreaterThan(end, 500, "50 tabs scroll")
        let step: CGFloat = 4000 / 120
        let frame = Duration.nanoseconds(8_333_333)
        let clock = ContinuousClock()
        var work: [Duration] = []
        var wall: [Duration] = []
        // There and back, twice: rows are made on the first pass and reused after.
        for pass in 0..<4 {
            var offset: CGFloat = pass % 2 == 0 ? 0 : end
            while pass % 2 == 0 ? offset < end : offset > 0 {
                let start = clock.now, cpu = Self.mainThreadCPU()
                offset = pass % 2 == 0 ? min(end, offset + step) : max(0, offset - step)
                scroll.contentOffset = vertical ? CGPoint(x: 0, y: offset) : CGPoint(x: offset, y: 0)
                scroll.layoutIfNeeded()
                work.append(Self.mainThreadCPU() - cpu)
                wall.append(clock.now - start)
                try await Task.sleep(until: start + frame, tolerance: .zero, clock: clock)
            }
        }
        let sorted = work.sorted(), walls = wall.sorted()
        return (sorted.count, sorted[Int(Double(sorted.count) * 0.95)], sorted.last!, walls[Int(Double(walls.count) * 0.95)])
    }

    /// CPU time the calling (main) thread has used.
    private static func mainThreadCPU() -> Duration {
        .nanoseconds(Int64(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)))
    }
}

extension SideTabsViewTests {
    private func control(_ identifier: String, in view: UIView) -> UIControl? {
        if let control = view as? UIControl, control.accessibilityIdentifier == identifier { return control }
        for child in view.subviews { if let found = control(identifier, in: child) { return found } }
        return nil
    }

    /// Private is a mode on wide screens: the sidebar lists one mode's tabs, never both. Its
    /// footer's Private switch is the mode control there (owner, 2026-12-01: "private mode can be
    /// toggled from the side menu"), on while private; no Tabs row.
    func testTheSidebarShowsOneModeWithItsPrivateSwitch() throws {
        let data = FakeSideTabs(count: 3, cached: true)
        data.privateTabs = (0..<2).map { TabGalleryItem(id: UUID(), title: "Private \($0)", url: URL(string: "https://p\($0).example"), isPrivate: true) }
        let sidebar = showSidebar(data, width: SidebarState.expanded.width)
        XCTAssertEqual(cells(sidebar).count, 3, "the regular tabs only")
        let privateSwitch = try XCTUnwrap(control("sideTabs.private", in: sidebar.view), "the Private switch")
        XCTAssertFalse(privateSwitch.accessibilityTraits.contains(.selected), "off while regular")
        XCTAssertNil(control("sideTabs.regular", in: sidebar.view), "no Tabs row")
        data.showsPrivate = true
        sidebar.reloadTabs()
        sidebar.collectionView.layoutIfNeeded()
        XCTAssertEqual(cells(sidebar).count, 2, "the private tabs only")
        XCTAssertTrue(privateSwitch.accessibilityTraits.contains(.selected), "on while private")
        data.showsPrivate = false
        sidebar.reloadTabs()
        sidebar.collectionView.layoutIfNeeded()
        XCTAssertEqual(cells(sidebar).count, 3)
    }

    /// The footer rows at the largest accessibility size: 44 pt each, the glyph inside its 32 pt
    /// tile and the title on one line, as a tab's row (sidebar lane, Codex design round 2).
    func testTheFooterRowsKeepTheirLineAtAccessibilitySizes() throws {
        let data = FakeSideTabs(count: 3, cached: true)
        let sidebar = showSidebar(data, width: SidebarState.expanded.width)
        sidebar.traitOverrides.preferredContentSizeCategory = .accessibilityExtraExtraExtraLarge
        sidebar.view.setNeedsLayout()
        sidebar.view.layoutIfNeeded()
        for id in ["sideTabs.private", "sideTabs.allTabs", "sideTabs.more", "sideTabs.newTab"] {
            let row = try XCTUnwrap(control(id, in: sidebar.view), id)
            row.layoutIfNeeded()
            XCTAssertEqual(row.bounds.height, SideTabMetrics.rowHeight, accuracy: 0.5, "\(id): one 44 pt line")
            let glyph = try XCTUnwrap(subview(UIImageView.self, in: row), id)
            let size = glyph.intrinsicContentSize
            XCTAssertLessThanOrEqual(size.width, SideTabMetrics.tileSize, "\(id): the glyph fits its tile (\(size))")
            XCTAssertLessThanOrEqual(size.height, SideTabMetrics.tileSize, "\(id): the glyph fits its tile (\(size))")
            let label = try XCTUnwrap(subview(UILabel.self, in: row), id)
            XCTAssertEqual(label.numberOfLines, 1, "\(id): one line")
            XCTAssertLessThanOrEqual(label.font.lineHeight, SideTabMetrics.rowHeight, "\(id): the title fits the row")
        }
    }

    /// A tab row's × at the largest accessibility size: no taller than at the largest standard
    /// size, as the title and the footer's glyphs (polish backlog: it grew as tall as the row).
    func testATabRowsCloseStopsGrowingWithTheTitle() throws {
        let data = FakeSideTabs(count: 2, cached: true)
        let sidebar = showSidebar(data, width: SidebarState.expanded.width)
        func closeGlyph(_ size: UIContentSizeCategory) throws -> CGSize {
            sidebar.traitOverrides.preferredContentSizeCategory = size
            sidebar.view.setNeedsLayout()
            sidebar.view.layoutIfNeeded()
            let row = try XCTUnwrap(cells(sidebar).first)
            let close = try XCTUnwrap(row.closeControls.first as? UIButton)
            close.layoutIfNeeded()
            return try XCTUnwrap(close.imageView?.image?.size)
        }
        let normal = try closeGlyph(.large)
        let standard = try closeGlyph(.extraExtraExtraLarge)
        let largest = try closeGlyph(.accessibilityExtraExtraExtraLarge)
        XCTAssertGreaterThan(standard.height, normal.height, "it grows with the text up to the cap")
        XCTAssertEqual(largest.height, standard.height, accuracy: 0.5, "capped at the largest standard size")
        XCTAssertLessThan(largest.height, SideTabMetrics.tileSize, "well inside the 44 pt row")
    }

    /// Right-to-left: the sidebar stands on the right and its rail shows the rows' right end, so
    /// every row mirrors: the tile (or a split's icons) and the own rows' glyphs in the rail,
    /// the title to their left, the × at the far (left) end. No empty paper in the rail.
    func testTheRowsMirrorInRightToLeft() throws {
        let data = FakeSideTabs(count: 2, cached: true)
        let rail = SidebarState.rail.width
        let expanded = SidebarState.expanded.width
        let sidebar = SideTabsViewController(dataSource: data)
        sidebar.traitOverrides.layoutDirection = .rightToLeft
        let host = UIViewController()
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.addChild(sidebar)
        sidebar.view.frame = CGRect(x: 951 - rail, y: 0, width: rail, height: 669)
        host.view.addSubview(sidebar.view)
        sidebar.didMove(toParent: host)
        sidebar.visibleWidth = rail
        sidebar.view.layoutIfNeeded()
        sidebar.collectionView.layoutIfNeeded()
        let shown = sidebar.view.bounds
        let row = try XCTUnwrap(cells(sidebar).first)
        let tile = try XCTUnwrap(subview(SiteIconView.self, in: row))
        let tileFrame = tile.convert(tile.bounds, to: sidebar.view)
        XCTAssertTrue(shown.contains(tileFrame), "the tile shows in the rail (\(tileFrame) in \(shown))")
        XCTAssertEqual(tileFrame.midX, rail / 2, accuracy: 0.5, "centered in the rail")
        for id in ["sideTabs.newTab", "sideTabs.allTabs", "sideTabs.more"] {
            let control = try XCTUnwrap(self.control(id, in: sidebar.view), id)
            let glyph = try XCTUnwrap(subview(UIImageView.self, in: control), id)
            let frame = glyph.convert(glyph.bounds, to: sidebar.view)
            XCTAssertEqual(frame.midX, rail / 2, accuracy: 0.5, "\(id): its glyph in the rail")
        }

        // Expanded: the tile at the right end, the title to its left, the × at the left end.
        sidebar.view.frame = CGRect(x: 951 - expanded, y: 0, width: expanded, height: 669)
        sidebar.visibleWidth = expanded
        sidebar.view.layoutIfNeeded()
        row.layoutIfNeeded()
        let title = try XCTUnwrap(row.contentView.subviews.compactMap { $0 as? UILabel }.first)
        let close = try XCTUnwrap(row.closeControls.first)
        let tileX = tile.convert(tile.bounds, to: row).midX
        XCTAssertEqual(tileX, expanded - rail / 2, accuracy: 0.5)
        XCTAssertLessThanOrEqual(title.frame.maxX, expanded - rail + 0.5, "the title starts left of the tile")
        XCTAssertLessThan(close.frame.maxX, title.frame.minX + 0.5, "the × at the far end")
        XCTAssertEqual(title.effectiveUserInterfaceLayoutDirection, .rightToLeft, "its text set from the tile's side")
    }

    /// A split's row in the rail: the joined icons stand inside the rail's plate with room around
    /// them, so the plate shows as the row's (design review, 2026-12-01: they filled the rail).
    func testASplitRowsIconsLeaveTheRailsPlateShowing() throws {
        let data = FakeSideTabs(count: 2, cached: true)
        let cell = SplitSideCell(frame: CGRect(x: 0, y: 0, width: SidebarState.expanded.width, height: SideTabMetrics.rowHeight))
        window.addSubview(cell)
        window.makeKeyAndVisible()
        let left = data.regularTabs[0], right = data.regularTabs[1]
        let split = TabListSplit(id: UUID(), left: left.id, right: right.id, focused: 0, isOnScreen: false)
        cell.configure(split: split, left: left, right: right, visibleWidth: SidebarState.rail.width, icons: data)
        cell.layoutIfNeeded()
        let icons = cell.iconFrames(in: cell)
        let pair = icons.left.union(icons.right)
        let plate = SideTabMetrics.markFrame(rowHeight: SideTabMetrics.rowHeight, visibleWidth: SidebarState.rail.width)
        XCTAssertGreaterThanOrEqual(pair.minX - plate.minX, 3, "plate shows left of the icons (\(pair) in \(plate))")
        XCTAssertGreaterThanOrEqual(plate.maxX - pair.maxX, 3, "plate shows right of the icons")
        XCTAssertEqual(pair.midX, SidebarState.rail.width / 2, accuracy: 0.5)
        cell.removeFromSuperview()
    }

    /// The strip: one mode's tabs, no switch at its end.
    func testTheStripShowsOneModeWithoutASwitch() throws {
        let data = FakeSideTabs(count: 3, cached: true)
        data.privateTabs = [TabGalleryItem(id: UUID(), title: "Private", url: URL(string: "https://p.example"), isPrivate: true)]
        let strip = TabStripViewController(dataSource: data)
        let host = UIViewController()
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.addChild(strip)
        host.view.addSubview(strip.view)
        strip.didMove(toParent: host)
        strip.view.frame = CGRect(x: 12, y: 80, width: 900, height: 34)
        strip.view.layoutIfNeeded()
        strip.collectionView.layoutIfNeeded()
        XCTAssertEqual(strip.collectionView.numberOfItems(inSection: 0), 3)
        XCTAssertNil(control("tabStrip.private", in: strip.view), "no Private | Tabs at the strip's end")
        data.showsPrivate = true
        strip.reloadTabs()
        strip.collectionView.layoutIfNeeded()
        XCTAssertEqual(strip.collectionView.numberOfItems(inSection: 0), 1, "the private tab only")
        data.showsPrivate = false
        strip.reloadTabs()
        strip.collectionView.layoutIfNeeded()
        XCTAssertEqual(strip.collectionView.numberOfItems(inSection: 0), 3)
    }

    /// The strip's tabs show the short title the gallery and the sidebar show, from the same
    /// `ShortTitles`, at every width a tab takes (the row's share, down to
    /// `FixedChoices.tabStripItemWidth`), on screen (semibold, with ×) or not, and in a split's
    /// entry: the full title while it fits, else the longest short form that fits, never cut while
    /// a short form fits.
    func testStripTitlesAreShortAtEveryWidth() async throws {
        let data = FakeSideTabs(count: 0, cached: true)
        let titles = [
            ("Amazon.com: Apple AirPods Pro (2nd Generation) Wireless Ear Buds with USB-C Charging", "https://www.amazon.com/dp/B0D1XD1ZV3"),
            ("Opinion | The Quiet Return of the Neighborhood Hardware Store - The New York Times", "https://www.nytimes.com/2026/12/01/opinion/hardware.html"),
            ("Swift Concurrency: Updating an App to Use Strict Concurrency Checking | Apple Developer Documentation", "https://developer.apple.com/documentation/swift"),
            ("Short", "https://short.example/"),
        ]
        let items = titles.map { TabGalleryItem(id: UUID(), title: $0.0, url: URL(string: $0.1)) }
        let shortTitles = ShortTitles(writer: nil, conditions: { false })
        let keys = items.map { ShortTitleKey(url: $0.url, title: $0.title) }
        // The rules run at utility priority: on a loaded Mac they take seconds, not milliseconds.
        // Each result posts didChange; wait for the one that leaves every key ready, not for a
        // guessed time (a 5 s poll failed under load, 2026-12-11).
        let ready = expectation(forNotification: ShortTitles.didChange, object: shortTitles) { _ in
            !keys.contains { shortTitles.cached($0) == nil }
        }
        for item in items { shortTitles.prepare(title: item.title, url: item.url, isPrivate: false) }
        await fulfillment(of: [ready], timeout: 30)
        XCTAssertFalse(keys.contains { shortTitles.cached($0) == nil }, "the rules' short titles are ready")

        func label(in view: UIView) -> UILabel? {
            if let label = view as? UILabel, label.text?.isEmpty == false { return label }
            for child in view.subviews { if let found = label(in: child) { return found } }
            return nil
        }
        func measure(_ text: String, _ font: UIFont) -> CGFloat {
            ceil((text as NSString).size(withAttributes: [.font: font]).width)
        }
        var shortened = 0
        let widths = Array(stride(from: CGFloat(FixedChoices.tabStripItemWidth), through: 720, by: 3))
        for (item, key) in zip(items, keys) {
            for focused in [false, true] {
                for width in widths {
                    let cell = TabStripCell(frame: CGRect(x: 0, y: 0, width: width, height: TabStripViewController.touchHeight))
                    cell.configure(item: item, isFocused: focused, isInOtherPane: false, icons: data, shortTitles: shortTitles)
                    cell.layoutIfNeeded()
                    let shown = try XCTUnwrap(label(in: cell.contentView))
                    let font = TabStripCell.titleFont(focused: focused)
                    let room = StripTabContent.titleRoom(
                        in: CGRect(x: 0, y: 0, width: width, height: cell.bounds.height), closeWidth: focused ? Metrics.tapTarget : 0, tile: 22
                    )
                    let expected = ShortTitleBinding.text(full: item.compactTitle, short: shortTitles.cached(key), width: room) { measure($0, font) }
                    XCTAssertEqual(shown.text, expected.shown, "\(item.title) at \(width) pt, focused \(focused)")
                    if !expected.cut {
                        XCTAssertGreaterThanOrEqual(shown.frame.width + 0.5, measure(expected.shown, font), "\(expected.shown) shows whole at \(width) pt")
                    }
                    if expected.shown != item.compactTitle { shortened += 1 }
                }
            }
        }
        XCTAssertGreaterThan(shortened, 0, "narrow tabs show the short form")

        // A split's entry: the focused half's title, the same way.
        let split = TabListSplit(id: UUID(), left: items[0].id, right: items[1].id, focused: 0, isOnScreen: true)
        for width in widths {
            let cell = SplitStripCell(frame: CGRect(x: 0, y: 0, width: width, height: TabStripViewController.touchHeight))
            cell.configure(split: split, left: items[0], right: items[1], icons: data, shortTitles: shortTitles)
            cell.layoutIfNeeded()
            let shown = try XCTUnwrap(label(in: cell.contentView))
            let font = SplitStripCell.titleFont(onScreen: true)
            let room = SplitStripCell.titleRoom(in: CGRect(x: 0, y: 0, width: width, height: cell.bounds.height), closeWidth: Metrics.tapTarget)
            let expected = ShortTitleBinding.text(full: items[0].compactTitle, short: shortTitles.cached(keys[0]), width: room) { measure($0, font) }
            XCTAssertEqual(shown.text, expected.shown, "split at \(width) pt")
            // The combine's landing measures the same text the entry shows.
            let landing = SplitStripCell.rightIconFrame(
                in: cell.contentView.bounds, focused: items[0], shortTitles: shortTitles, onScreen: true, rightToLeft: false
            )
            let icons = SplitStripCell.contentFrames(
                in: cell.contentView.bounds, closeWidth: Metrics.tapTarget, titleWidth: measure(expected.shown, font), rightToLeft: false
            ).icons
            XCTAssertEqual(landing.maxX, icons.maxX, accuracy: 0.5, "the drop lands on the right icon at \(width) pt")
        }
    }

    /// A closed row in the sidebar shrinks to `Motion.closeScale` and fades behind its neighbours
    /// at its position while the rows below rise into its place; non-deleted rows keep their
    /// attributes unchanged, and Reduce Motion fades without scaling.
    func testSideTabsFlowLayoutShrinksAClosedRowInPlace() throws {
        let data = FakeSideTabs(count: 3, cached: true)
        let sidebar = showSidebar(data, width: SidebarState.expanded.width)
        let layout = try XCTUnwrap(sidebar.collectionView.collectionViewLayout as? SideTabsFlowLayout)

        let deletedPath = IndexPath(item: 1, section: 0)
        let keptPath = IndexPath(item: 0, section: 0)
        let deletedFrameBefore = try XCTUnwrap(layout.layoutAttributesForItem(at: deletedPath)?.frame)
        let keptFrameBefore = try XCTUnwrap(layout.layoutAttributesForItem(at: keptPath)?.frame)
        let deletedCenterBefore = CGPoint(x: deletedFrameBefore.midX, y: deletedFrameBefore.midY)
        let keptCenterBefore = CGPoint(x: keptFrameBefore.midX, y: keptFrameBefore.midY)

        // Direct check of the layout's disappearing rule for deleted, Reduce Motion and kept rows.
        let deletedBase = UICollectionViewLayoutAttributes(forCellWith: deletedPath)
        deletedBase.frame = deletedFrameBefore
        let deletedEnd = try XCTUnwrap(layout.disappearingAttributes(base: deletedBase, isDeleted: true, reducedMotion: false))
        XCTAssertEqual(deletedEnd.center, deletedCenterBefore)
        XCTAssertEqual(deletedEnd.size, deletedFrameBefore.size)
        XCTAssertEqual(deletedEnd.transform.a, Motion.closeScale, accuracy: 0.0001)
        XCTAssertEqual(deletedEnd.transform.d, Motion.closeScale, accuracy: 0.0001)
        XCTAssertEqual(deletedEnd.alpha, 0)
        XCTAssertEqual(deletedEnd.zIndex, -1)

        let reducedEnd = try XCTUnwrap(layout.disappearingAttributes(base: deletedBase, isDeleted: true, reducedMotion: true))
        XCTAssertEqual(reducedEnd.center, deletedCenterBefore)
        XCTAssertEqual(reducedEnd.size, deletedFrameBefore.size)
        XCTAssertEqual(reducedEnd.transform, .identity)
        XCTAssertEqual(reducedEnd.alpha, 0)
        XCTAssertEqual(reducedEnd.zIndex, -1)

        let keptBase = UICollectionViewLayoutAttributes(forCellWith: keptPath)
        keptBase.frame = keptFrameBefore
        let keptEnd = try XCTUnwrap(layout.disappearingAttributes(base: keptBase, isDeleted: false, reducedMotion: false))
        XCTAssertEqual(keptEnd.center, keptCenterBefore)
        XCTAssertEqual(keptEnd.size, keptFrameBefore.size)
        XCTAssertEqual(keptEnd.transform, .identity)
        XCTAssertEqual(keptEnd.alpha, 1)
        XCTAssertEqual(keptEnd.zIndex, 0)

        // End-to-end delete update through UICollectionView: `prepare(forCollectionViewUpdates:)`
        // marks the deleted index path, `finalLayoutAttributesForDisappearingItem(at:)` returns
        // the shrunk, faded attributes behind its neighbours, and `finalizeCollectionViewUpdates()`
        // clears the deleted set.
        var observed: [IndexPath: UICollectionViewLayoutAttributes] = [:]
        layout.onDisappearingAttributesForTests = { indexPath, attributes in
            if let attributes { observed[indexPath] = attributes }
        }
        defer { layout.onDisappearingAttributesForTests = nil }

        data.closeTab(data.regularTabs[1].id)
        sidebar.reloadTabs()
        sidebar.collectionView.layoutIfNeeded()

        XCTAssertTrue(layout.deleted.isEmpty, "finalizeCollectionViewUpdates clears deleted index paths")
        if !Motion.prefersCrossfade {
            let liveDeleted = try XCTUnwrap(observed[deletedPath])
            XCTAssertEqual(liveDeleted.center, deletedCenterBefore)
            XCTAssertEqual(liveDeleted.size, deletedFrameBefore.size)
            XCTAssertEqual(liveDeleted.transform.a, Motion.closeScale, accuracy: 0.0001)
            XCTAssertEqual(liveDeleted.transform.d, Motion.closeScale, accuracy: 0.0001)
            XCTAssertEqual(liveDeleted.alpha, 0)
            XCTAssertEqual(liveDeleted.zIndex, -1)
        }
        for path in [keptPath, IndexPath(item: 2, section: 0)] {
            if let liveKept = observed[path] {
                XCTAssertEqual(liveKept.size, keptFrameBefore.size)
                XCTAssertEqual(liveKept.transform, .identity)
                XCTAssertEqual(liveKept.zIndex, 0)
            }
        }
    }
}

/// Tabs for the sidebar and the strip, with an icon each.
@MainActor
final class FakeSideTabs: SideTabsDataSource {
    var regularTabs: [TabGalleryItem]
    var privateTabs: [TabGalleryItem] = []
    var showsPrivate = false
    var tabs: [TabGalleryItem] { showsPrivate ? privateTabs : regularTabs }
    var focusedTabID: UUID?
    var otherPaneTabID: UUID?
    var canOpenInOtherPane = false
    /// Icons are decoded in memory already (`cachedIcon` answers).
    let cached: Bool
    private(set) var loads = 0
    private(set) var askedPixelSizes: Set<Int> = []
    private let icon: SiteIcon

    init(count: Int, cached: Bool) {
        self.cached = cached
        regularTabs = (0..<count).map { index in
            TabGalleryItem(id: UUID(), title: "Tab \(index) - Site\(index)", url: URL(string: "https://site\(index).example/page"))
        }
        focusedTabID = regularTabs.first?.id
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(size: CGSize(width: 60, height: 60), format: format).image { context in
            UIColor.systemOrange.setFill()
            context.fill(CGRect(x: 6, y: 6, width: 48, height: 48))
        }
        icon = SiteIcon(image: image, style: .glyph)
    }

    func cachedIcon(for item: TabGalleryItem, pixelSize: Int) -> SiteIcon? {
        askedPixelSizes.insert(pixelSize)
        return cached ? icon : nil
    }

    func icon(for item: TabGalleryItem, pixelSize: Int) async -> SiteIcon? {
        loads += 1
        return icon
    }

    func selectTab(_ id: UUID) { focusedTabID = id }
    /// As the store: closing the tab on screen shows its neighbour, the tab now in its place.
    func closeTab(_ id: UUID) {
        let index = regularTabs.firstIndex { $0.id == id }
        regularTabs.removeAll { $0.id == id }
        if focusedTabID == id, let index, !regularTabs.isEmpty {
            focusedTabID = regularTabs[min(index, regularTabs.count - 1)].id
        }
    }
    func moveTab(_ id: UUID, to index: Int) {}
    private(set) var newTabs = 0
    func newTab(private isPrivate: Bool) { newTabs += 1 }
    func openInOtherPane(_ id: UUID) {}
}
#endif
