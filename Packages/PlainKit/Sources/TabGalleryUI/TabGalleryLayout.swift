import BrowserCore
import CoreGraphics
import Foundation

/// The tab gallery's column rule for the wide grid (docs/plan.md, section 6). Columns are always
/// even, so on the Duo's inner screen the middle gap sits on the fold. The width comes from the
/// gallery's own bounds, never from the screen or the device model. The values live in
/// `FixedChoices`.
public enum TabGalleryLayout {
    /// Below this width the wide grid shows the narrow column count.
    public static let wideWidth = CGFloat(FixedChoices.tabGalleryWideWidth)

    public static func columnCount(forWidth width: CGFloat) -> Int {
        width < wideWidth ? FixedChoices.tabGalleryColumns.narrow : FixedChoices.tabGalleryColumns.wide
    }
}

/// Where a card sits in the app-switcher cascade, as a function of its position relative to the
/// focused card (`r = index - scroll position`, in cards). Distances are in card widths.
/// docs/research/arc-tab-switcher.md has the measurements these numbers come from.
///
/// Later tabs lie on top. Cards to the left bunch up and shrink a little: the first peeks about
/// 0.21 of a card, the second a sliver more. The card to the right sits 0.78 of a card over and
/// covers the focused card's right edge. One smooth curve joins the two sides (the slope matches at
/// r = 0), so a card never changes speed abruptly as it passes the middle: cards to the right move
/// faster than the finger, cards to the left slower, which is the parallax of the iOS app switcher.
enum CascadeCurve {
    /// How far the left stack reaches at most, in card widths.
    static let leftLimit: CGFloat = 0.294
    /// How fast the left stack bunches up: each step left shows about 29% of the step before.
    static let leftDecay: CGFloat = 1.252
    /// Where the next card to the right sits, in card widths.
    static let rightOffset: CGFloat = 0.78
    /// The first card to the left is this much smaller; deeper ones shrink a little more, to 0.93.
    static let firstStepShrink: CGFloat = 0.05

    /// The slope at r = 0, shared by both sides.
    static var slope: CGFloat { leftLimit * leftDecay }
    private static var rightBend: CGFloat { rightOffset - slope }

    /// The horizontal offset of the card's center from the focus point, in card widths.
    static func offset(_ r: CGFloat) -> CGFloat {
        if r >= 0 { return slope * r + rightBend * r * r }
        return -leftLimit * (1 - exp(leftDecay * r))
    }

    /// The card's scale: full size from the focus to the right, a little smaller to the left.
    static func scale(_ r: CGFloat) -> CGFloat {
        1 - firstStepShrink * depth(r) / depth(-1)
    }

    /// How deep in the stack, 0 (the focus or right of it) to 1 (far left).
    static func depth(_ r: CGFloat) -> CGFloat {
        r >= 0 ? 0 : 1 - exp(leftDecay * r)
    }

    /// The farthest a visible card sits to the left and right of the focus, in cards. Beyond these
    /// a card is hidden under its neighbors or off screen.
    static let visibleRange: ClosedRange<CGFloat> = -4.5...3
}

/// The gallery's geometry as plain values, free of UIKit so `swift test` checks it on macOS.
///
/// Compact width (phones, the Duo's outer screen): the app-switcher cascade, one row of
/// page-shaped cards that scrolls sideways. Regular width (the Duo's inner screen): pages of an
/// even-column grid that also scroll sideways, so swiping up closes a card everywhere. Every size
/// is absolute and comes from the gallery's bounds, so a scroll never measures anything.
struct TabGalleryMetrics: Equatable {
    enum Style: Equatable {
        case cascade
        case grid
    }

    /// The gallery's bounds.
    var width: CGFloat
    var height: CGFloat
    /// The safe area, which cards stay inside.
    var safeTop: CGFloat = 0
    var safeLeft: CGFloat = 0
    var safeBottom: CGFloat = 0
    var safeRight: CGFloat = 0
    /// Whether the horizontal size class is compact.
    var isCompactWidth: Bool
    /// The title font's line height at the current Dynamic Type size.
    var titleLineHeight: CGFloat
    /// Room the floating bar takes at the bottom, from the bottom edge of the safe area.
    var bottomChrome: CGFloat = 0
    /// Room a control over the cards takes at the top (the profile switcher), under the safe area.
    var topChrome: CGFloat = 0
    /// In the grid, this many slots (a lone card) sit in one row centered on the screen instead
    /// of filling the grid from its top left; 0 fills the grid as usual.
    var centeredRow = 0
    /// The page's top that a floating bar covers; thumbnails leave it out (`pageAspect`).
    var pageTopInset: CGFloat = 0
    /// The bottom edge of a sensor the system reports over the cards' top (the camera on the Duo's
    /// outer screen, which sits below the safe area's top there): the cascade starts under it,
    /// so the card right of the focus never runs under the camera. 0 with none, and in the grid.
    var occludedTop: CGFloat = 0
    /// How many tabs the list has: a wide grid with a few shows them larger and centered
    /// (`isSparse`). 0 leaves the grid as it is.
    var tabCount = 0

    /// Space around the cards and between grid cards.
    static let margin: CGFloat = 16
    static let spacing: CGFloat = 16
    /// A cascade card is this much of the space it has: the Arc measurement (0.66 of the screen).
    static let cascadeWidthFraction: CGFloat = 0.66
    /// Grid cards take the page's shape, kept inside these bounds (height over width;
    /// `FixedChoices.tabGalleryGridAspect`).
    static let gridAspect = CGFloat(FixedChoices.tabGalleryGridAspect.min)...CGFloat(FixedChoices.tabGalleryGridAspect.max)
    /// The narrowest grid card (`FixedChoices.tabGalleryMinGridCardWidth`).
    static let minGridCardWidth = CGFloat(FixedChoices.tabGalleryMinGridCardWidth)
    /// The site icon over each card.
    static let faviconSize: CGFloat = 20
    /// The icon inside it: the strip's 16 pt, with room for a one-tone mark's plate.
    static let faviconGlyphSide: CGFloat = 16
    /// The gap between the title row and its card.
    static let headerGap: CGFloat = 8
    /// A card with no picture yet (a tab not shown since launch, docs/decisions.md, "A tab never
    /// shown draws its site"): the site's icon at this side, over its title and host on paper. The
    /// icon is decoded once at this size and the title row's 20 pt icon shows the same image, so a
    /// card still decodes one icon.
    static let siteIconSide: CGFloat = 32
    /// The icon inside it, with room for a one-tone mark's plate (`SiteIconView`).
    static let siteIconGlyphSide: CGFloat = 26
    /// The title on such a card: this share of the card's width in points, kept inside the range,
    /// so it reads as a page's title in miniature on a phone's cascade card and a small grid card.
    static let siteTitleWidthShare: CGFloat = 0.072
    static let siteTitleSize: ClosedRange<CGFloat> = 13...21
    /// The most title lines such a card shows before it truncates.
    static let siteTitleLines = 3
    /// The host under the title: this share of the title's size, a caption's step down.
    static let siteHostScale: CGFloat = 0.72
    /// The margin from the card's leading edge: this share of its width, kept inside the range
    /// (a page's margin in miniature, never tight on a small grid card nor wide on a big one).
    static let siteInsetWidthShare: CGFloat = 0.09
    static let siteInset: ClosedRange<CGFloat> = 12...24
    /// The icon's distance from the card's top: this share of its height, between one and two
    /// margins, so the site sits in the page's upper part where a page's header would be.
    static let siteTopHeightShare: CGFloat = 0.12
    /// The narrowest the site's words run, as a share of the card: a narrower shown part (a
    /// short landscape cascade) lets the words run on under the edge rather than wrap a letter a line.
    static let siteColumnMinShare: CGFloat = 0.45
    /// The × on a card: a plate this wide inside a `Metrics.tapTarget` hit area, its glyph this
    /// big. Small enough to stay quiet next to the title, as Safari's.
    static let closePlateSide: CGFloat = 24
    static let closeGlyphSize: CGFloat = 10
    /// The plate's gap to the edge of the card's shown part (the title row's own inset).
    static let closeInset: CGFloat = 2
    /// A card shows its × while at least this much of it is uncovered: the focused cascade card
    /// has the next card over its trailing 22%, and still needs a close target.
    static let closeMinimumShownFraction: CGFloat = 0.5
    /// The most grid rows a page shows.
    static let maxGridRows = 3

    var style: Style { isCompactWidth ? .cascade : .grid }

    /// The area cards may use: inside the safe area, above the floating bar.
    var contentMinX: CGFloat { safeLeft }
    var contentWidth: CGFloat { max(1, width - safeLeft - safeRight) }
    var contentMinY: CGFloat { max(safeTop, style == .cascade ? occludedTop : 0) + topChrome + Self.margin }
    var contentHeight: CGFloat { max(1, height - safeBottom - bottomChrome - Self.margin - contentMinY) }

    /// The row above a card with its icon and title.
    var headerHeight: CGFloat {
        (max(Self.faviconSize, titleLineHeight) + Self.headerGap).rounded(.up)
    }

    /// The page's own shape: the shell's page runs from under the status bar to the bottom edge,
    /// beside a vertical bar (the safe area's sides). Thumbnails are pictures of that area, so a
    /// card of this shape shows the whole picture with no strip of card under it.
    var pageAspect: CGFloat {
        guard width > 0 else { return 1 }
        return max(1, height - safeTop - pageTopInset) / contentWidth
    }

    /// The page preview's height over its width. In the cascade a card is the whole page, the
    /// way the app switcher shows a whole app, so the zoom into it is one continuous scale.
    var thumbnailAspect: CGFloat {
        guard width > 0 else { return 1 }
        switch style {
        case .cascade: return pageAspect
        case .grid: return min(max(pageAspect, Self.gridAspect.lowerBound), Self.gridAspect.upperBound)
        }
    }

    // MARK: Cascade

    /// The card's width: two-thirds of the space, or less when the height is short.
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

    /// A wide grid (four columns) with only a few tabs: they show as the narrow grid would,
    /// larger and centered, instead of small in the top left corner of a large screen
    /// (`FixedChoices.tabGallerySparseCount`). Never on a width that shows the narrow grid anyway.
    var isSparse: Bool {
        guard style == .grid, (1...FixedChoices.tabGallerySparseCount).contains(tabCount) else { return false }
        let wide = TabGalleryLayout.columnCount(forWidth: contentWidth)
        return wide > FixedChoices.tabGalleryColumns.narrow && gridCardWidth(columns: wide) >= Self.minGridCardWidth
    }

    /// The widest grid card that still leaves room for two rows above the bar, so a page of the
    /// grid always shows at least four tabs.
    private var gridWidthForTwoRows: CGFloat {
        let thumbnail = (contentHeight - Self.spacing) / 2 - headerHeight
        return max(1, (thumbnail / thumbnailAspect).rounded(.down))
    }

    var thumbnailHeight: CGFloat {
        (cardWidth * thumbnailAspect).rounded()
    }

    /// A card with its title row.
    var cardSize: CGSize {
        CGSize(width: cardWidth, height: headerHeight + thumbnailHeight)
    }

    /// Scroll distance per card in the cascade: the distance the next card travels to reach the
    /// focus, so the focused card follows the finger on average.
    var cascadeStep: CGFloat {
        max(1, (CascadeCurve.rightOffset * cardWidth).rounded())
    }

    /// How much of its width a card shows from its leading edge while it rests next to the focus
    /// in the cascade: the screen's edge cuts the rest. A never-shown card's icon, title and host
    /// keep to this column, so its title wraps inside what shows instead of running off the
    /// screen (cards-archive design review, 2026-12-01). The whole card in the grid.
    var siteColumnShare: CGFloat {
        guard style == .cascade, cardWidth > 1 else { return 1 }
        let left = focusPoint.x + (CascadeCurve.rightOffset - 0.5) * cardWidth
        let shown = (width - safeRight - left) / cardWidth
        return shown.clamped(to: Self.siteColumnMinShare...1)
    }

    /// The focused card's preview center, on screen.
    var focusPoint: CGPoint {
        let blockHeight = headerHeight + thumbnailHeight
        let top = contentMinY + ((contentHeight - blockHeight) / 2).rounded()
        return CGPoint(x: (contentMinX + contentWidth / 2).rounded(), y: top + headerHeight + thumbnailHeight / 2)
    }

    // MARK: Grid

    /// Visible grid columns. Even, so the middle gap stays on the Duo's fold.
    var columns: Int {
        let wide = TabGalleryLayout.columnCount(forWidth: contentWidth)
        // Fewer, wider cards when the wide count would leave titles unreadable (the Duo's inner
        // screen in portrait). Still even.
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

    /// Grid rows per page: as many whole cards as fit above the bar.
    var rows: Int {
        let row = headerHeight + thumbnailHeight
        let count = Int(((contentHeight + Self.spacing) / (row + Self.spacing)).rounded(.down))
        return min(max(1, count), Self.maxGridRows)
    }

    var cardsPerPage: Int { columns * rows }

    /// The rows a page centers top to bottom: every row of a full page, or only the rows a sparse
    /// grid has.
    var centeredRows: Int {
        isSparse ? min(rows, (tabCount + columns - 1) / columns) : rows
    }

    /// The inset that centers the columns in the safe area. With an even column count the middle
    /// gap sits on the center line, where the Duo folds.
    var sideInset: CGFloat {
        let count = CGFloat(columns)
        let used = cardWidth * count + Self.spacing * (count - 1)
        return ((contentWidth - used) / 2).rounded(.down)
    }

    /// Scroll distance per grid page.
    var pageWidth: CGFloat { contentWidth }

    /// The center of grid card `index`'s preview, in content coordinates (scroll offset 0).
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
        // A sparse grid centers the rows it has, not the rows a full page would have.
        let shownRows = centeredRows
        let block = CGFloat(shownRows) * rowHeight + CGFloat(shownRows - 1) * Self.spacing
        let top = contentMinY + ((contentHeight - block) / 2).rounded()
        let x = CGFloat(page) * pageWidth + contentMinX + sideInset + CGFloat(column) * (cardWidth + Self.spacing) + cardWidth / 2
        let y = top + CGFloat(row) * (rowHeight + Self.spacing) + headerHeight + thumbnailHeight / 2
        return CGPoint(x: x, y: y)
    }

    // MARK: Split cards (docs/research/tab-model-2026-11-30.md, section 6.1)

    /// Each of `count` cards' slot: its entry's place. A split's right half (`rightHalves`, by
    /// index; its left half is the card before it) shares its left half's slot: a split is one
    /// card, one unit wide (owner, 2026-12-01: "One card wide, same scale"). Every other card
    /// has a slot of its own.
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

    /// A split card's half: its width, half a card's less the seam's share
    /// (`FixedChoices.switcherSplitSeam`), so each pane shows at the scale of a whole page on any
    /// other card.
    var splitHalfWidth: CGFloat {
        max(1, ((cardWidth - CGFloat(FixedChoices.switcherSplitSeam)) / 2).rounded(.down))
    }

    /// How far a half's center sits from its card's center.
    var splitHalfOffset: CGFloat {
        (cardWidth - splitHalfWidth) / 2
    }

    // MARK: Scrolling

    /// The scroll distance between two resting positions: one card, or one grid page.
    var snapUnit: CGFloat {
        style == .cascade ? cascadeStep : pageWidth
    }

    /// How many resting positions `count` tabs have.
    func stopCount(for count: Int) -> Int {
        guard count > 0 else { return 1 }
        switch style {
        case .cascade: return count
        case .grid: return (count + cardsPerPage - 1) / cardsPerPage
        }
    }

    /// The scroll view's content width for `count` tabs.
    func contentWidth(for count: Int) -> CGFloat {
        width + CGFloat(stopCount(for: count) - 1) * snapUnit
    }

    func maxOffset(for count: Int) -> CGFloat {
        CGFloat(stopCount(for: count) - 1) * snapUnit
    }

    /// The resting scroll offset that shows tab `index`: focused in the cascade, its page in the grid.
    func restingOffset(for index: Int) -> CGFloat {
        switch style {
        case .cascade: return CGFloat(index) * cascadeStep
        case .grid: return CGFloat(index / cardsPerPage) * pageWidth
        }
    }

    /// Where a card at fractional slot `slot` shows when the scroll offset is `offset`, on screen.
    /// Fractional slots are cards moving between places (closing a gap, a reorder).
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

    /// The tab indices that may be on screen at scroll offset `offset`, before any card moves.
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
    /// the system's projected stop, rounded to the nearest card or page. A clear flick always
    /// moves at least one, so a short quick swipe is never swallowed.
    func snappedOffset(projected: CGFloat, current: CGFloat, velocity: CGFloat, count: Int) -> CGFloat {
        let unit = snapUnit
        let last = CGFloat(stopCount(for: count) - 1)
        var stop = (projected / unit).rounded()
        let start = (current / unit).rounded()
        if stop == start, abs(velocity) > ScrollSnap.minimumFlick {
            stop += velocity > 0 ? 1 : -1
        }
        if style == .grid {
            // Pages move one at a time, like the Home Screen: a page is a screenful to read.
            stop = min(max(stop, start - 1), start + 1)
        }
        return min(max(stop, 0), last) * unit
    }
}

/// Where a card shows on screen.
struct CardPlacement: Equatable {
    /// The center of the card's preview.
    var center: CGPoint
    var scale: CGFloat
    /// How deep in the cascade's left stack, 0...1.
    var depth: CGFloat
    /// Position relative to the focus, in cards (cascade only).
    var r: CGFloat
}

enum ScrollSnap {
    /// A release faster than this (points per millisecond) counts as a flick.
    static let minimumFlick: CGFloat = 0.3
}

/// Swipe a card up to close it (docs/plan.md, section 5, "Close tab"; WWDC18 "Designing Fluid
/// Interfaces").
///
/// The card follows the finger 1:1 upward and resists downward. On release, the throw is
/// projected with `UIScrollView.DecelerationRate.fast`. It closes when the projection passes 40%
/// of the card's height, or when the flick is faster than 500 pt/s upward. Otherwise it springs
/// back.
enum CardSwipe {
    static let closeFraction: CGFloat = 0.4
    /// A flick up this fast closes from any height: the app switcher takes a light flick, and
    /// at 800 pt/s a quick thumb flick often fell short (owner feedback, "hard to drag a tab").
    static let closeVelocity: CGFloat = 500
    /// `UIScrollView.DecelerationRate.fast`: a slow release does not carry a card far.
    static let decelerationRate: CGFloat = 0.99
    /// A release moving down faster than this keeps the card, wherever it is.
    static let keepVelocity: CGFloat = 300
    /// UIScrollView's rubber-band constant.
    static let rubberBand: CGFloat = 0.55
    /// A drag up this close to vertical lifts the card (tan 30°: within 60° of straight up);
    /// flatter, the gallery scrolls. Thumbs swipe up in an arc, so an even split (45°) sent many
    /// lifts to the scroll. Down stays at 45°: it only rubber-bands.
    static let liftSlope: CGFloat = 0.577
    /// The finger's travel before its direction decides between lifting the card and scrolling
    /// (`LiftGestureRecognizer`): a few points, under the scroll view's own ~10 pt, so a lift
    /// starts first and the card moves from the first frames of the drag.
    static let lockDistance: CGFloat = 6
    /// The card pays the locking travel back over this much more finger travel, so it neither
    /// jumps on the first frame nor stays behind the finger.
    static let takeUp: CGFloat = 12

    /// Whether a move in `direction` (a velocity or a travel) lifts a card rather than scrolling
    /// the gallery.
    static func isLift(velocity direction: CGPoint) -> Bool {
        if direction.y < 0 { return -direction.y > abs(direction.x) * liftSlope }
        return direction.y > abs(direction.x)
    }

    /// Where a throw released at `velocity` (pt/s) would come to rest, relative to the release.
    static func projectedDistance(velocity: CGFloat) -> CGFloat {
        (velocity / 1000) * decelerationRate / (1 - decelerationRate)
    }

    /// `translation` and `velocity` are vertical, negative upward.
    static func shouldClose(translation: CGFloat, velocity: CGFloat, cardHeight: CGFloat) -> Bool {
        if velocity < -closeVelocity { return true }
        if velocity > keepVelocity { return false }
        return translation + projectedDistance(velocity: velocity) < -cardHeight * closeFraction
    }

    /// The card's offset for a finger `translation` points down: 1:1 upward, resisting downward.
    static func offset(translation: CGFloat, cardHeight: CGFloat) -> CGFloat {
        guard translation > 0, cardHeight > 0 else { return translation }
        return (1 - 1 / (translation * rubberBand / cardHeight + 1)) * cardHeight
    }

    /// The finger translation that `offset(translation:cardHeight:)` shows as `offset`: a card
    /// caught while it springs back down picks the band up from where it is on screen.
    static func translation(forOffset offset: CGFloat, cardHeight: CGFloat) -> CGFloat {
        guard offset > 0, cardHeight > 0 else { return offset }
        let fraction = min(offset / cardHeight, 0.999)
        return (1 / (1 - fraction) - 1) * cardHeight / rubberBand
    }
}

/// The swipe up from the address bar into the gallery, modeled on the home-indicator swipe into
/// the app switcher (docs/research/arc-tab-switcher.md). The page shrinks with the distance the
/// finger travels and reaches its card's size a little under halfway up; past that it resists.
/// On release the movement is projected like a scroll view's; the thresholds are the shell's
/// (`FixedChoices.gallerySwipeCommit`, `galleryFlickSpeed`).
enum SwitcherSwipe {
    /// The page is card-sized after the finger travels this share of the page's height.
    static let travel: CGFloat = 0.4
    /// How far past the card's size a long drag can shrink the page.
    static let overshoot: CGFloat = 0.15
    /// `UIScrollView.DecelerationRate.fast`: a slow release does not carry far.
    static let decelerationRate: CGFloat = 0.99
    static var commit: CGFloat { CGFloat(FixedChoices.gallerySwipeCommit) }
    /// A swipe up on the gallery's empty space this long goes back to the page, like a swipe up
    /// in the app switcher goes home.
    static let backTravel: CGFloat = 40
    static var flickSpeed: CGFloat { CGFloat(FixedChoices.galleryFlickSpeed) }

    /// 0 (the page) to 1 (the card) for a finger `translationY` points down (negative is up).
    /// One curve with no bend on the way up: 1:1 with the travel to the card's size, then it
    /// eases off toward `overshoot` starting at that same slope (`resist`). The page's size is
    /// nothing the eye can place on the way (the card's rest is elsewhere), so a change of pace
    /// there read as a catch under the finger: the rubber band used to begin at 0.55 of the
    /// finger's pace (docs/research/tab-gallery-feel.md). Below the start the page is at full
    /// size, an edge the eye sees: it resists at once there, as a scroll view does at its end.
    static func progress(translationY: CGFloat, pageHeight: CGFloat) -> CGFloat {
        let raw = -translationY / max(1, pageHeight * travel)
        if raw <= 0 { return max(-0.05, raw * 0.1) }
        if raw <= 1 { return raw }
        return 1 + resist(raw - 1, limit: overshoot)
    }

    /// Resistance with no bend where it begins: `distance` past a line shows as at most `limit`,
    /// and starts at the finger's own pace (slope 1 at 0, falling smoothly).
    static func resist(_ distance: CGFloat, limit: CGFloat) -> CGFloat {
        guard distance > 0, limit > 0 else { return 0 }
        return limit * (1 - 1 / (distance / limit + 1))
    }

    /// Where a finger holds the page: how far along (0 the page, 1 the card) and how far off the
    /// zoom's own path, in points.
    struct Pose: Equatable {
        var progress: CGFloat
        var offset: CGPoint
    }

    /// The pose for a finger at `translation` (points, negative up) from where it came down: the
    /// page shrinks with the travel, its bottom edge stays under the finger and it moves
    /// sideways with it. Its top stays out of the status bar: past the page's own top edge it
    /// resists, by `topOvershoot` at most, so the page's heading never slides under the clock.
    /// A pure function of the finger: the same point always shows the same page.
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

    /// How fast the pose is changing for a finger at `translation` moving at `velocity` (points
    /// per second): what the release's springs start with, so the page leaves the finger at the
    /// pace it had under it. Measured over a 240th of a second of the finger's travel.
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

    /// Whether a release at `progress` moving at `velocityY` (pt/s, negative up) lands in the
    /// gallery: any clear flick up does, a release moving down never does, else the projection
    /// must pass `commit`.
    static func opensGallery(progress: CGFloat, velocityY: CGFloat, pageHeight: CGFloat) -> Bool {
        if velocityY < -flickSpeed { return true }
        if velocityY > flickSpeed / 2 { return false }
        let projected = -(velocityY / 1000) * decelerationRate / (1 - decelerationRate)
        return progress + projected / max(1, pageHeight * travel) > commit
    }
}

/// The swipe up's first points, before the gallery exists (the phone bar's pre-lift, lead
/// 2026-12-11): where the page would be for a finger at `translation`, by the same pose the swipe
/// uses once it runs (`SwitcherSwipe.pose`), so the hand-over to the real transition moves
/// nothing. The card is only estimated here: at these first points the page has moved a few
/// hundredths of the way, and the card's size changes the page's by that share of the difference.
public enum SwitcherPreview {
    /// The cascade's card for a page of `page`'s shape: two thirds of its width (`TabGalleryMetrics`).
    public static func estimatedCard(for page: CGRect) -> CGRect {
        let width = (page.width * TabGalleryMetrics.cascadeWidthFraction).rounded(.down)
        let height = page.height * width / max(1, page.width)
        return CGRect(x: page.midX - width / 2, y: page.midY - height / 2, width: width, height: height)
    }

    /// 0 (the page) to 1 (the card), as the swipe shows it.
    public static func progress(translationY: CGFloat, pageHeight: CGFloat) -> CGFloat {
        SwitcherSwipe.progress(translationY: translationY, pageHeight: pageHeight)
    }

    /// The finger travel (points, negative up) that shows `progress` of the way, short of the card.
    public static func translationY(forProgress progress: CGFloat, pageHeight: CGFloat) -> CGFloat {
        -min(max(progress, 0), 1) * max(1, pageHeight * SwitcherSwipe.travel)
    }

    /// The page's frame for a finger at `translation` (points, negative up).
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

/// When a card's title shows. Covered cards in the cascade show only their icon, as in Arc: a
/// title needs most of the card's width to say anything.
enum CardTitle {
    /// Below this visible fraction of the card, the title is hidden; above `shown`, fully visible.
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
