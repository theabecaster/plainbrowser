#if canImport(UIKit)
import BrowserCore
import DesignSystem
@testable import ShellUI
import Testing
import UIKit

/// The phone bar's collapse on the pill (docs/decisions.md, "The bar's collapse follows the
/// finger"): Page Appearance fades with Reload and comes back with the bar, however the bar comes
/// back; the host keeps its resting room while the glass widens, and the small pill's host takes
/// over from it without a pop; the widened glass takes taps and is VoiceOver's frame.
@MainActor
struct AddressPillCollapseTests {
    /// The window the pill is in, kept for the test's life (a view does not keep its window).
    private let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 600, height: 200))

    private func pill(width: CGFloat = 226, url: URL? = URL(string: "https://www.apple.com/iphone"), notSecure: Bool = false) -> AddressPill {
        let pill = AddressPill(frame: CGRect(x: 100, y: 80, width: width, height: ChromeGeometry.pillHeight))
        window.addSubview(pill)
        pill.display(url: url, notSecure: notSecure)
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

    @Test func thePillIsInAWindow() {
        #expect(pill().window === window)
    }

    @Test func pageAppearanceFadesWithTheCollapse() throws {
        let pill = pill()
        let glyph = try appearance(pill)
        #expect(glyph.alpha == 1 && glyph.isUserInteractionEnabled)
        pill.setCollapse(0.2)
        #expect(glyph.alpha > 0 && glyph.alpha < 1 && !glyph.isUserInteractionEnabled)
        // Not whole, so not offered to VoiceOver either: a tap would not reach it.
        #expect(!(pill.accessibilityElements ?? []).contains { ($0 as? UIView) === glyph })
        pill.setCollapse(1)
        #expect(glyph.alpha == 0)
        pill.setCollapse(0)
        #expect(glyph.alpha == 1 && glyph.isUserInteractionEnabled)
        #expect((pill.accessibilityElements ?? []).contains { ($0 as? UIView) === glyph })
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

    /// Placed while the bar is collapsed (a page that turned dark under the small pill), it comes
    /// back with the bar too, even in one step, and never takes a tap while it does not show.
    @Test func pageAppearancePlacedWhileCollapsedComesBackWithTheBar() throws {
        let pill = pill()
        pill.setPageAppearance(.hidden, isOwn: false, menu: nil, animated: false)
        pill.isCompact = true
        pill.setCollapse(1)
        pill.setPageAppearance(.shown(.dark), isOwn: true, menu: nil, animated: false)
        let glyph = try appearance(pill)
        #expect(glyph.alpha == 0 && !glyph.isUserInteractionEnabled)
        pill.setCollapse(0)
        pill.isCompact = false
        #expect(glyph.alpha == 1 && glyph.isUserInteractionEnabled)
        // Taken away, it takes no tap on its way out.
        pill.setPageAppearance(.hidden, isOwn: false, menu: nil, animated: false)
        #expect(!glyph.isUserInteractionEnabled)
    }

    /// While the glass widens the host keeps the width it rests at (no text fit per frame), and
    /// the glass widens by its frame alone: the pill's glyphs and host are not laid out for it.
    @Test func theHostKeepsItsRoomWhileTheGlassWidens() throws {
        let pill = pill(url: URL(string: "https://www.a-registrable-domain-too-long-for-the-resting-pill.com/page"))
        pill.setCollapse(0.7)
        pill.layoutIfNeeded()
        let rest = pill.hostLabelView.bounds.width
        let text = pill.hostLabelView.attributedText
        // The host's room is held from the collapse's first step.
        pill.setCollapseOutset(1)
        pill.layoutIfNeeded()
        let passes = pill.contentLayoutPasses
        for outset in stride(from: CGFloat(2), through: 60, by: 2) {
            pill.setCollapseOutset(outset, widening: outset / 60, wideWidth: 226 + 120)
            pill.layoutIfNeeded()
            // The glyphs' room and the host's fit are not worked out again for the glass.
            #expect(pill.contentLayoutPasses == passes, "outset \(outset)")
            #expect(abs(pill.hostLabelView.bounds.width - rest) < 0.5, "outset \(outset)")
            #expect(pill.hostLabelView.attributedText === text, "outset \(outset)")
            #expect(abs(pill.glassView.frame.width - (226 + 2 * outset)) < 0.01)
        }
        pill.setCollapseOutset(0)
        pill.layoutIfNeeded()
        #expect(abs(pill.hostLabelView.bounds.width - rest) < 0.5)
        #expect(abs(pill.glassView.frame.width - 226) < 0.01)
    }

    /// The small pill shows a host the resting pill cut or drew smaller, whole: the two drawings
    /// cross over the widening, their ends together, never one swapped for the other in a frame.
    @Test func theSmallPillsHostCrossesOverFromTheRestingOne() throws {
        let pill = pill(url: URL(string: "https://www.a-registrable-domain-too-long-for-the-resting-pill.com/page"))
        #expect(pill.restingHostFades || pill.restingHostScale < 1)
        pill.setCollapse(0.5)
        pill.setCollapseOutset(1, widening: 0.001, wideWidth: 560)
        let wide = try #require(pill.wideHostView)
        let host = pill.hostLabelView
        // Its first frame is the resting drawing: the small pill's barely there, at its end.
        #expect(host.alpha == 1 && wide.alpha < 0.01)
        let restEnd = host.frame.maxX
        #expect(abs(wide.frame.maxX - restEnd) < 1)
        var lastHost = host.alpha, lastWide = wide.alpha
        for step in 1...10 {
            let e = CGFloat(step) / 10
            pill.setCollapseOutset(CGFloat(step) * 16, widening: e, wideWidth: 560)
            // One drawing always whole, the resting one only leaving, the small pill's only coming.
            #expect(host.alpha <= lastHost && wide.alpha >= lastWide && max(host.alpha, wide.alpha) == 1, "at \(e)")
            // The two ends together and the letters the same size all along, so the host's own
            // letters lie on each other; never past the glass's end.
            let content = pill.glassContentWidthForTest
            let lead = Spacing.l
            func drawnEnd(_ label: UILabel) -> CGFloat {
                label.frame.maxX - label.transform.a * ((label as? HostLabel)?.drawnTrailingInset ?? 0)
            }
            #expect(abs(drawnEnd(host) - drawnEnd(wide)) < 0.5, "at \(e)")
            #expect(abs(host.transform.a * pill.restingHostScale - wide.transform.a * ((wide as? HostLabel)?.fit?.scale ?? 1)) < 0.001, "at \(e)")
            #expect(wide.frame.maxX <= content - lead + 0.5, "at \(e)")
            lastHost = host.alpha
            lastWide = wide.alpha
        }
        #expect(host.alpha == 0 && wide.alpha == 1 && wide.transform.a == 1 && wide.transform.d == 1)
        // Centred in the small pill, as the resting host is in the resting pill.
        #expect(abs(wide.frame.midX - pill.glassContentWidthForTest / 2) < 0.5)
        // Its host whole: drawn at its size, nothing faded.
        let fit = (wide as? HostLabel)?.fit
        #expect(fit == nil || (!fit!.fades && fit!.scale == 1))
        // Back: the resting drawing alone again.
        pill.setCollapseOutset(0)
        #expect(pill.wideHostView == nil && host.alpha == 1 && host.transform == .identity)
    }

    /// "Not Secure —" in words where the small pill has room for them, in from the resting
    /// pill's symbol over the widening.
    @Test func theWarningsWordsComeBackInTheSmallPill() throws {
        let pill = pill(url: URL(string: "http://example-site.com/"), notSecure: true)
        let resting = try #require(pill.hostLabelView.attributedText?.string)
        #expect(!resting.contains("Not Secure"))
        pill.setCollapse(1)
        pill.setCollapseOutset(100, widening: 1, wideWidth: 500)
        let wide = try #require(pill.wideHostView)
        #expect(wide.attributedText?.string.contains("Not Secure") == true)
        #expect(pill.hostLabelView.alpha == 0 && wide.alpha == 1)
    }

    /// A host that the resting pill already shows whole needs no second drawing: nothing moves
    /// in it while the glass widens.
    @Test func aHostWholeAtRestIsLeftAlone() {
        let pill = pill(url: URL(string: "https://apple.com/"))
        pill.setCollapse(1)
        pill.setCollapseOutset(100, widening: 1, wideWidth: 500)
        #expect(pill.wideHostView == nil)
        #expect(pill.hostLabelView.alpha == 1 && pill.hostLabelView.transform == .identity)
    }

    /// A search's words cut where the pill rests show whole in the small pill (a plain label has
    /// no fit: whole is its text inside its width).
    @Test func aLongSearchShowsWholeInTheSmallPill() throws {
        let pill = pill(url: nil)
        pill.searchQuery = { _ in "how long does it take to walk from one end of the bridge to the other" }
        pill.display(url: URL(string: "https://www.google.com/search?q=x"))
        pill.setNeedsLayout()
        pill.layoutIfNeeded()
        try #require(!pill.restingHostFits, "the resting pill cuts the words")
        pill.setCollapse(1)
        // The row as wide as the glass is drawn: the pill's 226 pt and 240 pt each side.
        pill.setCollapseOutset(240, widening: 1, wideWidth: 706)
        let wide = try #require(pill.wideHostView)
        #expect(wide.alpha == 1 && pill.hostLabelView.alpha == 0)
        // Whole: its words inside its label, and the label inside the glass.
        #expect(ceil(wide.intrinsicContentSize.width) <= ceil(wide.bounds.width) + 0.5)
        #expect(wide.frame.minX >= -0.5 && wide.frame.maxX <= pill.glassContentWidthForTest + 0.5)
    }

    /// A new page under a collapsed bar, the bar held still (no scroll, no new size): the small
    /// pill's drawing follows the new host on the pill's next layout, nothing else asked.
    @Test func aNewPageUnderTheSmallPillChangesItsHost() throws {
        let pill = pill(url: URL(string: "http://localhost/"), notSecure: true)
        pill.setCollapse(1)
        pill.setCollapseOutset(240, widening: 1, wideWidth: 706)
        let wide = try #require(pill.wideHostView)
        #expect(wide.text?.contains("Not Secure") == true)
        pill.display(url: URL(string: "http://example.org/"), notSecure: true)
        pill.layoutIfNeeded()
        let next = try #require(pill.wideHostView)
        #expect(next.text?.contains("example.org") == true && next.alpha == 1)
        #expect(pill.hostLabelView.alpha == 0)
        // A page whose host the resting pill already draws whole: the resting drawing alone.
        pill.display(url: URL(string: "https://a.org/"))
        pill.layoutIfNeeded()
        #expect(pill.wideHostView == nil && pill.hostLabelView.alpha == 1)
    }

    /// A rest that narrows under the small pill (Forward's slot), same text and row: the resting
    /// host is now drawn smaller, so the small pill takes over with its whole drawing.
    @Test func aRestThatNarrowsUnderTheSmallPillHandsTheHostOver() throws {
        let pill = pill(url: URL(string: "https://apple.com/"))
        pill.setCollapse(1)
        pill.setCollapseOutset(100, widening: 1, wideWidth: 500)
        #expect(pill.wideHostView == nil)
        pill.frame.size.width = 96
        pill.layoutIfNeeded()
        try #require(pill.restingHostScale < 1 || pill.restingHostFades, "the narrow rest draws the host smaller")
        let wide = try #require(pill.wideHostView)
        #expect(wide.alpha == 1 && pill.hostLabelView.alpha == 0)
    }

    /// The widened glass takes taps anywhere on it, and VoiceOver sees it whole.
    @Test func theWidenedGlassTakesTapsAndIsVoiceOversFrame() {
        let pill = pill()
        let outside = CGPoint(x: -10, y: ChromeGeometry.pillHeight / 2)
        #expect(!pill.point(inside: outside, with: nil))
        pill.setCollapseOutset(30)
        #expect(pill.point(inside: outside, with: nil))
        #expect(!pill.point(inside: CGPoint(x: -40, y: ChromeGeometry.pillHeight / 2), with: nil))
        let frame = pill.accessibilityFrame
        #expect(abs(frame.width - (226 + 60)) < 0.5)
        pill.setCollapseOutset(0)
        #expect(!pill.point(inside: outside, with: nil))
    }

    /// The focus rim follows the glass it draws around.
    @Test func theRimFollowsTheGlass() {
        let pill = pill()
        pill.setCollapseOutset(20)
        pill.setFocusProgress(1)
        #expect(pill.rimViewForTest.frame == pill.glassView.frame)
        pill.setCollapseOutset(0)
        #expect(pill.rimViewForTest.frame == pill.glassView.frame)
    }
}
#endif
