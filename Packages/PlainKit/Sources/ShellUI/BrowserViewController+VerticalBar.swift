#if canImport(UIKit)
import BrowserCore
import DesignSystem
import UIKit
import WebEngine
import WebKit

// MARK: - The vertical bar's ground (the Duo's outer screen)

extension BrowserViewController {
    /// Gives the vertical bar's ground the color at the page's edge (`VerticalBarGround`), and
    /// watches the page for a change of it. Called with the rules (the tab on screen, a load, the
    /// reader, the switcher) and when the bar comes or goes; nothing per frame.
    func updateVerticalBarGround() {
        guard !verticalBarGround.isHidden else {
            verticalBarPageColor = nil
            verticalBarPage = nil
            return
        }
        let page = verticalBarGroundPage
        if page !== verticalBarPage {
            verticalBarPage = page
            verticalBarPageColor = page?.observe(\.underPageBackgroundColor) { [weak self] _, _ in
                Task { @MainActor in self?.applyVerticalBarPageColor() }
            }
        }
        applyVerticalBarPageColor()
    }

    /// The web view whose edge the bar's column meets: the reader over the page, else the page;
    /// none on the start screen or under the switcher.
    private var verticalBarGroundPage: WKWebView? {
        guard !isShowingGallery, let tab = currentTab, !session.tabs.isEmpty(tab.id) else { return nil }
        return engineUI.reader.webView ?? session.pool.webView(for: tab)
    }

    private func applyVerticalBarPageColor() {
        let color = verticalBarPage.map { $0.underPageBackgroundColor ?? $0.backgroundColor ?? Palette.background }
        guard view.window != nil, UIView.inheritedAnimationDuration == 0 else {
            return verticalBarGround.setPageColor(color)
        }
        Motion.animate(Motion.quick) { self.verticalBarGround.setPageColor(color) }
    }
}
#endif
