#if canImport(UIKit)
import BrowserCore
import DesignSystem
@testable import ShellUI
import Testing
import UIKit

/// The search sheet's morph draws the pill's glass at its real size between the open field and the
/// resting pill: nothing is scaled, so its text is never stretched (owner, 2026-12-07) and its ends
/// are round at every step (owner, 2026-12-23: "then it settles and boom it gets rounded").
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
        pill.setMorphScale(x: sx, y: sy, restWidth: 600 * sx)
        pill.layoutIfNeeded()
        let drawn = label.convert(label.bounds, to: window)
        #expect(abs(drawn.width - label.bounds.width) < 0.5, "no horizontal stretch at \(sx)")
        #expect(abs(drawn.height - label.bounds.height) < 0.5, "no vertical stretch at \(sy)")
        let glass = pill.glassView.convert(pill.glassView.bounds, to: window)
        #expect(abs(glass.width - 600 * sx) < 0.5 && abs(glass.minX - pill.frame.minX) < 0.5, "the glass has its size")
        #expect(pill.transform == .identity, "and nothing is scaled")
        #expect(drawn.minX >= glass.minX - 0.5 && drawn.maxX <= glass.maxX + 0.5, "the host stays inside the scaled pill")
        let handle = pill.grabber.convert(pill.grabber.bounds, to: window)
        #expect(abs(handle.midX - glass.midX) < 0.5, "the handle stays in the middle")
        // Where it will rest: centered, or pushed toward the leading end by Reload.
        #expect(drawn.midX <= glass.midX + 0.5, "the host sits where it rests")
    }

    @Test func atRestNothingIsCounterScaled() {
        let (pill, _) = pill(width: 600)
        pill.setMorphScale(x: 0.5, y: 1, restWidth: 300)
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

    /// The last step of a close and the pill at rest are the same drawing, in every layer of the
    /// glass, the border and the ground: whatever differs there is seen as a jump.
    @Test func theLastStepIsThePillAtRest() {
        func looks(_ pill: AddressPill, in window: UIWindow) -> [String] {
            func all(_ layer: CALayer) -> [CALayer] {
                // Not what the glass keeps inside its shape layers: it is as large as it ever was, unseen.
                "\(type(of: layer))".contains("SDFLayer") ? [layer] : [layer] + (layer.sublayers ?? []).flatMap(all)
            }
            func r(_ value: CGFloat) -> Double { (Double(value) * 10).rounded() / 10 + 0 }
            func text(_ layer: CALayer, _ box: CGRect) -> String {
                let frame = layer.convert(box, to: window.layer)
                return "\(type(of: layer)) \(r(frame.minX)) \(r(frame.minY)) \(r(frame.width)) \(r(frame.height))"
            }
            // The field keeps the open one's width and is out of sight.
            let glass = all(pill.glassView.layer).filter { layer in
                !sequence(first: layer, next: \.superlayer).contains { $0 === pill.textField.layer }
            }
            let ground = pill.layer.sublayers?.first { $0.shadowPath != nil }
            return glass.map { text($0, $0.bounds) } + pill.borderLayers.prefix(1).map { text($0, $0.bounds) }
                + [ground.map { text($0, $0.shadowPath?.boundingBoxOfPath ?? .null) } ?? "no ground"]
        }
        let (moving, first) = pill(width: 700)
        moving.setMorphScale(x: 300.0 / 700, y: 1, restWidth: 300, landing: true)
        let (resting, second) = pill(width: 300)
        let a = looks(moving, in: first), b = looks(resting, in: second)
        #expect(a.count == b.count && a.count > 8)
        for (step, rest) in zip(a, b) { #expect(step == rest, "\(step) is not \(rest)") }
    }

    @Test func theMoveScalesNothing() {
        let open = CGRect(x: 0, y: 0, width: 600, height: 44)
        let rest = CGRect(x: 100, y: 0, width: 300, height: 36)
        let scale = SearchSheetGeometry.scale(open: open, rest: rest, progress: 0.25)
        let transform = SearchSheetGeometry.transform(open: open, rest: rest, progress: 0.25)
        #expect(transform.a == 1 && transform.d == 1, "a move only")
        #expect(abs(scale.width - 0.625) < 0.0001)
        #expect(SearchSheetGeometry.scale(open: open, rest: rest, progress: 1) == CGSize(width: 1, height: 1))
    }
}
#endif
