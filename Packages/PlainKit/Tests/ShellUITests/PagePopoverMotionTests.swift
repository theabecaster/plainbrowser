#if canImport(UIKit)
@testable import ShellUI
import Testing
import UIKit

/// The page sheet's popover motion finds what to move in UIKit's own popover views, which are not
/// API. Where they are not the shape it expects, the popover still appears: it fades in as the
/// system's does, and nothing is scaled (`PagePopoverMotion.parts`, `fallbackView`).
@MainActor
struct PagePopoverMotionTests {
    /// window > container > card (300 × 400) > [paper, wrapper > content], as UIKit builds a popover.
    private func popover(paper: Bool) -> (container: UIView, card: UIView, content: UIView) {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 800, height: 800))
        let container = UIView(frame: window.bounds)
        window.addSubview(container)
        let card = UIView(frame: CGRect(x: 100, y: 100, width: 300, height: 400))
        container.addSubview(card)
        if paper {
            let surface = PaperPopoverBackground(frame: card.bounds)
            surface.arrowDirection = .up
            surface.arrowOffset = 0
            card.addSubview(surface)
        }
        let wrapper = UIView(frame: card.bounds)
        card.addSubview(wrapper)
        let content = UIView(frame: wrapper.bounds)
        wrapper.addSubview(content)
        return (container, card, content)
    }

    @Test func theCardIsThePopoverAroundThePaper() throws {
        let (container, card, content) = popover(paper: true)
        let parts = try #require(PagePopoverMotion.parts(of: content, in: container))
        #expect(parts.card === card)
        // The arrow's tip: the middle of the top edge, from the card's center.
        #expect(parts.tip == CGPoint(x: 0, y: -200))
    }

    @Test func withoutThePaperNothingIsScaledAndThePopoverFades() {
        let (container, card, content) = popover(paper: false)
        #expect(PagePopoverMotion.parts(of: content, in: container) == nil)
        #expect(PagePopoverMotion.fallbackView(of: content, in: container) === card)
    }

    @Test func theContainerIsNeverTheCard() {
        // The paper right beside the content in the container: scaling the container would move
        // the dimming view and the whole presentation with it.
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 800, height: 800))
        let container = UIView(frame: window.bounds)
        window.addSubview(container)
        container.addSubview(PaperPopoverBackground(frame: CGRect(x: 0, y: 0, width: 300, height: 400)))
        let content = UIView(frame: CGRect(x: 0, y: 0, width: 300, height: 400))
        container.addSubview(content)
        #expect(PagePopoverMotion.parts(of: content, in: container) == nil)
        #expect(PagePopoverMotion.fallbackView(of: content, in: container) === content)
    }

    @Test func aSheetOutsideAPopoverFadesInAndIsAtRest() {
        let controller = PageSheetController { PageSheetModel() }
        controller.growsFromSource = true
        var rested = false
        controller.onRest = { rested = true }
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 600))
        window.addSubview(controller.view)
        controller.grow()
        #expect(rested)
        #expect(controller.view.layer.animation(forKey: PagePopoverMotion.key + ".fallback") != nil)
        #expect(controller.view.layer.animation(forKey: PagePopoverMotion.key + ".transform") == nil)
    }
}
#endif
