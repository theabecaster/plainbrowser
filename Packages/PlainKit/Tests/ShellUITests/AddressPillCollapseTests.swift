#if canImport(UIKit)
import BrowserCore
import DesignSystem
@testable import ShellUI
import Testing
import UIKit

/// The phone bar's collapse on the pill (docs/decisions.md, "The bar's collapse follows the
/// finger"): Page Appearance fades with Reload and comes back with the bar, however the bar comes
/// back, and the host keeps its resting room while the glass widens.
@MainActor
struct AddressPillCollapseTests {
    private func pill(width: CGFloat = 226, url: URL? = URL(string: "https://www.apple.com/iphone")) -> AddressPill {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: width + 200, height: 200))
        let pill = AddressPill(frame: CGRect(x: 100, y: 80, width: width, height: ChromeGeometry.pillHeight))
        window.addSubview(pill)
        pill.display(url: url)
        pill.setReload(.reload)
        pill.setPageAppearance(.shown(.dark), isOwn: true, menu: nil, animated: false)
        pill.setNeedsLayout()
        pill.layoutIfNeeded()
        return pill
    }

    private func appearance(_ pill: AddressPill) throws -> UIView {
        try #require(Self.find("pill.pageAppearance", in: pill))
    }

    private static func find(_ identifier: String, in view: UIView) -> UIView? {
        if view.accessibilityIdentifier == identifier { return view }
        for sub in view.subviews { if let found = find(identifier, in: sub) { return found } }
        return nil
    }

    @Test func pageAppearanceFadesWithTheCollapse() throws {
        let pill = pill()
        let glyph = try appearance(pill)
        #expect(glyph.alpha == 1 && glyph.isUserInteractionEnabled)
        pill.setCollapse(0.2)
        #expect(glyph.alpha > 0 && glyph.alpha < 1 && !glyph.isUserInteractionEnabled)
        pill.setCollapse(1)
        #expect(glyph.alpha == 0)
        pill.setCollapse(0)
        #expect(glyph.alpha == 1 && glyph.isUserInteractionEnabled)
    }

    /// A Reduce Motion reveal, or a bar put back without a snap, goes from the pill to rest in
    /// one step: the glyph comes back with it.
    @Test func pageAppearanceComesBackInOneStep() throws {
        let pill = pill()
        let glyph = try appearance(pill)
        pill.setCollapse(1)
        #expect(glyph.alpha == 0)
        pill.setCollapse(0)
        #expect(glyph.alpha == 1 && glyph.isUserInteractionEnabled)
    }

    /// While the glass widens the host keeps the width it rests at (no text fit per frame); at the
    /// small pill it may take the wide glass's room.
    @Test func theHostKeepsItsRoomWhileTheGlassWidens() throws {
        let pill = pill(url: URL(string: "https://www.a-registrable-domain-too-long-for-the-resting-pill.com/page"))
        pill.setCollapse(0.7)
        pill.layoutIfNeeded()
        let rest = pill.restingHostFrame.width
        for outset in stride(from: CGFloat(2), through: 60, by: 2) {
            pill.setCollapseOutset(outset)
            pill.layoutIfNeeded()
            #expect(abs(pill.restingHostFrame.width - rest) < 0.5, "outset \(outset)")
        }
        pill.setCollapseOutset(60, widened: true)
        pill.layoutIfNeeded()
        #expect(pill.restingHostFrame.width > rest + 10, "the small pill gives a long host the wide room")
        pill.setCollapseOutset(58)
        pill.layoutIfNeeded()
        #expect(abs(pill.restingHostFrame.width - rest) < 0.5, "back to its resting room as the bar returns")
        pill.setCollapseOutset(0)
        pill.layoutIfNeeded()
        #expect(abs(pill.restingHostFrame.width - rest) < 0.5)
    }
}
#endif
