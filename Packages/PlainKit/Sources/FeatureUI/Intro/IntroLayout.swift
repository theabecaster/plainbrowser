#if canImport(UIKit)
import BrowserCore
import CoreGraphics

/// Where the dawn window and the mark sit on each step, shared by the view controller (which
/// moves them) and the steps (which leave room for them). Measured from the safe area, never the
/// device.
enum IntroLayout {
    static let topRow: CGFloat = 44
    /// The row's targets sit this far inside the window's top and trailing edges.
    static let rowInset: CGFloat = 8
    /// Each trailing control's room on either side of what it shows. Tight on purpose: each control's
    /// tap area reaches `targetOutset` past what it draws, so targets stay at least 44 pt without
    /// spreading the row.
    static let controlPadding: CGFloat = 6
    static let targetOutset: CGFloat = 8
    /// Between a band's sun and the top row's first trailing control.
    static let sunGap: CGFloat = 10
    /// What a setup page's words and rings take at a band's leading edge, at their largest.
    static let leadingWords: CGFloat = 130
    static let markSize: CGFloat = 96
    /// How far the mark rises above the sill: the ring sits in the window, its stem stands on
    /// the paper.
    static let markLift: CGFloat = 0.2 * markSize
    /// The window's gap to the safe area's top and sides, and its corners.
    static let windowTop: CGFloat = 2
    static let windowInset: CGFloat = 12
    static let windowCorner: CGFloat = 30
    static let bandCorner: CGFloat = 22
    static let windowMaxWidth: CGFloat = 520

    /// The widest the window gets in a layout: the column's own width in the regular one-column
    /// layout, so the window, the sheets and the demos share their edges.
    static func windowWidthLimit(_ mode: Mode) -> CGFloat {
        mode == .regular ? IntroStyle.contentWidth : windowMaxWidth
    }
    /// The tallest the one-column page grows: the dawn window, the headline and the button stay
    /// together instead of spreading over a tall iPad.
    static let regularMaxHeight: CGFloat = 860

    /// How the intro lays out in the window (`IntroViewController.mode()`): from the size classes,
    /// the safe area, the text size and the fold, never the device.
    enum Mode: Equatable {
        /// Not regular both ways: iPhones and the Duo's outer screen.
        case phone
        /// Regular both ways, one column (upright, or the accessibility text sizes).
        case regular
        /// Regular both ways and wide (`IntroRules.columns`): the art in the leading column; the
        /// headline, its line and the buttons in the trailing one. Horizontal spans in the view, inside
        /// the spread's outer margins.
        case wide(words: ClosedRange<CGFloat>, picture: ClosedRange<CGFloat>)

        var isWide: Bool { if case .wide = self { true } else { false } }
    }

    /// The words' column where it is the right one. Beside a fold the safe area keeps a whole strip
    /// clear for the clock, which only fills the top corner: the words take the column to the page's
    /// margin, and only the top row stays clear (`rowInset`).
    static func words(_ column: ClosedRange<CGFloat>, bounds: CGRect, hasFold: Bool) -> (span: ClosedRange<CGFloat>, rowInset: CGFloat) {
        let end = bounds.maxX - CGFloat(FixedChoices.introWideMargin)
        guard hasFold, end > column.upperBound else { return (column, 0) }
        return (column.lowerBound...end, end - column.upperBound)
    }

    /// The paper under the promise mark's foot in the wide layout.
    static let wideFootRoom: CGFloat = 24
    /// The least room between the headline group and the buttons in the wide layout.
    nonisolated static let wideButtonGap: CGFloat = 24

    /// The page the steps are laid out on, in the view: the safe area on a phone. In the regular
    /// layouts its top is at least `FixedChoices.introWideMargin` from the view's (the Duo's inner
    /// screen has no status bar in landscape), its height is capped, and it is centered. The steps,
    /// the scene and the mark take it for the safe area.
    static func spread(safe: CGRect, bounds: CGRect, mode: Mode) -> CGRect {
        guard mode != .phone else { return safe }
        let topPad = max(0, CGFloat(FixedChoices.introWideMargin) - (safe.minY - bounds.minY))
        let room = max(0, safe.height - topPad)
        let height = min(room, mode.isWide ? CGFloat(FixedChoices.introWideMaxHeight) : regularMaxHeight)
        return CGRect(x: safe.minX, y: safe.minY + topPad + (room - height) / 2, width: safe.width, height: height)
    }

    /// Where the room under the art starts in the wide layout, from the spread's top. The step's
    /// picture and the headline share this room's center line.
    static func wideRoomTop(_ step: IntroModel.Step, safeHeight: CGFloat) -> CGFloat {
        switch step {
        // The window and its picture fill the art column: the words center on all of it.
        case .promise, .messages, .defaultBrowser: rowTop(step, safeHeight: safeHeight, wide: true) + topRow
        default: windowTop + windowHeight(step, safeHeight: safeHeight, wide: true)
        }
    }

    /// The room under the tall window on the Messages and default steps in the wide layout, so the
    /// window and its picture read as one piece of art. The default step's room also holds the mark's
    /// foot.
    static func widePictureRoom(_ step: IntroModel.Step) -> CGFloat {
        step == .defaultBrowser ? 150 + markSize / 2 - markLift : 150
    }

    private static func clamp(_ value: CGFloat, _ low: CGFloat, _ high: CGFloat) -> CGFloat {
        min(max(value, low), high)
    }

    /// `typing`: a field of the Messages step is open on the phone's layout (the keyboard is up).
    static func isBand(_ step: IntroModel.Step, typing: Bool = false) -> Bool {
        step == .inside || step == .icon || step == .blocking || step == .browseForMe || step == .packages
            || (step == .messages && typing)
    }

    static func windowHeight(_ step: IntroModel.Step, safeHeight: CGFloat, wide: Bool = false, typing: Bool = false) -> CGFloat {
        // While a Messages field is open on a phone the window closes to a band: the fields and the
        // buttons need the room the keyboard leaves.
        if step == .messages, typing, !wide { return clamp(safeHeight * 0.085, 56, 76) }
        if wide {
            switch step {
            case .promise: return max(200, safeHeight - windowTop - (markSize / 2 - markLift) - wideFootRoom)
            case .defaultBrowser, .messages: return max(170, safeHeight - windowTop - widePictureRoom(step))
            default: break
            }
        }
        return switch step {
        case .promise: clamp(safeHeight * 0.40, 200, 360)
        // A shorter window on a short screen, so the example keeps its room.
        case .defaultBrowser: safeHeight < 700 ? clamp(safeHeight * 0.2, 120, 170) : clamp(safeHeight * 0.28, 170, 280)
        // Shorter than the default step's: more goes under it.
        case .messages: clamp(safeHeight * 0.2, 120, 220)
        case .inside, .icon, .blocking, .browseForMe, .packages: clamp(safeHeight * 0.085, 56, 76)
        }
    }

    static func rise(_ step: IntroModel.Step) -> CGFloat {
        switch step {
        case .promise: 0.12
        case .inside: 0.35
        case .icon: 0.55
        case .blocking: 0.75
        case .browseForMe: 0.88
        case .defaultBrowser: 0.94
        case .packages: 0.94
        case .messages: 1
        }
    }

    /// The room a step leaves under its top row for the window, and on the promise step for the
    /// mark's foot.
    static func reserve(_ step: IntroModel.Step, safeHeight: CGFloat, wide: Bool = false, typing: Bool = false) -> CGFloat {
        let window = windowTop + windowHeight(step, safeHeight: safeHeight, wide: wide, typing: typing)
            - rowTop(step, safeHeight: safeHeight, wide: wide, typing: typing) - topRow
        return step == .promise ? window + markSize / 2 - markLift : window
    }

    /// The room above the top row: less than `rowInset` on a band, so the row stays in its middle.
    static func rowTop(_ step: IntroModel.Step, safeHeight: CGFloat, wide: Bool = false, typing: Bool = false) -> CGFloat {
        let height = windowHeight(step, safeHeight: safeHeight, wide: wide, typing: typing)
        return windowTop + min(rowInset, max(0, (height - topRow) / 2))
    }

    static func promiseMark(safe: CGRect, mode: Mode = .phone) -> CGRect {
        let sill = safe.minY + windowTop + windowHeight(.promise, safeHeight: safe.height, wide: mode.isWide)
        let midX = if case let .wide(_, picture) = mode { (picture.lowerBound + picture.upperBound) / 2 } else { safe.midX }
        return CGRect(x: midX - markSize / 2, y: sill - markSize / 2 - markLift, width: markSize, height: markSize)
    }

    /// The mark during the splash: in the middle of the safe area, or of the picture column in the
    /// wide layout (never on the Duo's crease).
    static func splashMark(safe: CGRect, mode: Mode = .phone) -> CGRect {
        var area = safe
        if case let .wide(_, picture) = mode {
            area.origin.x = picture.lowerBound
            area.size.width = picture.upperBound - picture.lowerBound
        }
        let side = min(min(area.width, area.height) * 0.46, 220)
        return CGRect(x: area.midX - side / 2, y: area.midY - side / 2 - 20, width: side, height: side)
    }

    /// The dawn window on a step. `safe` is the safe area, or in the wide layout the spread.
    /// - Parameter trailingControls: the width the top row's glyph and Skip take at the window's
    ///   right edge (0 with no glyph, and in a right-to-left layout, where they are on the left).
    static func scene(
        _ step: IntroModel.Step, safe: CGRect, mode: Mode = .phone, trailingControls: CGFloat = 0, typing: Bool = false
    ) -> DawnView.Scene {
        var width = min(safe.width - 2 * windowInset, windowWidthLimit(mode))
        var midX = safe.midX
        if case let .wide(_, picture) = mode {
            // The art column's whole width: its edges are the spread's (the margin and the gutter).
            width = picture.upperBound - picture.lowerBound
            midX = (picture.lowerBound + picture.upperBound) / 2
        }
        let band = isBand(step, typing: typing)
        let sunMaxX = band && trailingControls > 0 ? width - trailingControls - sunGap : .infinity
        // Large controls can leave the sun no room beside the leading words: it stays under the horizon.
        let sunFits = sunMaxX - 2 * DawnView.smallestSun >= leadingWords
        return DawnView.Scene(
            frame: CGRect(x: midX - width / 2, y: safe.minY + windowTop, width: width,
                          height: windowHeight(step, safeHeight: safe.height, wide: mode.isWide, typing: typing)),
            cornerRadius: band ? bandCorner : windowCorner,
            rise: sunFits ? rise(step) : -1,
            horizon: band ? 0.8 : 0.72,
            sunMaxX: sunMaxX
        )
    }
}
#endif
