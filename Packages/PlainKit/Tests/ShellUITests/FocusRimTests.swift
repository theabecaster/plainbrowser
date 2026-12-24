#if os(iOS)
import DesignSystem
@testable import ShellUI
import Testing
import UIKit

/// The search field's border comes out of the place the finger touched, in its own time, and
/// leaves before the field lands.
@MainActor struct FocusRimTests {
    private func rim(origin: CGFloat) -> FocusRim {
        let rim = FocusRim(frame: CGRect(x: 0, y: 0, width: 360, height: 48))
        rim.origin = origin
        return rim
    }

    @Test(arguments: [0, 0.25, 0.5, 1] as [CGFloat])
    func itGrowsFromTheFingerInItsOwnTime(origin: CGFloat) throws {
        let rim = rim(origin: origin)
        rim.openWidth = 360
        rim.comes()
        rim.setProgress(0, moving: true)
        rim.setProgress(1, moving: true)
        guard rim.entrance == .bloom else { return }
        let start = CACurrentMediaTime() + 0.05
        rim.grow(at: start)
        let growth = try #require(rim.veil.animation(forKey: FocusRim.growthKey) as? CABasicAnimation)
        #expect(growth.duration >= 0.45 && growth.duration <= 0.65, "long enough to follow: its soft ends are not seen")
        #expect(rim.layer.mask === rim.veil && rim.alpha == 1)
        #expect(rim.veil.position.x == origin * 360, "its middle stays under the finger")
        let reach = rim.veil.bounds.width / 2
        #expect(origin * 360 - (reach - FocusRim.softEnd) <= 0, "solid to the left end")
        #expect(origin * 360 + (reach - FocusRim.softEnd) >= 360, "solid to the right end")
        // The field arrives first: that ends nothing.
        rim.setProgress(1, moving: false)
        #expect(rim.layer.mask === rim.veil && rim.veil.animation(forKey: FocusRim.growthKey) != nil)
        // Closed: nothing is left.
        rim.leaves(from: 1)
        rim.setProgress(0, moving: false)
        #expect(rim.layer.mask == nil && rim.alpha == 0 && rim.veil.animation(forKey: FocusRim.growthKey) == nil)
    }

    @Test func itFadesOnTheWayOutAndComesBackAsItWent() {
        let rim = rim(origin: 0.3)
        rim.setProgress(1, moving: false)
        guard rim.entrance == .bloom else { return }
        rim.leaves(from: 1)
        rim.setProgress(1, moving: true)
        #expect(rim.alpha == 1)
        rim.setProgress(0.7, moving: true)
        #expect(rim.alpha > 0 && rim.alpha < 1)
        // Turned around while it is still seen: no second growth.
        rim.comes()
        rim.grow(at: CACurrentMediaTime())
        #expect(rim.veil.animation(forKey: FocusRim.growthKey) == nil)
        rim.setProgress(0.95, moving: true)
        #expect(rim.alpha == 1)
        for step in 0...4 {
            rim.setProgress(CGFloat(step) / 20, moving: true)
            #expect(rim.alpha == 0, "never on the pill as it lands")
        }
        // Turned around once it is gone: it runs again.
        rim.comes()
        rim.setProgress(0.6, moving: true)
        rim.grow(at: CACurrentMediaTime())
        #expect(rim.alpha == 1 && rim.veil.animation(forKey: FocusRim.growthKey) != nil)
    }

    /// A finger takes the field all the way down and up again: the border is the way it was at every
    /// place, never whole on a pill that is almost closed.
    @Test func aFingerTakesItToAnEndAndBack() {
        let rim = rim(origin: 0.3)
        rim.setProgress(1, moving: false)
        guard rim.entrance == .bloom else { return }
        rim.leaves(from: 1, held: true)
        for progress in [0.5, 0, 0.1, 0.5, 1, 0.5] as [CGFloat] {
            rim.setProgress(progress, moving: false)
            #expect(abs(rim.alpha - FocusRim.leaving(progress, from: 1)) < 0.001, "at \(progress)")
        }
        // Let go open: it stands whole, and the next time runs as ever.
        rim.comes()
        rim.setProgress(1, moving: false)
        #expect(rim.alpha == 1)
    }

    @Test func highContrastIsWholeAtOnceAndAPlainPhoneFades() {
        #expect(FocusRim.entrance(highContrast: true, plain: false) == .atOnce)
        #expect(FocusRim.entrance(highContrast: true, plain: true) == .atOnce)
        #expect(FocusRim.entrance(highContrast: false, plain: true) == .fade)
        #expect(FocusRim.entrance(highContrast: false, plain: false) == .bloom)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.traitOverrides.accessibilityContrast = .high
        let rim = rim(origin: 0.2)
        window.addSubview(rim)
        window.updateTraitsIfNeeded()
        rim.setProgress(0.12, moving: true)
        #expect(rim.alpha == 1 && rim.layer.mask == nil)
    }
}
#endif
