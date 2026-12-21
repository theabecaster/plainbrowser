#if canImport(UIKit)
import UIKit

/// An iPad window's controls (close, minimize, tile) sit in its top-leading corner, inside the
/// plain safe area. Screens whose own layout keeps nothing up there (the phone's layout in a compact
/// window, the intro) move their safe area's top down past them with this.
public enum WindowControls {
    /// The top inset to add (`additionalSafeAreaInsets.top`) so `view`'s safe area clears the
    /// window controls: how far the vertical corner-adaptive safe area reaches below the plain one,
    /// where the window is smaller than its screen and the corner is the leading one (window
    /// controls); 0 on every window that fills its screen (phones in either orientation, the Duo,
    /// a full-screen iPad) and for a trailing corner. `added` is the inset already added, so the reading settles in
    /// one pass: the adaptive top is the lower of the two tops, never their sum.
    public static func topInset(in view: UIView, added: CGFloat, limit: CGFloat) -> CGFloat {
        // Window controls exist only on a window smaller than its screen (an iPad window in
        // Windowed Apps or Stage Manager). A window filling its screen has none: phones in either
        // orientation and the Duo's outer screen (plain safe top 0, while the corner-adaptive top
        // still reaches about 17 pt down around the Dynamic Island or the side bar's status items:
        // their page must stay at row 0), and a full-screen iPad. The screen is the scene's own,
        // compared with the window's bounds only to tell a window from full screen.
        guard let window = view.window, let screen = window.windowScene?.screen,
              window.bounds.width < screen.bounds.width - 1 || window.bounds.height < screen.bounds.height - 1,
              view.traitCollection.verticalBarEdge == .unspecified else { return 0 }
        let safe = view.safeAreaInsets
        let plainTop = safe.top - added
        let vertical = view.edgeInsets(for: .safeArea(cornerAdaptation: .vertical))
        guard vertical.top - plainTop > 0.5 else { return 0 }
        // Already added: which corner was settled then. Below the controls nothing reaches in from
        // the side any more, so asking again answered 0, took the inset off, and the next pass put
        // it back: an endless layout, the app frozen in a narrow iPad window (card-side-close,
        // 2026-12-21).
        if added > 0.5 { return min(vertical.top - plainTop, limit) }
        let horizontal = view.edgeInsets(for: .safeArea(cornerAdaptation: .horizontal))
        let leftReach = horizontal.left - safe.left
        let rightReach = horizontal.right - safe.right
        let leftToRight = view.effectiveUserInterfaceLayoutDirection == .leftToRight
        let leadingReach = leftToRight ? leftReach : rightReach
        let trailingReach = leftToRight ? rightReach : leftReach
        guard leadingReach > 0.5, leadingReach > trailingReach else { return 0 }
        return min(vertical.top - plainTop, limit)
    }
}
#endif
