import BrowserCore
import CoreGraphics
import Foundation

// The top bar on a wide screen (the Duo's inner screen, iPad-size windows), free of UIKit so `swift test` checks it on macOS.
//
// Where the system keeps its status items to a corner, the row sits on their row, clear of the corner; under a status bar that
// spans the width, the row sits below it. The pill and the bare buttons sit on a band of glass (`TopBand`), which shrinks to a
// slim band with the host while reading. The chrome moves by transform and alpha only, and the page's top
// `obscuredContentInsets` follows the band's visible bottom frame by frame (`TopChromeGeometry.pageObscuredTop`).
// Decisions: docs/decisions.md, "Duo inner screen: the bar in the status row", "Duo inner screen: a glass band with the host
// while reading" and "The page's obscured top follows the band".

/// The corner the system's status items keep to, read from the root view's safe area and its corner-adaptive variant
/// (`UIView.edgeInsets(for: .safeArea(cornerAdaptation: .horizontal))`). Never from the device or the screen.
enum StatusCorner {
    /// The corner in the root view's coordinates, or nil where the status bar spans the width. The adapted guide's top is what
    /// the row may use beside the corner; its leading or trailing inset is how far the corner reaches in.
    static func rect(
        width: CGFloat, safeTop: CGFloat, safeLeft: CGFloat, safeRight: CGFloat,
        adaptedTop: CGFloat, adaptedLeft: CGFloat, adaptedRight: CGFloat
    ) -> CGRect? {
        let slack: CGFloat = 0.5
        guard width > 0, adaptedTop < safeTop - slack else { return nil }
        let top = max(adaptedTop, 0)
        let height = safeTop - top
        if adaptedRight > safeRight + slack, adaptedRight - safeRight >= adaptedLeft - safeLeft {
            return CGRect(x: width - adaptedRight, y: top, width: adaptedRight - safeRight, height: height)
        }
        if adaptedLeft > safeLeft + slack {
            return CGRect(x: safeLeft, y: top, width: adaptedLeft - safeLeft, height: height)
        }
        return nil
    }

    /// An occlusion region as UIKit reports it (`UIView.ReservedRegion`): its frame, which includes margins for interactive
    /// content, and the element's own rect inside them.
    struct Region: Equatable, Sendable {
        var frame: CGRect
        var reserved: CGRect

        init(frame: CGRect, reserved: CGRect? = nil) {
            self.frame = frame
            self.reserved = reserved ?? frame
        }
    }

    enum Source: String, Sendable {
        /// The status items' own occlusion region (the Duo's inner screen, Device Hub's simulator).
        case statusRegion
        case guide
        /// The camera the status items wrap, plus `FixedChoices.statusItemsReach`.
        case camera
        /// The guide's reach across, the camera's row up and down.
        case guideAndCamera
        /// Nothing reported yet under a safe area tall enough to hold the row beside the items.
        case assumed
    }

    /// The corner from everything the system reports, in order:
    /// 1. The status items' own occlusion region (`statusRegion(in:...)`).
    /// 2. The guide, which says how far across the status items reach; with a camera they wrap on the same side, the camera's row
    ///    up and down (a guide band from the screen's top to the safe area's would put the row above the items).
    /// 3. The camera alone.
    /// 4. None of them under a safe area tall enough to hold the row beside the items: the region assumed, so the row never drops
    ///    under the whole safe area while the regions are on their way.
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

    /// The region the Duo's inner screen reports, assumed at the top-right until the system reports one. Nil under a status bar
    /// that spans the width (iPad, 24 to 32 pt).
    static func assumedRegion(width: CGFloat, safeTop: CGFloat) -> CGRect? {
        guard width > 0, safeTop >= CGFloat(FixedChoices.statusZoneAssumedMinimumTop) else { return nil }
        let regionWidth = CGFloat(FixedChoices.statusRegionAssumedWidth)
        let region = Region(frame: CGRect(x: width - regionWidth, y: 0, width: regionWidth, height: safeTop))
        return statusRegion(in: [region], width: width, safeTop: safeTop)
    }

    static func read(
        width: CGFloat, safeTop: CGFloat, safeLeft: CGFloat, safeRight: CGFloat,
        adaptedTop: CGFloat, adaptedLeft: CGFloat, adaptedRight: CGFloat, occlusions: [CGRect]
    ) -> (rect: CGRect, source: Source)? {
        read(
            width: width, safeTop: safeTop, safeLeft: safeLeft, safeRight: safeRight, adaptedTop: adaptedTop,
            adaptedLeft: adaptedLeft, adaptedRight: adaptedRight, occlusions: occlusions.map { Region(frame: $0) }
        )
    }

    /// The side of a region that can hold a corner element: inside the top safe area and wholly within `reach` of one side edge
    /// (true for trailing, false for leading). The status items' region passes `width / 2`, because the system widens it for a
    /// call or a Live Activity; a camera never widens, so it keeps the outer quarter.
    private static func cornerSide(_ region: Region, width: CGFloat, safeTop: CGFloat, reach: CGFloat) -> Bool? {
        let frame = region.frame
        let rounding = CGFloat(FixedChoices.statusZoneRounding)
        guard frame.height > 0, frame.minY < safeTop, frame.maxY <= safeTop + rounding else { return nil }
        if frame.minX >= width - reach { return true }
        if frame.maxX <= reach { return false }
        return nil
    }

    private static func band(around rect: CGRect) -> (top: CGFloat, height: CGFloat) {
        let half = max(rect.height, TopChromeGeometry.rowHeight) / 2
        let top = max(0, rect.midY - half)
        return (top, rect.midY + half - top)
    }

    /// The status items' own region: a corner region that reaches the screen's side edge, as the Duo's inner screen reports. Its
    /// frame includes margins kept for interactive content; the items start `FixedChoices.statusRegionPadding` inside it, or where
    /// the region's own margins say, whichever is further in. The row is centered on the items: on the region's reserved rect where
    /// its margins make that shorter than the frame, else a row high, `FixedChoices.statusRegionBottomPadding` above the region's
    /// bottom (the frame's own middle would put the row 7 pt above them).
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

    /// The corner around a camera the status items wrap: a corner region clear of the side edge, as the simulator's resizable
    /// window reports the Duo's inner camera. It reaches `FixedChoices.statusItemsReach` past the camera toward the middle and is
    /// centered on the camera's row.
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

    /// The corner from occlusion frames alone, for tests.
    static func rect(aroundOcclusions frames: [CGRect], width: CGFloat, safeTop: CGFloat) -> CGRect? {
        let regions = frames.map { Region(frame: $0) }
        return statusRegion(in: regions, width: width, safeTop: safeTop) ?? camera(in: regions, width: width, safeTop: safeTop)
    }
}

/// Where the top bar and the strip under it sit, expanded and collapsed, in the root view's coordinates. The pages start at the
/// root view's top edge, so the insets are measured from there too.
struct TopChromeGeometry: Equatable {
    var width: CGFloat
    /// The safe area's top: under every status item.
    var safeTop: CGFloat
    var corner: CGRect?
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

    static var rowHeight: CGFloat { CGFloat(FixedChoices.topBarHeight) }
    /// Between a full-width status bar and the row.
    static let topGap: CGFloat = 2
    /// Between the row and the strip, and under the lowest of them.
    static let gap: CGFloat = 4
    /// Between the lane's edges and the capsules, the pill and the strip.
    static let edgeMargin: CGFloat = 12
    static var cornerGap: CGFloat { CGFloat(FixedChoices.statusItemsGap) }
    static var compactScale: CGFloat { CGFloat(FixedChoices.topBarCollapsedScale) }

    var isInStatusZone: Bool { corner != nil }

    /// In the status zone: centered on the corner's middle, never above the corner's top.
    var rowTop: CGFloat {
        guard let corner else { return safeTop + Self.topGap }
        return max(corner.midY - Self.rowHeight / 2, corner.minY)
    }

    var rowBottom: CGFloat { rowTop + Self.rowHeight }

    /// How far the row keeps from the root view's edges: past the corner and `cornerGap`, or 0.
    var rowClearance: (leading: CGFloat, trailing: CGFloat) {
        guard let corner else { return (0, 0) }
        let onTrailing = corner.midX > width / 2
        let clearance = onTrailing ? width - corner.minX + Self.cornerGap : corner.maxX + Self.cornerGap
        return onTrailing ? (0, clearance) : (clearance, 0)
    }

    /// Where the row's pieces land in `lane`, as the top bar's constraints place them (`makeTopBarConstraints`). For tests.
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

    /// The tab row's frame in `lane` (`DuoLayout.stripLane`), under the controls.
    func stripFrame(lane: ClosedRange<CGFloat>) -> CGRect {
        let full = max(0, lane.upperBound - lane.lowerBound - 2 * Self.edgeMargin)
        return CGRect(x: lane.lowerBound + Self.edgeMargin, y: stripTop, width: full, height: stripHeight)
    }

    /// The strip's top: under the row, and in the status zone under the status items too, so the strip always spans its lane.
    ///
    /// Under the status items it keeps `FixedChoices.tabStripStatusGap` from their bottom, more than the gap under the row: their
    /// backing reaches below the region the system reports. A corner that already runs down to the safe area's top needs only the
    /// row's gap.
    var stripTop: CGFloat {
        guard let corner else { return rowBottom + Self.gap }
        let underItems = min(corner.maxY + CGFloat(FixedChoices.tabStripStatusGap), max(corner.maxY, safeTop) + Self.gap)
        return max(rowBottom + Self.gap, underItems)
    }

    var expandedBottom: CGFloat {
        (stripHeight > 0 ? stripTop + stripHeight : rowBottom) + Self.gap
    }

    /// The collapsed band's bottom: the page's obscured top while reading (`obscuredInset`). In the status zone the status items
    /// fade out as the bar collapses (`hidesStatusItemsWhileReading`), so it is a slim band with the host alone
    /// (`FixedChoices.topBandCollapsedWithoutStatus`); else see `statusRowBandBottom`.
    var collapsedBandBottom: CGFloat {
        if hidesStatusItemsWhileReading { return CGFloat(FixedChoices.topBandCollapsedWithoutStatus) }
        return statusRowBandBottom
    }

    var hidesStatusItemsWhileReading: Bool { isInStatusZone && FixedChoices.topBarHidesStatusItemsWhileReading }

    /// The band's bottom under the status row with the status items showing; under a full-width status bar, the host's row under it.
    var statusRowBandBottom: CGFloat {
        guard let corner else { return safeTop + CGFloat(FixedChoices.topBandHostRow) }
        return max(rowBottom, corner.maxY) + Self.gap
    }

    /// The glass behind the row, and the strip when it shows. Never above the row band's.
    var expandedBandBottom: CGFloat { max(expandedBottom, rowBandBottom) }

    /// The host's vertical center in the collapsed band.
    var hostCenterY: CGFloat {
        if hidesStatusItemsWhileReading {
            return collapsedBandBottom - Self.gap - CGFloat(FixedChoices.topBandHostRow) / 2
        }
        return isInStatusZone ? rowTop + Self.rowHeight / 2 : safeTop + CGFloat(FixedChoices.topBandHostRow) / 2
    }

    /// The band's vertical translation at collapse `progress`. Past 1 the band stays: under a top bar the chrome never hides
    /// (docs/state-rules.md, "Duo inner screen (top bar)").
    func bandTranslation(progress: CGFloat) -> CGFloat {
        bandTranslation(reading: progress, strip: progress)
    }

    /// The band's bottom without the strip: under the row, never above the collapsed band's.
    var rowBandBottom: CGFloat { max(rowBottom + Self.gap, statusRowBandBottom) }

    /// Where the strip's reveal ends (`stripReveal`): the page's obscured top, or the status row's band where the status items go
    /// with the collapse (the slim band under it is the collapse's, not the strip's).
    var stripRevealFloor: CGFloat { hidesStatusItemsWhileReading ? statusRowBandBottom : obscuredInset }

    /// The band's vertical translation for the bar's collapse (`reading`) and the strip's progress toward gone (`strip`) apart: the
    /// strip going takes away only the strip's part, so an expanded bar mid-page keeps its row on glass.
    func bandTranslation(reading: CGFloat, strip: CGFloat) -> CGFloat {
        let r = min(max(reading, 0), 1)
        let s = max(min(max(strip, 0), 1), r)
        return -(expandedBandBottom - rowBandBottom) * s - (rowBandBottom - collapsedBandBottom) * r
    }

    /// How far the band's bottom comes down over the page as the bar goes from collapse `from` to `to` (the row's part only): 0
    /// when it rises. The page's scroll range does not follow the band, so without a push the growing band would cover the lines the
    /// reader was on.
    func bandGrowth(from: CGFloat, to: CGFloat) -> CGFloat {
        let a = min(max(from, 0), 1), b = min(max(to, 0), 1)
        return max(0, a - b) * (rowBandBottom - collapsedBandBottom)
    }

    /// As `bandGrowth`, for the strip's part of the band (docs/decisions.md, "The tabs come back on a move up").
    func stripGrowth(from: CGFloat, to: CGFloat) -> CGFloat {
        guard stripHeight > 0 else { return 0 }
        let a = min(max(from, 0), 1), b = min(max(to, 0), 1)
        return max(0, a - b) * (expandedBandBottom - rowBandBottom)
    }

    /// The strip's progress (1 tucked) that puts the band's visible bottom at `bottom` with the collapse at `reading`. A finger
    /// moving up mid-page brings the strip out by this, so the band never covers the lines it brings down (`followUpwardDrag`).
    func strip(forBandBottom bottom: CGFloat, reading: CGFloat) -> CGFloat {
        let part = expandedBandBottom - rowBandBottom
        let r = min(max(reading, 0), 1)
        guard stripHeight > 0, part > 0 else { return r }
        let s = (expandedBandBottom - (rowBandBottom - collapsedBandBottom) * r - bottom) / part
        return min(max(s, r), 1)
    }

    /// Where a page at `offset` goes as the band grows by `growth` over it: down by as much, never past its top (`start`).
    static func pushedOffset(_ offset: CGFloat, start: CGFloat, growth: CGFloat) -> CGFloat {
        guard growth > 0, offset > start else { return offset }
        return max(start, offset - growth)
    }

    /// How much of the strip a page scrolled to `offset` allows: 1 while the page's top is in view, 0 once its top is at the slim
    /// band's bottom, in between in step with the page. A strip latched tucked mid-page (`StripTuck`) follows this. `rest`: where
    /// that scroll view's page rests at its top (its `-adjustedContentInset.top`).
    func stripReveal(offset: CGFloat, rest: CGFloat? = nil) -> CGFloat {
        let travel = expandedInset - stripRevealFloor
        guard stripHeight > 0, travel > 0 else { return 1 }
        let scrolled = offset - (rest ?? -expandedInset)
        return min(max(1 - scrolled / travel, 0), 1)
    }


    /// The pill's transform about its center at collapse `progress`: its text shrinks to the host's size and moves to the host's
    /// row while the pill fades, so the address reads as one text growing small. Past 1 nothing changes.
    func pillTransform(progress: CGFloat) -> (translationY: CGFloat, scale: CGFloat) {
        let p = min(max(progress, 0), 1)
        let scale = 1 - (1 - Self.compactScale) * p
        let restCenter = rowTop + Self.rowHeight / 2
        return ((hostCenterY - restCenter) * p, scale)
    }

    /// The pill's opacity. It fades off a host that is already whole under it, at the same place and shape: with mirrored curves the
    /// pill's glass keeps covering the host, which then shows only once the pill is gone.
    static func pillAlpha(progress: CGFloat) -> CGFloat {
        1 - smoothstep(CGFloat(FixedChoices.addressHandoffPillFade.lowerBound), CGFloat(FixedChoices.addressHandoffPillFade.upperBound), progress)
    }

    /// The host's opacity in the band: whole before the pill above it starts to fade, and gone again on the way back only once the
    /// pill is whole over it.
    static func hostAlpha(progress: CGFloat) -> CGFloat {
        smoothstep(0, CGFloat(FixedChoices.addressHandoffHostWhole), progress)
    }

    /// The host capsule's on-screen size at `progress`: exactly the pill's shell until the pill is gone (`handoffEnd`), then to its
    /// own by 1. Blended from 0, the swap would show as a change of shape.
    static func hostShellSize(progress: CGFloat, pill: CGSize, host: CGSize) -> CGSize {
        let p = min(max(progress, 0), 1)
        let s = 1 - (1 - compactScale) * p
        let u = hostSettle(progress: p)
        return CGSize(
            width: pill.width * s * (1 - u) + host.width * u,
            height: pill.height * s * (1 - u) + host.height * u
        )
    }

    static var handoffEnd: CGFloat { CGFloat(FixedChoices.addressHandoffPillFade.upperBound) }

    /// How far the host has gone from the pill's place and shape to its own: 0 until `handoffEnd`, 1 at the end of the collapse.
    static func hostSettle(progress: CGFloat) -> CGFloat {
        min(max((progress - handoffEnd) / (1 - handoffEnd), 0), 1)
    }

    static func hostScale(progress: CGFloat) -> CGFloat {
        1 - (1 - compactScale) * min(max(progress, 0), 1)
    }

    private static func smoothstep(_ from: CGFloat, _ to: CGFloat, _ value: CGFloat) -> CGFloat {
        let t = min(max((value - from) / (to - from), 0), 1)
        return t * t * (3 - 2 * t)
    }

    /// The buttons' transform at `progress`: the pill's rise and shrink about the pill's center (`pillOffset`: that center from the
    /// buttons' center, both untransformed), so the row reads as one bar shrinking.
    func buttonsTransform(progress: CGFloat, pillOffset: CGPoint) -> CGAffineTransform {
        let move = pillTransform(progress: progress)
        let s = move.scale
        return CGAffineTransform(a: s, b: 0, c: 0, d: s, tx: pillOffset.x * (1 - s), ty: pillOffset.y * (1 - s) + move.translationY)
    }

    /// Gone when the pill hands the address to the band's host (`handoffEnd`).
    static func buttonsAlpha(progress: CGFloat) -> CGFloat {
        1 - min(max(progress / handoffEnd, 0), 1)
    }

    /// The line the strip tucks under while the bar collapses. A clip there cuts it: glass does not follow a fade reliably on the
    /// device.
    var stripClipTop: CGFloat { rowBandBottom }

    /// The strip's rise: the band's own translation, so the strip rides on the band's bottom edge at every frame and never hangs
    /// below the glass.
    func stripTranslation(reading: CGFloat, strip: CGFloat) -> CGFloat {
        guard stripHeight > 0 else { return 0 }
        return bandTranslation(reading: reading, strip: strip)
    }

    func stripTranslation(progress: CGFloat) -> CGFloat {
        stripTranslation(reading: progress, strip: progress)
    }

    func stripVisibleTop(reading: CGFloat, strip: CGFloat) -> CGFloat {
        max(stripTop + stripTranslation(reading: reading, strip: strip), stripClipTop)
    }

    /// The strip's opacity for the share of it still below the clip line: it softens to nothing before the last of it goes under,
    /// so a tab cut by the line never shows as a fragment.
    static func stripAlpha(visible: CGFloat) -> CGFloat {
        let fade = FixedChoices.stripTuckFade
        return smoothstep(CGFloat(fade.lowerBound), CGFloat(fade.upperBound), visible)
    }

    /// The share of the strip's height still below the clip line (at 0 its glass draws nothing while reading). 1 for a geometry
    /// without a strip.
    func stripVisibleFraction(reading: CGFloat, strip: CGFloat) -> CGFloat {
        guard stripHeight > 0 else { return 1 }
        let bottom = stripTop + stripHeight + stripTranslation(reading: reading, strip: strip)
        return min(max((bottom - stripVisibleTop(reading: reading, strip: strip)) / stripHeight, 0), 1)
    }

    /// The page's least obscured top inset, while reading: the floor of `pageObscuredTop` (`minimumViewportInset`).
    var obscuredInset: CGFloat { collapsedBandBottom }

    /// The page's obscured top (`obscuredContentInsets.top`) for the band as drawn, every frame, so a fixed or sticky header always
    /// sits just under the visible bar (docs/decisions.md, "The page's obscured top follows the band").
    func pageObscuredTop(reading: CGFloat, strip: CGFloat) -> CGFloat {
        let bottom = expandedBandBottom + bandTranslation(reading: reading, strip: strip)
        return min(max(bottom, obscuredInset), expandedBandBottom)
    }

    /// The expanded chrome's height over the page, where the page's first line rests. Never above the corner's bottom, so that line
    /// starts clear of the clock.
    var expandedInset: CGFloat { max(expandedBandBottom, corner?.maxY ?? 0) }

    /// Strictly larger than the obscured inset, as WebKit wants.
    var maximumViewportInset: CGFloat { max(expandedInset, obscuredInset + 1) }

    /// The share of `screen` the chrome covers, for tests.
    func chromeShare(of screen: CGSize, collapsed: Bool) -> CGFloat {
        guard screen.width > 0, screen.height > 0 else { return 0 }
        return (collapsed ? obscuredInset : expandedInset) / screen.height
    }
}

/// The page's host as VoiceOver reads it on the collapsed top band.
enum TopBandHost {
    /// `host` without "www." and a trailing dot. Never cut to the registrable domain: without the public suffix list that makes
    /// "alice.github.io" read "github.io", the hosting service instead of the site.
    static func baseDomain(_ host: String) -> String {
        var host = host.lowercased()
        if host.hasSuffix(".") { host.removeLast() }
        if host.hasPrefix("www."), host.count > 4 { host.removeFirst(4) }
        return host
    }
}

/// The strip's progress toward tucked under the row's band (0 out, 1 tucked), from the address field's own collapse progress, so
/// the field, the band and the strip move as one.
///
/// Once the field has fully collapsed with the page's top out of view the strip is *latched*: the page moving on its own never
/// brings it out mid-page, only the page's top coming back into view (`TopChromeGeometry.stripReveal`). The reader's ask
/// releases the latch: a move up the page, a tap on the band, the pointer on it, a drag arriving, another tab shown.
struct StripTuck: Equatable {
    private(set) var isLatched = false
    /// After a release with the bar part way collapsed: the strip's progress is the field's times this, so it starts from where it
    /// is and arrives out with the bar. 1 once the field is out.
    private var lead: CGFloat = 1
    /// The latch closes as the field *arrives* at collapsed, so a release at the slim band is not undone by the next frame.
    private var lastCollapse: CGFloat = 0
    /// A collapsed bar whose page leaves its top latches too.
    private var lastReveal: CGFloat = 1
    /// The reader asked for the strip (`release`): it stays out mid-page until the field collapses again or the page's top is back.
    private var isAsked = false
    /// While latched: the strip's progress from the page alone. When the page left its top without the field it starts from where the
    /// strip was and goes on with the page from there.
    private var page: CGFloat = 0
    private var lastStrip: CGFloat = 0
    /// Latched with the page all the way off its top and the field still springing back out: the strip's and the field's progress
    /// then. The strip finishes going under as the field comes out. `settleField` 0: nothing to finish.
    private var settleStrip: CGFloat = 0
    private var settleField: CGFloat = 0
    /// While a release brings the strip out with the field already out: the part of the strip still under, as its own spring has it on
    /// screen now. Whatever starts during the release takes over from where the strip is drawn. 0 once it is out.
    var releaseCarry: CGFloat = 0
    /// While the reader's finger brings the strip out mid-page: the progress the finger has reached, so the band's bottom never runs
    /// ahead of the page under the finger.
    private(set) var fingerStrip: CGFloat?

    /// Feeds the field's collapse (`collapse`, 0 to 1) and how much of the strip the page's scroll position allows (`reveal`, 1 at the
    /// page's top); returns the strip's progress. `pageAlone`: no finger is on the page and the field rests expanded or is on its way
    /// there.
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
                // A page off its top that moves on its own (a nudge let go, a coast, a page that came back scrolled): nobody asked
                // for the strip there, so it follows the page.
                isLatched = true
                page = lastStrip
                if r <= 0 {
                    settleStrip = lastStrip
                    settleField = p
                }
            }
            if isLatched {
                if r <= 0 {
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
        // It also comes out with the page's top as that comes into view.
        let unlatched = fingerStrip.map { max(p, min($0, 1 - r)) } ?? min(1, p * lead)
        let strip = max(isLatched ? max(p, min(max(page, 0), 1)) : unlatched, min(max(releaseCarry, 0), 1))
        lastCollapse = p
        lastReveal = r
        lastStrip = strip
        return strip
    }

    /// The reader asked for the tabs: the strip follows the field again from where it is, arriving out with it.
    mutating func release(current: CGFloat, collapse: CGFloat) {
        let p = min(max(collapse, 0), 1)
        let s = min(max(current, 0), 1)
        fingerStrip = nil
        isLatched = false
        isAsked = true
        settleField = 0
        lead = p > 0 ? max(1, s / p) : 1
    }

    /// The reader's finger, moving up the page, has brought the strip to `strip`: the latch is released, and the strip is where the
    /// finger puts it until `endFinger`.
    mutating func follow(finger strip: CGFloat) {
        isLatched = false
        isAsked = true
        settleField = 0
        lead = 1
        fingerStrip = min(max(strip, 0), 1)
    }

    /// The strip follows the field again from where it is.
    mutating func endFinger() {
        fingerStrip = nil
    }

    mutating func reset() {
        self = StripTuck()
    }
}
