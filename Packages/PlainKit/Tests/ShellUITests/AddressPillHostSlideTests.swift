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
        // One long name that still fits beside Reload (a longer one takes Reload's room), too long
        // to sit centred with Reload's room kept at both ends: between 362 - 100 and 362 - 66 pt.
        // No subdomain: a site with one would rest as the site alone, centred.
        let font = UIFont.preferredFont(forTextStyle: .body)
        var name = "long-name-"
        while ceil(("\(name).com" as NSString).size(withAttributes: [.font: font]).width) < 280 { name += "a" }
        let url = try #require(URL(string: "https://\(name).com/path"))
        let pill = pill(width: 362, url: url, reload: true)
        #expect(!pill.reloadYields)
        pill.beginHostSlide(to: url)
        defer { pill.endHostSlide() }
        let incoming = try #require(pill.incomingHost).frame
        let resting = pill.restingHostFrame
        #expect(abs(incoming.minX - resting.minX) <= 0.5, "incoming \(incoming) resting \(resting)")
        #expect(abs(incoming.maxX - resting.maxX) <= 0.5, "incoming \(incoming) resting \(resting)")
        // Off center: Reload's room is kept at the trailing end only.
        #expect(resting.midX < pill.bounds.midX - 1)
    }

    /// From a short name beside Reload to one that takes Reload's room: the incoming host waits
    /// where it will rest without Reload, so it does not widen or shift as the swipe lands.
    @Test func aHostThatTakesReloadsRoomLandsOnTheRestingFrame() throws {
        let short = try #require(URL(string: "https://x.com/home"))
        let long = try #require(URL(string: "https://stackoverflow.com/questions"))
        let pill = pill(width: 190, url: short, reload: true)
        #expect(!pill.reloadYields)
        pill.beginHostSlide(to: long)
        let incoming = try #require(pill.incomingHost).frame
        pill.endHostSlide()
        pill.display(url: long)
        pill.layoutIfNeeded()
        #expect(pill.reloadYields)
        let resting = pill.restingHostFrame
        #expect(abs(incoming.minX - resting.minX) <= 0.5, "incoming \(incoming) resting \(resting)")
        #expect(abs(incoming.maxX - resting.maxX) <= 0.5, "incoming \(incoming) resting \(resting)")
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
