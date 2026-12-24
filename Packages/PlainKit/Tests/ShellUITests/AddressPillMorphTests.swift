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
        let handle = pill.grabber.convert(pill.grabber.bounds, to: window)
        #expect(abs(handle.midX - glass.midX) < 0.5, "the handle stays in the middle")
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

    /// A new tab's first load makes Stop as the field closes. It slid over the site's name from the
    /// corner: made inside an animation, it had no place yet.
    @Test func stopHasItsPlaceFromTheStartAndWaitsForTheClose() throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 440, height: 200))
        window.isHidden = false
        defer { window.isHidden = true }
        let pill = AddressPill(frame: CGRect(x: 20, y: 80, width: 400, height: ChromeGeometry.pillHeight))
        window.addSubview(pill)
        pill.setEditing(true)
        pill.layoutIfNeeded()
        UIView.animate(withDuration: 0.3) {
            pill.setReload(.stop)
            pill.layoutIfNeeded()
        }
        func find(_ view: UIView) -> UIView? {
            view.accessibilityIdentifier == "pill.stop" ? view : view.subviews.lazy.compactMap(find).first
        }
        let stop = try #require(find(pill))
        #expect(stop.layer.animation(forKey: "position") == nil, "it travels nowhere")
        #expect(stop.convert(stop.bounds, to: pill).maxX > 390)
        pill.setEditing(false)
        pill.setMorphScale(x: 0.9, y: 1, restWidth: 360, landing: true)
        #expect(stop.alpha == 0, "the pill still shrinks")
        pill.setMorphScale(x: 1, y: 1, restWidth: nil)
        #expect(stop.alpha == 1 && stop.isUserInteractionEnabled)
    }

    /// Reload leaves at once as the field opens, and its room let the phone's leaving "⚠ host"
    /// become "Not Secure — host" for a few pictures.
    @Test func theLeavingNameKeepsItsRestingForm() throws {
        let (pill, _) = pill(width: 226)
        pill.display(url: URL(string: "http://example-site.com/"), notSecure: true)
        pill.setNeedsLayout()
        pill.layoutIfNeeded()
        let resting = try #require(pill.hostLabelView.attributedText?.string)
        #expect(!resting.contains("Not Secure"), "the phone's bar has room for the symbol only")
        // As the shell does it: the open field's rules hide Reload first.
        pill.willOpen()
        pill.setReload(.hidden)
        pill.setEditing(true)
        pill.frame.size.width = 380
        pill.setMorphScale(x: 0.6, y: 1, restWidth: 226)
        pill.layoutIfNeeded()
        #expect(pill.hostLabelView.attributedText?.string == resting, "the opening")
        pill.setMorphScale(x: 1, y: 1, restWidth: nil)
        pill.setEditing(false)
        pill.setNeedsLayout()
        pill.layoutIfNeeded()
        #expect(pill.hostLabelView.attributedText?.string.contains("Not Secure") == true, "at rest a wide pill has room for the words")
    }

    /// Reload goes with the name beside it, and takes no tap on its way out.
    @Test func reloadLeavesWithTheName() throws {
        func find(_ view: UIView) -> UIView? {
            view.accessibilityIdentifier == "pill.reload" ? view : view.subviews.lazy.compactMap(find).first
        }
        let (pill, _) = pill(width: 600)
        let reload = try #require(find(pill))
        #expect(reload.alpha == 1)
        pill.willOpen()
        pill.setReload(.hidden)
        pill.setEditing(true)
        pill.setFocusProgress(0)
        #expect(reload.alpha == 1 && !reload.isUserInteractionEnabled)
        pill.setFocusProgress(0.1)
        #expect(reload.alpha == pill.hostLabelView.alpha && reload.alpha < 1)
        pill.setFocusProgress(1)
        #expect(reload.alpha == 0)
        pill.setReload(.reload)
        pill.setEditing(false)
        #expect(reload.alpha == 1 && reload.isUserInteractionEnabled)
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
