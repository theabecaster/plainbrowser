#if canImport(UIKit)
import Foundation
import WebKit

extension WebViewPool {
    /// Keeps the lines being read in place over a change of the page's width that Plain makes by
    /// itself (the bar's column or the sidebar going away). Call it right before the change: the
    /// question is on its way before the web view has its new size, so the page answers from the
    /// layout the reader saw, and the answer puts it back in the new one, unless the reader
    /// touches the page first. The same scripts keep the place over a fold's reload.
    public func keepReadingPlace(of tab: Tab) {
        guard let slot = attachedSlots().first(where: { $0.tab === tab }) else { return }
        let webView = slot.webView
        guard let url = webView.url, url.scheme == "http" || url.scheme == "https", !webView.isLoading,
              webView.scrollView.contentOffset.y > 0 else { return }
        let top = Double(webView.obscuredContentInsets.top / max(webView.scrollView.zoomScale, 0.01))
        webView.callAsyncJavaScript(
            ContentModeScripts.place, arguments: ["topInset": top], in: nil, in: UserScripts.world
        ) { [weak webView] result in
            guard let webView, webView.url == url, let answer = (try? result.get()) as? [String: Any],
                  !webView.scrollView.isTracking, !webView.scrollView.isDecelerating else { return }
            // The same lines at the same height on screen, whatever covers the page's top then.
            webView.callAsyncJavaScript(
                ContentModeScripts.restore,
                arguments: ContentModeProbe(answer).restoreArguments(top: top), in: nil, in: UserScripts.world
            ) { _ in }
        }
    }
}
#endif
