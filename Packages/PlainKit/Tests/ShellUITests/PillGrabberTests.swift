#if canImport(UIKit)
import BrowserCore
import DesignSystem
@testable import ShellUI
import Testing
import UIKit

/// The phone bar's grabber inside the pill (lead, 2026-12-11, variant B; docs/state-rules.md, "The
/// phone bar"): centred at the glass's top inner edge, hidden until the rules want it and where
/// the host's text would crowd it, never a touch target or an element, faded (never moved) by the
/// collapse; the address carries the tab count.
@MainActor
struct PillGrabberTests {
    private let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 600, height: 200))

    private func pill(width: CGFloat = 226) -> AddressPill {
        let pill = AddressPill(frame: CGRect(x: 100, y: 80, width: width, height: ChromeGeometry.pillHeight))
        window.addSubview(pill)
        pill.display(url: URL(string: "https://www.apple.com/iphone"), notSecure: false)
        pill.setNeedsLayout()
        pill.layoutIfNeeded()
        return pill
    }

    @Test func itSitsCentredAtTheTopInnerEdge() {
        let grabber = PillGrabber()
        let content = CGRect(x: 0, y: 0, width: 226, height: 44)
        grabber.place(in: content, hostTextTop: 12)
        #expect(grabber.frame.midX == content.midX)
        #expect(grabber.frame.minY == CGFloat(FixedChoices.pillGrabberInset))
        #expect(grabber.frame.size == CGSize(width: FixedChoices.pillGrabberWidth, height: FixedChoices.pillGrabberHeight))
    }

    @Test func itShowsOnlyWhereWantedAndRoomy() {
        let grabber = PillGrabber()
        let content = CGRect(x: 0, y: 0, width: 226, height: 44)
        let bottom = CGFloat(FixedChoices.pillGrabberInset + FixedChoices.pillGrabberHeight)
        grabber.place(in: content, hostTextTop: bottom + CGFloat(FixedChoices.pillGrabberClearance))
        #expect(grabber.isHidden, "hidden until the rules want it")
        grabber.setWanted(true)
        #expect(!grabber.isHidden)
        // The host's line at the largest sizes comes within the clearance: the grabber yields.
        grabber.place(in: content, hostTextTop: bottom + CGFloat(FixedChoices.pillGrabberClearance) - 0.5)
        #expect(grabber.isHidden)
        grabber.place(in: content, hostTextTop: bottom + 4)
        #expect(!grabber.isHidden)
        grabber.setWanted(false)
        #expect(grabber.isHidden)
    }

    /// The host's font stops growing at XXXL: there, in the 48 pt pill, the grabber still shows
    /// (lead, 2026-12-11: large-text users keep the sign).
    @Test func itShowsAtTheLargestHostSize() {
        let grabber = PillGrabber()
        grabber.setWanted(true)
        let content = CGRect(x: 0, y: 0, width: 226, height: ChromeGeometry.pillHeight)
        let largest = UITraitCollection(preferredContentSizeCategory: .extraExtraExtraLarge)
        let line = UIFont.preferredFont(forTextStyle: .body, compatibleWith: largest).lineHeight
        grabber.place(in: content, hostTextTop: content.midY - line / 2)
        #expect(!grabber.isHidden, "line \(line) pt")
    }

    @Test func itTakesNoTouchAndIsNoElement() {
        let grabber = PillGrabber()
        #expect(!grabber.isUserInteractionEnabled)
        #expect(!grabber.isAccessibilityElement)
    }

    @Test func itLivesInTheGlassAndShowsAtTheDefaultSize() throws {
        let pill = pill()
        pill.grabber.setWanted(true)
        pill.setNeedsLayout()
        pill.layoutIfNeeded()
        let glass = try #require(pill.grabber.superview)
        #expect(glass.isDescendant(of: pill.glassView))
        #expect(!pill.grabber.isHidden, "the body size leaves the host room")
        #expect(abs(pill.grabber.frame.midX - glass.bounds.midX) < 0.5)
    }

    @Test func theCollapseFadesItWithoutMovingIt() {
        let pill = pill()
        pill.grabber.setWanted(true)
        let rest = pill.grabber.frame
        pill.setCollapse(0.2)
        pill.layoutIfNeeded()
        pill.grabber.setFade(0.4)
        #expect(pill.grabber.frame == rest, "alpha only")
        // The layer keeps opacity as a Float: 0.4 reads back as 0.4000000059604645.
        #expect(abs(pill.grabber.alpha - 0.4) < 0.001)
        pill.setCollapse(0)
        pill.layoutIfNeeded()
        pill.grabber.setFade(1)
        #expect(pill.grabber.frame == rest)
    }

    @Test func theAddressCarriesTheTabCount() {
        let pill = pill()
        let address = pill.accessibilityValue ?? ""
        #expect(!address.isEmpty)
        pill.tabCountValue = "3 tabs"
        #expect(pill.accessibilityValue == address + ", 3 tabs")
        pill.tabCountValue = nil
        #expect(pill.accessibilityValue == address)
    }
}
#endif
