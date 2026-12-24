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
        updateVerticalBarWash()
        let page = verticalBarGroundPage
        if page !== verticalBarPage {
            verticalBarPage = page
            verticalBarPageColor = page?.observe(\.underPageBackgroundColor) { [weak self] _, _ in
                Task { @MainActor in self?.applyVerticalBarPageColor() }
            }
        }
        applyVerticalBarPageColor()
    }

    /// The system's capsule in the column, dark while the column is Pine: light glyphs on dark glass, as
    /// the pill beside it. Left to itself it takes the app's style, and by day it stood pale on Pine with
    /// black glyphs. Regular while Messages fills the window: its paper is over the column.
    /// The bar is drawn beside the toolbar, not in it, and hears neither the toolbar's style nor its
    /// appearances (iOS 27.2). Plain's own Messages button stands in it, so the bar is the last view
    /// above that button that does not hold the page too. Not found, the capsule keeps the app's style.
    /// Called in the same step as the column's ground (`setChromeLook`), as Messages comes and goes,
    /// and as the button joins a bar (a fold, a bar with room again).
    func updateVerticalBarStyle() {
        if let button = barItems[.messages]?.customView, let window = view.window, button.window === window {
            let above = sequence(first: button) { $0.superview }
            verticalBarContainer = above.prefix { !self.view.isDescendant(of: $0) }.reversed().first
        }
        let style: UIUserInterfaceStyle = pill.isPrivateTint && !isMessagesSurfaceOpen ? .dark : .unspecified
        guard let bar = verticalBarContainer, bar.overrideUserInterfaceStyle != style else { return }
        bar.overrideUserInterfaceStyle = style
    }

    /// The start screen's wash under the column, where the start screen shows beside it (not
    /// under the switcher). Called with the ground and on each layout of the column.
    func updateVerticalBarWash() {
        let start = tabsUI.start
        guard !verticalBarGround.isHidden, !isShowingGallery, !start.isHidden, start.window != nil else {
            return verticalBarGround.setStartWash(nil)
        }
        let frame = start.convert(start.bounds, to: verticalBarGround)
        verticalBarGround.setStartWash(frame.minY...frame.maxY)
    }

    /// The web view whose edge the bar's column meets: the reader over the page, else the page;
    /// none on the start screen or under the switcher.
    private var verticalBarGroundPage: WKWebView? {
        guard !isShowingGallery, let tab = currentTab, !session.tabs.isEmpty(tab.id) else { return nil }
        return engineUI.reader.webView ?? session.pool.webView(for: tab)
    }

    /// The page's edge color, else the private start screen's Pine where it shows beside the
    /// column: the column meets either through the seam's short ramp. A page's is faint; the
    /// start screen's starts at all of its Pine (`verticalBarStartSeamBleed`), so its Pine and
    /// the column's lifted Pine meet without a hard vertical line.
    private func applyVerticalBarPageColor() {
        let start = tabsUI.start
        let startBeside = !isShowingGallery && !start.isHidden && start.window != nil
        let pageColor = verticalBarPage.map { $0.underPageBackgroundColor ?? $0.backgroundColor ?? Palette.background }
        let startColor = pageColor == nil && startBeside ? start.groundColor : nil
        let color = pageColor ?? startColor
        let bleed = startColor != nil ? FixedChoices.verticalBarStartSeamBleed : FixedChoices.verticalBarSeam.bleed
        guard view.window != nil, UIView.inheritedAnimationDuration == 0 else {
            return verticalBarGround.setPageColor(color, bleed: bleed)
        }
        Motion.animate(Motion.quick) { self.verticalBarGround.setPageColor(color, bleed: bleed) }
    }
}
#endif
