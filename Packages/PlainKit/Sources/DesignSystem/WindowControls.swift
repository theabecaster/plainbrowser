#if canImport(UIKit)
import UIKit

/// An iPad window's controls (close, minimize, tile) sit in its top-leading corner, inside the
/// plain safe area. Screens whose own layout keeps nothing up there (the phone's layout in a compact
/// window, the intro) move their safe area's top down past them with this.
public enum WindowControls {
    /// The top inset to add (`additionalSafeAreaInsets.top`) so `view`'s safe area clears the
    /// window controls: how far the vertical corner-adaptive safe area reaches below the plain one,
    /// where the corner is the leading one (window controls); 0 on phones and the Duo's outer
    /// screen, for a trailing corner, and where the two tops agree (a full-screen iPad). `added` is the inset already added, so the reading settles in
    /// one pass: the adaptive top is the lower of the two tops, never their sum.
    public static func topInset(in view: UIView, added: CGFloat, limit: CGFloat) -> CGFloat {
        // Only a scene the system resizes has window controls (`sizeRestrictions` is nil where
        // scenes never resize: phones), and never a screen with the system's vertical bar (the
        // Duo's outer screen, whose status items live in that bar while its corner-adaptive top
        // still reaches about 17 pt down: the page must stay at row 0 there).
        guard view.window?.windowScene?.sizeRestrictions != nil,
              view.traitCollection.verticalBarEdge == .unspecified else { return 0 }
        let safe = view.safeAreaInsets
        let plainTop = safe.top - added
        let vertical = view.edgeInsets(for: .safeArea(cornerAdaptation: .vertical))
        guard vertical.top - plainTop > 0.5 else { return 0 }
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
