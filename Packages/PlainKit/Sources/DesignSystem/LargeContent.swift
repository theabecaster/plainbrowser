#if canImport(UIKit)
import UIKit

/// The large content viewer for controls that keep their size at every text size (the bars' and
/// the pill's glyphs, the close buttons): at the accessibility text sizes a long press shows the
/// control's symbol and name large in the middle of the screen, as a tab bar's or toolbar's buttons
/// do. Lifting the finger on the control acts as a tap; sliding off cancels. It does nothing at
/// the other text sizes, where `UILargeContentViewerInteraction.isEnabled` is false.
///
/// Where the control also has a button menu on a long press (Back, Forward, Tabs, New Tab,
/// Reload), UIKit shows the viewer first and opens the menu if the hold goes on, about a second
/// later, as the `UILargeContentViewerInteraction` header asks ("so that a user can read text in
/// the large content viewer first"); nothing here changes that order. Seen on the simulator at
/// the largest accessibility size; docs/decisions.md, "Large Content Viewer".
public enum LargeContent {
    /// Marks `view` for the viewer with `title` and `image` (a symbol, scaled to the viewer).
    /// `interaction`: add the viewer's interaction to `view` itself; false where an ancestor
    /// already has one for a row of controls (the button bar).
    public static func show(_ view: UIView, title: String?, image: UIImage?, interaction: Bool = true) {
        view.showsLargeContentViewer = true
        set(view, title: title, image: image)
        view.scalesLargeContentImage = true
        if interaction, !view.interactions.contains(where: { $0 is UILargeContentViewerInteraction }) {
            view.addInteraction(UILargeContentViewerInteraction())
        }
    }

    /// The name and symbol the viewer shows, for a control whose face changes (Reload and Stop,
    /// the sidebar's toggle). Only a change is written.
    public static func set(_ view: UIView, title: String?, image: UIImage?) {
        if view.largeContentTitle != title { view.largeContentTitle = title }
        if let image, view.largeContentImage != image { view.largeContentImage = image }
    }
}
#endif
