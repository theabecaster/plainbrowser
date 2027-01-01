#if canImport(UIKit)
import UIKit

/// An iPad window's controls (close, minimize, tile) sit in its top corner, on the system's leading
/// side, inside the plain safe area. Screens whose layout keeps nothing up there move their safe
/// area's top past them with this.
public enum WindowControls {
    /// The top inset to add (`additionalSafeAreaInsets.top`) so the safe area of `view`, which
    /// fills its window, clears the window controls: 0 on every window that fills its screen.
    ///
    /// Read from the window, never from the view: the added inset changes the view's own answer,
    /// which flips between 0 and the inset on every layout pass and freezes a narrow iPad window.
    ///
    /// `onRight`: only controls on that side of the window count, for a column at one edge; nil for
    /// either.
    public static func topInset(in view: UIView, onRight: Bool? = nil, limit: CGFloat) -> CGFloat {
        // A window filling its screen has no controls, yet the corner-adaptive top still reaches
        // about 17 pt down around the Dynamic Island or the side bar's status items, where the page
        // must stay at row 0.
        // The screen is the scene's own, compared with the window's bounds only to tell a window
        // from full screen.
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

    /// How far the vertical corner-adaptive top (`clearTop`) reaches below the plain one
    /// (`safeTop`), where a corner reaches in from one side. `hasControls`: an iPad, where that
    /// corner is the window controls', on the system's leading side: the right one in Arabic or
    /// Hebrew, whichever way the app itself runs. Elsewhere (the Duo) such a corner is the status
    /// items'.
    static func topInset(
        safeTop: CGFloat, clearTop: CGFloat, leftReach: CGFloat, rightReach: CGFloat, hasControls: Bool, onRight: Bool? = nil, limit: CGFloat
    ) -> CGFloat {
        guard hasControls, clearTop - safeTop > 0.5, abs(leftReach - rightReach) > 0.5, max(leftReach, rightReach) > 0.5 else { return 0 }
        if let onRight, onRight != (rightReach > leftReach) { return 0 }
        return min(clearTop - safeTop, limit)
    }

    /// Whether `region`, in a view `height` tall, is an iPad's status bar reported turned on its side
    /// (`UIView.occlusions`): upright, from the view's top to below its middle. Nothing the system
    /// draws over an iPad window has that shape.
    static func isTurnedStatusBar(_ region: CGRect, height: CGFloat) -> Bool {
        region.height > region.width && region.minY <= 0.5 && region.maxY > height / 2
    }

    /// `region` where it is on screen, in an iPad's view of `size`. Turned over (one landscape to the
    /// other), iOS 27.2 goes on giving the window controls where they were before, at the bottom
    /// corner across. They are always at the top, so a small region in the lower half is turned
    /// back about the window's middle.
    static func turnedBack(_ region: CGRect, in size: CGSize) -> CGRect {
        guard region.midY > size.height / 2, region.height < size.height / 4, region.width < size.width / 4 else { return region }
        return CGRect(x: size.width - region.maxX, y: size.height - region.maxY, width: region.width, height: region.height)
    }
}

extension UIView {
    /// What the system draws over the view: its active occlusion regions. Read in a layout pass, as
    /// `reservedRegions`, so a change runs the pass again.
    ///
    /// On an iPad on its side, without the status bar: iOS 27.2 gives it turned, as a strip down
    /// one side of the window past its bottom, full screen too. Taken at its word it leaves a
    /// narrow window's page sheet no height and moves the bar and the cards aside. The window
    /// controls are put back too (`WindowControls.turnedBack`).
    public var occlusions: [CGRect] {
        let regions = reservedRegions(kind: .occlusion).map(\.frame)
        guard traitCollection.userInterfaceIdiom == .pad else { return regions }
        return regions.filter { !WindowControls.isTurnedStatusBar($0, height: bounds.height) }
            .map { WindowControls.turnedBack($0, in: bounds.size) }
    }
}
#endif
