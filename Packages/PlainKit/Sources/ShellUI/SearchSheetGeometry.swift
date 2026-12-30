import BrowserCore
import CoreGraphics
import Foundation

// Plain values free of UIKit, so `swift test` checks them on macOS.

/// Where the open search sheet sits and how its parts follow one progress value (0 closed, 1 open).
enum SearchSheetGeometry {
    /// A share of the screen's height.
    static var topShare: CGFloat { CGFloat(FixedChoices.searchSheetTopShare) }
    /// Under this height the sheet starts right under the safe area.
    static var shortScreen: CGFloat { CGFloat(FixedChoices.searchSheetShortScreen) }
    /// From the safe area's top.
    static let topMargin: CGFloat = 8
    static let fieldInset: CGFloat = 16
    /// The bar's buttons are gone by this progress.
    static let barFadeEnd: CGFloat = 0.35
    static var collapseProgress: CGFloat { CGFloat(FixedChoices.searchSheetCollapseProgress) }
    static var flickVelocity: CGFloat { CGFloat(FixedChoices.searchSheetFlickVelocity) }

    static func sheetTop(height: CGFloat, safeTop: CGFloat) -> CGFloat {
        let least = safeTop + topMargin
        guard height >= shortScreen else { return least }
        return max(least, (height * topShare).rounded())
    }

    static func barAlpha(progress: CGFloat) -> CGFloat {
        1 - min(max(progress / barFadeEnd, 0), 1)
    }

    /// What comes waits this much further than what goes: the render server draws straight lines between the curve's points, up to 0.137
    /// apart, and one line must not hold both.
    static let turnGap: CGFloat = 0.14

    /// Cancel stands where the bar's buttons were, so it comes once they are gone.
    static func cancelAlpha(progress: CGFloat) -> CGFloat {
        min(max((progress - barFadeEnd - turnGap) / 0.3, 0), 1)
    }

    /// The resting site's name goes, then the open field's text comes.
    static func words(progress: CGFloat) -> (host: CGFloat, field: CGFloat) {
        let turn: CGFloat = 0.2
        return (1 - min(max(progress / turn, 0), 1), min(max((progress - turn - turnGap) / 0.25, 0), 1))
    }

    /// The bar's handle hands over to the sheet's: two are never drawn.
    static func handles(progress: CGFloat) -> (bar: CGFloat, sheet: CGFloat) {
        let turn: CGFloat = 0.15
        return (1 - min(max(progress / turn, 0), 1), min(max((progress - turn - turnGap) / 0.2, 0), 1))
    }

    /// `translation` is points down from `start`. Never past fully open.
    static func progress(start: CGFloat, translation: CGFloat, travel: CGFloat) -> CGFloat {
        guard travel > 0 else { return start }
        return min(max(start - translation / travel, 0), 1)
    }

    /// `velocity`: points per second, down positive.
    static func collapses(progress: CGFloat, velocity: CGFloat) -> Bool {
        if velocity >= flickVelocity { return true }
        if velocity <= -flickVelocity { return false }
        return progress < collapseProgress
    }

    /// The move that brings the corner of a view laid out at `open` to `rest`'s at 0. Never a scale: the pill draws its glass at the size
    /// `scale` gives, so its ends stay round (`AddressPill.setMorphScale`).
    static func transform(open: CGRect, rest: CGRect, progress: CGFloat) -> CGAffineTransform {
        guard open.width > 0, open.height > 0 else { return .identity }
        let closed = 1 - min(max(progress, 0), 1)
        return CGAffineTransform(translationX: (rest.minX - open.minX) * closed, y: (rest.minY - open.minY) * closed)
    }

    static func scale(open: CGRect, rest: CGRect, progress: CGFloat) -> CGSize {
        guard open.width > 0, open.height > 0 else { return CGSize(width: 1, height: 1) }
        let closed = 1 - min(max(progress, 0), 1)
        return CGSize(width: 1 + (rest.width / open.width - 1) * closed, height: 1 + (rest.height / open.height - 1) * closed)
    }

    /// `point` lands on the visible side pane, so the sheet's background lets the touch through. Both in the sheet's coordinates.
    static func passesToPane(_ point: CGPoint, paneFrame: CGRect?) -> Bool {
        guard let paneFrame, !paneFrame.isEmpty else { return false }
        return paneFrame.contains(point)
    }
}
