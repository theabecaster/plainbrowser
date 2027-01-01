import BrowserCore
import CoreGraphics
import Foundation

/// The wide grid's columns: always even, so on the Duo's inner screen the middle gap sits on the
/// fold. The width comes from the gallery's own bounds, never from the screen or the device model.
public enum TabGalleryLayout {
    public static let wideWidth = CGFloat(FixedChoices.tabGalleryWideWidth)

    public static func columnCount(forWidth width: CGFloat) -> Int {
        width < wideWidth ? FixedChoices.tabGalleryColumns.narrow : FixedChoices.tabGalleryColumns.wide
    }
}

/// Where a card sits in the app-switcher cascade, by its position relative to the focused card
/// (`r = index - scroll position`, in cards). Distances are in card widths.
///
/// Later tabs lie on top. Cards to the left bunch up and shrink a little; the card to the right
/// covers the focused card's right edge. The slope matches at r = 0, so a card never changes speed
/// abruptly as it passes the middle.
enum CascadeCurve {
    /// How far the left stack reaches at most.
    static let leftLimit: CGFloat = 0.294
    /// How fast the left stack bunches up: each step left shows about 29% of the step before.
    static let leftDecay: CGFloat = 1.252
    static let rightOffset: CGFloat = 0.78
    /// The first card to the left is this much smaller; deeper ones shrink a little more, to 0.93.
    static let firstStepShrink: CGFloat = 0.05

    static var slope: CGFloat { leftLimit * leftDecay }
    private static var rightBend: CGFloat { rightOffset - slope }

    /// Of the card's center from the focus point.
    static func offset(_ r: CGFloat) -> CGFloat {
        if r >= 0 { return slope * r + rightBend * r * r }
        return -leftLimit * (1 - exp(leftDecay * r))
    }

    static func scale(_ r: CGFloat) -> CGFloat {
        1 - firstStepShrink * depth(r) / depth(-1)
    }

    /// 0 (the focus or right of it) to 1 (far left).
    static func depth(_ r: CGFloat) -> CGFloat {
        r >= 0 ? 0 : 1 - exp(leftDecay * r)
    }

    /// Beyond these a card is hidden under its neighbors or off screen.
    static let visibleRange: ClosedRange<CGFloat> = -4.5...3
}

/// The gallery's geometry as plain values, free of UIKit so `swift test` checks it on macOS.
///
/// Compact width: the app-switcher cascade, one row that scrolls sideways. Regular width: pages of
/// an
/// even-column grid that also scroll sideways, so swiping up closes a card everywhere. Every size
/// comes from the gallery's bounds, so a scroll never measures anything.
struct TabGalleryMetrics: Equatable {
    enum Style: Equatable {
        case cascade
        case grid
    }

    var width: CGFloat
    var height: CGFloat
    var safeTop: CGFloat = 0
    var safeLeft: CGFloat = 0
    var safeBottom: CGFloat = 0
    var safeRight: CGFloat = 0
    var isCompactWidth: Bool
    /// At the current Dynamic Type size.
    var titleLineHeight: CGFloat
    /// Room the floating bar takes, from the bottom edge of the safe area.
    var bottomChrome: CGFloat = 0
    /// Room the profile switcher takes, under the safe area.
    var topChrome: CGFloat = 0
    /// In the grid, this many slots sit in one row centered on the screen; 0 fills the grid from
    /// its top left.
    var centeredRow = 0
    /// The page's top that a floating bar covers; thumbnails leave it out (`pageAspect`).
    var pageTopInset: CGFloat = 0
    /// The bottom edge of a sensor under the safe area's top (the camera on the Duo's outer
    /// screen): the cascade starts under it. 0 with none, and in the grid.
    var occludedTop: CGFloat = 0
    /// A wide grid with few tabs shows them larger and centered (`isSparse`).
    var tabCount = 0

    static let margin: CGFloat = 16
    static let spacing: CGFloat = 16
    static let cascadeWidthFraction: CGFloat = 0.66
    /// Height over width: grid cards take the page's shape within these bounds.
    static let gridAspect = CGFloat(FixedChoices.tabGalleryGridAspect.min)...CGFloat(FixedChoices.tabGalleryGridAspect.max)
    static let minGridCardWidth = CGFloat(FixedChoices.tabGalleryMinGridCardWidth)
    static let faviconSize: CGFloat = 20
    /// Leaves room for a one-tone mark's plate.
    static let faviconGlyphSide: CGFloat = 16
    static let headerGap: CGFloat = 8
    /// The site's icon on a card with no picture yet (`SiteFaceView`). Decoded once at this size;
    /// the title row's 20 pt icon shows the same image.
    static let siteIconSide: CGFloat = 32
    /// Leaves room for a one-tone mark's plate.
    static let siteIconGlyphSide: CGFloat = 26
    /// The title on such a card: a share of the card's width, kept inside the range.
    static let siteTitleWidthShare: CGFloat = 0.072
    static let siteTitleSize: ClosedRange<CGFloat> = 13...21
    static let siteTitleLines = 3
    /// A share of the title's size.
    static let siteHostScale: CGFloat = 0.72
    /// The margin from the card's leading edge: a share of its width, kept inside the range.
    static let siteInsetWidthShare: CGFloat = 0.09
    static let siteInset: ClosedRange<CGFloat> = 12...24
    /// The icon's distance from the card's top: a share of its height, between one and two margins.
    static let siteTopHeightShare: CGFloat = 0.12
    /// The narrowest the site's words run, as a share of the card: where less shows, they run on
    /// under the edge rather than wrap a letter a line.
    static let siteColumnMinShare: CGFloat = 0.45
    /// The × on a card: a plate this wide inside a `Metrics.tapTarget` hit area.
    static let closePlateSide: CGFloat = 24
    static let closeGlyphSize: CGFloat = 10
    static let closeInset: CGFloat = 2
    /// A card shows its × while at least this much of it is uncovered: the focused cascade card has
    /// the next card over its trailing 22%, and still needs a close target.
    static let closeMinimumShownFraction: CGFloat = 0.5
    static let maxGridRows = 3

    /// The bottom edge of the sensor regions (`UIView.occlusions`) at the top of the cards' area,
    /// `clip`, in a gallery `height` tall: the camera of the Duo's outer screen sits below the safe
    /// area's top. A region that runs on past the middle is none: on an iPhone on its side, iOS gives
    /// the status bar as a strip down the whole side. Bounded, so an unexpected region can never
    /// squeeze the cards.
    static func occludedTop(_ regions: [CGRect], over clip: CGRect, height: CGFloat) -> CGFloat {
        let atTop = regions.filter { region in
            region.maxX > clip.minX && region.minX < clip.maxX && region.minY < height / 4 && region.maxY <= height / 2
        }
        return min(atTop.map(\.maxY).max() ?? 0, height / 5)
    }

    var style: Style { isCompactWidth ? .cascade : .grid }

    /// Inside the safe area, above the floating bar.
    var contentMinX: CGFloat { safeLeft }
    var contentWidth: CGFloat { max(1, width - safeLeft - safeRight) }
    var contentMinY: CGFloat { max(safeTop, style == .cascade ? occludedTop : 0) + topChrome + Self.margin }
    var contentHeight: CGFloat { max(1, height - safeBottom - bottomChrome - Self.margin - contentMinY) }

    var headerHeight: CGFloat {
        (max(Self.faviconSize, titleLineHeight) + Self.headerGap).rounded(.up)
    }

    /// The page's own shape, beside a vertical bar where there is one. Thumbnails are pictures of
    /// that area, so a card of this shape shows the whole picture.
    var pageAspect: CGFloat {
        guard width > 0 else { return 1 }
        return max(1, height - safeTop - pageTopInset) / contentWidth
    }

    /// Height over width. In the cascade a card is the whole page, so the zoom into it is one
    /// continuous scale.
    var thumbnailAspect: CGFloat {
        guard width > 0 else { return 1 }
        switch style {
        case .cascade: return pageAspect
        case .grid: return min(max(pageAspect, Self.gridAspect.lowerBound), Self.gridAspect.upperBound)
        }
    }

    // MARK: Cascade

    var cardWidth: CGFloat {
        switch style {
        case .cascade:
            let byWidth = contentWidth * Self.cascadeWidthFraction
            let byHeight = (contentHeight - headerHeight) / thumbnailAspect
            return max(1, min(byWidth, byHeight).rounded(.down))
        case .grid:
            let width = min(gridCardWidth(columns: columns), gridWidthForTwoRows)
            return isSparse ? min(width, CGFloat(FixedChoices.tabGallerySparseCardWidth)) : width
        }
    }

    /// A wide grid (four columns) with only a few tabs shows them as the narrow grid would, larger
    /// and centered (`FixedChoices.tabGallerySparseCount`).
    var isSparse: Bool {
        guard style == .grid, (1...FixedChoices.tabGallerySparseCount).contains(tabCount) else { return false }
        let wide = TabGalleryLayout.columnCount(forWidth: contentWidth)
        return wide > FixedChoices.tabGalleryColumns.narrow && gridCardWidth(columns: wide) >= Self.minGridCardWidth
    }

    /// The widest grid card that still leaves room for two rows above the bar.
    private var gridWidthForTwoRows: CGFloat {
        max(1, (thumbnailRoomForTwoRows / thumbnailAspect).rounded(.down))
    }

    private var thumbnailRoomForTwoRows: CGFloat { (contentHeight - Self.spacing) / 2 - headerHeight }

    var thumbnailHeight: CGFloat {
        let aspect = thumbnailAspect
        let height = (cardWidth * aspect).rounded()
        guard style == .grid else { return height }
        // Rounding up would take the second row from a card whose width was chosen for two.
        let room = thumbnailRoomForTwoRows
        return height > room && room >= aspect ? room.rounded(.down) : height
    }

    /// With its title row.
    var cardSize: CGSize {
        CGSize(width: cardWidth, height: headerHeight + thumbnailHeight)
    }

    /// Scroll distance per card in the cascade: what the next card travels to reach the focus, so
    /// the focused card follows the finger on average.
    var cascadeStep: CGFloat {
        max(1, (CascadeCurve.rightOffset * cardWidth).rounded())
    }

    /// How much of its width a card next to the focus shows in the cascade: the screen's edge cuts
    /// the rest, so a never-shown card's words keep to this column. The whole card in the grid.
    var siteColumnShare: CGFloat {
        guard style == .cascade, cardWidth > 1 else { return 1 }
        let left = focusPoint.x + (CascadeCurve.rightOffset - 0.5) * cardWidth
        let shown = (width - safeRight - left) / cardWidth
        return shown.clamped(to: Self.siteColumnMinShare...1)
    }

    /// On screen.
    var focusPoint: CGPoint {
        let blockHeight = headerHeight + thumbnailHeight
        let top = contentMinY + ((contentHeight - blockHeight) / 2).rounded()
        return CGPoint(x: (contentMinX + contentWidth / 2).rounded(), y: top + headerHeight + thumbnailHeight / 2)
    }

    // MARK: Grid

    /// Even, so the middle gap stays on the Duo's fold.
    var columns: Int {
        let wide = TabGalleryLayout.columnCount(forWidth: contentWidth)
        // Fewer, wider cards when the wide count would leave titles unreadable (the Duo's inner
        // screen in portrait).
        if wide > FixedChoices.tabGalleryColumns.narrow, gridCardWidth(columns: wide) < Self.minGridCardWidth {
            return FixedChoices.tabGalleryColumns.narrow
        }
        return isSparse ? FixedChoices.tabGalleryColumns.narrow : wide
    }

    private func gridCardWidth(columns: Int) -> CGFloat {
        let count = CGFloat(columns)
        let available = contentWidth - Self.margin * 2 - Self.spacing * (count - 1)
        return max(1, (available / count).rounded(.down))
    }

    var rows: Int {
        let row = headerHeight + thumbnailHeight
        let count = Int(((contentHeight + Self.spacing) / (row + Self.spacing)).rounded(.down))
        return min(max(1, count), Self.maxGridRows)
    }

    var cardsPerPage: Int { columns * rows }

    /// Every row of a full page, or only the rows a sparse grid has.
    var centeredRows: Int {
        isSparse ? min(rows, (tabCount + columns - 1) / columns) : rows
    }

    /// Centers the columns in the safe area.
    var sideInset: CGFloat {
        let count = CGFloat(columns)
        let used = cardWidth * count + Self.spacing * (count - 1)
        return ((contentWidth - used) / 2).rounded(.down)
    }

    var pageWidth: CGFloat { contentWidth }

    /// In content coordinates (scroll offset 0).
    func gridPoint(_ index: Int) -> CGPoint {
        let rowHeight = headerHeight + thumbnailHeight
        if (1...columns).contains(centeredRow), index >= 0, index < centeredRow {
            let count = CGFloat(centeredRow)
            let used = cardWidth * count + Self.spacing * (count - 1)
            let left = contentMinX + ((contentWidth - used) / 2).rounded(.down)
            let top = contentMinY + ((contentHeight - rowHeight) / 2).rounded()
            return CGPoint(
                x: left + CGFloat(index) * (cardWidth + Self.spacing) + cardWidth / 2,
                y: top + headerHeight + thumbnailHeight / 2
            )
        }
        let perPage = cardsPerPage
        let page = index / perPage
        let within = index % perPage
        let row = within / columns
        let column = within % columns
        let shownRows = centeredRows
        let block = CGFloat(shownRows) * rowHeight + CGFloat(shownRows - 1) * Self.spacing
        let top = contentMinY + ((contentHeight - block) / 2).rounded()
        let x = CGFloat(page) * pageWidth + contentMinX + sideInset + CGFloat(column) * (cardWidth + Self.spacing) + cardWidth / 2
        let y = top + CGFloat(row) * (rowHeight + Self.spacing) + headerHeight + thumbnailHeight / 2
        return CGPoint(x: x, y: y)
    }

    // MARK: Split cards

    /// Each card's slot. A split's right half (`rightHalves`, by index; its left half is the card
    /// before it) shares its left half's slot: a split is one card, one unit wide.
    static func entrySlots(count: Int, rightHalves: Set<Int>) -> [Int] {
        var slots: [Int] = []
        slots.reserveCapacity(max(0, count))
        var slot = -1
        for index in 0..<max(0, count) {
            if !(index > 0 && rightHalves.contains(index)) { slot += 1 }
            slots.append(slot)
        }
        return slots
    }

    /// Half a card's width less half the seam (`FixedChoices.switcherSplitSeam`), so each pane
    /// shows at the scale of a whole page on any other card.
    var splitHalfWidth: CGFloat {
        max(1, ((cardWidth - CGFloat(FixedChoices.switcherSplitSeam)) / 2).rounded(.down))
    }

    /// From its card's center.
    var splitHalfOffset: CGFloat {
        (cardWidth - splitHalfWidth) / 2
    }

    // MARK: Scrolling

    /// The scroll distance between two resting positions: one card, or one grid page.
    var snapUnit: CGFloat {
        style == .cascade ? cascadeStep : pageWidth
    }

    func stopCount(for count: Int) -> Int {
        guard count > 0 else { return 1 }
        switch style {
        case .cascade: return count
        case .grid: return (count + cardsPerPage - 1) / cardsPerPage
        }
    }

    func contentWidth(for count: Int) -> CGFloat {
        width + CGFloat(stopCount(for: count) - 1) * snapUnit
    }

    func maxOffset(for count: Int) -> CGFloat {
        CGFloat(stopCount(for: count) - 1) * snapUnit
    }

    /// Tab `index` focused in the cascade, or its page in the grid.
    func restingOffset(for index: Int) -> CGFloat {
        switch style {
        case .cascade: return CGFloat(index) * cascadeStep
        case .grid: return CGFloat(index / cardsPerPage) * pageWidth
        }
    }

    /// On screen. Fractional slots are cards moving between places (closing a gap, a reorder).
    func placement(slot: CGFloat, offset: CGFloat) -> CardPlacement {
        switch style {
        case .cascade:
            let r = slot - offset / cascadeStep
            let focus = focusPoint
            let x = focus.x + CascadeCurve.offset(r) * cardWidth
            return CardPlacement(center: CGPoint(x: x, y: focus.y), scale: CascadeCurve.scale(r), depth: CascadeCurve.depth(r), r: r)
        case .grid:
            let lower = max(0, Int(slot.rounded(.down)))
            let fraction = slot - CGFloat(lower)
            var point = gridPoint(lower)
            if fraction > 0.0001 {
                let next = gridPoint(lower + 1)
                point.x += (next.x - point.x) * fraction
                point.y += (next.y - point.y) * fraction
            } else if slot < 0 {
                // Before the first slot: keep going left along the first row.
                point.x += slot * (cardWidth + Self.spacing)
            }
            point.x -= offset
            return CardPlacement(center: point, scale: 1, depth: 0, r: 0)
        }
    }

    /// The tabs that may be on screen, before any card moves.
    func candidateRange(offset: CGFloat, count: Int) -> ClosedRange<Int>? {
        guard count > 0 else { return nil }
        switch style {
        case .cascade:
            let p = offset / cascadeStep
            let low = Int((p + CascadeCurve.visibleRange.lowerBound).rounded(.down))
            let high = Int((p + CascadeCurve.visibleRange.upperBound).rounded(.up))
            let lo = max(0, low), hi = min(count - 1, high)
            return lo <= hi ? lo...hi : nil
        case .grid:
            let firstPage = Int((offset / pageWidth).rounded(.down)) - 1
            let lastPage = Int(((offset + width) / pageWidth).rounded(.down))
            let lo = max(0, firstPage * cardsPerPage), hi = min(count - 1, (lastPage + 1) * cardsPerPage - 1)
            return lo <= hi ? lo...hi : nil
        }
    }

    /// Where a scroll released at `velocity` (points per millisecond, UIScrollView's unit) rests:
    /// the system's projected stop, rounded to the nearest card or page. A clear flick always moves
    /// at least one.
    func snappedOffset(projected: CGFloat, current: CGFloat, velocity: CGFloat, count: Int) -> CGFloat {
        let unit = snapUnit
        let last = CGFloat(stopCount(for: count) - 1)
        var stop = (projected / unit).rounded()
        let start = (current / unit).rounded()
        if stop == start, abs(velocity) > ScrollSnap.minimumFlick {
            stop += velocity > 0 ? 1 : -1
        }
        if style == .grid {
            // Pages move one at a time.
            stop = min(max(stop, start - 1), start + 1)
        }
        return min(max(stop, 0), last) * unit
    }
}

/// On screen.
struct CardPlacement: Equatable {
    /// Of the card's preview.
    var center: CGPoint
    var scale: CGFloat
    /// In the cascade's left stack, 0...1.
    var depth: CGFloat
    /// Position relative to the focus, in cards (cascade only).
    var r: CGFloat
}

enum ScrollSnap {
    /// Points per millisecond.
    static let minimumFlick: CGFloat = 0.3
}

/// Swipe a card up to close it. The card follows the finger 1:1 upward and resists downward. It
/// closes when the projected throw passes 40% of the card's height, or on a flick up faster than
/// `closeVelocity`.
enum CardSwipe {
    static let closeFraction: CGFloat = 0.4
    /// A flick up this fast (pt/s) closes from any height.
    static let closeVelocity: CGFloat = 500
    /// `UIScrollView.DecelerationRate.fast`: a slow release does not carry a card far.
    static let decelerationRate: CGFloat = 0.99
    /// A release moving down faster than this keeps the card, wherever it is.
    static let keepVelocity: CGFloat = 300
    /// UIScrollView's rubber-band constant.
    static let rubberBand: CGFloat = 0.55
    /// tan 30°: a drag within 60° of straight up lifts the card; flatter, the gallery scrolls.
    /// Thumbs swipe up in an arc, so an even split (45°) sent many lifts to the scroll. Down stays
    /// at 45°: it only rubber-bands.
    static let liftSlope: CGFloat = 0.577
    /// The finger's travel before its direction decides between a lift and a scroll: under the
    /// scroll view's own ~10 pt, so a lift starts first.
    static let lockDistance: CGFloat = 6
    /// The card pays the locking travel back over this much more finger travel, so it neither jumps
    /// on the first frame nor stays behind the finger.
    static let takeUp: CGFloat = 12

    /// `direction`: a velocity or a travel.
    static func isLift(velocity direction: CGPoint) -> Bool {
        if direction.y < 0 { return -direction.y > abs(direction.x) * liftSlope }
        return direction.y > abs(direction.x)
    }

    /// `velocity` in pt/s; the distance is from the release.
    static func projectedDistance(velocity: CGFloat) -> CGFloat {
        (velocity / 1000) * decelerationRate / (1 - decelerationRate)
    }

    /// `translation` and `velocity` are vertical, negative upward.
    static func shouldClose(translation: CGFloat, velocity: CGFloat, cardHeight: CGFloat) -> Bool {
        if velocity < -closeVelocity { return true }
        if velocity > keepVelocity { return false }
        return translation + projectedDistance(velocity: velocity) < -cardHeight * closeFraction
    }

    /// 1:1 upward, resisting downward.
    static func offset(translation: CGFloat, cardHeight: CGFloat) -> CGFloat {
        guard translation > 0, cardHeight > 0 else { return translation }
        return (1 - 1 / (translation * rubberBand / cardHeight + 1)) * cardHeight
    }

    /// The inverse of `offset(translation:cardHeight:)`: a card caught while it springs back is
    /// picked up from where it is on screen.
    static func translation(forOffset offset: CGFloat, cardHeight: CGFloat) -> CGFloat {
        guard offset > 0, cardHeight > 0 else { return offset }
        let fraction = min(offset / cardHeight, 0.999)
        return (1 / (1 - fraction) - 1) * cardHeight / rubberBand
    }
}

/// The swipe up from the address bar into the gallery, modeled on the home-indicator swipe. The
/// page shrinks with the finger's travel, reaches its card's size a little under halfway up, and
/// resists past that.
enum SwitcherSwipe {
    /// The page is card-sized after the finger travels this share of the page's height.
    static let travel: CGFloat = 0.4
    /// How far past the card's size a long drag can shrink the page.
    static let overshoot: CGFloat = 0.15
    /// `UIScrollView.DecelerationRate.fast`: a slow release does not carry far.
    static let decelerationRate: CGFloat = 0.99
    static var commit: CGFloat { CGFloat(FixedChoices.gallerySwipeCommit) }
    /// A swipe up on the gallery's empty space this long goes back to the page.
    static let backTravel: CGFloat = 40
    static var flickSpeed: CGFloat { CGFloat(FixedChoices.galleryFlickSpeed) }

    /// 0 (the page) to 1 (the card) for a finger `translationY` points down (negative is up). 1:1
    /// up to the card's size, then it eases off toward `overshoot` from that same slope: a bend
    /// there reads as a catch under the finger. Below the start it resists at once, as a scroll
    /// view at its end.
    static func progress(translationY: CGFloat, pageHeight: CGFloat) -> CGFloat {
        let raw = -translationY / max(1, pageHeight * travel)
        if raw <= 0 { return max(-0.05, raw * 0.1) }
        if raw <= 1 { return raw }
        return 1 + resist(raw - 1, limit: overshoot)
    }

    /// `distance` past a line shows as at most `limit`, starting at the finger's own pace (slope 1
    /// at 0), so there is no bend where it begins.
    static func resist(_ distance: CGFloat, limit: CGFloat) -> CGFloat {
        guard distance > 0, limit > 0 else { return 0 }
        return limit * (1 - 1 / (distance / limit + 1))
    }

    /// How far along (0 the page, 1 the card) and how far off the zoom's own path, in points.
    struct Pose: Equatable {
        var progress: CGFloat
        var offset: CGPoint
    }

    /// The pose for a finger at `translation` (points, negative up): the page's bottom edge stays
    /// under the finger. Past its own top edge it resists, by `topOvershoot` at most, so its
    /// heading never slides under the clock. A pure function of the finger.
    static func pose(translation: CGPoint, page: CGRect, card: CGRect, topOvershoot: CGFloat) -> Pose {
        let progress = progress(translationY: translation.y, pageHeight: page.height)
        let bottom = page.maxY + (card.maxY - page.maxY) * progress
        var offset = CGPoint(x: translation.x, y: page.maxY + min(0, translation.y) - bottom)
        let top = page.minY + (card.minY - page.minY) * progress + offset.y
        if top < page.minY {
            let over = page.minY - top
            offset.y += over - resist(over, limit: topOvershoot)
        }
        return Pose(progress: progress, offset: offset)
    }

    /// How fast the pose changes for a finger moving at `velocity` (points per second), so the
    /// release's springs start at the pace the page had. Measured over a 240th of a second of the
    /// finger's travel.
    static func poseVelocity(
        translation: CGPoint, velocity: CGPoint, page: CGRect, card: CGRect, topOvershoot: CGFloat
    ) -> Pose {
        let step: CGFloat = 1.0 / 240
        let now = pose(translation: translation, page: page, card: card, topOvershoot: topOvershoot)
        let next = pose(
            translation: CGPoint(x: translation.x + velocity.x * step, y: translation.y + velocity.y * step),
            page: page, card: card, topOvershoot: topOvershoot
        )
        return Pose(
            progress: (next.progress - now.progress) / step,
            offset: CGPoint(x: (next.offset.x - now.offset.x) / step, y: (next.offset.y - now.offset.y) / step)
        )
    }

    /// Whether a release at `velocityY` (pt/s, negative up) lands in the gallery: any clear flick
    /// up does, a release moving down never does, else the projection must pass `commit`.
    static func opensGallery(progress: CGFloat, velocityY: CGFloat, pageHeight: CGFloat) -> Bool {
        if velocityY < -flickSpeed { return true }
        if velocityY > flickSpeed / 2 { return false }
        let projected = -(velocityY / 1000) * decelerationRate / (1 - decelerationRate)
        return progress + projected / max(1, pageHeight * travel) > commit
    }
}

/// The swipe up's first points, before the gallery exists: the same pose the swipe uses once it
/// runs, so the hand-over to the real transition moves nothing. The card is only estimated: this
/// early its size barely changes the page's.
public enum SwitcherPreview {
    /// The cascade's card: two thirds of the page's width (`TabGalleryMetrics`).
    public static func estimatedCard(for page: CGRect) -> CGRect {
        let width = (page.width * TabGalleryMetrics.cascadeWidthFraction).rounded(.down)
        let height = page.height * width / max(1, page.width)
        return CGRect(x: page.midX - width / 2, y: page.midY - height / 2, width: width, height: height)
    }

    public static func progress(translationY: CGFloat, pageHeight: CGFloat) -> CGFloat {
        SwitcherSwipe.progress(translationY: translationY, pageHeight: pageHeight)
    }

    /// The inverse of `progress`, short of the card.
    public static func translationY(forProgress progress: CGFloat, pageHeight: CGFloat) -> CGFloat {
        -min(max(progress, 0), 1) * max(1, pageHeight * SwitcherSwipe.travel)
    }

    public static func pageFrame(translation: CGPoint, page: CGRect, card: CGRect, topOvershoot: CGFloat) -> CGRect {
        let pose = SwitcherSwipe.pose(translation: translation, page: page, card: card, topOvershoot: topOvershoot)
        let p = pose.progress
        return CGRect(
            x: page.minX + (card.minX - page.minX) * p + pose.offset.x,
            y: page.minY + (card.minY - page.minY) * p + pose.offset.y,
            width: max(1, page.width + (card.width - page.width) * p),
            height: max(1, page.height + (card.height - page.height) * p)
        )
    }
}

/// Covered cards in the cascade show only their icon: a title needs most of the card's width to say
/// anything.
enum CardTitle {
    /// Below this visible fraction the title is hidden; above `shown`, fully visible.
    static let hidden: CGFloat = 0.55
    static let shown: CGFloat = 0.7

    static func alpha(visibleFraction: CGFloat) -> CGFloat {
        ((visibleFraction - hidden) / (shown - hidden)).clamped(to: 0...1)
    }
}

extension Comparable {
    func clamped(to range: ClosedRange<Self>) -> Self {
        min(max(self, range.lowerBound), range.upperBound)
    }
}
