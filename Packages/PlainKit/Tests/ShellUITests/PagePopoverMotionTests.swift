#if canImport(UIKit)
@testable import ShellUI
import Testing
import UIKit

/// The page sheet's popover motion moves the presentation's container (the popover with its
/// shadow) about the tip of Plain's own popover background. Where that background is not there,
/// nothing is scaled: the popover fades in as the system's does (`PagePopoverMotion.parts`,
/// `fallbackView`).
@MainActor
struct PagePopoverMotionTests {
    /// window > container (800 × 800) > popover at (100, 100), 300 × 400 > [paper, wrapper > content],
    /// as UIKit builds one.
    private func popover(paper: Bool) -> (container: UIView, popover: UIView, content: UIView) {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 800, height: 800))
        let container = UIView(frame: window.bounds)
        window.addSubview(container)
        let popover = UIView(frame: CGRect(x: 100, y: 100, width: 300, height: 400))
        container.addSubview(popover)
        if paper {
            let surface = PaperPopoverBackground(frame: popover.bounds)
            surface.arrowDirection = .up
            surface.arrowOffset = 0
            popover.addSubview(surface)
        }
        let wrapper = UIView(frame: popover.bounds)
        popover.addSubview(wrapper)
        let content = UIView(frame: wrapper.bounds)
        wrapper.addSubview(content)
        return (container, popover, content)
    }

    @Test func theWholePresentationGrowsFromTheArrowsTip() throws {
        let (container, _, content) = popover(paper: true)
        let parts = try #require(PagePopoverMotion.parts(of: content, in: container))
        #expect(parts.card === container)
        // The arrow's tip, the middle of the popover's top edge (250, 100), from the container's
        // center (400, 400).
        #expect(parts.tip == CGPoint(x: -150, y: -300))
        // Scaled about it, the tip stays where it is.
        let scaled = CGPoint(x: parts.tip.x, y: parts.tip.y).applying(CATransform3DGetAffineTransform(
            PagePopoverMotion.transform(scale: 0.6, about: parts.tip)
        ))
        #expect(abs(scaled.x - parts.tip.x) < 0.001 && abs(scaled.y - parts.tip.y) < 0.001)
    }

    @Test func withoutThePaperNothingIsScaledAndThePopoverFades() {
        let (container, _, content) = popover(paper: false)
        #expect(PagePopoverMotion.parts(of: content, in: container) == nil)
        #expect(PagePopoverMotion.fallbackView(of: content, in: container) === container)
    }

    @Test func withoutAContainerOnlyTheSheetFades() {
        let (_, _, content) = popover(paper: true)
        #expect(PagePopoverMotion.parts(of: content, in: nil) == nil)
        #expect(PagePopoverMotion.fallbackView(of: content, in: nil) === content)
        // A container the sheet is not in is not the sheet's.
        let other = UIView(frame: CGRect(x: 0, y: 0, width: 800, height: 800))
        #expect(PagePopoverMotion.parts(of: content, in: other) == nil)
        #expect(PagePopoverMotion.fallbackView(of: content, in: other) === content)
    }

    @Test func aSheetOutsideAPopoverFadesInAndIsAtRest() async throws {
        let controller = PageSheetController { PageSheetModel() }
        controller.growsFromSource = true
        var rested = false
        controller.onRest = { rested = true }
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 600))
        window.addSubview(controller.view)
        controller.grow()
        #expect(controller.view.layer.animation(forKey: PagePopoverMotion.key + ".fallback") != nil)
        #expect(controller.view.layer.animation(forKey: PagePopoverMotion.key + ".transform") == nil)
        // At rest once the fade is done, not before.
        #expect(!rested)
        try await Task.sleep(for: .milliseconds(500))
        #expect(rested)
    }
}
#endif
