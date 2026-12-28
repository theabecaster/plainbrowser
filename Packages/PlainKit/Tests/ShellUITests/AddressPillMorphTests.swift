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

    /// A pill on its way from the open field (560 pt) to its rest (224 pt). `during` runs about half-way,
    /// on a pill in a window, so UIKit's animation is a real one.
    private func closing(
        _ url: String? = nil, isPrivate: Bool = false, to rest: CGSize = rest, during: (AddressPill) async throws -> Void
    ) async throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 640, height: 200))
        window.isHidden = false
        defer { window.isHidden = true }
        let pill = AddressPill(frame: CGRect(x: 20, y: 80, width: 560, height: ChromeGeometry.pillHeight))
        window.addSubview(pill)
        if isPrivate { pill.setPrivate(true) }
        if let url { pill.display(url: URL(string: url)) }
        pill.setReload(.reload)
        pill.setEditing(true)
        pill.layoutIfNeeded()
        pill.setEditing(false)
        pill.playMorph(from: CGSize(width: 1, height: 1), to: rest, restWidth: 224, spring: Self.spring, after: 0)
        CATransaction.flush()
        await narrows(pill, to: 400)
        let seen = try #require(pill.glassView.layer.presentation()?.bounds.width)
        try #require(pill.playsMorph && seen > 224.5 && seen <= 400, "on its way: \(seen)")
        try await during(pill)
    }

    /// Until the closing glass is seen at `width` or less (or its animation is over).
    private func narrows(_ pill: AddressPill, to width: CGFloat) async {
        let limit = ContinuousClock.now + .seconds(30)
        while (pill.glassView.layer.presentation()?.bounds.width ?? 560) > width, pill.playsMorph, ContinuousClock.now < limit {
            await Task.yield()
        }
    }

    /// From and to: nil, the placeholder.
    private nonisolated static let changes: [(from: String?, to: String?, isPrivate: Bool)] = [
        (nil, "https://longwalk.example/", false), ("https://longwalk.example/", nil, false),
        (nil, "https://longwalk.example/", true), ("https://longwalk.example/", nil, true),
        ("https://longwalk.example/", "https://notes.longwalk.example/", false),
    ]
    private static let rest = CGSize(width: 0.4, height: 1)
    /// Slow: half-way after about a second and on its way for three more, so a busy Mac does not miss it.
    private static let spring = UISpringTimingParameters(mass: 1, stiffness: 4, damping: 4, initialVelocity: .zero)

    private func onGlass(_ pill: AddressPill) -> [UIView] { (pill.glassView as? UIVisualEffectView)?.contentView.subviews ?? [] }

    /// Every view on the glass and in it, by where its layers draw it in the pill.
    private func places(_ pill: AddressPill) -> [(name: String, frame: CGRect)] {
        func all(_ view: UIView) -> [UIView] { view is UITextField ? [view] : [view] + view.subviews.flatMap(all) }
        return onGlass(pill).flatMap(all).map {
            ("\(type(of: $0)) \($0.accessibilityIdentifier ?? "")", $0.layer.convert($0.layer.bounds, to: pill.layer))
        }
    }

    /// The words change while the closing field is on its way, and the bar then moves (the side pane
    /// opens), so the close is played again from there. The site's name stood 95 pt right of its place
    /// and 12 pt low, for good (the unfolded Duo, 2026-12-28).
    @Test(arguments: changes)
    func wordsThatChangeDuringTheCloseStandInTheirPlace(from: String?, to: String?, isPrivate: Bool) async throws {
        func end(_ pill: AddressPill) -> [(name: String, frame: CGRect)] {
            pill.setMorphScale(x: 1, y: 1, restWidth: nil)
            pill.frame.size.width = 224
            pill.setNeedsLayout()
            pill.layoutIfNeeded()
            return places(pill)
        }
        var played: [(name: String, frame: CGRect)] = [], still = played
        try await closing(from, isPrivate: isPrivate) { pill in
            pill.display(url: to.flatMap(URL.init(string:)))
            pill.setReload(.stop)
            pill.layoutIfNeeded()
            // Twice: the pane moves the bar at each of its steps.
            for width in [0.7, 0.6] {
                pill.playMorph(from: CGSize(width: width, height: 1), to: Self.rest, restWidth: 224, spring: Self.spring, after: 0)
            }
            pill.endMorph()
            played = end(pill)
        }
        // The same with no close under it.
        let (pill, window) = pill(width: 560)
        window.isHidden = false
        defer { window.isHidden = true }
        if isPrivate { pill.setPrivate(true) }
        pill.display(url: from.flatMap(URL.init(string:)))
        pill.layoutIfNeeded()
        pill.display(url: to.flatMap(URL.init(string:)))
        pill.setReload(.stop)
        still = end(pill)
        #expect(played.count == still.count && !played.isEmpty)
        for (a, b) in zip(played, still) {
            #expect(a.name == b.name)
            let off = [a.frame.minX - b.frame.minX, a.frame.minY - b.frame.minY, a.frame.width - b.frame.width, a.frame.height - b.frame.height]
            #expect(off.allSatisfy { abs($0) < 0.01 }, "\(a.name) at \(a.frame), not \(b.frame)")
        }
    }

    /// A close stopped on its way goes on from where it is seen: neither the glass nor what stands on it
    /// jumps, also with a name that came on the way, and at the second stop as at the first.
    @Test(arguments: [false, true], [1, 0.75])
    func aCloseTurnedAroundGoesOnFromWhereItIs(renamed: Bool, height: CGFloat) async throws {
        let rest = CGSize(width: 0.4, height: height)
        try await closing(renamed ? nil : "https://longwalk.example/", to: rest) { pill in
            if renamed {
                pill.display(url: URL(string: "https://longwalk.example/"))
                pill.layoutIfNeeded()
            }
            let label = pill.hostLabelView, glass = pill.glassView
            let reload = try #require(onGlass(pill).first { $0.accessibilityIdentifier == "pill.reload" })
            for stop in 1...2 {
                // Drawn on its way: until then what is seen of it is not known.
                CATransaction.flush()
                await narrows(pill, to: (glass.layer.presentation()?.bounds.width ?? 560) - 4)
                try #require(pill.playsMorph)
                let shown = try #require(pill.layer.presentation())
                let before = try [glass, label, reload].map { view in
                    let layer = try #require(view.layer.presentation())
                    return layer.convert(layer.bounds, to: shown)
                }
                let share = CGSize(width: before[0].width / 560, height: before[0].height / ChromeGeometry.pillHeight)
                pill.endMorph()
                pill.setMorphScale(x: share.width, y: share.height, restWidth: 224, landing: true)
                let after = [glass, label, reload].map { $0.layer.convert($0.layer.bounds, to: pill.layer) }
                for (name, (a, b)) in zip(["glass", "name", "Reload"], zip(before, after)) {
                    #expect(abs(a.midX - b.midX) < 1 && abs(a.midY - b.midY) < 0.5, "stop \(stop), \(name) seen at \(a), goes on from \(b)")
                    #expect(abs(b.midY - after[0].midY) < 0.5, "\(name) at \(b), the glass at \(after[0])")
                }
                pill.playMorph(from: share, to: rest, restWidth: 224, spring: Self.spring, after: 0)
            }
        }
    }

    /// A close taken back before it began: the glass is as wide as the open field already.
    @Test func aCloseTakenBackAtOnceLeavesTheHostInTheMiddle() throws {
        let (pill, window) = pill(width: 560)
        window.isHidden = false
        defer { window.isHidden = true }
        pill.display(url: URL(string: "https://longwalk.example/"))
        pill.layoutIfNeeded()
        let before = places(pill)
        pill.playMorph(from: CGSize(width: 1, height: 1), to: Self.rest, restWidth: 224, spring: Self.spring, after: 0.5)
        try #require(pill.playsMorph)
        pill.endMorph()
        pill.setMorphScale(x: 1, y: 1, restWidth: nil)
        for (a, b) in zip(places(pill), before) {
            #expect(abs(a.frame.minX - b.frame.minX) < 0.01 && abs(a.frame.minY - b.frame.minY) < 0.01, "\(a), not \(b)")
        }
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
