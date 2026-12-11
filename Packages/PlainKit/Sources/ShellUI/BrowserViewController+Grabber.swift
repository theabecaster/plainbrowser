#if canImport(UIKit)
import BrowserCore
import DesignSystem
import PerfSignposts
import UIKit

/// The phone bar's tabs slot: the grabber over the pill instead of a Tabs button (owner,
/// 2026-12-11; docs/decisions.md, "The phone bar's grabber"; docs/state-rules.md §3).
extension BrowserViewController {
    /// The band the phone bar keeps above its pill for the grabber (`ChromeGeometry.topBand`):
    /// always on the phone bar, so the page's inset never changes with the tab count; nowhere else.
    var phoneBarTopBand: CGFloat {
        usesSingleRow ? CGFloat(FixedChoices.phoneBarGrabberBand) : 0
    }

    func installGrabber() {
        grabberTouchZone.install(on: view, browser: self)
        switcherHint.browser = self
        let button = grabber.menuButton
        button.menu = tabsMenu()
        button.onActivate = { [weak self] in self?.grabberTapped(source: "grabberVoiceOver") }
        button.menuActions = { [weak self] in self?.tabsMenuAccessibilityActions() ?? [] }
        grabber.isHidden = true
    }

    /// Shows the grabber where the rules draw the tabs slot as one on a page or Start, with the
    /// switcher to go to. It steps aside with the bar's capsules (the search sheet's progress,
    /// Find's and Hide Items' fade of the chrome), so its own flag follows the slot only.
    func applyGrabber(onPage: Bool) {
        let shows = usesSingleRow && onPage && rules.tabsSlotIsGrabber && rules.tabsSlot == .tabs
        if grabber.isHidden == shows { grabber.isHidden = !shows }
        grabber.setPrivate(showsPrivateMode)
        // In VoiceOver's order only while it takes touches (the bar shows).
        let reachable = shows && rules.barGrabber == .shown
        if grabber.menuButton.isAccessibilityElement != reachable { grabber.menuButton.isAccessibilityElement = reachable }
    }

    /// The grabber's touch zone in `space`: the band over the pill, at rest only. Empty while the
    /// bar is collapsing or collapsed, the gallery or a sheet is up, or the bar takes no gestures:
    /// then every touch there is the page's.
    func grabberZone(in space: UIView) -> CGRect {
        guard !grabber.isHidden, grabber.window != nil, usesSingleRow, rules.barGrabber == .shown,
              collapseProgress == 0, !sheetUI.isLaidOutOpen, presentedViewController == nil, !isShowingGallery,
              acceptsBarGestures, chromeGlass.alpha > 0.99, grabber.body.alpha > 0.99 else { return .null }
        return grabber.convert(grabber.bounds, to: space)
    }

    /// A tap on the grabber, or VoiceOver's activate: the switcher, as Tabs' tap was.
    func grabberTapped(source: StaticString) {
        Signposts.signposter.emitEvent(Signposts.barGrabberTap, "\(source)")
        guard currentRules().tabsSlot == .tabs, presentGallery(source: "grabber") != nil || isShowingGallery else {
            return Haptic.nothingThere.play()
        }
    }

    /// A hold on the grabber: the tabs menu, as Tabs' long press was.
    func grabberHeld() {
        tabsUI.swipe.endPreLift(animated: true, reason: "hold")
        grabber.menuButton.menu = tabsMenu()
        grabber.menuButton.performPrimaryAction()
    }

    /// The grabber through the bar's collapse (`applyCollapse`): it fades with the capsules over the
    /// collapse's first third and goes down with the pill's top edge, never sideways (it is
    /// centred on the window, not the pill). Transform and alpha only, on its drawing: its frame,
    /// and the pill's, never change mid-scroll.
    func applyGrabberCollapse(_ progress: CGFloat, pillMove: (translationY: CGFloat, scale: CGFloat), capsulesAlpha: CGFloat) {
        guard !isEditingAddress else { return }
        // The pill scales about its centre: its top edge moves by its translation and half the
        // height it lost.
        let topShift = pillMove.translationY + ChromeGeometry.pillHeight * (1 - pillMove.scale) / 2
        let transform = progress == 0 ? .identity : CGAffineTransform(translationX: 0, y: topShift)
        if grabber.body.transform != transform { grabber.body.transform = transform }
        if grabber.body.alpha != capsulesAlpha { grabber.body.alpha = capsulesAlpha }
    }
}
#endif
