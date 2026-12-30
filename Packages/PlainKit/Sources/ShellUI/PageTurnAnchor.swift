#if canImport(UIKit)
import UIKit
import WebKit

/// Where a page was when the window started to turn, kept so the page comes back to exactly that place when the window turns back to
/// the same size. WebKit lays the page out again for each width and keeps the reader's place only roughly.
///
/// One anchor per page scroll view, kept through further turns while nothing moves the page between them.
@MainActor
final class PageTurnAnchor {
    /// What the offset belongs to.
    let size: CGSize
    let contentSize: CGSize
    let zoomScale: CGFloat
    let insetTop: CGFloat
    let offsetY: CGFloat
    let url: URL?
    /// The top hold keeps such a page there, not the anchor.
    let wasAtTop: Bool
    /// The anchor is moving the page now (the move calls the scroll callback again).
    var isRestoring = false
    /// At the last turn's completion.
    private var leftAt: (offsetY: CGFloat, contentSize: CGSize)?
    /// A turn is under way or just ended: a callback in which the page is laid out as at the anchor puts it back. Off one turn of the run
    /// loop later, so a page's own scroll is left alone.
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

    func noteTurnEnded(_ scrollView: UIScrollView) {
        leftAt = (scrollView.contentOffset.y, scrollView.contentSize)
    }

    func isUntouchedSinceTurn(_ scrollView: UIScrollView) -> Bool {
        guard let leftAt, (scrollView.superview as? WKWebView)?.url == url else { return false }
        return abs(scrollView.contentOffset.y - leftAt.offsetY) <= 0.5 && scrollView.contentSize == leftAt.contentSize
    }

    /// Only when the page is laid out as it was is the offset the same place.
    func matches(_ scrollView: UIScrollView) -> Bool {
        (scrollView.superview as? WKWebView)?.url == url
            && scrollView.bounds.size == size && scrollView.contentSize == contentSize
            && abs(scrollView.zoomScale - zoomScale) < 0.001
            && abs(scrollView.adjustedContentInset.top - insetTop) < 0.5
    }
}
#endif
