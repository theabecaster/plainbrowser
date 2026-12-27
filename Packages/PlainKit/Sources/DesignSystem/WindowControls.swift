#if canImport(UIKit)
import UIKit

/// An iPad window's controls (close, minimize, tile) sit in its top corner, on the system's leading side, inside the
/// plain safe area. Screens whose own layout keeps nothing up there (the phone's layout in a compact
/// window, the intro) move their safe area's top down past them with this.
public enum WindowControls {
    /// The top inset to add (`additionalSafeAreaInsets.top`) so the safe area of `view`, which
    /// fills its window, clears the window controls: 0 on every window that fills its screen
    /// (phones in either orientation, the Duo, a full-screen iPad) and for a corner that is not theirs.
    ///
    /// Read from the window, never from the view: what a view controller adds to its own safe area
    /// does not reach its window's. The answer is then the same whatever was added before, and the
    /// layout settles. Read from the view, the added inset moved it below the controls, the corner
    /// no longer reached in from the side, the answer was 0, the inset came off and the next pass
    /// put it back: a narrow iPad window froze (card-side-close, 2026-12-21).
    ///
    /// `onRight`: only controls on that side of the window count, for a column at one edge; nil for either.
    public static func topInset(in view: UIView, onRight: Bool? = nil, limit: CGFloat) -> CGFloat {
        // Window controls exist only on a window smaller than its screen (an iPad window in
        // Windowed Apps or Stage Manager). A window filling its screen has none: phones in either
        // orientation and the Duo's outer screen (plain safe top 0, while the corner-adaptive top
        // still reaches about 17 pt down around the Dynamic Island or the side bar's status items:
        // their page must stay at row 0), and a full-screen iPad. The screen is the scene's own,
        // compared with the window's bounds only to tell a window from full screen.
        guard let window = view.window, let screen = window.windowScene?.screen,
              window.bounds.width < screen.bounds.width - 1 || window.bounds.height < screen.bounds.height - 1,
              view.traitCollection.verticalBarEdge == .unspecified else { return 0 }
        let safe = window.safeAreaInsets
        let vertical = window.edgeInsets(for: .safeArea(cornerAdaptation: .vertical))
        let horizontal = window.edgeInsets(for: .safeArea(cornerAdaptation: .horizontal))
        return topInset(
            safeTop: safe.top, clearTop: vertical.top, leftReach: horizontal.left - safe.left, rightReach: horizontal.right - safe.right,
            hasControls: view.traitCollection.userInterfaceIdiom == .pad, onRight: onRight, limit: limit
        )
    }

    /// The rule: how far the vertical corner-adaptive top (`clearTop`) reaches below the plain one
    /// (`safeTop`), where a corner reaches in from one side. `hasControls`: only an iPad's windows
    /// have controls, and there that corner is theirs, on the system's leading side: the right one on
    /// an iPad in Arabic or Hebrew, whichever way the app itself runs. Elsewhere (the Duo) such a
    /// corner is the status items'.
    static func topInset(
        safeTop: CGFloat, clearTop: CGFloat, leftReach: CGFloat, rightReach: CGFloat, hasControls: Bool, onRight: Bool? = nil, limit: CGFloat
    ) -> CGFloat {
        guard hasControls, clearTop - safeTop > 0.5, abs(leftReach - rightReach) > 0.5, max(leftReach, rightReach) > 0.5 else { return 0 }
        if let onRight, onRight != (rightReach > leftReach) { return 0 }
        return min(clearTop - safeTop, limit)
    }

    /// Whether `region`, in a view `height` tall, is an iPad's status bar reported turned on its side
    /// (`UIView.occlusions`): upright, from the view's top or above it to below its middle. Nothing the
    /// system draws over an iPad window has that shape: the status bar runs across, the window
    /// controls are a small row.
    static func isTurnedStatusBar(_ region: CGRect, height: CGFloat) -> Bool {
        region.height > region.width && region.minY <= 0.5 && region.maxY > height / 2
    }

    /// `region` where it is on screen, in an iPad's view of `size`. Turned over (one landscape to the
    /// other), iOS 27.2 goes on giving the window controls where they were before: a small region at
    /// the bottom corner across (622, 915 for 21, 43 in a 684 x 980 window). They are always at the top,
    /// so a small region in the lower half is turned back about the window's middle.
    static func turnedBack(_ region: CGRect, in size: CGSize) -> CGRect {
        guard region.midY > size.height / 2, region.height < size.height / 4, region.width < size.width / 4 else { return region }
        return CGRect(x: size.width - region.maxX, y: size.height - region.maxY, width: region.width, height: region.height)
    }
}

extension UIView {
    /// What the system draws over the view: its active occlusion regions, for everything that keeps
    /// clear of them. Read in a layout pass, as `reservedRegions`, so a change runs the pass again.
    ///
    /// On an iPad on its side, without the status bar: iOS 27.2 gives it turned, as a strip down one
    /// side of the window past its bottom (0, -52, 32 x 1032 in a 440 x 980 window at the top of a
    /// 1376 x 1032 screen; 408, 0 the other way up), full screen too. Taken at its word it left a narrow
    /// window's page sheet no height, pushed the switcher's cards down and moved the bar and the strip's
    /// tabs to one side (narrow-ipad and wide-ipad, 2026-12-25). The window controls are put back where
    /// they are after the iPad is turned over (`WindowControls.turnedBack`).
    public var occlusions: [CGRect] {
        let regions = reservedRegions(kind: .occlusion).map(\.frame)
        guard traitCollection.userInterfaceIdiom == .pad else { return regions }
        return regions.filter { !WindowControls.isTurnedStatusBar($0, height: bounds.height) }
            .map { WindowControls.turnedBack($0, in: bounds.size) }
    }
}
#endif
