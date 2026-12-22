#if canImport(UIKit)
import BrowserCore
import Testing
import UIKit
@testable import ShellUI

/// The arrival signal a UI test waits for (`arriving`, `settled` on Messages' view) is set only
/// in a UI test's launch: anywhere else VoiceOver would read it (lead, 2026-12-16). This process is
/// not one (no isolation argument), as no person's app is.
@MainActor
struct SurfaceShieldSignalTests {
    @Test func outsideAUITestNothingIsSaid() {
        #expect(!TestIsolation.isActive)
        let surface = UIView(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
        let shield = MessagesSurfaceShield()
        shield.arrive(over: surface)
        surface.addSubview(shield)
        #expect(surface.accessibilityValue == nil, "arriving: nothing said")
        // The arrival's first frame never lets it go, however near (a reopen keeps the close's
        // outward speed); moving out never does; within 1 pt and coming in, it goes.
        shield.drawn(away: 0.5)
        #expect(shield.superview != nil, "the first frame: it stays")
        shield.drawn(away: 2)
        #expect(shield.superview != nil, "moving out: it stays")
        shield.drawn(away: 0.8)
        #expect(shield.superview == nil, "within 1 pt and coming in, the shield goes")
        #expect(surface.accessibilityValue == nil, "settled: nothing said")
    }
}
#endif
