#if canImport(UIKit)
@testable import ShellUI
import Testing
import UIKit

/// A bar swipe's incoming host waits where the resting host will sit once the swipe lands, so it
/// arrives with no sideways step: a long host beside Reload sits off center, cut to the room
/// between the pill's ends (docs/polish-backlog.md, B1).
@MainActor
struct AddressPillHostSlideTests {
    private func pill(width: CGFloat, url: URL, reload: Bool) -> AddressPill {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: width + 40, height: 200))
        let pill = AddressPill(frame: CGRect(x: 20, y: 80, width: width, height: ChromeGeometry.pillHeight))
        window.addSubview(pill)
        pill.display(url: url)
        if reload { pill.setReload(.reload) }
        pill.setNeedsLayout()
        pill.layoutIfNeeded()
        return pill
    }

    @Test func aLongHostBesideReloadLandsOnTheRestingFrame() throws {
        // One long name: a site with a subdomain would rest as the site alone, centred.
        let url = try #require(URL(string: "https://a-very-long-name-of-an-even-longer-site-than-the-pill.com/path"))
        let pill = pill(width: 362, url: url, reload: true)
        pill.beginHostSlide(to: url)
        defer { pill.endHostSlide() }
        let incoming = try #require(pill.incomingHost).frame
        let resting = pill.restingHostFrame
        #expect(abs(incoming.minX - resting.minX) <= 0.5, "incoming \(incoming) resting \(resting)")
        #expect(abs(incoming.maxX - resting.maxX) <= 0.5, "incoming \(incoming) resting \(resting)")
        // Off center: Reload's room is kept at the trailing end only.
        #expect(resting.midX < pill.bounds.midX - 1)
    }

    @Test func aShortHostLandsCentered() throws {
        let url = try #require(URL(string: "https://example.com"))
        let pill = pill(width: 362, url: url, reload: true)
        pill.beginHostSlide(to: url)
        defer { pill.endHostSlide() }
        let incoming = try #require(pill.incomingHost).frame
        let resting = pill.restingHostFrame
        #expect(abs(incoming.midX - resting.midX) <= 0.5, "incoming \(incoming) resting \(resting)")
        #expect(abs(incoming.width - resting.width) <= 1)
    }

    @Test func spanFollowsTheConstraints() {
        // Fits: centered.
        #expect(AddressPill.restingHostSpan(textWidth: 100, width: 300, leading: 16, trailing: 50, scale: 3) == 100...200)
        // Too long: the whole room, from the leading inset to Reload's.
        #expect(AddressPill.restingHostSpan(textWidth: 400, width: 300, leading: 16, trailing: 50, scale: 3) == 16...250)
        // Centered would cross Reload's room: pushed in from the trailing end.
        #expect(AddressPill.restingHostSpan(textWidth: 220, width: 300, leading: 16, trailing: 50, scale: 3) == 30...250)
    }
}
#endif
