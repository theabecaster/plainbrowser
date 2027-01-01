#if canImport(UIKit)
import UIKit

/// The large content viewer for controls that keep their size at every text size: at the
/// accessibility text sizes a long press shows the control's symbol and name large
/// (docs/decisions.md, "Large Content Viewer"). Lifting the finger on the control acts as a tap.
///
/// Where the control also has a long-press menu, UIKit shows the viewer first and opens the menu
/// about 1.5 s in. The bar's buttons with a menu have no viewer, so their menu opens sooner.
public enum LargeContent {
    /// Marks `view` for the viewer and gives it the viewer's interaction.
    public static func show(_ view: UIView, title: String?, image: UIImage?) {
        view.showsLargeContentViewer = true
        set(view, title: title, image: image)
        view.scalesLargeContentImage = true
        if !view.interactions.contains(where: { $0 is UILargeContentViewerInteraction }) {
            view.addInteraction(UILargeContentViewerInteraction())
        }
    }

    /// For a control whose face changes (Reload and Stop). Only a change is written.
    public static func set(_ view: UIView, title: String?, image: UIImage?) {
        if view.largeContentTitle != title { view.largeContentTitle = title }
        if let image, view.largeContentImage != image { view.largeContentImage = image }
    }
}
#endif
