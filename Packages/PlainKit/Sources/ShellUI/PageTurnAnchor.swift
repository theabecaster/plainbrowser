#if canImport(UIKit)
import UIKit
import WebKit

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
/// starts and kept through further turns while nothing moves the page between them, so side and
/// back lands where the reading was, not where the side's layout put it. A move of the reader
/// ends it; a page moved between turns (its own scroll, find, another page) gets a new one.
@MainActor
final class PageTurnAnchor {
    /// The scroll view's size, the page's size, zoom and top inset the offset belongs to.
    let size: CGSize
    let contentSize: CGSize
    let zoomScale: CGFloat
    let insetTop: CGFloat
    let offsetY: CGFloat
    /// The page's address: another page (or another route of the same app) is another place.
    let url: URL?
    /// The page rested at its top: the top hold keeps it there, not the anchor.
    let wasAtTop: Bool
    /// The anchor is moving the page now (the move calls the scroll callback again).
    var isRestoring = false
    /// Where the last turn left the page: offset and page size at its completion.
    private var leftAt: (offsetY: CGFloat, contentSize: CGSize)?
    /// A turn is under way or just ended: a callback in which the page is laid out as at the
    /// anchor puts it back. Off one turn of the run loop after the page is back, so a page's own
    /// scroll later is left alone.
    var isSettling = true

    init(_ scrollView: UIScrollView) {
        size = scrollView.bounds.size
        contentSize = scrollView.contentSize
        zoomScale = scrollView.zoomScale
        insetTop = scrollView.adjustedContentInset.top
        offsetY = scrollView.contentOffset.y
        url = (scrollView.superview as? WKWebView)?.url
        wasAtTop = offsetY <= -insetTop + 0.5
    }

    /// The turn ended with the page where it is now.
    func noteTurnEnded(_ scrollView: UIScrollView) {
        leftAt = (scrollView.contentOffset.y, scrollView.contentSize)
    }

    /// Nothing moved the page since the last turn ended: no scroll of its own, no find, no other
    /// page loaded in its place.
    func isUntouchedSinceTurn(_ scrollView: UIScrollView) -> Bool {
        guard let leftAt, (scrollView.superview as? WKWebView)?.url == url else { return false }
        return abs(scrollView.contentOffset.y - leftAt.offsetY) <= 0.5 && scrollView.contentSize == leftAt.contentSize
    }

    /// The page is laid out as it was when the anchor was set: same scroll view size, same page
    /// size, same zoom. Only then is the offset the same place.
    func matches(_ scrollView: UIScrollView) -> Bool {
        (scrollView.superview as? WKWebView)?.url == url
            && scrollView.bounds.size == size && scrollView.contentSize == contentSize
            && abs(scrollView.zoomScale - zoomScale) < 0.001
            && abs(scrollView.adjustedContentInset.top - insetTop) < 0.5
    }
}
#endif
