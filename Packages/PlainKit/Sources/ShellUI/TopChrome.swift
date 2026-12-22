import BrowserCore
import CoreGraphics
import Foundation

// The top bar on a wide screen (the Duo's inner screen, iPad-size windows), as plain values free of
// UIKit so `swift test` checks them on macOS. Safari puts its bar there on the Duo's inner screen:
// one row at the top, the page under it at full width (docs/research/safari-duo.md).
//
// Where the system keeps its status items to a corner (the Duo's inner screen: clock and battery in
// the top-trailing corner of an 81 pt safe area), the row sits in that zone, on the status items'
// row and clear of their corner. Where the status bar spans the width, the row sits under it.
// Either way the pill and the bare buttons sit on a band of glass across the top (`TopBand`), which shrinks to a
// slim band with the host while reading; the chrome moves by transform and alpha only, and the
// page's top `obscuredContentInsets` follows the band's visible bottom frame by frame
// (`TopChromeGeometry.pageObscuredTop`), so a fixed header always sits just under the bar.
// Decisions: docs/decisions.md, "Duo inner screen: the bar in the status row", "Duo inner screen:
// a glass band with the host while reading" and "The page's obscured top follows the band".

/// The corner the system's status items keep to, read from the root view's safe area and its
/// corner-adaptive variant (`UIView.edgeInsets(for: .safeArea(cornerAdaptation: .horizontal))`,
/// the guide for bar-like content beside a corner element). Never from the device or the screen.
enum StatusCorner {
    /// The corner as a rect in the root view's coordinates, or nil where the status bar spans the
    /// width (the adapted guide is no shorter than the safe area, or no wider at either side).
    ///
    /// The adapted guide's top is what the row may use beside the corner; its leading or trailing
    /// inset is how far the corner reaches in. The corner then runs from that inset to the edge,
    /// from the adapted top down to the safe area's top.
    static func rect(
        width: CGFloat, safeTop: CGFloat, safeLeft: CGFloat, safeRight: CGFloat,
        adaptedTop: CGFloat, adaptedLeft: CGFloat, adaptedRight: CGFloat
    ) -> CGRect? {
        // Half a point either way is rounding, not a corner.
        let slack: CGFloat = 0.5
        guard width > 0, adaptedTop < safeTop - slack else { return nil }
        let top = max(adaptedTop, 0)
        let height = safeTop - top
        // The side the guide grew on more holds the corner.
        if adaptedRight > safeRight + slack, adaptedRight - safeRight >= adaptedLeft - safeLeft {
            return CGRect(x: width - adaptedRight, y: top, width: adaptedRight - safeRight, height: height)
        }
        if adaptedLeft > safeLeft + slack {
            return CGRect(x: safeLeft, y: top, width: adaptedLeft - safeLeft, height: height)
        }
        return nil
    }

    /// An occlusion region as UIKit reports it (`UIView.ReservedRegion`): its frame, which
    /// includes the margins it keeps around the element for interactive content, and the
    /// element's own rect inside them (the frame less `margins`).
    struct Region: Equatable, Sendable {
        var frame: CGRect
        var reserved: CGRect

        init(frame: CGRect, reserved: CGRect? = nil) {
            self.frame = frame
            self.reserved = reserved ?? frame
        }
    }

    /// What the corner was read from, for the `duo` log.
    enum Source: String, Sendable {
        /// The status items' own occlusion region (the Duo's inner screen, Device Hub's simulator).
        case statusRegion
        /// The corner-adaptive guide alone.
        case guide
        /// The camera the status items wrap, plus `FixedChoices.statusItemsReach`.
        case camera
        /// The guide's reach across, the camera's row up and down.
        case guideAndCamera
        /// Nothing reported yet under a safe area tall enough to hold the row beside the items:
        /// the region assumed at the top-right (`FixedChoices.statusRegionAssumedWidth`).
        case assumed
    }

    /// The corner from everything the system reports, in order:
    /// 1. The status items' own occlusion region (`statusRegion(in:...)`): the most direct word.
    /// 2. The guide (`rect(width:safeTop:...)`), which says how far across the status items reach;
    ///    with a camera they wrap on the same side (`camera(in:...)`), the camera's row up and down:
    ///    the battery ring is drawn around it, the clock beside it (the device: items at y 27–69,
    ///    the camera's middle at 47.8), where a guide band from the screen's top to the safe
    ///    area's (0–81) would put the row above the items.
    /// 3. The camera alone.
    /// 4. None of them under a safe area tall enough to hold the row beside the items
    ///    (`FixedChoices.statusZoneAssumedMinimumTop`): the region assumed (`assumedRegion`), so the
    ///    row never drops under the whole safe area while the regions are on their way.
    static func read(
        width: CGFloat, safeTop: CGFloat, safeLeft: CGFloat, safeRight: CGFloat,
        adaptedTop: CGFloat, adaptedLeft: CGFloat, adaptedRight: CGFloat, occlusions: [Region]
    ) -> (rect: CGRect, source: Source)? {
        if let region = statusRegion(in: occlusions, width: width, safeTop: safeTop) {
            return (region, .statusRegion)
        }
        let guide = rect(
            width: width, safeTop: safeTop, safeLeft: safeLeft, safeRight: safeRight,
            adaptedTop: adaptedTop, adaptedLeft: adaptedLeft, adaptedRight: adaptedRight
        )
        let camera = camera(in: occlusions, width: width, safeTop: safeTop)
        switch (guide, camera) {
        case let (guide?, camera?) where (guide.midX > width / 2) == (camera.midX > width / 2):
            return (CGRect(x: guide.minX, y: camera.minY, width: guide.width, height: camera.height), .guideAndCamera)
        case let (guide?, _):
            return (guide, .guide)
        case let (nil, camera?):
            return (camera, .camera)
        case (nil, nil):
            return assumedRegion(width: width, safeTop: safeTop).map { ($0, .assumed) }
        }
    }

    /// The status items' row where the system has reported nothing yet but the safe area's top is
    /// tall enough to hold the row beside them: the region the Duo's inner screen reports, assumed
    /// at the top-right (`FixedChoices.statusRegionAssumedWidth`), read as `statusRegion` reads
    /// a reported one. Nil under a status bar that spans the width (iPad, 24 to 32 pt).
    static func assumedRegion(width: CGFloat, safeTop: CGFloat) -> CGRect? {
        guard width > 0, safeTop >= CGFloat(FixedChoices.statusZoneAssumedMinimumTop) else { return nil }
        let regionWidth = CGFloat(FixedChoices.statusRegionAssumedWidth)
        let region = Region(frame: CGRect(x: width - regionWidth, y: 0, width: regionWidth, height: safeTop))
        return statusRegion(in: [region], width: width, safeTop: safeTop)
    }

    /// `read` with plain frames (no margins), for tests.
    static func read(
        width: CGFloat, safeTop: CGFloat, safeLeft: CGFloat, safeRight: CGFloat,
        adaptedTop: CGFloat, adaptedLeft: CGFloat, adaptedRight: CGFloat, occlusions: [CGRect]
    ) -> (rect: CGRect, source: Source)? {
        read(
            width: width, safeTop: safeTop, safeLeft: safeLeft, safeRight: safeRight, adaptedTop: adaptedTop,
            adaptedLeft: adaptedLeft, adaptedRight: adaptedRight, occlusions: occlusions.map { Region(frame: $0) }
        )
    }

    /// A region that can hold a corner element: inside the top safe area and wholly within `reach`
    /// of one side edge (true for the trailing side, false for the leading side). Nil for anything
    /// below the safe area's top or further toward the middle (such as the outer screen's Dynamic
    /// Island). The status items' region passes `width / 2` so it may be any width on its side of
    /// the middle because the system widens it for a call or a Live Activity; a camera clear of
    /// the edge keeps the outer-quarter rule (`width * 0.25`) because a camera never widens, and
    /// a region further in is not the camera the status items wrap.
    private static func cornerSide(_ region: Region, width: CGFloat, safeTop: CGFloat, reach: CGFloat) -> Bool? {
        let frame = region.frame
        // A point or two past the safe area's top is rounding (`FixedChoices.statusZoneRounding`).
        let rounding = CGFloat(FixedChoices.statusZoneRounding)
        guard frame.height > 0, frame.minY < safeTop, frame.maxY <= safeTop + rounding else { return nil }
        if frame.minX >= width - reach { return true }
        if frame.maxX <= reach { return false }
        return nil
    }

    /// The row a corner element sits on: centered on it, at least a row high, never above the top.
    private static func band(around rect: CGRect) -> (top: CGFloat, height: CGFloat) {
        let half = max(rect.height, TopChromeGeometry.rowHeight) / 2
        let top = max(0, rect.midY - half)
        return (top, rect.midY + half - top)
    }

    /// The status items' own region: a corner region that reaches the screen's side edge. The
    /// Duo's inner screen reports one (Device Hub's simulator, landscape: 807–951 x 0–82, the
    /// safe area's height, active) around the time, the indicators and the battery ring, which
    /// are drawn at 831–924 x 27–69, as on the device. The frame includes margins kept for
    /// interactive content; the items start `FixedChoices.statusRegionPadding` inside it, or where
    /// the region's own margins say, whichever is further in. The row is centered on the items:
    /// on the region's reserved rect where its margins make that shorter than the frame, else a
    /// row high, `FixedChoices.statusRegionBottomPadding` above the region's bottom (the items'
    /// middle at 48 in 0–82; the frame's own middle, 41, put the row 7 pt above them).
    static func statusRegion(in regions: [Region], width: CGFloat, safeTop: CGFloat) -> CGRect? {
        let padding = CGFloat(FixedChoices.statusRegionPadding)
        for region in regions {
            guard let trailing = cornerSide(region, width: width, safeTop: safeTop, reach: width / 2) else { continue }
            let frame = region.frame
            let reserved = region.reserved
            let rowHeight = TopChromeGeometry.rowHeight
            let items = reserved.height < frame.height - 0.5 ? reserved : CGRect(
                x: reserved.minX, y: frame.maxY - CGFloat(FixedChoices.statusRegionBottomPadding) - rowHeight,
                width: reserved.width, height: rowHeight
            )
            let band = band(around: items)
            if trailing, frame.maxX >= width - 0.5 {
                let left = min(max(region.reserved.minX, frame.minX + padding), width)
                return CGRect(x: left, y: band.top, width: width - left, height: band.height)
            }
            if !trailing, frame.minX <= 0.5 {
                let right = max(min(region.reserved.maxX, frame.maxX - padding), 0)
                return CGRect(x: 0, y: band.top, width: right, height: band.height)
            }
        }
        return nil
    }

    /// The corner around a camera the status items wrap: a corner region clear of the side
    /// edge. The simulator's resizable window reports the Duo's inner camera so (37 pt at
    /// x 885–922, y 29–66 in landscape), its safe area's top (81 pt) clears it, and the clock and
    /// battery ring sit around it. The corner reaches `FixedChoices.statusItemsReach` past the
    /// camera toward the middle (the clock's left edge) and is centered on the camera's row, at
    /// least a row high.
    static func camera(in regions: [Region], width: CGFloat, safeTop: CGFloat) -> CGRect? {
        let reach = CGFloat(FixedChoices.statusItemsReach)
        for region in regions {
            guard let trailing = cornerSide(region, width: width, safeTop: safeTop, reach: width * 0.25) else { continue }
            let camera = region.reserved
            let band = band(around: camera)
            if trailing {
                return CGRect(x: camera.minX - reach, y: band.top, width: width - camera.minX + reach, height: band.height)
            }
            return CGRect(x: 0, y: band.top, width: camera.maxX + reach, height: band.height)
        }
        return nil
    }

    /// The corner from occlusion frames alone (no guide): the status items' region, else a
    /// camera. For tests.
    static func rect(aroundOcclusions frames: [CGRect], width: CGFloat, safeTop: CGFloat) -> CGRect? {
        let regions = frames.map { Region(frame: $0) }
        return statusRegion(in: regions, width: width, safeTop: safeTop) ?? camera(in: regions, width: width, safeTop: safeTop)
    }
}

/// Where the top bar and the strip under it sit, expanded and collapsed, in the root view's
/// coordinates. The pages start at the root view's top edge under a top bar, so the insets are
/// measured from there too.
struct TopChromeGeometry: Equatable {
    /// The root view's width.
    var width: CGFloat
    /// The safe area's top: under every status item.
    var safeTop: CGFloat
    /// The corner the status items keep to (`StatusCorner`), nil under a full-width status bar.
    var corner: CGRect?
    /// The strip's height under the bar, 0 when it does not show.
    var stripHeight: CGFloat

    init(width: CGFloat, safeTop: CGFloat, corner: CGRect? = nil, stripHeight: CGFloat) {
        self.width = width
        self.safeTop = safeTop
        self.stripHeight = stripHeight
        // A corner too thin to hold the row's controls beside it is a full-width status bar.
        if let corner, corner.width > 0, corner.height > 0, corner.minX > 0 || corner.maxX < width {
            self.corner = corner
        } else {
            self.corner = nil
        }
    }

    /// The bar's row: one 44 pt control high.
    static var rowHeight: CGFloat { CGFloat(FixedChoices.topBarHeight) }
    /// Between a full-width status bar and the row.
    static let topGap: CGFloat = 2
    /// Between the row and the strip, and under the lowest of them.
    static let gap: CGFloat = 4
    /// Between the screen's (the lane's) edges and the capsules, the pill and the strip:
    /// `Spacing.m`.
    static let edgeMargin: CGFloat = 12
    /// Between the row's end and the status items' left edge (`FixedChoices.statusItemsGap`).
    static var cornerGap: CGFloat { CGFloat(FixedChoices.statusItemsGap) }
    /// The collapsed pill's size relative to the expanded one.
    static var compactScale: CGFloat { CGFloat(FixedChoices.topBarCollapsedScale) }

    /// The row sits in the status zone, beside the status items, rather than under it.
    var isInStatusZone: Bool { corner != nil }

    /// The row's top (the pill's and the buttons'). In the status zone: centered on the corner's
    /// middle, never above the corner's top; under a full-width status bar: just under it.
    var rowTop: CGFloat {
        guard let corner else { return safeTop + Self.topGap }
        return max(corner.midY - Self.rowHeight / 2, corner.minY)
    }

    /// The row's bottom.
    var rowBottom: CGFloat { rowTop + Self.rowHeight }

    /// How far the row keeps from the leading and trailing edges of the root view: past the
    /// corner and `cornerGap`, or 0 where nothing is in the way.
    var rowClearance: (leading: CGFloat, trailing: CGFloat) {
        guard let corner else { return (0, 0) }
        let onTrailing = corner.midX > width / 2
        let clearance = onTrailing ? width - corner.minX + Self.cornerGap : corner.maxX + Self.cornerGap
        return onTrailing ? (0, clearance) : (clearance, 0)
    }

    /// Where the row's pieces land in `lane` (the chrome lane's x range), as the top bar's
    /// constraints place them (`makeTopBarConstraints`): the button bar from the lane's margin to
    /// the status corner's clearance, its two capsules (`leadingCapsule` and `trailingCapsule`
    /// wide) at its ends; the address pill as wide as the room between them allows, up to
    /// `FixedChoices.topBarPillMaxWidth`, then as near the lane's center as that leaves it (beside a
    /// status corner the center comes first, `arrangeTopBar`; its leading capsule there is Back,
    /// Forward and the pair). For
    /// tests: the device's numbers in both orientations.
    func rowFrames(
        lane: ClosedRange<CGFloat>, leadingCapsule: CGFloat, trailingCapsule: CGFloat
    ) -> (leadingCapsule: CGRect, pill: CGRect, trailingCapsule: CGRect) {
        let clearance = rowClearance
        let margin = Self.edgeMargin
        let gap = ChromeGeometry.gap
        let barStart = max(lane.lowerBound + margin, clearance.leading)
        let barEnd = min(lane.upperBound - margin, width - clearance.trailing)
        let pillStart = max(barStart, barStart + leadingCapsule + gap)
        let pillEnd = min(barEnd, barEnd - trailingCapsule - gap)
        let middle = (lane.lowerBound + lane.upperBound) / 2
        var room = pillEnd - pillStart
        // Beside a status corner the middle comes first, down to the least width.
        if corner != nil {
            let even = 2 * min(middle - pillStart, pillEnd - middle)
            room = max(even, min(room, CGFloat(FixedChoices.topBarPillCenteredMinWidth)))
        }
        let pillWidth = max(0, min(CGFloat(FixedChoices.topBarPillMaxWidth), room))
        let centered = middle - pillWidth / 2
        let pillX = min(max(centered, pillStart), pillEnd - pillWidth)
        let height = Self.rowHeight
        return (
            CGRect(x: barStart, y: rowTop, width: leadingCapsule, height: height),
            CGRect(x: pillX, y: rowTop, width: pillWidth, height: height),
            CGRect(x: barEnd - trailingCapsule, y: rowTop, width: trailingCapsule, height: height)
        )
    }

    /// The tab row's frame in `lane` (`DuoLayout.stripLane`), under the controls (`placeStrip`):
    /// the lane's whole width less its margins, the band's side insets. The tabs share it
    /// (docs/research/tab-model-2026-11-30.md, 1.3.3).
    func stripFrame(lane: ClosedRange<CGFloat>) -> CGRect {
        let full = max(0, lane.upperBound - lane.lowerBound - 2 * Self.edgeMargin)
        return CGRect(x: lane.lowerBound + Self.edgeMargin, y: stripTop, width: full, height: stripHeight)
    }

    /// The strip's top: under the row, and in the status zone under the status items too, so the
    /// strip always spans its lane, right under the clock and battery (owner, on the
    /// device: "The tabs should go all the way to under the status bar icons"). It never stops
    /// short beside the corner: a strip cut where the status items begin read as broken. On the
    /// device the corner is the row's height around the camera, so this is the row's bottom + 4.
    ///
    /// Under the status items it keeps `FixedChoices.tabStripStatusGap` from their bottom, more
    /// than the gap under the row: their backing reaches below the region the system reports,
    /// and the strip's edge must never sit under it. A corner that already runs down to the safe
    /// area's top (the guide's band, which holds the items and their backing) needs only the
    /// row's gap under it.
    var stripTop: CGFloat {
        guard let corner else { return rowBottom + Self.gap }
        let underItems = min(corner.maxY + CGFloat(FixedChoices.tabStripStatusGap), max(corner.maxY, safeTop) + Self.gap)
        return max(rowBottom + Self.gap, underItems)
    }

    /// The bottom of the expanded chrome: the row, or the strip under it.
    var expandedBottom: CGFloat {
        (stripHeight > 0 ? stripTop + stripHeight : rowBottom) + Self.gap
    }

    /// The collapsed band's bottom: the page's top boundary and obscured top while reading
    /// (`obscuredInset`). In the status zone it is the status row's (the row's or
    /// the status items', whichever is lower) + `gap`, so the band reads as one with the status
    /// items and the host sits on their row; under a full-width status bar, the host's row
    /// (`FixedChoices.topBandHostRow`) under it. Safari's collapsed band on the inner screen: 45 pt,
    /// with the status bar hidden (docs/research/safari-duo-top.md).
    ///
    /// In the status zone the status items fade out as the bar collapses
    /// (`hidesStatusItemsWhileReading`, owner 2026-12-01), so the collapsed band is Safari's slim
    /// band with the host alone (`FixedChoices.topBandCollapsedWithoutStatus`), reached on the
    /// collapse's own progress (`bandTranslation`).
    var collapsedBandBottom: CGFloat {
        if hidesStatusItemsWhileReading { return CGFloat(FixedChoices.topBandCollapsedWithoutStatus) }
        return statusRowBandBottom
    }

    /// The status items fade out while reading: they keep to a corner of the bar's own row.
    var hidesStatusItemsWhileReading: Bool { isInStatusZone && FixedChoices.topBarHidesStatusItemsWhileReading }

    /// The band's bottom under the status row with the status items showing: the status row's (the
    /// row's or the items', whichever is lower) + `gap`; under a full-width status bar, the host's
    /// row under it.
    var statusRowBandBottom: CGFloat {
        guard let corner else { return safeTop + CGFloat(FixedChoices.topBandHostRow) }
        return max(rowBottom, corner.maxY) + Self.gap
    }

    /// The expanded band's bottom: the glass behind the row, and the strip under it when it
    /// shows. Never above the row band's.
    var expandedBandBottom: CGFloat { max(expandedBottom, rowBandBottom) }

    /// The host's vertical center in the collapsed band: on the status row in the status zone, or
    /// in the slim band's host row once the status items go with the collapse; in the middle of
    /// the host's row under a full-width status bar.
    var hostCenterY: CGFloat {
        if hidesStatusItemsWhileReading {
            return collapsedBandBottom - Self.gap - CGFloat(FixedChoices.topBandHostRow) / 2
        }
        return isInStatusZone ? rowTop + Self.rowHeight / 2 : safeTop + CGFloat(FixedChoices.topBandHostRow) / 2
    }

    /// The band's vertical translation at collapse `progress`: its bottom edge rises from the
    /// expanded chrome's bottom to the collapsed band's (none when they are the same: one tab, the
    /// status zone). Past 1 the band stays: under a top bar the chrome never hides
    /// (docs/state-rules.md, "Duo inner screen (top bar)").
    func bandTranslation(progress: CGFloat) -> CGFloat {
        bandTranslation(reading: progress, strip: progress)
    }

    /// The band's bottom without the strip: under the row, never above the collapsed band's.
    var rowBandBottom: CGFloat { max(rowBottom + Self.gap, statusRowBandBottom) }

    /// Where the strip's reveal ends (`stripReveal`): the page's obscured top, or the status row's
    /// band where the status items go with the collapse, so the strip still follows the page's top
    /// over its own height there (the slim band under it is the collapse's, not the strip's).
    var stripRevealFloor: CGFloat { hidesStatusItemsWhileReading ? statusRowBandBottom : obscuredInset }

    /// The band's vertical translation for the bar's collapse (`reading`) and the strip's progress
    /// toward gone (`strip`, `stripProgress`) apart: the strip going (a page scrolled past its top)
    /// takes away only the strip's part, so an expanded bar mid-page keeps its row on glass. Under a
    /// full-width status bar the row reaches below the collapsed band; in the status zone the two
    /// are the same, so there only the strip's part moves.
    func bandTranslation(reading: CGFloat, strip: CGFloat) -> CGFloat {
        let r = min(max(reading, 0), 1)
        let s = max(min(max(strip, 0), 1), r)
        return -(expandedBandBottom - rowBandBottom) * s - (rowBandBottom - collapsedBandBottom) * r
    }

    /// How far the band's bottom comes down over the page as the bar goes from collapse `from` to
    /// `to` (0 expanded, 1 collapsed; the row's part only, `rowBandBottom` above
    /// `collapsedBandBottom`): 0 when it rises. The page's scroll range does not follow the band,
    /// so without a push the growing band would cover the lines
    /// the reader was on (owner, 2026-12-01). The strip's part is `stripGrowth`'s; at the page's
    /// top it rides on the page's own top (`stripReveal`) and pushes nothing.
    func bandGrowth(from: CGFloat, to: CGFloat) -> CGFloat {
        let a = min(max(from, 0), 1), b = min(max(to, 0), 1)
        return max(0, a - b) * (rowBandBottom - collapsedBandBottom)
    }

    /// How far the band's bottom comes down over the page as the strip's share goes from `from` to
    /// `to` (its progress as drawn, `max(strip, reading)`; 1 tucked): the strip's part of the band
    /// only, the row's is `bandGrowth`'s. 0 when it goes under. Mid-page the strip comes back with
    /// the bar on a move up (docs/decisions.md, "The tabs come back on a move up"), and the lines
    /// the reader was on stay just under it, as with the row.
    func stripGrowth(from: CGFloat, to: CGFloat) -> CGFloat {
        guard stripHeight > 0 else { return 0 }
        let a = min(max(from, 0), 1), b = min(max(to, 0), 1)
        return max(0, a - b) * (expandedBandBottom - rowBandBottom)
    }

    /// The strip's progress (1 tucked) that puts the band's visible bottom at `bottom` with the
    /// collapse at `reading`, never further out than all the way, never further under than the
    /// field (`bandTranslation` draws `max(strip, reading)`). A finger moving up mid-page brings the
    /// strip out by this, so the band's bottom moves with the page under the finger and never
    /// covers the lines it brings down (`followUpwardDrag`).
    func strip(forBandBottom bottom: CGFloat, reading: CGFloat) -> CGFloat {
        let part = expandedBandBottom - rowBandBottom
        let r = min(max(reading, 0), 1)
        guard stripHeight > 0, part > 0 else { return r }
        let s = (expandedBandBottom - (rowBandBottom - collapsedBandBottom) * r - bottom) / part
        return min(max(s, r), 1)
    }

    /// Where a page at `offset` goes as the band grows by `growth` over it (`bandGrowth`): down by
    /// as much, so its first visible line stays just under the band, never past its top
    /// (`start`, its rest under the expanded bar). A page at its top is already clear of the band.
    static func pushedOffset(_ offset: CGFloat, start: CGFloat, growth: CGFloat) -> CGFloat {
        guard growth > 0, offset > start else { return offset }
        return max(start, offset - growth)
    }

    /// How much of the strip a page scrolled to `offset` (its scroll view's `contentOffset.y`)
    /// allows: 1 while the page's top is in view (it starts under the strip, at `expandedInset`),
    /// 0 once it has scrolled the strip's height and its top is at the slim band's bottom
    /// (`obscuredInset`), in between in step with the page. A strip latched tucked mid-page
    /// (`StripTuck`: the page left its top on its own, a coast, a restored position) follows this:
    /// it comes back with the page's top, or with the bar on the reader's move up. 1 without
    /// a strip. `rest`: where that scroll view's page rests at its top (its
    /// `-adjustedContentInset.top`), `-expandedInset` once the bar's inset is applied.
    func stripReveal(offset: CGFloat, rest: CGFloat? = nil) -> CGFloat {
        let travel = expandedInset - stripRevealFloor
        guard stripHeight > 0, travel > 0 else { return 1 }
        let scrolled = offset - (rest ?? -expandedInset)
        return min(max(1 - scrolled / travel, 0), 1)
    }


    /// The pill's vertical translation and scale at collapse `progress` (0 expanded, 1 collapsed),
    /// for a transform about its center: its text shrinks to the host's size and moves to the
    /// host's row while the pill fades (`pillAlpha`), so the address reads as one text growing
    /// small. Past 1 nothing changes: the band stays.
    func pillTransform(progress: CGFloat) -> (translationY: CGFloat, scale: CGFloat) {
        let p = min(max(progress, 0), 1)
        let scale = 1 - (1 - Self.compactScale) * p
        let restCenter = rowTop + Self.rowHeight / 2
        return ((hostCenterY - restCenter) * p, scale)
    }

    /// The pill's opacity: whole until `FixedChoices.addressHandoffPillFade` begins, gone by 40% of
    /// the collapse. Under it the host's capsule and text are already whole (`hostAlpha`) and sit
    /// exactly where the pill's shell and text are at every step (`hostShellSize`, `hostScale`), so
    /// the pill fades off a host that is all there and the handoff reads as one pill shrinking.
    /// Mirrored curves left the capsule nearly empty for a frame or two: the pill's glass keeps
    /// covering what is under it while it fades, so a host fading in under it showed only once the
    /// pill was gone (design review, 2026-11-28; 30 fps strips, 2026-11-29).
    static func pillAlpha(progress: CGFloat) -> CGFloat {
        1 - smoothstep(CGFloat(FixedChoices.addressHandoffPillFade.lowerBound), CGFloat(FixedChoices.addressHandoffPillFade.upperBound), progress)
    }

    /// The host's opacity in the band, its capsule and text alike: whole by
    /// `FixedChoices.addressHandoffHostWhole` of the collapse, before the pill above it starts to
    /// fade, and gone again on the way back only once the pill is whole over it.
    static func hostAlpha(progress: CGFloat) -> CGFloat {
        smoothstep(0, CGFloat(FixedChoices.addressHandoffHostWhole), progress)
    }

    /// The host capsule's on-screen size at `progress`: exactly the pill's shell (`pill`, as the
    /// pill itself shrinks) until the pill is gone (`handoffEnd`), then from there to its own
    /// (`host`) by 1. Blended from 0, the capsule under the pill had already left the pill's shape
    /// when the pill went, so the swap showed as a change of shape (design review, round 2).
    static func hostShellSize(progress: CGFloat, pill: CGSize, host: CGSize) -> CGSize {
        let p = min(max(progress, 0), 1)
        let s = 1 - (1 - compactScale) * p
        let u = hostSettle(progress: p)
        return CGSize(
            width: pill.width * s * (1 - u) + host.width * u,
            height: pill.height * s * (1 - u) + host.height * u
        )
    }

    /// Where the handoff is over: the pill gone (`FixedChoices.addressHandoffPillFade`).
    static var handoffEnd: CGFloat { CGFloat(FixedChoices.addressHandoffPillFade.upperBound) }

    /// How far the host has gone from the pill's place and shape to its own: 0 until the pill is
    /// gone (`handoffEnd`), 1 at the end of the collapse, linear in between.
    static func hostSettle(progress: CGFloat) -> CGFloat {
        min(max((progress - handoffEnd) / (1 - handoffEnd), 0), 1)
    }

    /// The host's scale at `progress`, relative to its own (collapsed) size: the pill's text
    /// size at that moment, so the host grows out of it on the way back. `textRatio`: the pill's
    /// font size over the host's (`1 / compactScale` when the host's size is the pill's times
    /// that exactly; the host's font is rounded to a whole point, so the views pass their own).
    static func hostScale(progress: CGFloat, textRatio: CGFloat = 1 / compactScale) -> CGFloat {
        let p = min(max(progress, 0), 1)
        return (1 - (1 - compactScale) * p) * textRatio
    }

    private static func smoothstep(_ from: CGFloat, _ to: CGFloat, _ value: CGFloat) -> CGFloat {
        let t = min(max((value - from) / (to - from), 0), 1)
        return t * t * (3 - 2 * t)
    }

    /// The buttons' transform at `progress`, about their own center: the pill's rise and the
    /// pill's shrink about the pill's center (`pillOffset`: the pill's center from the buttons'
    /// center, both untransformed), so the buttons ride with the pill and the row reads as one bar
    /// shrinking. Rising half a row on their own while the pill rose and shrank faster, they sat
    /// below it near the handoff and the bar read as two rows for a few frames (design review,
    /// 2026-12-02).
    func buttonsTransform(progress: CGFloat, pillOffset: CGPoint) -> CGAffineTransform {
        let move = pillTransform(progress: progress)
        let s = move.scale
        return CGAffineTransform(a: s, b: 0, c: 0, d: s, tx: pillOffset.x * (1 - s), ty: pillOffset.y * (1 - s) + move.translationY)
    }

    /// The buttons' opacity at `progress`: gone when the pill hands the address to the band's host
    /// (`handoffEnd`), so no button outlives the bar it sat in while the host settles into the
    /// slim band.
    static func buttonsAlpha(progress: CGFloat) -> CGFloat {
        1 - min(max(progress / handoffEnd, 0), 1)
    }

    /// The line the strip tucks under while the bar collapses: the band's bottom without the
    /// strip (`rowBandBottom`). A clip there cuts the strip, so whatever of it has risen past the
    /// line is not drawn: it goes under the row's band rather than fading (glass does not follow
    /// a fade reliably on the device). In the status zone it is the status row's bottom, so no
    /// frame shows the strip over the clock. Docs: docs/research/strip-collapse.md.
    var stripClipTop: CGFloat { rowBandBottom }

    /// The strip's rise for the bar's collapse (`reading`) and the strip's progress toward tucked
    /// (`strip`, `StripTuck`): the band's own translation, so the strip rides on the band's bottom
    /// edge, its bottom `gap` above the band's at every frame (no page shows between them, and the
    /// strip never hangs below the glass). Once the strip's part is done its bottom is `gap` above
    /// the clip line: all of it is under. Under a full-width status bar the band's row part
    /// carries on alone, with the strip already under the line.
    func stripTranslation(reading: CGFloat, strip: CGFloat) -> CGFloat {
        guard stripHeight > 0 else { return 0 }
        return bandTranslation(reading: reading, strip: strip)
    }

    /// `stripTranslation` with the bar and the strip at the same progress (the strip following
    /// the field, unlatched).
    func stripTranslation(progress: CGFloat) -> CGFloat {
        stripTranslation(reading: progress, strip: progress)
    }

    /// The strip's top as drawn: where it is, or the clip line once it has passed it.
    func stripVisibleTop(reading: CGFloat, strip: CGFloat) -> CGFloat {
        max(stripTop + stripTranslation(reading: reading, strip: strip), stripClipTop)
    }

    /// The strip's opacity for the share of it still below the clip line: whole while most of it
    /// shows, then softening to nothing before the last of it goes under
    /// (`FixedChoices.stripTuckFade`), so a tab cut by the line never shows as a fragment under
    /// the pill, on its way under or on its way out.
    static func stripAlpha(visible: CGFloat) -> CGFloat {
        let fade = FixedChoices.stripTuckFade
        return smoothstep(CGFloat(fade.lowerBound), CGFloat(fade.upperBound), visible)
    }

    /// The share of the strip's height still below the clip line (1 all of it, 0 none: the strip
    /// is hidden, so its glass draws nothing while reading). 1 for a geometry without a strip (one
    /// read before the strip came, which has nothing to clip).
    func stripVisibleFraction(reading: CGFloat, strip: CGFloat) -> CGFloat {
        guard stripHeight > 0 else { return 1 }
        let bottom = stripTop + stripHeight + stripTranslation(reading: reading, strip: strip)
        return min(max((bottom - stripVisibleTop(reading: reading, strip: strip)) / stripHeight, 0), 1)
    }

    /// The page's least obscured top inset: the collapsed band's bottom, its obscured top while
    /// reading and the floor of `pageObscuredTop` (CSS `svh`'s viewport, `minimumViewportInset`).
    /// At the page's top the first line starts under the expanded chrome (`expandedInset`,
    /// `setPageTopStart`, `UIScrollView.keepPageTopUnderBar`).
    var obscuredInset: CGFloat { collapsedBandBottom }

    /// The page's obscured top (`obscuredContentInsets.top`) for the band as drawn: its visible
    /// bottom at collapse `reading` and strip progress `strip` (`bandTranslation`), every frame of
    /// a collapse, a regrow and a held finger, as Safari feeds WebKit its bar's live height. So a
    /// fixed or sticky header always sits just under the visible bar, never under it (owner,
    /// 2026-12-02), and whatever WebKit paints in the inset above such a header (its fixed color
    /// extension) is behind the band's glass. Never above the collapsed band, never below the
    /// expanded one. Decisions: docs/decisions.md, "The page's obscured top follows the band".
    func pageObscuredTop(reading: CGFloat, strip: CGFloat) -> CGFloat {
        let bottom = expandedBandBottom + bandTranslation(reading: reading, strip: strip)
        return min(max(bottom, obscuredInset), expandedBandBottom)
    }

    /// The expanded chrome's height over the page: where the page's first line rests (the scroll
    /// range's start). In the status zone never above the corner's bottom, so the page's first
    /// line at rest starts clear of the clock; never above the obscured inset.
    var expandedInset: CGFloat { max(expandedBandBottom, corner?.maxY ?? 0) }

    /// The largest viewport inset (`maximumViewportInset`, CSS `svh`): the expanded chrome, and
    /// strictly larger than the obscured inset, as WebKit wants.
    var maximumViewportInset: CGFloat { max(expandedInset, obscuredInset + 1) }

    /// The share of `screen` the chrome covers at rest (`collapsed` false) or while reading: the
    /// page's first line at rest, its obscured inset while reading, across the full width. For
    /// the design record and tests.
    func chromeShare(of screen: CGSize, collapsed: Bool) -> CGFloat {
        guard screen.width > 0, screen.height > 0 else { return 0 }
        return (collapsed ? obscuredInset : expandedInset) / screen.height
    }
}

/// What the collapsed top band says (`TopBand`): the page's site, nothing else.
enum TopBandHost {
    /// `host` as Safari shows it while reading: without "www." and a trailing dot, no scheme,
    /// path or query ("www.apple.com" reads "apple.com", as in the owner's recording). Never cut
    /// to the registrable domain: without the public suffix list that makes "alice.github.io"
    /// read "github.io", the hosting service instead of the site (Codex review), and Safari keeps
    /// "developer.apple.com" whole too.
    static func baseDomain(_ host: String) -> String {
        var host = host.lowercased()
        if host.hasSuffix(".") { host.removeLast() }
        if host.hasPrefix("www."), host.count > 4 { host.removeFirst(4) }
        return host
    }
}

/// The strip's progress toward tucked under the row's band (0 out, 1 tucked), from the address
/// field's own collapse progress, so the field, the band and the strip move as one
/// (docs/research/strip-collapse.md).
///
/// Once the field has fully collapsed with the page's top out of view the strip is *latched*: the
/// page moving on its own (a coast, the page's own scroll) never brings it out mid-page; it comes
/// out as the page's top comes back into view (`TopChromeGeometry.stripReveal`, 1:1 with the page).
/// The reader's ask releases the latch and the strip comes back with the bar: a move up the page
/// (`FixedChoices.stripRevealDragTravel`, an upward flick; owner, 2026-12-18, as Safari), a tap on
/// the band, the pointer on it, a drag arriving, another tab shown.
struct StripTuck: Equatable {
    /// The strip stays tucked until the page's top is in view or the reader asks for it.
    private(set) var isLatched = false
    /// After a release with the bar part way collapsed: the strip's progress is the field's times
    /// this (at least 1, at most 1 in all), so it starts from where it is and arrives out with the
    /// bar, without a jump. 1 once the field is out.
    private var lead: CGFloat = 1
    /// The field's progress last fed: the latch closes as the field *arrives* at collapsed, so a
    /// release at the slim band is not undone by the next frame.
    private var lastCollapse: CGFloat = 0
    /// The page's share last fed: a collapsed bar whose page leaves its top latches too.
    private var lastReveal: CGFloat = 1
    /// The reader asked for the strip (`release`): it stays out mid-page until reading resumes
    /// (the field collapses again) or the page's top is back.
    private var isAsked = false
    /// While latched: the strip's progress from the page alone (the field may hold it further
    /// under). `1 - reveal` when reading latched it; when the page left its top without the
    /// field it starts from where the strip was and goes on with the page from there: all under
    /// once the page has left by the strip's height, all out at the page's top.
    private var page: CGFloat = 0
    /// The strip's progress last returned.
    private var lastStrip: CGFloat = 0
    /// Latched with the page already all the way off its top and the field still springing back
    /// out (a drag reversed and let go mid-page): the strip's and the field's progress then. The
    /// strip finishes going under as the field comes out, in the same spring. `settleField` 0:
    /// nothing to finish.
    private var settleStrip: CGFloat = 0
    private var settleField: CGFloat = 0
    /// While a release brings the strip out with the field already out (`release`, the strip's
    /// own spring, `Motion.stripRelease`): the part of the strip still under, as that spring has it
    /// on screen now. The strip is never further out than this, so a drag, a scroll or the bar's
    /// spring that starts during the release takes over from where the strip is drawn: nothing
    /// jumps, and the band, the clip and the fade all follow the one progress. 0 once it is out.
    var releaseCarry: CGFloat = 0
    /// While the reader's finger brings the strip out mid-page (`follow(finger:)`): the strip's
    /// progress the finger has reached, so the band's bottom never runs ahead of the page under
    /// the finger. The strip is never further under than the field. Nil otherwise.
    private(set) var fingerStrip: CGFloat?

    /// Feeds the field's collapse (`collapse`, 0 to 1) and how much of the strip the page's scroll
    /// position allows (`reveal`, 1 at the page's top); returns the strip's progress.
    /// `pageAlone`: no finger is on the page and the field rests expanded or is on its way there,
    /// so from here the page moves without the field.
    mutating func update(collapse: CGFloat, reveal: CGFloat, pageAlone: Bool = false) -> CGFloat {
        let p = min(max(collapse, 0), 1)
        let r = min(max(reveal, 0), 1)
        if p <= 0 { lead = 1 }
        if r >= 1 {
            isLatched = false
            isAsked = false
            page = 0
            settleField = 0
            fingerStrip = nil
        } else if p >= 1, fingerStrip.map({ $0 >= 1 }) ?? true, lastCollapse < 1 || lastReveal >= 1 || lastStrip < 1 {
            // The field arrived collapsed, or a strip the finger held out arrived tucked with it.
            isLatched = true
            isAsked = false
            lead = 1
            page = 1 - r
            settleField = 0
            fingerStrip = nil
        } else {
            if pageAlone, !isLatched, !isAsked {
                // The finger is off a page that is not at its top, and the field is out or
                // springing back out: a short nudge let go, a coast after it, a page that came
                // back scrolled (Back, a reload) or scrolled itself. Nobody asked for the strip
                // there, so from where it is it follows the page: under as the page leaves, out
                // with the page's top.
                isLatched = true
                page = lastStrip
                if r <= 0 {
                    settleStrip = lastStrip
                    settleField = p
                }
            }
            if isLatched {
                if r <= 0 {
                    // All the way off its top: under, at once or with the field's way out.
                    page = settleField > 0 ? 1 - (1 - settleStrip) * min(1, p / settleField) : 1
                    if p <= 0 { settleField = 0 }
                } else {
                    settleField = 0
                    if r < lastReveal, lastReveal > 0 {
                        page = 1 - (1 - page) * r / lastReveal
                    } else if r > lastReveal, lastReveal < 1 {
                        page *= (1 - r) / (1 - lastReveal)
                    }
                }
            }
        }
        // Under the finger the strip is where the finger has brought it, and comes out with the
        // page's top like a latched one as that comes into view.
        let unlatched = fingerStrip.map { max(p, min($0, 1 - r)) } ?? min(1, p * lead)
        let strip = max(isLatched ? max(p, min(max(page, 0), 1)) : unlatched, min(max(releaseCarry, 0), 1))
        lastCollapse = p
        lastReveal = r
        lastStrip = strip
        return strip
    }

    /// The reader asked for the tabs, with the field at `collapse` and the strip at `current`:
    /// the strip follows the field again from where it is, arriving out with it.
    mutating func release(current: CGFloat, collapse: CGFloat) {
        let p = min(max(collapse, 0), 1)
        let s = min(max(current, 0), 1)
        fingerStrip = nil
        isLatched = false
        isAsked = true
        settleField = 0
        lead = p > 0 ? max(1, s / p) : 1
    }

    /// The reader's finger, moving up the page, has brought the strip to `strip` (0 out, 1
    /// tucked): the latch is released (the reader asked, as with a tap on the band) and the strip
    /// is where the finger puts it until `endFinger`.
    mutating func follow(finger strip: CGFloat) {
        isLatched = false
        isAsked = true
        settleField = 0
        lead = 1
        fingerStrip = min(max(strip, 0), 1)
    }

    /// The finger lifted: the strip follows the field again from where it is (`release`, or the
    /// field's way back under), never jumping.
    mutating func endFinger() {
        fingerStrip = nil
    }

    /// Forgets everything (the strip went away).
    mutating func reset() {
        self = StripTuck()
    }
}
