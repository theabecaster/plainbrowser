import BrowserCore
import CoreGraphics
import Foundation

// The search sheet's open and close as plain values, free of UIKit so `swift test` checks them on
// macOS. Measured from Arc Search on the Duo's outer screen, frame by frame
// (docs/research/arc-address-expand.md); the numbers that are Plain's own say so.

/// Where the open search sheet sits and how its parts follow one progress value (0 closed: the
/// resting pill; 1 open).
enum SearchSheetGeometry {
    /// The open sheet's top edge as a share of the screen's height (`FixedChoices`).
    static var topShare: CGFloat { CGFloat(FixedChoices.searchSheetTopShare) }
    /// Under this height the sheet starts right under the safe area (`FixedChoices`).
    static var shortScreen: CGFloat { CGFloat(FixedChoices.searchSheetShortScreen) }
    /// The sheet's top never comes closer to the safe area's top than this.
    static let topMargin: CGFloat = 8
    /// The field's distance under the sheet's top edge (Arc Search: 16 pt); the handle sits in it.
    static let fieldInset: CGFloat = 16
    /// The bar's buttons ride up with the sheet and are gone by this progress (Arc Search: its
    /// bar icons are gone about 100 ms into a 280 ms move).
    static let barFadeEnd: CGFloat = 0.35
    /// A release less open than this collapses the sheet (`FixedChoices`).
    static var collapseProgress: CGFloat { CGFloat(FixedChoices.searchSheetCollapseProgress) }
    /// A flick this fast decides the release (`FixedChoices`).
    static var flickVelocity: CGFloat { CGFloat(FixedChoices.searchSheetFlickVelocity) }

    /// The open sheet's top edge, from the root view's top.
    static func sheetTop(height: CGFloat, safeTop: CGFloat) -> CGFloat {
        let least = safeTop + topMargin
        guard height >= shortScreen else { return least }
        return max(least, (height * topShare).rounded())
    }

    /// The bar's opacity at `progress`.
    static func barAlpha(progress: CGFloat) -> CGFloat {
        1 - min(max(progress / barFadeEnd, 0), 1)
    }

    /// What comes waits this much further than what goes: the render server draws straight lines
    /// between the curve's points, up to 0.137 apart, and one line must not hold both.
    static let turnGap: CGFloat = 0.14

    /// Cancel's opacity beside a top bar's field: it stands where the bar's buttons were, so it
    /// comes once they are gone.
    static func cancelAlpha(progress: CGFloat) -> CGFloat {
        min(max((progress - barFadeEnd - turnGap) / 0.3, 0), 1)
    }

    /// The resting site's name and the open field's text at `progress`: one goes, then the other
    /// comes.
    static func words(progress: CGFloat) -> (host: CGFloat, field: CGFloat) {
        let turn: CGFloat = 0.2
        return (1 - min(max(progress / turn, 0), 1), min(max((progress - turn - turnGap) / 0.25, 0), 1))
    }

    /// The bar's handle and the sheet's at `progress`: the sheet stands just over the bar as it
    /// leaves, so one hands over to the other and two are never drawn.
    static func handles(progress: CGFloat) -> (bar: CGFloat, sheet: CGFloat) {
        let turn: CGFloat = 0.15
        return (1 - min(max(progress / turn, 0), 1), min(max((progress - turn - turnGap) / 0.2, 0), 1))
    }

    /// The progress under a finger that has moved `translation` points down from where it took
    /// the sheet at `start`, over a `travel`-point move. It never passes fully open: a pull up on
    /// the open sheet has nowhere to go.
    static func progress(start: CGFloat, translation: CGFloat, travel: CGFloat) -> CGFloat {
        guard travel > 0 else { return start }
        return min(max(start - translation / travel, 0), 1)
    }

    /// Whether a drag released at `progress` with `velocity` (points per second, down positive)
    /// collapses the sheet.
    static func collapses(progress: CGFloat, velocity: CGFloat) -> Bool {
        if velocity >= flickVelocity { return true }
        if velocity <= -flickVelocity { return false }
        return progress < collapseProgress
    }

    /// The transform that shows a view laid out at `open` as if it were at `rest` when `progress`
    /// is 0, and leaves it alone at 1: a move of its center and a scale about it.
    static func transform(open: CGRect, rest: CGRect, progress: CGFloat) -> CGAffineTransform {
        guard open.width > 0, open.height > 0 else { return .identity }
        let closed = 1 - min(max(progress, 0), 1)
        let scale = scale(open: open, rest: rest, progress: progress)
        return CGAffineTransform(translationX: (rest.midX - open.midX) * closed, y: (rest.midY - open.midY) * closed)
            .scaledBy(x: scale.width, y: scale.height)
    }

    /// The pill's scale in `transform`: the pill draws its text and glyphs back at their own size
    /// by its inverse (`AddressPill.setMorphScale`).
    static func scale(open: CGRect, rest: CGRect, progress: CGFloat) -> CGSize {
        guard open.width > 0, open.height > 0 else { return CGSize(width: 1, height: 1) }
        let closed = 1 - min(max(progress, 0), 1)
        return CGSize(width: 1 + (rest.width / open.width - 1) * closed, height: 1 + (rest.height / open.height - 1) * closed)
    }

    /// Whether `point` (in the search sheet's coordinates) lands on the visible side pane
    /// (`paneFrame`, in the same coordinates), so the sheet's background lets the touch through.
    static func passesToPane(_ point: CGPoint, paneFrame: CGRect?) -> Bool {
        guard let paneFrame, !paneFrame.isEmpty else { return false }
        return paneFrame.contains(point)
    }
}
