#if os(iOS)
@testable import ShellUI
import Testing
import UIKit

/// The search field's border comes out of the place the finger touched and rests as a plain stroke.
@MainActor struct FocusRimTests {
    private func rim(origin: CGFloat) -> FocusRim {
        let rim = FocusRim(frame: CGRect(x: 0, y: 0, width: 360, height: 48))
        rim.origin = origin
        return rim
    }

    @Test(arguments: [0, 0.25, 0.5, 1] as [CGFloat])
    func itGrowsFromTheFingerToBothEndsAndIsWholeAsTheFieldArrives(origin: CGFloat) {
        let rim = rim(origin: origin)
        rim.setProgress(0, moving: true)
        #expect(rim.alpha == 0)
        rim.setProgress(0.01, moving: true)
        guard rim.entrance == .bloom else { return }
        var reach: CGFloat = 0
        for step in 1...20 {
            rim.setProgress(CGFloat(step) / 20, moving: true)
            #expect(rim.layer.mask === rim.veil)
            #expect(rim.veil.position.x == origin * 360, "its middle stays under the finger")
            #expect(rim.veil.bounds.width / 2 > reach)
            reach = rim.veil.bounds.width / 2
        }
        #expect(origin * 360 - (reach - FocusRim.softEnd) <= 0, "solid to the left end")
        #expect(origin * 360 + (reach - FocusRim.softEnd) >= 360, "solid to the right end")
        rim.setProgress(0, moving: true)
        #expect(rim.layer.mask === rim.veil, "a closing motion stands here while it is drawn")
        // At rest nothing is left over the stroke, and nothing shows once closed.
        rim.setProgress(1, moving: false)
        #expect(rim.layer.mask == nil && rim.alpha == 1)
        rim.setProgress(0, moving: false)
        #expect(rim.layer.mask == nil && rim.alpha == 0)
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
