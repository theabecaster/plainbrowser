#if canImport(UIKit)
import CoreGraphics
import Foundation
import UIKit
import WebKit

/// The screenshot editor's Full Page (docs/research/print-pdf.md, §2): the whole page as WebKit's
/// `createPDF` paints it (in the web content process; the app's main thread only asks), with the
/// part on screen located in it, so the editor opens where the user was. As Firefox and Chrome do.
public enum FullPagePDF {
    /// Where the visible part of the page sits in the PDF: the page (slice) and the rect in that
    /// page's own PDF coordinates (origin at the bottom left).
    public struct Location: Equatable, Sendable {
        public var page: Int
        public var rect: CGRect
    }

    /// What is on screen, in the scroll view's content points (the bounds less the bars over it),
    /// with the content's whole size. Read on the main thread when the editor asks, before
    /// anything moves.
    public struct Viewport: Equatable, Sendable {
        public var visible: CGRect
        public var content: CGSize
    }

    @MainActor
    public static func viewport(of webView: WKWebView) -> Viewport {
        let scroll = webView.scrollView
        let insets = scroll.adjustedContentInset
        let visible = CGRect(
            x: max(0, scroll.contentOffset.x + insets.left), y: max(0, scroll.contentOffset.y + insets.top),
            width: max(1, scroll.bounds.width - insets.left - insets.right),
            height: max(1, scroll.bounds.height - insets.top - insets.bottom)
        )
        return Viewport(visible: visible, content: scroll.contentSize)
    }

    /// `viewport` in the PDF's own units, measured against the PDF itself: the content's size maps
    /// onto the pages' total, so the pinch zoom and the page zoom (Zoom − % +) both drop out,
    /// whatever units WebKit paints the PDF in.
    public static func documentRect(_ viewport: Viewport, pages: [CGRect]) -> CGRect {
        let height = pages.reduce(0) { $0 + $1.height }
        let width = pages.map(\.width).max() ?? 0
        guard viewport.content.width > 0, viewport.content.height > 0, height > 0 else { return .zero }
        let sx = width / viewport.content.width, sy = height / viewport.content.height
        let v = viewport.visible
        return CGRect(x: v.minX * sx, y: v.minY * sy, width: v.width * sx, height: v.height * sy)
    }

    /// The page holding the top of `visible` (document points, from the top of the document),
    /// with `visible` clipped to it and flipped into that page's PDF coordinates. `pages`: each
    /// page's media box, in order (WebKit cuts a tall page into slices of 200 inches).
    public static func locate(_ visible: CGRect, in pages: [CGRect]) -> Location {
        guard !pages.isEmpty else { return Location(page: 0, rect: .zero) }
        var top: CGFloat = 0
        for (index, box) in pages.enumerated() {
            let bottom = top + box.height
            if visible.minY < bottom || index == pages.count - 1 {
                let y = max(0, visible.minY - top)
                let height = max(0, min(visible.height, box.height - y))
                let x = min(max(0, visible.minX), box.width)
                let width = max(0, min(visible.width, box.width - x))
                let rect = CGRect(x: box.minX + x, y: box.minY + box.height - y - height, width: width, height: height)
                return Location(page: index, rect: rect)
            }
            top = bottom
        }
        return Location(page: 0, rect: .zero)
    }

    /// Each page's media box, read off the main thread.
    public static func pageBoxes(of data: Data) async -> [CGRect] {
        await Task.detached(priority: .userInitiated) {
            guard let provider = CGDataProvider(data: data as CFData), let document = CGPDFDocument(provider) else { return [] }
            return (0..<document.numberOfPages).compactMap { document.page(at: $0 + 1)?.getBoxRect(.mediaBox) }
        }.value
    }

    /// The whole page of `webView` and where `viewport` sits in it, or nil when WebKit couldn't
    /// make it.
    @MainActor
    public static func make(from webView: WKWebView, viewport: Viewport) async -> (data: Data, location: Location)? {
        guard let data = try? await webView.pdf(configuration: WKPDFConfiguration()) else { return nil }
        // A page that grew or shrank while it was painted (a lazy image, a feed) is measured as it is
        // now, closer to the paint, so the content size and the PDF agree.
        let now = Self.viewport(of: webView)
        let measured = abs(now.content.height - viewport.content.height) > 1 ? now : viewport
        let boxes = await pageBoxes(of: data)
        guard !boxes.isEmpty else { return nil }
        return (data, locate(documentRect(measured, pages: boxes), in: boxes))
    }
}
#endif
