#if canImport(UIKit)
import UIKit

/// Where a page was when the window started to turn (a phone on its side, a fold), kept so the
/// page comes back to exactly that place when the window turns back to the same size.
///
/// WebKit lays the page out again for each width and keeps the reader's place only roughly: on an
/// iPhone 17 a page read 1,550 pt down came back upright 440 pt higher after a turn to the side
/// and back, with the side insets right throughout (RotationTests). Back at the width it was read
/// at, the page's layout is the same as before, so the same offset is the same place to the
/// point. The landscape position stays WebKit's: there the layout is another one.
///
/// One anchor per page scroll view (`BrowserViewController.turnAnchors`). It is set when a turn
/// starts and kept through further turns while the reader leaves the page alone, so side and back
/// lands where the reading was, not where the side's layout put it. A move of the reader ends it.
@MainActor
final class PageTurnAnchor {
    /// The scroll view's size, the page's size and zoom the offset belongs to.
    let size: CGSize
    let contentSize: CGSize
    let zoomScale: CGFloat
    let offsetY: CGFloat
    /// A turn is under way or just ended: a callback in which the page is laid out as at the
    /// anchor puts it back. Off one turn of the run loop after the page is back, so a page's own
    /// scroll later is left alone.
    var isSettling = true

    init(_ scrollView: UIScrollView) {
        size = scrollView.bounds.size
        contentSize = scrollView.contentSize
        zoomScale = scrollView.zoomScale
        offsetY = scrollView.contentOffset.y
    }

    /// The page is laid out as it was when the anchor was set: same scroll view size, same page
    /// size, same zoom. Only then is the offset the same place.
    func matches(_ scrollView: UIScrollView) -> Bool {
        scrollView.bounds.size == size && scrollView.contentSize == contentSize
            && abs(scrollView.zoomScale - zoomScale) < 0.001
    }
}
#endif
