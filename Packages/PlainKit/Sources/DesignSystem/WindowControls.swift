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
    public static func topInset(in view: UIView, limit: CGFloat) -> CGFloat {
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
            hasControls: view.traitCollection.userInterfaceIdiom == .pad, limit: limit
        )
    }

    /// The rule: how far the vertical corner-adaptive top (`clearTop`) reaches below the plain one
    /// (`safeTop`), where a corner reaches in from one side. `hasControls`: only an iPad's windows
    /// have controls, and there that corner is theirs, on the system's leading side: the right one on
    /// an iPad in Arabic or Hebrew, whichever way the app itself runs. Elsewhere (the Duo) such a
    /// corner is the status items'.
    static func topInset(
        safeTop: CGFloat, clearTop: CGFloat, leftReach: CGFloat, rightReach: CGFloat, hasControls: Bool, limit: CGFloat
    ) -> CGFloat {
        guard hasControls, clearTop - safeTop > 0.5, abs(leftReach - rightReach) > 0.5, max(leftReach, rightReach) > 0.5 else { return 0 }
        return min(clearTop - safeTop, limit)
    }
}
#endif
