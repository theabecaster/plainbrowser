#if canImport(UIKit)
import BrowserCore
import DesignSystem
@testable import ShellUI
import Testing
import UIKit

/// The search sheet's morph scales the whole pill between the open field and the resting pill;
/// its text and glyphs are drawn back at their own size (owner, 2026-12-07: after Go the URL
/// "looks stretched weird for a slight second" on the inner screen upright).
@MainActor
struct AddressPillMorphTests {
    private func pill(width: CGFloat) -> (AddressPill, UIWindow) {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: width + 40, height: 200))
        let pill = AddressPill(frame: CGRect(x: 20, y: 80, width: width, height: ChromeGeometry.pillHeight))
        window.addSubview(pill)
        pill.display(url: URL(string: "https://a-longer-host-name.example.com/b"))
        pill.setReload(.reload)
        pill.layoutIfNeeded()
        return (pill, window)
    }

    @Test(arguments: [(CGFloat(0.45), CGFloat(1)), (0.7, 0.82), (1.3, 1.1)])
    func theTextKeepsItsOwnSize(sx: CGFloat, sy: CGFloat) {
        let (pill, window) = pill(width: 600)
        let label = pill.hostLabelView
        pill.transform = CGAffineTransform(scaleX: sx, y: sy)
        pill.setMorphScale(x: sx, y: sy, restWidth: 600 * sx)
        pill.layoutIfNeeded()
        let drawn = label.convert(label.bounds, to: window)
        #expect(abs(drawn.width - label.bounds.width) < 0.5, "no horizontal stretch at \(sx)")
        #expect(abs(drawn.height - label.bounds.height) < 0.5, "no vertical stretch at \(sy)")
        let glass = pill.convert(pill.bounds, to: window)
        #expect(drawn.minX >= glass.minX - 0.5 && drawn.maxX <= glass.maxX + 0.5, "the host stays inside the scaled pill")
        // Where it will rest: centered, or pushed toward the leading end by Reload.
        #expect(drawn.midX <= glass.midX + 0.5, "the host sits where it rests")
    }

    @Test func atRestNothingIsCounterScaled() {
        let (pill, _) = pill(width: 600)
        pill.transform = CGAffineTransform(scaleX: 0.5, y: 1)
        pill.setMorphScale(x: 0.5, y: 1, restWidth: 300)
        pill.transform = .identity
        pill.setMorphScale(x: 1, y: 1, restWidth: nil)
        pill.layoutIfNeeded()
        #expect(pill.hostLabelView.transform == .identity)
        #expect(pill.textField.transform == .identity)
    }

    @Test func theScaleMatchesTheTransform() {
        let open = CGRect(x: 0, y: 0, width: 600, height: 44)
        let rest = CGRect(x: 100, y: 0, width: 300, height: 36)
        let scale = SearchSheetGeometry.scale(open: open, rest: rest, progress: 0.25)
        let transform = SearchSheetGeometry.transform(open: open, rest: rest, progress: 0.25)
        #expect(abs(transform.a - scale.width) < 0.0001 && abs(transform.d - scale.height) < 0.0001)
        #expect(SearchSheetGeometry.scale(open: open, rest: rest, progress: 1) == CGSize(width: 1, height: 1))
    }
}
#endif
