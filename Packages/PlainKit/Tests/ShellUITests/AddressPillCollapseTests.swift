#if canImport(UIKit)
import BrowserCore
import DesignSystem
@testable import ShellUI
import Testing
import UIKit

/// The phone bar's collapse on the pill (docs/decisions.md, "The bar's collapse follows the
/// finger"): Page Appearance fades with Reload and comes back with the bar, however the bar comes
/// back; the host keeps its resting room while the glass widens, and the small pill's host takes
/// over from it without a pop; the widened glass takes taps and is VoiceOver's frame.
@MainActor
struct AddressPillCollapseTests {
    /// The window the pill is in, kept for the test's life (a view does not keep its window).
    private let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 600, height: 200))

    private func pill(width: CGFloat = 226, url: URL? = URL(string: "https://www.apple.com/iphone"), notSecure: Bool = false) -> AddressPill {
        let pill = AddressPill(frame: CGRect(x: 100, y: 80, width: width, height: ChromeGeometry.pillHeight))
        window.addSubview(pill)
        pill.display(url: url, notSecure: notSecure)
        pill.setReload(.reload)
        pill.setPageAppearance(.shown(.dark), isOwn: true, menu: nil, animated: false)
        pill.setNeedsLayout()
        pill.layoutIfNeeded()
        return pill
    }

    private func appearance(_ pill: AddressPill) throws -> UIView {
        try #require(Self.find("pill.pageAppearance", in: pill))
    }

    private static func find(_ identifier: String, in view: UIView) -> UIView? {
        if view.accessibilityIdentifier == identifier { return view }
        for sub in view.subviews { if let found = find(identifier, in: sub) { return found } }
        return nil
    }

    @Test func thePillIsInAWindow() {
        #expect(pill().window === window)
    }

    @Test func pageAppearanceFadesWithTheCollapse() throws {
        let pill = pill()
        let glyph = try appearance(pill)
        #expect(glyph.alpha == 1 && glyph.isUserInteractionEnabled)
        pill.setCollapse(0.2)
        #expect(glyph.alpha > 0 && glyph.alpha < 1 && !glyph.isUserInteractionEnabled)
        // Not whole, so not offered to VoiceOver either: a tap would not reach it.
        #expect(!(pill.accessibilityElements ?? []).contains { ($0 as? UIView) === glyph })
        pill.setCollapse(1)
        #expect(glyph.alpha == 0)
        pill.setCollapse(0)
        #expect(glyph.alpha == 1 && glyph.isUserInteractionEnabled)
        #expect((pill.accessibilityElements ?? []).contains { ($0 as? UIView) === glyph })
    }

    /// A Reduce Motion reveal, or a bar put back without a snap, goes from the pill to rest in
    /// one step: the glyph comes back with it.
    @Test func pageAppearanceComesBackInOneStep() throws {
        let pill = pill()
        let glyph = try appearance(pill)
        pill.setCollapse(1)
        #expect(glyph.alpha == 0)
        pill.setCollapse(0)
        #expect(glyph.alpha == 1 && glyph.isUserInteractionEnabled)
    }

    /// Placed while the bar is collapsed (a page that turned dark under the small pill), it comes
    /// back with the bar too, even in one step, and never takes a tap while it does not show.
    @Test func pageAppearancePlacedWhileCollapsedComesBackWithTheBar() throws {
        let pill = pill()
        pill.setPageAppearance(.hidden, isOwn: false, menu: nil, animated: false)
        pill.isCompact = true
        pill.setCollapse(1)
        pill.setPageAppearance(.shown(.dark), isOwn: true, menu: nil, animated: false)
        let glyph = try appearance(pill)
        #expect(glyph.alpha == 0 && !glyph.isUserInteractionEnabled)
        pill.setCollapse(0)
        pill.isCompact = false
        #expect(glyph.alpha == 1 && glyph.isUserInteractionEnabled)
        // Taken away, it takes no tap on its way out.
        pill.setPageAppearance(.hidden, isOwn: false, menu: nil, animated: false)
        #expect(!glyph.isUserInteractionEnabled)
    }

    /// While the glass widens the host keeps the width it rests at (no text fit per frame), and
    /// the glass widens by its frame alone: the pill's glyphs and host are not laid out for it.
    @Test func theHostKeepsItsRoomWhileTheGlassWidens() throws {
        let pill = pill(url: URL(string: "https://www.a-registrable-domain-too-long-for-the-resting-pill.com/page"))
        pill.setCollapse(0.7)
        pill.layoutIfNeeded()
        let rest = pill.hostLabelView.bounds.width
        let text = pill.hostLabelView.attributedText
        // The host's room is held from the collapse's first step.
        pill.setCollapseOutset(1)
        pill.layoutIfNeeded()
        let passes = pill.contentLayoutPasses
        for outset in stride(from: CGFloat(2), through: 60, by: 2) {
            pill.setCollapseOutset(outset, widening: outset / 60, wideWidth: 226 + 120)
            pill.layoutIfNeeded()
            // The glyphs' room and the host's fit are not worked out again for the glass.
            #expect(pill.contentLayoutPasses == passes, "outset \(outset)")
            #expect(abs(pill.hostLabelView.bounds.width - rest) < 0.5, "outset \(outset)")
            #expect(pill.hostLabelView.attributedText === text, "outset \(outset)")
            #expect(abs(pill.glassView.frame.width - (226 + 2 * outset)) < 0.01)
        }
        pill.setCollapseOutset(0)
        pill.layoutIfNeeded()
        #expect(abs(pill.hostLabelView.bounds.width - rest) < 0.5)
        #expect(abs(pill.glassView.frame.width - 226) < 0.01)
    }

    /// The small pill shows a host the resting pill cut or drew smaller, whole: the two drawings
    /// cross over the widening, their ends together, never one swapped for the other in a frame.
    @Test func theSmallPillsHostCrossesOverFromTheRestingOne() throws {
        let pill = pill(url: URL(string: "https://www.a-registrable-domain-too-long-for-the-resting-pill.com/page"))
        #expect(pill.restingHostFades || pill.restingHostScale < 1)
        pill.setCollapse(0.5)
        pill.setCollapseOutset(1, widening: 0.001, wideWidth: 560)
        let wide = try #require(pill.wideHostView)
        let host = pill.hostLabelView
        // Each drawing as shown: mid-crossover a copy of each lead stands in for its label.
        func restAlpha() -> CGFloat { pill.restingHostDrawingView.alpha }
        func wideAlpha() -> CGFloat { pill.smallHostDrawingView?.alpha ?? 0 }
        // Its first frame is the resting drawing: the small pill's barely there, at its end.
        #expect(restAlpha() == 1 && wideAlpha() < 0.01)
        let restEnd = host.frame.maxX
        #expect(abs(wide.frame.maxX - restEnd) < 1)
        var lastHost = restAlpha(), lastWide = wideAlpha()
        for step in 1...10 {
            let e = CGFloat(step) / 10
            pill.setCollapseOutset(CGFloat(step) * 16, widening: e, wideWidth: 560)
            // One drawing always whole, the resting one only leaving, the small pill's only coming.
            #expect(restAlpha() <= lastHost && wideAlpha() >= lastWide && max(restAlpha(), wideAlpha()) == 1, "at \(e)")
            // The two ends together and the letters the same size all along, so the host's own
            // letters lie on each other; never past the glass's end.
            let content = pill.glassContentWidthForTest
            let lead = Spacing.l
            func drawnEnd(_ label: UILabel) -> CGFloat {
                label.frame.maxX - label.transform.a * ((label as? HostLabel)?.drawnTrailingInset ?? 0)
            }
            #expect(abs(drawnEnd(host) - drawnEnd(wide)) < 0.5, "at \(e)")
            #expect(abs(host.transform.a * pill.restingHostScale - wide.transform.a * ((wide as? HostLabel)?.fit?.scale ?? 1)) < 0.001, "at \(e)")
            #expect(wide.frame.maxX <= content - lead + 0.5, "at \(e)")
            lastHost = restAlpha()
            lastWide = wideAlpha()
        }
        #expect(restAlpha() == 0 && host.alpha == 0 && wide.alpha == 1 && wide.transform.a == 1 && wide.transform.d == 1)
        // Centred in the small pill, as the resting host is in the resting pill.
        #expect(abs(wide.frame.midX - pill.glassContentWidthForTest / 2) < 0.5)
        // Its host whole: drawn at its size, nothing faded.
        let fit = (wide as? HostLabel)?.fit
        #expect(fit == nil || (!fit!.fades && fit!.scale == 1))
        // Back: the resting drawing alone again.
        pill.setCollapseOutset(0)
        #expect(pill.wideHostView == nil && host.alpha == 1 && host.transform == .identity)
    }

    /// "Not Secure —" in words where the small pill has room for them, in from the resting
    /// pill's symbol over the widening.
    @Test func theWarningsWordsComeBackInTheSmallPill() throws {
        let pill = pill(url: URL(string: "http://example-site.com/"), notSecure: true)
        let resting = try #require(pill.hostLabelView.attributedText?.string)
        #expect(!resting.contains("Not Secure"))
        pill.setCollapse(1)
        pill.setCollapseOutset(100, widening: 1, wideWidth: 500)
        let wide = try #require(pill.wideHostView)
        #expect(wide.attributedText?.string.contains("Not Secure") == true)
        #expect(pill.hostLabelView.alpha == 0 && wide.alpha == 1)
    }

    /// The small pill's drawing is never cut at the glass's start while the glass is still
    /// narrower than it ("ot Secure"): clear while its start is outside the glass, coming in as
    /// the glass reaches it, and the resting drawing stays meanwhile.
    @Test func theWarningsWordsAreNeverCutAtTheGlasssStart() throws {
        let pill = pill(url: URL(string: "http://a-fairly-long-example-site.com/"), notSecure: true)
        pill.setCollapse(1)
        var outside = 0, inside = 0
        for step in 1...40 {
            let e = CGFloat(step) / 40
            pill.setCollapseOutset(CGFloat(step) * 4, widening: e, wideWidth: 560)
            let wide = try #require(pill.wideHostView)
            let start = wide.frame.minX
            if start < -0.01 {
                outside += 1
                #expect(wide.alpha == 0, "at \(e): its start \(start) is outside the glass")
                #expect(pill.restingHostDrawingView.alpha == 1, "at \(e)")
            } else if start >= 3 * Spacing.l {
                inside += 1
                #expect(pill.smallHostDrawingView?.alpha == min(1, 2 * e), "at \(e)")
            }
        }
        // The sweep saw both: a drawing wider than the glass early, held by it later.
        try #require(outside > 0 && inside > 0, "outside \(outside), inside \(inside)")
    }

    /// A host that the resting pill already shows whole needs no second drawing: nothing moves
    /// in it while the glass widens.
    @Test func aHostWholeAtRestIsLeftAlone() {
        let pill = pill(url: URL(string: "https://apple.com/"))
        pill.setCollapse(1)
        pill.setCollapseOutset(100, widening: 1, wideWidth: 500)
        #expect(pill.wideHostView == nil)
        #expect(pill.hostLabelView.alpha == 1 && pill.hostLabelView.transform == .identity)
    }

    /// A search's words cut where the pill rests show whole in the small pill (a plain label has
    /// no fit: whole is its text inside its width).
    @Test func aLongSearchShowsWholeInTheSmallPill() throws {
        let pill = pill(url: nil)
        pill.searchQuery = { _ in "how long does it take to walk from one end of the bridge to the other" }
        pill.display(url: URL(string: "https://www.google.com/search?q=x"))
        pill.setNeedsLayout()
        pill.layoutIfNeeded()
        try #require(!pill.restingHostFits, "the resting pill cuts the words")
        pill.setCollapse(1)
        // The row as wide as the glass is drawn: the pill's 226 pt and 240 pt each side.
        pill.setCollapseOutset(240, widening: 1, wideWidth: 706)
        let wide = try #require(pill.wideHostView)
        #expect(wide.alpha == 1 && pill.hostLabelView.alpha == 0)
        // Whole: its words inside its label, and the label inside the glass.
        #expect(ceil(wide.intrinsicContentSize.width) <= ceil(wide.bounds.width) + 0.5)
        #expect(wide.frame.minX >= -0.5 && wide.frame.maxX <= pill.glassContentWidthForTest + 0.5)
    }

    /// A new page under a collapsed bar, the bar held still (no scroll, no new size): the small
    /// pill's drawing follows the new host on the pill's next layout, nothing else asked.
    @Test func aNewPageUnderTheSmallPillChangesItsHost() throws {
        let pill = pill(url: URL(string: "http://localhost/"), notSecure: true)
        pill.setCollapse(1)
        pill.setCollapseOutset(240, widening: 1, wideWidth: 706)
        let wide = try #require(pill.wideHostView)
        #expect(wide.text?.contains("Not Secure") == true)
        pill.display(url: URL(string: "http://example.org/"), notSecure: true)
        pill.layoutIfNeeded()
        let next = try #require(pill.wideHostView)
        #expect(next.text?.contains("example.org") == true && next.alpha == 1)
        #expect(pill.hostLabelView.alpha == 0)
        // A page whose host the resting pill already draws whole: the resting drawing alone.
        pill.display(url: URL(string: "https://a.org/"))
        pill.layoutIfNeeded()
        #expect(pill.wideHostView == nil && pill.hostLabelView.alpha == 1)
    }

    /// The glass's content as its layers draw it (each label's own drawing, placed, scaled and
    /// faded as on screen): a test host's window shows nothing, so the layers are rendered. Every
    /// host label draws at the render's scale (its own drawing, not only the output resampled).
    @MainActor
    private struct Renderer {
        let content: UIView
        /// Light letters (a private pill's, drawn for its dark glass): rendered on black and the
        /// render inverted, so they read as dark letters on white, as every check reads a render.
        var lightLetters = false
        enum Mode {
            case asShown
            /// One label alone, drawn whole and opaque.
            case only(HostLabel)
            /// As shown, with this label drawn whole and opaque on top too (a drawing twice).
            case alsoWhole(HostLabel)
            /// As shown, with these labels moved together by `x` and `y` points (out of place).
            case moved([HostLabel], x: CGFloat, y: CGFloat)
            /// One label alone, opaque, its line from character `from` on drawn plain (its host
            /// neither cut nor faded), centred at `center` and transformed so.
            case placed(HostLabel, center: CGPoint, transform: CGAffineTransform, from: Int)
        }

        func render(_ mode: Mode = .asShown, scale: CGFloat = 3) -> UIImage {
            // As a frame's commit does: the layout a change asked for, before the layers draw (a
            // glass that narrowed lays its content out again only then).
            content.window?.layoutIfNeeded()
            let labels = content.subviews.compactMap { $0 as? HostLabel }
            let saved = labels.map { ($0.isHidden, $0.alpha, $0.part, $0.contentScaleFactor, $0.transform, $0.headFade, $0.center, $0.plainLineForTest) }
            func alone(_ only: HostLabel) {
                for label in labels { label.isHidden = label !== only }
                only.alpha = 1
                only.part = .whole
                only.headFade = nil
            }
            switch mode {
            case .asShown: break
            case .only(let only):
                alone(only)
            case .alsoWhole(let label):
                label.isHidden = false
                label.alpha = 1
                label.part = .whole
                label.headFade = nil
            case .moved(let moved, let x, let y):
                for label in moved { label.transform = label.transform.concatenating(CGAffineTransform(translationX: x, y: y)) }
            case .placed(let label, let center, let transform, let from):
                alone(label)
                label.part = .from(from)
                label.plainLineForTest = true
                label.center = center
                label.transform = transform
            }
            for label in labels where label.contentScaleFactor != scale {
                label.contentScaleFactor = scale
                label.setNeedsDisplay()
            }
            Self.display(labels)
            let format = UIGraphicsImageRendererFormat()
            format.scale = scale
            let image = UIGraphicsImageRenderer(bounds: content.bounds, format: format).image { context in
                (lightLetters ? UIColor.black : UIColor.white).setFill()
                context.fill(content.bounds)
                content.layer.render(in: context.cgContext)
                if lightLetters {
                    // (`fill(_:)` alone copies, whatever the context's blend mode.)
                    UIColor.white.setFill()
                    context.fill(content.bounds, blendMode: .difference)
                }
            }
            for (label, state) in zip(labels, saved) {
                (label.isHidden, label.alpha, label.part, label.transform, label.headFade, label.center, label.plainLineForTest) =
                    (state.0, state.1, state.2, state.4, state.5, state.6, state.7)
                if label.contentScaleFactor != state.3 {
                    label.contentScaleFactor = state.3
                    label.setNeedsDisplay()
                }
            }
            Self.display(labels)
            return image
        }

        /// Each label's drawing and then what it holds (a faded head's unwinding), as a frame's
        /// display pass does.
        static func display(_ labels: [HostLabel]) {
            for label in labels {
                label.layer.displayIfNeeded()
                for view in label.subviews { view.layer.displayIfNeeded() }
            }
        }
    }

    /// Mid-crossover, over the host the two drawings share (from past both leads to the glass's
    /// end): how far the frame is from what it must be, worked out here independently of how
    /// the pill splits and places its drawings: the small pill's drawing alone, placed as the
    /// spec has it at `widening` (from the labels as laid out, untransformed: the ends together
    /// from the resting end to the small pill's centred in the glass, never past the glass's end
    /// less the host's inset, the baselines from the resting one's to the small pill's, the
    /// letters from the resting size to the small pill's), with the resting drawing's faded head
    /// on it as far as the crossover has unwound it. A host drawn twice anywhere (heavier), a
    /// letter cut, missing or out of place, or a fade that does not unwind, each differs by far
    /// more than rounding.
    /// At either rest of the widening (no crossover running: none yet, or all of it) one label
    /// alone shows, whole, the resting one or the small pill's, and the frame is that label alone,
    /// pixel for pixel: a resting bar is the plain label by construction. Nil where it holds;
    /// where a crossover runs, whether the shared drawing shows.
    @MainActor
    private static func restMiss(_ pill: AddressPill, _ renderer: Renderer, _ frame: UIImage, scale: CGFloat = 3) -> String? {
        guard let crossover = pill.hostCrossoverForTest else { return "no small pill's drawing" }
        guard crossover <= 0 || crossover >= 1 else {
            return pill.wideHostTailView == nil ? "crossover \(crossover): the shared host is not drawn once" : nil
        }
        guard let alone = (crossover >= 1 ? pill.wideHostView : pill.hostLabelView) as? HostLabel else { return "no label to rest on" }
        let shown = pill.shownHostLabelsForTest
        if shown.count != 1 || shown.first !== alone {
            return "crossover \(crossover): shows \(shown.count) labels, not the \(crossover >= 1 ? "small pill's" : "resting") one alone"
        }
        let miss = inkDifference(frame, renderer.render(.only(alone), scale: scale), in: renderer.content.bounds, most: true)
        return miss <= same ? nil : "crossover \(crossover): \(miss) from the \(crossover >= 1 ? "small pill's" : "resting") label alone"
    }

    /// The same frame with the head drawn as one layer (`HostLabel.oneLayerMixForTest`): its miss
    /// beside the check's tells how much of a miss the two unwinding drawings' resampling makes.
    @MainActor
    private static func oneLayerSplit(
        _ pill: AddressPill, _ renderer: Renderer, _ check: HostCheck, widening e: CGFloat, wideWidth: CGFloat = 560, scale: CGFloat
    ) -> String {
        guard let tail = pill.wideHostTailView as? HostLabel, tail.headFade != nil else { return "" }
        tail.oneLayerMixForTest = tail.headUnwound
        defer { tail.oneLayerMixForTest = nil }
        let frame = renderer.render(scale: scale)
        guard let one = HostCheck(pill: pill, renderer: renderer, frame: frame, widening: e, wideWidth: wideWidth, scale: scale) else {
            return "; one layer: not shared"
        }
        return String(format: "; one layer: most %.4f at %.2f (unwound %.3f)", one.most, one.mostAt, tail.headUnwound)
    }

    @MainActor
    private struct HostCheck {
        /// Where the shared host starts in the glass's content, and the first shared character.
        let start: CGFloat
        let index: Int
        /// The most any pixel differs from the reference, and where.
        let most: Double
        let mostAt: CGFloat
        /// The reference's ink there (a drawing the render left out would compare as equal).
        let ink: Double
        /// How far the crossover has gone, as the spec has it, and as the pill reports it.
        let crossover: CGFloat
        let reported: CGFloat
        /// What it compared: the reference (the small pill's drawing placed plain) and the
        /// opacity the spec wants at each pixel column, recorded where a check fails.
        let reference: UIImage
        let alphas: [Double]

        /// Rounding: each layer's 8-bit drawing and its resampling, with the fade applied before
        /// the resampling on screen and after it here (a sixtieth of the fade a pixel at 3x).
        static let tolerance = 8.0 / 255

        init?(
            pill: AddressPill, renderer: Renderer, frame: UIImage, widening e: CGFloat, wideWidth: CGFloat = 560, scale: CGFloat = 3,
            crossoverError: CGFloat = 0
        ) {
            guard let wide = pill.wideHostView as? HostLabel, let tail = pill.wideHostTailView as? HostLabel,
                  let stand = pill.restingHostDrawingView as? HostLabel, stand !== pill.hostLabelView,
                  let host = pill.hostLabelView as? HostLabel, let crossover = pill.hostCrossoverForTest,
                  case .from(let index) = tail.part, case .before(let restIndex) = stand.part,
                  let wideCaret = tail.caretX(index), let restCaret = host.caretX(restIndex) else { return nil }
            let content = renderer.content
            func x(_ label: UIView, _ x: CGFloat) -> CGFloat { label.convert(CGPoint(x: x, y: 0), to: content).x }
            // Past the small pill's lead (cut at its own fade where its head fades) and the
            // resting one's (cut where its host's head fades).
            var start = index == 0 ? 0 : x(tail, wideCaret)
            if index > 0, let fit = wide.drawing, fit.fades { start = max(start, x(tail, fit.leadWidth)) }
            if restIndex > 0 { start = max(start, x(host, restCaret)) }
            if restIndex > 0, let fit = host.drawing, fit.fades { start = max(start, x(host, fit.leadWidth)) }
            self.start = start
            self.index = index
            // Where the spec places the two drawings at `e`, from the labels as laid out.
            let restScale = host.fit?.scale ?? 1, wideScale = wide.fit?.scale ?? 1
            let size = restScale + (wideScale - restScale) * e
            let glass = content.bounds.width
            let wideCenter = CGPoint(x: glass / 2, y: host.center.y)
            let restHalf = host.bounds.width / 2 - host.drawnTrailingInset, wideHalf = wide.bounds.width / 2 - wide.drawnTrailingInset
            let restEnd = host.center.x + restHalf, wideEnd = wideCenter.x + wideHalf
            let end = min(restEnd + (wideEnd - restEnd) * e, glass - pill.hostInsetForTest)
            let restBase = host.center.y + host.drawnBaselineOffset, wideBase = wideCenter.y + wide.drawnBaselineOffset
            let base = restBase + (wideBase - restBase) * e
            func placement(center: CGPoint, half: CGFloat, baseline: CGFloat, scale: CGFloat) -> CGAffineTransform {
                CGAffineTransform(translationX: end - (center.x + scale * half), y: base - (center.y + scale * baseline))
                    .scaledBy(x: scale, y: scale)
            }
            let widePlaced = placement(center: wideCenter, half: wideHalf, baseline: wide.drawnBaselineOffset, scale: size / wideScale)
            let restPlaced = placement(center: host.center, half: restHalf, baseline: host.drawnBaselineOffset, scale: size / restScale)
            let reference = renderer.render(.placed(wide, center: wideCenter, transform: widePlaced, from: index), scale: scale)
            // The crossover as the spec has it: none while the small pill's drawing starts outside
            // the glass, all once it starts three insets inside (or where it will start in the
            // whole row, if that is nearer), and never ahead of the widening.
            let inset = pill.hostInsetForTest
            let wideStart = end - size / wideScale * (wideHalf + wide.bounds.width / 2)
            let finalStart = min(wideWidth / 2 + wideHalf, wideWidth - inset) - (wideHalf + wide.bounds.width / 2)
            let ramp = max(1, min(finalStart, 3 * inset))
            let expected = e >= 1 ? 1 : min(e, min(max(wideStart / ramp, 0), 1))
            (self.crossover, self.reported) = (expected, crossover)
            let shownCrossover = min(max(expected + crossoverError, 0), 1)
            // The fades as the spec has them, each clear where its drawing's host is cut and whole
            // a fade's width on, in its own label's points (placed as above), 1 where it draws the
            // host whole: the frame goes from the resting fade to the small pill's own,
            // `crossover` of the way, over the shared line drawn plain (the reference), never the
            // two multiplied, either way round.
            let fadeWidth = CGFloat(FixedChoices.pillHostFadeWidth)
            func fade(_ label: HostLabel, center: CGPoint, placed: CGAffineTransform, at contentX: CGFloat) -> CGFloat {
                guard let fit = label.drawing, fit.fades else { return 1 }
                let x = (contentX - center.x - placed.tx) / placed.a + label.bounds.width / 2
                return min(max((x - fit.leadWidth) / fadeWidth, 0), 1)
            }
            func alpha(at contentX: CGFloat) -> Double {
                let resting = fade(host, center: host.center, placed: restPlaced, at: contentX)
                let own = fade(wide, center: wideCenter, placed: widePlaced, at: contentX)
                return Double(resting + (own - resting) * shownCrossover)
            }
            let a = AddressPillCollapseTests.gray(frame), b = AddressPillCollapseTests.gray(reference)
            let w = frame.cgImage!.width, h = frame.cgImage!.height
            self.reference = reference
            self.alphas = (0..<w).map { alpha(at: (CGFloat($0) + 0.5) / scale) }
            var most = 0.0, mostAt = start, ink = 0.0
            for px in max(0, Int((start * scale).rounded(.up)))..<w {
                let contentX = (CGFloat(px) + 0.5) / scale
                let shown = alpha(at: contentX)
                for py in 0..<h {
                    let wanted = (1 - Double(b[py * w + px]) / 255) * shown
                    let got = 1 - Double(a[py * w + px]) / 255
                    ink = max(ink, wanted)
                    if abs(got - wanted) > most { (most, mostAt) = (abs(got - wanted), contentX) }
                }
            }
            (self.most, self.mostAt, self.ink) = (most, mostAt, ink)
        }

        /// Mid-crossover (the spec's crossover strictly between 0 and 1) a frame may miss the spec
        /// by `residual`: each test's worst miss in run 16 (e6e38eefd, 2x and 3x) plus a margin, per
        /// the lead's ruling of 2026-12-11 (a residual below perception is bounded, not chased, and
        /// the strips beside dev's go to the lead to judge by eye). The miss is a column's ink near
        /// the end of the fade, for the frames of the crossover only. At either rest the tolerance
        /// holds unchanged, and the structural rests (one label alone) are checked apart.
        func holds(residual: Double) -> Bool {
            let bound = crossover > 0 && crossover < 1 ? max(residual, Self.tolerance) : Self.tolerance
            return most <= bound && ink > 0.3 && abs(crossover - reported) < 0.000_1
        }

        /// A failing check's frame, reference and wanted opacities, to read the miss from.
        func record(_ frame: UIImage, named name: String) {
            guard let framePNG = frame.pngData(), let referencePNG = reference.pngData() else { return }
            Attachment.record(framePNG, named: "\(name)-frame.png")
            Attachment.record(referencePNG, named: "\(name)-reference.png")
            Attachment.record("start \(start) scale \(frame.scale)\n" + alphas.map { String(format: "%.4f", $0) }.joined(separator: " "),
                              named: "\(name)-alphas.txt")
        }
        var description: String {
            "shared from \(index) at \(start): most \(most) at \(mostAt), ink \(ink), crossover \(reported) (spec \(crossover))"
        }
    }

    /// Whenever no crossover runs (the widening not started, the crossover not yet begun, or all
    /// of it done: the collapsed bar at rest), one label alone shows, whole, and the frame is that
    /// label's own pixels: the resting one, or the small pill's. The shared drawing and the leads
    /// that stand in for the labels show only mid-crossover, so a resting bar cannot differ from
    /// the plain label. Each rest is seen, on a 3x and a 2x screen.
    @Test(arguments: [
        ("https://www.registrable-domain-a-bit-long.com/page", false, 226),
        ("http://registrable-domain-a-bit-long.com/", true, 226),
        ("http://localhost/", true, 190),
        ("https://www.a-registrable-domain-too-long-for-the-resting-pill.com/page", false, 226),
    ] as [(String, Bool, CGFloat)])
    func eachRestShowsOneLabelAlone(url: String, notSecure: Bool, width: CGFloat) throws {
        let pill = pill(width: width, url: URL(string: url), notSecure: notSecure)
        pill.setCollapse(0.5)
        let host = try #require(pill.hostLabelView as? HostLabel)
        let renderer = Renderer(content: try #require(host.superview))
        for scale: CGFloat in [3, 2] {
            // Before the widening (none at all): the resting label alone.
            pill.setCollapseOutset(1, widening: 0, wideWidth: 560)
            #expect(pill.shownHostLabelsForTest.map(ObjectIdentifier.init) == [ObjectIdentifier(host)], "before the widening")
            let all = renderer.content.bounds
            #expect(Self.inkDifference(renderer.render(scale: scale), renderer.render(.only(host), scale: scale), in: all, most: true) <= Self.same,
                    "before the widening, at \(scale)x")
            // A crossover that starts with the widening has no rest before it but this one.
            var restsSeen: Set<Bool> = [], failing: [String] = []
            for e in stride(from: CGFloat(0.01), through: 1, by: 0.01) {
                pill.setCollapseOutset(1 + e * 160, widening: e, wideWidth: 560)
                let crossover = try #require(pill.hostCrossoverForTest)
                guard crossover <= 0 || crossover >= 1 else { continue }
                restsSeen.insert(crossover >= 1)
                if let miss = Self.restMiss(pill, renderer, renderer.render(scale: scale), scale: scale) { failing.append("e \(e): \(miss)") }
            }
            #expect(restsSeen.contains(true), "the collapsed bar's rest seen at \(scale)x")
            #expect(failing.isEmpty, "at \(scale)x: \(failing)")
        }
        #expect(pill.hostSharedForTest, "the two drawings share a part")
        pill.setCollapseOutset(0)
        #expect(pill.shownHostLabelsForTest.map(ObjectIdentifier.init) == [ObjectIdentifier(host)], "after the widening")
    }

    /// Where a drawn fade lies, measured in the label's own points (rendered untransformed, so no
    /// placement or resampling enters): the resting label's own fade, from its cut, against its
    /// line drawn plain; and mid-crossover the shared drawing's resting fade (its head turned
    /// all the way to the resting look) against the small pill's line, which it draws alike past
    /// its lead. Each must lie where it is asked for (`fit.leadWidth`, `headFade.rest`), within a
    /// twentieth of a point. Records the offset and the fit for each.
    @Test(arguments: [
        ("https://www.registrable-domain-a-bit-long.com/page", false, 226),
        ("http://registrable-domain-a-bit-long.com/", true, 226),
        ("https://www.a-registrable-domain-too-long-for-the-resting-pill.com/page", false, 226),
    ] as [(String, Bool, CGFloat)])
    func aFadeLiesWhereItIsAsked(url: String, notSecure: Bool, width: CGFloat) throws {
        let pill = pill(width: width, url: URL(string: url), notSecure: notSecure)
        pill.setCollapse(0.5)
        let host = try #require(pill.hostLabelView as? HostLabel)
        let fadeWidth = CGFloat(FixedChoices.pillHostFadeWidth)
        func image(_ label: HostLabel, scale: CGFloat) -> UIImage {
            let format = UIGraphicsImageRendererFormat()
            format.scale = scale
            return UIGraphicsImageRenderer(bounds: label.bounds, format: format).image { context in
                UIColor.white.setFill()
                context.fill(label.bounds)
                label.layer.render(in: context.cgContext)
            }
        }
        func prepare(_ labels: [HostLabel], scale: CGFloat) {
            for label in labels where label.contentScaleFactor != scale {
                label.contentScaleFactor = scale
                label.setNeedsDisplay()
            }
            Renderer.display(labels)
        }
        /// The fade drawn (`faded`'s ink over `plain`'s, column by column where `plain` has ink)
        /// against a ramp from `start` to `end`: the shift of the ramp that fits it best, and the
        /// fit's largest miss there. Only past `from` (where a drawing that starts at a character
        /// starts drawing).
        func offset(_ faded: UIImage, _ plain: UIImage, start: CGFloat, end: CGFloat, from: CGFloat = 0, scale: CGFloat) -> (shift: CGFloat, most: Double, columns: Int) {
            let a = Self.gray(faded), b = Self.gray(plain)
            let w = faded.cgImage!.width, h = faded.cgImage!.height
            var samples: [(x: CGFloat, ratio: Double)] = []
            for px in 0..<w {
                var inkA = 0.0, inkB = 0.0
                for py in 0..<h {
                    inkA += 1 - Double(a[py * w + px]) / 255
                    inkB += 1 - Double(b[py * w + px]) / 255
                }
                guard inkB > 1 else { continue }
                let x = (CGFloat(px) + 0.5) / scale
                let f = (x - start) / (end - start)
                if f > 0.05, f < 0.95, x > from + 0.5 { samples.append((x, inkA / inkB)) }
            }
            var best = (shift: CGFloat(0), error: Double.infinity, most: 0.0)
            for step in -100...100 {
                let d = CGFloat(step) / 100
                var error = 0.0, most = 0.0
                for s in samples {
                    let miss = abs(s.ratio - Double(min(max((s.x - d - start) / (end - start), 0), 1)))
                    error += miss * miss
                    most = max(most, miss)
                }
                if error < best.error { best = (d, error, most) }
            }
            return (best.shift, best.most, samples.count)
        }
        var notes: [String] = []
        // Where a fade may lie off what was asked, by this measure: at 3x within 0.05 pt. At 2x
        // the measure reads both fades (the own and the shared) 0.65 to 0.84 pt early in run 16
        // (e6e38eefd), with a pure Core Graphics gradient in the same context within 0.015 pt
        // (`FadeGradientTests`) and the on-glass places equal (below): the text's 2x
        // rasterization under the ink ratio, under a pixel and a half on an 18 pt fade (at most
        // 5% of its opacity at a column). Bounded at 1 pt per the lead's ruling of 2026-12-11;
        // the strips beside dev's go to the lead.
        func allowed(_ scale: CGFloat) -> CGFloat { scale < 3 ? 1 : 0.05 }
        for scale: CGFloat in [3, 2] {
            // The resting label's own fade, before the widening.
            pill.setCollapseOutset(1, widening: 0, wideWidth: 560)
            if let fit = host.drawing, fit.fades {
                prepare([host], scale: scale)
                let faded = image(host, scale: scale)
                host.plainLineForTest = true
                prepare([host], scale: scale)
                let plain = image(host, scale: scale)
                host.plainLineForTest = false
                prepare([host], scale: scale)
                let own = offset(faded, plain, start: fit.leadWidth, end: fit.leadWidth + fadeWidth, scale: scale)
                notes.append(String(format: "%.0fx own fade: shift %+.3f pt, most %.4f over %d columns", scale, own.shift, own.most, own.columns))
                #expect(abs(own.shift) <= allowed(scale), "the resting fade lies \(own.shift) pt off at \(scale)x")
            }
            // The shared drawing's resting fade, mid-crossover.
            var e: CGFloat = 0.3
            while e < 1 {
                pill.setCollapseOutset(1 + e * 160, widening: e, wideWidth: 560)
                if let crossover = pill.hostCrossoverForTest, crossover > 0.2, crossover < 0.8, pill.wideHostTailView != nil { break }
                e += 0.05
            }
            guard let tail = pill.wideHostTailView as? HostLabel, let wide = pill.wideHostView as? HostLabel,
                  let rest = tail.headFade?.rest else { continue }
            let (alpha, unwound) = (wide.alpha, tail.headUnwound)
            wide.alpha = 1
            tail.headUnwound = 0
            prepare([tail, wide], scale: scale)
            var from: CGFloat = 0
            if case .from(let index) = tail.part, let caret = tail.caretX(index) { from = caret }
            let shared = offset(image(tail, scale: scale), image(wide, scale: scale), start: rest.start, end: rest.end, from: from, scale: scale)
            (wide.alpha, tail.headUnwound) = (alpha, unwound)
            notes.append(String(format: "%.0fx shared drawing's resting fade at e %.2f: asked %.3f to %.3f, shift %+.3f pt, most %.4f over %d columns",
                                scale, e, rest.start, rest.end, shared.shift, shared.most, shared.columns))
            #expect(abs(shared.shift) <= allowed(scale), "the shared drawing's resting fade lies \(shared.shift) pt off at \(scale)x")
        }
        // On screen, mid-crossover: the shared drawing's resting fade lies where the resting
        // drawing, as the bar places it that frame, fades (its cut and a fade's width on), both
        // carried through each label's own transform to the glass. Geometry only, every 0.05.
        if let fit = host.drawing, fit.fades {
            var misses: [String] = []
            for step in 1..<20 {
                let e = CGFloat(step) / 20
                pill.setCollapseOutset(1 + e * 160, widening: e, wideWidth: 560)
                guard let crossover = pill.hostCrossoverForTest, crossover > 0, crossover < 1,
                      let tail = pill.wideHostTailView as? HostLabel, let rest = tail.headFade?.rest else { continue }
                let stand = pill.restingHostDrawingView
                guard stand !== host, let content = host.superview else { continue }
                func onGlass(_ view: UIView, _ x: CGFloat) -> CGFloat { view.convert(CGPoint(x: x, y: 0), to: content).x }
                let lead = (stand as? HostLabel)?.drawing?.leadWidth ?? fit.leadWidth
                let start = (onGlass(tail, rest.start), onGlass(stand, lead))
                let end = (onGlass(tail, rest.end), onGlass(stand, lead + fadeWidth))
                let line = String(format: "e %.2f crossover %.3f: fade starts %.3f (shared) %.3f (resting), ends %.3f %.3f; scales %.4f %.4f",
                                  e, crossover, start.0, start.1, end.0, end.1, tail.transform.a, stand.transform.a)
                notes.append(line)
                if abs(start.0 - start.1) > 0.02 || abs(end.0 - end.1) > 0.02 { misses.append(line) }
            }
            #expect(misses.isEmpty, "the shared drawing's resting fade off the resting drawing's on screen: \(misses)")
        }
        Attachment.record(notes.joined(separator: "\n"), named: "fade-offsets-\(notSecure ? "warning" : url.count > 60 ? "faded" : "long").txt")
    }

    /// A host too long for the resting pill, mid-crossover (a long host, and one behind the
    /// warning's symbol that turns into its words): the resting drawing (smaller) and the small
    /// pill's (whole, scaled to the same size) lie on each other letter for letter, baselines
    /// included, and mid-crossover the host they share is drawn once, by one drawing, so it
    /// reads once and never bolder, and no letter is cut; a resting head that fades unwinds in
    /// that drawing. Renders the real layers; records the frames as a strip (attachments).
    @Test(arguments: [
        ("https://www.registrable-domain-a-bit-long.com/page", false, "long", 226),
        ("http://registrable-domain-a-bit-long.com/", true, "warning", 226),
        ("http://localhost/", true, "short-warning", 190),
        ("https://www.a-registrable-domain-too-long-for-the-resting-pill.com/page", false, "faded", 226),
    ] as [(String, Bool, String, CGFloat)])
    func aLongHostCrossesOverDrawnOnce(url: String, notSecure: Bool, name: String, width: CGFloat) throws {
        let pill = pill(width: width, url: URL(string: url), notSecure: notSecure)
        if name != "short-warning" {
            try #require(pill.restingHostScale < 1 || pill.restingHostFades, "the rest draws the host smaller")
        }
        if name == "faded" { try #require(pill.restingHostFades, "the rest fades the host's head") }
        pill.setCollapse(0.5)
        let host = pill.hostLabelView as! HostLabel
        let content = try #require(host.superview)
        let renderer = Renderer(content: content)
        // Over the host's last 60 points (its end is shared): the drawings' ink, compared.
        func hostEnd() throws -> CGRect {
            let wide = try #require(pill.wideHostView)
            let end = wide.frame.maxX - wide.transform.a * ((wide as? HostLabel)?.drawnTrailingInset ?? 0)
            return CGRect(x: end - 60, y: 0, width: 60, height: content.bounds.height)
        }
        // The glass as the bar collapses, before any widening: the resting drawing alone.
        pill.setCollapseOutset(1, widening: 0, wideWidth: 560)
        let zeroBefore = renderer.render()
        // Every frame, forward and back, finer at the start and the end, on a 3x and a 2x screen
        // (each label drawn at that scale, as on that screen).
        let es: [CGFloat] = [0.001, 0.02, 0.05] + (1...9).map { CGFloat($0) / 10 } + [0.95, 0.98, 1]
        pill.setCollapseOutset(1.16, widening: 0.001, wideWidth: 560)
        let labels = content.subviews.compactMap { $0 as? HostLabel }
        let screenScale = host.contentScaleFactor
        let all = content.bounds
        for scale: CGFloat in [3, 2] {
            for label in labels {
                label.contentScaleFactor = scale
                label.setNeedsDisplay()
            }
            var checks: [String] = [], failing: [String] = []
            for (index, e) in (es + es.reversed().dropFirst()).enumerated() {
                pill.setCollapseOutset(1 + e * 160, widening: e, wideWidth: 560)
                let frame = renderer.render(scale: scale)
                if index < es.count, scale == 3 {
                    Attachment.record(try #require(frame.pngData()), named: String(format: "%@-crossover-e%03d.png", name, Int((e * 100).rounded())))
                }
                guard let check = HostCheck(pill: pill, renderer: renderer, frame: frame, widening: e, scale: scale) else {
                    let miss = Self.restMiss(pill, renderer, frame, scale: scale)
                    checks.append("e \(e): \(miss ?? "at rest, one label alone")")
                    if let miss { failing.append("e \(e): \(miss)") }
                    continue
                }
                checks.append("e \(e): \(check.description)\(Self.oneLayerSplit(pill, renderer, check, widening: e, scale: scale))")
                // Run 16's worst: 0.169 (3x, long host, e 0.9).
                if !check.holds(residual: 0.20) {
                    if failing.count < 2 || e == 0.5 { check.record(frame, named: String(format: "%@-miss-%dx-e%03d", name, Int(scale), Int((e * 100).rounded()))) }
                    failing.append("e \(e): \(check.description)")
                }
                // The whole host is shared: never split inside it.
                let wide = try #require(pill.wideHostView as? HostLabel)
                let hostStart = (wide.attributedText?.length ?? 0) - (wide.hostLength ?? 0)
                if check.index > hostStart { failing.append("e \(e): the host is split at \(check.index), it starts at \(hostStart)") }
            }
            Attachment.record(checks.joined(separator: "\n"), named: "\(name)-crossover-checks-\(Int(scale))x.txt")
            #expect(failing.isEmpty, "the crossover differs from its reference at \(scale)x: \(failing)")
            // The ends: as the widening starts, and at its end, one label alone, the frame that
            // label's pixels (`restMiss`).
            pill.setCollapseOutset(1.16, widening: 0.001, wideWidth: 560)
            #expect(Self.restMiss(pill, renderer, renderer.render(scale: scale), scale: scale) == nil, "the start, at \(scale)x")
            pill.setCollapseOutset(161, widening: 1, wideWidth: 560)
            let wide = try #require(pill.wideHostView as? HostLabel)
            // Over the glass as wide as it is now, the whole host inside it.
            let now = content.bounds
            #expect(wide.frame.minX >= now.minX - 0.5 && wide.frame.maxX <= now.maxX + 0.5, "the end's host inside the glass, at \(scale)x")
            #expect(Self.restMiss(pill, renderer, renderer.render(scale: scale), scale: scale) == nil, "the end, at \(scale)x")
            // The handover into the crossover, its first frame: the shared drawing at the resting
            // look, the small pill's letters scaled down to the resting size, on the resting
            // letters. A scaled bitmap, a touch softer: closer to the resting drawing than that
            // drawing is to itself moved a pixel any way (0.011 against 0.021 at 3x).
            var first: CGFloat?
            for e in stride(from: CGFloat(0.002), to: 1, by: 0.002) {
                pill.setCollapseOutset(1 + e * 160, widening: e, wideWidth: 560)
                if (pill.hostCrossoverForTest ?? 0) > 0 { first = e; break }
            }
            let e = try #require(first, "the crossover never started, at \(scale)x")
            let start = renderer.render(scale: scale), rest = renderer.render(.only(host), scale: scale)
            let check = try #require(HostCheck(pill: pill, renderer: renderer, frame: start, widening: e, scale: scale))
            // Before the shared host the resting drawing itself (its lead, drawn by its stand-in).
            // (Nothing lies before a host shared from its first letter.)
            if check.start > 0 {
                let before = CGRect(x: 0, y: 0, width: check.start, height: all.height)
                #expect(Self.inkDifference(start, rest, in: before, most: true) <= Self.same, "the start before the shared host, at \(scale)x")
            }
            let end = try hostEnd().maxX
            let region = CGRect(x: check.start, y: 0, width: end - check.start, height: all.height)
            let soft = Self.inkDifference(start, rest, in: region)
            let moved = [(1, 0), (-1, 0), (0, 1), (0, -1)].map { Self.inkDifference(rest, rest, in: region, shift: $0) }
            Attachment.record("the crossover's first frame (e \(e), crossover \(check.crossover)) against the resting drawing: \(soft); "
                              + "the resting drawing a pixel off: \(moved)", named: "\(name)-start-softness-\(Int(scale))x.txt")
            #expect(moved.allSatisfy { soft < $0 }, "the crossover's first frame, at \(scale)x: \(soft) against a pixel off \(moved)")
        }
        for label in labels {
            label.contentScaleFactor = screenScale
            label.setNeedsDisplay()
        }
        // The check itself fails a host drawn twice, a pixel out of place, or both of the small
        // pill's drawings a pixel out of place together, mid-crossover and near its ends.
        let wideLabel = try #require(pill.wideHostView as? HostLabel)
        let pixel = 1.0 / 3
        let running = stride(from: CGFloat(0.02), to: 1, by: 0.02).filter { e in
            pill.setCollapseOutset(1 + e * 160, widening: e, wideWidth: 560)
            return (pill.hostCrossoverForTest ?? 0) > 0 && (pill.hostCrossoverForTest ?? 1) < 1
        }
        try #require(!running.isEmpty, "no frame mid-crossover")
        for e in [running.first!, running[running.count / 2], running.last!] {
            pill.setCollapseOutset(1 + e * 160, widening: e, wideWidth: 560)
            let tail = try #require(pill.wideHostTailView as? HostLabel)
            let lead = try #require(pill.smallHostDrawingView as? HostLabel)
            let modes: [(Renderer.Mode, String)] = [
                (.alsoWhole(wideLabel), "drawn twice"),
                (.moved([tail], x: pixel, y: 0), "a pixel out of place"),
                (.moved([lead, tail], x: 0, y: pixel), "drawn a pixel low"),
                (.moved([lead, tail], x: -pixel, y: 0), "drawn a pixel left"),
            ]
            for (mode, kind) in modes {
                let bad = try #require(HostCheck(pill: pill, renderer: renderer, frame: renderer.render(mode), widening: e))
                #expect(bad.most > 0.05, "the check passed a host \(kind) at \(e): \(bad.description)")
            }
        }
        // A faded head unwound a little more or less than the spec's crossover fails too, at
        // frames where the crossover is far enough from its ends for both errors to change it.
        if pill.restingHostFades {
            var tried = 0
            // Finer than the frames above: the crossover's ramp can be short.
            for e in stride(from: CGFloat(0.02), to: 1, by: 0.02) where tried < 3 {
                pill.setCollapseOutset(1 + e * 160, widening: e, wideWidth: 560)
                let frame = renderer.render()
                // (At either rest no shared drawing shows: nothing to check.)
                guard let good = HostCheck(pill: pill, renderer: renderer, frame: frame, widening: e),
                      good.crossover >= 0.15, good.crossover <= 0.85 else { continue }
                tried += 1
                for error: CGFloat in [-0.15, 0.15] {
                    let bad = try #require(HostCheck(pill: pill, renderer: renderer, frame: frame, widening: e, crossoverError: error))
                    #expect(bad.most > 0.05, "the check passed a fade unwound \(error) off at \(e): \(bad.description)")
                }
            }
            #expect(tried > 0, "no frame's crossover was far enough from its ends to test the fade's check")
        }
        // Back to the collapse's start after a whole widening and back: the frame as it was.
        pill.setCollapseOutset(1, widening: 0, wideWidth: 560)
        let zeroAfter = renderer.render()
        #expect(Self.inkDifference(zeroAfter, zeroBefore, in: all, most: true) <= Self.same, "the resting frame after a whole widening")
        let restAlone = renderer.render(.only(host))
        if Self.inkDifference(zeroAfter, restAlone, in: all, most: true) > Self.same {
            Attachment.record(try #require(zeroAfter.pngData()), named: "\(name)-rest-frame.png")
            Attachment.record(try #require(restAlone.pngData()), named: "\(name)-rest-alone.png")
            Attachment.record(Self.layers(content), named: "\(name)-rest-layers.txt")
        }
        #expect(Self.inkDifference(zeroAfter, restAlone, in: all, most: true) <= Self.same, "the resting drawing alone")
        #expect(content.subviews.compactMap { $0 as? HostLabel }.allSatisfy { $0.layer.mask == nil })
        // Moving and fading only: nothing draws again while the widening goes on, a faded
        // head's unwinding included (an opacity over a drawing made once).
        pill.setCollapseOutset(2, widening: 0.01, wideWidth: 560)
        Renderer.display(labels)
        let draws = labels.map { $0.drawCountForTest + $0.headUnwindDrawCountForTest }
        // The shared drawing shows only while the two cross over (hidden at either rest).
        var unwound: [CGFloat] = [], fadedHead = false
        for e in es + es.reversed() {
            pill.setCollapseOutset(1 + e * 160, widening: e, wideWidth: 560)
            Renderer.display(labels)
            if let tail = pill.wideHostTailView as? HostLabel {
                unwound.append(tail.headUnwound)
                fadedHead = fadedHead || tail.headFade != nil
            }
        }
        for (label, before) in zip(labels, draws) {
            #expect(label.drawCountForTest + label.headUnwindDrawCountForTest == before, "a label drew again mid-widening")
        }
        if pill.restingHostFades {
            #expect(fadedHead && Set(unwound).count > 3, "the faded head never unwound: \(unwound)")
        }
        pill.setCollapseOutset(81, widening: 0.5, wideWidth: 560)
        let wide = try #require(pill.wideHostView as? HostLabel)
        let restOnly = renderer.render(.only(host))
        let wideOnly = renderer.render(.only(wide))
        for (image, kind) in [(restOnly, "rest-only"), (wideOnly, "wide-only")] {
            Attachment.record(try #require(image.pngData()), named: "\(name)-crossover-\(kind).png")
        }
        let region = try hostEnd()
        let blank = renderer.render(.only(HostLabel()))
        // Both drew something there: a drawing the render leaves out would compare as equal.
        #expect(Self.inkDifference(restOnly, blank, in: region, blankAllowed: true) > 0.02, "the resting drawing rendered nothing")
        #expect(Self.inkDifference(wideOnly, blank, in: region, blankAllowed: true) > 0.02, "the small pill's drawing rendered nothing")
        // On each other to the pixel: closer than with either moved a pixel (a third of a point)
        // any way. Each layer's bitmap is scaled by its own transform, so even lined up they differ
        // a little (0.011 measured); a pixel off measured 0.021 to 0.025, and the doubled drawing
        // this replaces 0.05.
        let difference = Self.inkDifference(restOnly, wideOnly, in: region)
        let moved = [(1, 0), (-1, 0), (0, 1), (0, -1)].map { Self.inkDifference(restOnly, wideOnly, in: region, shift: $0) }
        Attachment.record(
            "ink difference over the host's end: \(difference), a pixel off: \(moved)",
            named: "\(name)-crossover-difference.txt"
        )
        #expect(difference < 0.016 && moved.allSatisfy { difference < $0 }, "the two drawings of the host differ: \(difference), \(moved)")
    }

    /// The same symbol in two texts made apart (the resting pill's and the small pill's) is the
    /// same attachment, so the texts are equal and the crossover shares it: the private mark and
    /// a lead's symbol are never two copies on each other.
    @Test func aSymbolMadeTwiceIsOneAttachment() throws {
        for onPage in [true, false] {
            let a = AddressPill.privateMarkedForTest("apple.com", onPage: onPage)
            let b = AddressPill.privateMarkedForTest("apple.com", onPage: onPage)
            #expect(a.isEqual(to: b), "two private texts of one host differ (on a page: \(onPage))")
        }
        let url = try #require(URL(string: "http://localhost/"))
        let font = UIFont.preferredFont(forTextStyle: .body)
        for lead: PillLead in [.notSecure, .reader, .translated] {
            for onNight in [false, true] {
                let a = try #require(AddressPill.compactLeadText(for: url, lead: lead, font: font, onNight: onNight))
                let b = try #require(AddressPill.compactLeadText(for: url, lead: lead, font: font, onNight: onNight))
                #expect(a.isEqual(to: b), "two \(lead) texts of one host differ (night: \(onNight))")
            }
        }
    }

    /// A faded rest's head can end anywhere, through a letter too: the small pill's drawing
    /// takes the whole host over with the resting fade on it, so the crossover's first frame is
    /// the resting drawing (scaled bitmap aside), and every frame is its reference. Rests a point
    /// apart move the fade's end across the host's letters.
    @Test func aFadedHeadUnwindsInOneDrawing() throws {
        var throughALetter = 0, rests = 0, bothFade = 0, failing: [String] = []
        for width in stride(from: CGFloat(200), through: 236, by: 1) {
            let pill = pill(width: width, url: URL(string: "https://www.a-registrable-domain-too-long-for-the-resting-pill.com/page"))
            guard pill.restingHostFades else { continue }
            rests += 1
            let host = pill.hostLabelView as! HostLabel
            let content = try #require(host.superview)
            let renderer = Renderer(content: content)
            let fit = try #require(host.fit)
            // Whether a letter's ink lies where the fade ends, at rest.
            let fadeEnd = host.convert(CGPoint(x: fit.leadWidth + CGFloat(FixedChoices.pillHostFadeWidth), y: 0), to: content).x
            let atRest = renderer.render(.only(host)), blank = renderer.render(.only(HostLabel()))
            let column = CGRect(x: fadeEnd - 1.0 / 3, y: 0, width: 2.0 / 3, height: content.bounds.height)
            if Self.inkDifference(atRest, blank, in: column, most: true, blankAllowed: true) > 0.1 { throughALetter += 1 }
            pill.setCollapse(0.5)
            // A small pill with room for the host whole, and one so narrow that its own drawing
            // fades too: the crossover goes from the resting fade to that one, never both at once.
            for wideWidth in [560, width + 24] {
                let reach = (wideWidth - width) / 2
                for e: CGFloat in [0.001, 0.3, 0.5, 0.8, 1] {
                    pill.setCollapseOutset(1 + e * reach, widening: e, wideWidth: wideWidth)
                    let frame = renderer.render()
                    let wide = try #require(pill.wideHostView as? HostLabel)
                    if wideWidth < 560, e == 0.001, wide.drawing?.fades == true { bothFade += 1 }
                    // At either rest one label alone, its own pixels (`restMiss`).
                    guard let check = HostCheck(pill: pill, renderer: renderer, frame: frame, widening: e, wideWidth: wideWidth) else {
                        if let miss = Self.restMiss(pill, renderer, frame) { failing.append("\(width) in \(wideWidth) at \(e): \(miss)") }
                        continue
                    }
                    // Run 16's worst: 0.125.
                    if !check.holds(residual: 0.15) {
                        if failing.count < 3 { check.record(frame, named: String(format: "faded-head-%d-in-%d-e%03d", Int(width), Int(wideWidth), Int((e * 100).rounded()))) }
                        failing.append("\(width) in \(wideWidth) at \(e): \(check.description)\(Self.oneLayerSplit(pill, renderer, check, widening: e, wideWidth: wideWidth, scale: 3))")
                    }
                }
                pill.setCollapseOutset(1, widening: 0, wideWidth: wideWidth)
            }
        }
        try #require(rests > 10, "the sweep saw \(rests) faded rests")
        #expect(bothFade > 0, "no small pill faded its own drawing too")
        #expect(throughALetter > 0, "no rest put the fade's end through a letter")
        #expect(failing.isEmpty, "\(failing)")
    }

    /// `aHeadTheSmallPillFadesTurnsToItsFade`'s bound mid-crossover (`HostCheck.holds`).
    static let headTurnsResidual = 0.14

    /// The other way round: a private search drawn whole at rest whose small pill, a little
    /// wider, brings the word Private back and has room for the words only with their head
    /// faded (the word takes more than the glass gains). The head turns from whole to that fade
    /// over the crossover, and is never faded at its start.
    @Test func aHeadTheSmallPillFadesTurnsToItsFade() throws {
        var cases = 0, failing: [String] = [], seen: [String] = []
        for count in stride(from: 8, through: 24, by: 2) where cases < 6 {
            let words = String(repeating: "m", count: count)
            for width in stride(from: CGFloat(150), through: 260, by: 10) where cases < 6 {
                for extra: CGFloat in [16, 40, 80] where cases < 6 {
                    let wideWidth = width + extra
                    let pill = AddressPill(frame: CGRect(x: 100, y: 80, width: width, height: ChromeGeometry.pillHeight))
                    window.addSubview(pill)
                    defer { pill.removeFromSuperview() }
                    // Private's text: white letters, for its dark glass (rendered on black and
                    // inverted, `Renderer.lightLetters`).
                    pill.isPrivateTint = true
                    pill.fitsNarrowRow = true
                    pill.searchQuery = { _ in words }
                    pill.display(url: URL(string: "https://www.google.com/search?q=\(words)"))
                    pill.setReload(.reload)
                    pill.setNeedsLayout()
                    pill.layoutIfNeeded()
                    let rest = try #require(pill.hostLabelView as? HostLabel)
                    let name = "\(count) m at \(width) in \(wideWidth)"
                    guard !pill.restingHostFades else { continue }
                    let content = try #require(rest.superview)
                    let renderer = Renderer(content: content, lightLetters: true)
                    pill.setCollapse(0.5)
                    pill.setCollapseOutset(1, widening: 0.001, wideWidth: wideWidth)
                    let shown = (pill.wideHostView as? HostLabel).map { "'\($0.attributedText?.string ?? "")' fades \($0.drawing?.fades ?? false)" } ?? "none"
                    seen.append("\(name): rest '\(rest.attributedText?.string ?? "")', small pill \(shown), shared \(pill.hostSharedForTest)")
                    guard let wide = pill.wideHostView as? HostLabel, wide.drawing?.fades == true, pill.hostSharedForTest else { continue }
                    cases += 1
                    for e: CGFloat in [0.001, 0.3, 0.5, 0.8, 1] {
                        pill.setCollapseOutset(1 + e * extra / 2, widening: e, wideWidth: wideWidth)
                        let frame = renderer.render()
                        // At either rest one label alone, its own pixels (`restMiss`).
                        guard let check = HostCheck(pill: pill, renderer: renderer, frame: frame, widening: e, wideWidth: wideWidth) else {
                            if let miss = Self.restMiss(pill, renderer, frame) { failing.append("\(name) at \(e): \(miss)") }
                            continue
                        }
                        // Run 16's worst: 0.112.
                        if !check.holds(residual: Self.headTurnsResidual) {
                            if failing.count < 3 { check.record(frame, named: String(format: "head-turns-%d-%d-%d-e%03d", count, Int(width), Int(wideWidth), Int((e * 100).rounded()))) }
                            failing.append("\(name) at \(e): \(check.description)")
                        }
                    }
                    // Its fade taken on early (the crossover's start shown with the small pill's own
                    // fade) fails the check.
                    pill.setCollapseOutset(1 + 0.5 * extra / 2, widening: 0.5, wideWidth: wideWidth)
                    let frame = renderer.render()
                    if let good = HostCheck(pill: pill, renderer: renderer, frame: frame, widening: 0.5, wideWidth: wideWidth),
                       good.crossover >= 0.15, good.crossover <= 0.85 {
                        let early = try #require(HostCheck(pill: pill, renderer: renderer, frame: frame, widening: 0.5, wideWidth: wideWidth, crossoverError: 0.15))
                        // Failed by the same bound as the frames themselves, so the residual never
                        // hides a fade taken on early.
                        if early.holds(residual: Self.headTurnsResidual) { failing.append("\(name): the check passed a fade taken on early: \(early.description)") }
                    }
                }
            }
        }
        if cases == 0 { Attachment.record(seen.joined(separator: "\n"), named: "head-turns-cases.txt") }
        try #require(cases > 0, "no private search drawn whole at rest had a small pill that fades it")
        #expect(failing.isEmpty, "\(failing)")
    }

    /// Two labels that split a line at any character they allow between them draw it exactly as
    /// one label draws it whole: every glyph once and whole, where letters touch or reach past
    /// their room ("ff", "fj", "/"), with a symbol in the lead, in a font that joins "fi" into
    /// one glyph (never split inside it), and in a line of two fonts. Each part draws nothing of
    /// the other's.
    @Test(arguments: ["words", "symbol", "none", "ligatures", "mixed"])
    func twoPartsOfALineDrawEveryGlyphOnce(lead: String) throws {
        let host = "jiffy-fjord.of/wikipedia.org"
        let system = UIFont.preferredFont(forTextStyle: .body)
        let serif = try #require(UIFont(name: "HoeflerText-Regular", size: system.pointSize))
        let font = lead == "ligatures" ? serif : system
        let text = NSMutableAttributedString()
        switch lead {
        case "words", "mixed": text.append(NSAttributedString(string: "Not Secure — ", attributes: [.font: font]))
        case "symbol":
            let symbol = try #require(UIImage(systemName: "lock.slash"))
            text.append(NSAttributedString(attachment: NSTextAttachment(image: symbol)))
            text.append(NSAttributedString(string: " ", attributes: [.font: font]))
        default: break
        }
        text.append(NSAttributedString(string: host, attributes: [.font: font]))
        let hostStart = text.length - (host as NSString).length
        if lead == "mixed" {
            text.addAttribute(.font, value: serif, range: NSRange(location: hostStart + 6, length: 9))
        }
        for (room, scale) in [(CGFloat(800), CGFloat(3)), (800, 2), (220, 3)] {
            let container = UIView(frame: CGRect(x: 0, y: 0, width: room, height: 40))
            let a = HostLabel(frame: container.bounds), b = HostLabel(frame: container.bounds)
            for label in [a, b] {
                label.font = font
                label.attributedText = text
                label.hostLength = (host as NSString).length
                label.contentScaleFactor = scale
                container.addSubview(label)
            }
            // A character inside a glyph that sets several ("ff" in the serif font): no glyph
            // starts at it, and no split is allowed there.
            let shape = try #require(a.lineShape)
            let string = text.string as NSString
            let joined = (1..<text.length).filter {
                string.rangeOfComposedCharacterSequence(at: $0).location == $0 && !shape.glyphStarts.contains($0)
            }
            if lead == "ligatures" { try #require(!joined.isEmpty, "the serif font joins no letters") }
            #expect(joined.allSatisfy { !a.canSplit(at: $0) }, "\(lead): split inside a glyph at \(joined)")
            let format = UIGraphicsImageRendererFormat()
            format.scale = scale
            func render(_ shown: [HostLabel]) -> UIImage {
                for label in [a, b] {
                    label.isHidden = !shown.contains { $0 === label }
                    label.layer.displayIfNeeded()
                }
                return UIGraphicsImageRenderer(bounds: container.bounds, format: format).image { context in
                    UIColor.white.setFill()
                    context.fill(container.bounds)
                    container.layer.render(in: context.cgContext)
                }
            }
            a.part = .whole
            let whole = render([a]), blank = render([])
            var failing: [String] = [], splits = 0
            for index in 1..<text.length where a.canSplit(at: index) {
                splits += 1
                a.part = .before(index)
                b.part = .from(index)
                let both = Self.inkDifference(render([a, b]), whole, in: container.bounds, most: true)
                var aPast = 0.0, bBefore = 0.0
                // Each part's ink stays its own side of the caret, a letter's reach aside (where
                // the line is drawn whole: a faded one draws its lead apart from the line).
                if a.drawing?.fades == false {
                    let caret = try #require(a.caretX(index))
                    let beforeOnly = render([a]), fromOnly = render([b])
                    let reach = 3 * (a.drawing?.scale ?? 1)
                    aPast = Self.inkDifference(beforeOnly, blank, in: CGRect(x: caret + reach, y: 0, width: room, height: 40), most: true, blankAllowed: true)
                    bBefore = Self.inkDifference(fromOnly, blank, in: CGRect(x: 0, y: 0, width: max(0, caret - reach), height: 40), most: true, blankAllowed: true)
                }
                if both > Self.same || aPast > Self.same || bBefore > Self.same {
                    if failing.isEmpty {
                        let tag = "parts-\(lead)-\(Int(room))-\(Int(scale))x-at\(index)"
                        let caret = a.caretX(index) ?? -1
                        for (image, kind) in [(render([a, b]), "both"), (whole, "whole"), (render([a]), "before"), (render([b]), "from")] {
                            Attachment.record(try #require(image.pngData()), named: "\(tag)-\(kind).png")
                        }
                        Attachment.record("caret \(caret) origin \(a.lineOrigin) scale \(a.drawing?.scale ?? -1) fades \(a.drawing?.fades ?? false)", named: "\(tag).txt")
                    }
                    failing.append("\(index) at \(room) pt, \(scale)x: both \(both), before part past its caret \(aPast), from part before it \(bBefore)")
                }
            }
            #expect(splits > (host as NSString).length / 2, "\(lead): only \(splits) splits allowed")
            #expect(failing.isEmpty, "\(lead): \(failing)")
        }
    }

    /// Two lines share their end only where both set it the same way from the line's end: a
    /// right-to-left host behind a left-to-right lead (in either lead), not a host behind a
    /// right-to-left lead (that line sets the host at its other end).
    @Test func linesShareTheirEndOnlyWhereSetAlike() throws {
        let font = UIFont.preferredFont(forTextStyle: .body)
        func label(_ string: String, host: String) -> HostLabel {
            let label = HostLabel(frame: CGRect(x: 0, y: 0, width: 800, height: 40))
            label.font = font
            label.attributedText = NSAttributedString(string: string + host, attributes: [.font: font])
            label.hostLength = (host as NSString).length
            return label
        }
        let hebrew = "דוגמה.example.com"
        let count = (hebrew as NSString).length
        #expect(HostLabel.setAlike(label("Not Secure — ", host: hebrew), label("Private ", host: hebrew), last: count))
        #expect(HostLabel.setAlike(label("Not Secure — ", host: "example.com"), label("Reader — ", host: "example.com"), last: 11))
        #expect(!HostLabel.setAlike(label("غير آمن — ", host: "example.com"), label("Not Secure — ", host: "example.com"), last: 11))
    }

    /// A host drawn smaller at rest, at 2x and 3x, each drawn at that scale: as sharp and as heavy
    /// as the same text set at the smaller size by UIKit, as the resting pill drew it before the
    /// scaled drawing.
    @Test(arguments: [2, 3] as [CGFloat])
    func aSmallerHostAtRestIsAsSharpAsTextSetSmaller(scale: CGFloat) throws {
        var found: AddressPill?
        for width in stride(from: CGFloat(200), through: 320, by: 4) {
            let pill = pill(width: width, url: URL(string: "https://www.registrable-domain-a-bit-long.com/page"))
            if pill.restingHostScale < 1, !pill.restingHostFades { found = pill; break }
        }
        let pill = try #require(found, "no rest draws the host smaller and whole")
        let host = pill.hostLabelView as! HostLabel
        let fit = try #require(host.fit)
        host.contentScaleFactor = scale
        host.setNeedsDisplay()
        host.layer.displayIfNeeded()
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        let renderer = UIGraphicsImageRenderer(bounds: host.bounds, format: format)
        let now = renderer.image { context in
            UIColor.white.setFill()
            context.fill(host.bounds)
            host.layer.render(in: context.cgContext)
        }
        // The text set at the smaller size, centred on whole points: the resting drawing before.
        let text = NSMutableAttributedString(attributedString: try #require(host.attributedText))
        text.enumerateAttribute(.font, in: NSRange(location: 0, length: text.length)) { value, range, _ in
            let font = value as? UIFont ?? host.font!
            text.addAttribute(.font, value: font.withSize(font.pointSize * fit.scale), range: range)
        }
        let size = text.size()
        let before = renderer.image { context in
            UIColor.white.setFill()
            context.fill(host.bounds)
            text.draw(at: CGPoint(x: ((host.bounds.width - ceil(size.width)) / 2).rounded(), y: ((host.bounds.height - size.height) / 2).rounded()))
        }
        let a = Self.sharpness(now), b = Self.sharpness(before)
        Attachment.record("now \(a), before \(b), scale \(fit.scale)", named: "rest-sharpness-\(Int(scale))x.txt")
        #expect(abs(a.ink - b.ink) / b.ink < 0.04, "ink now \(a.ink), before \(b.ink)")
        #expect(a.edge >= 0.97 * b.edge, "edges per ink now \(a.edge), before \(b.edge)")
    }

    /// How much ink an image holds (1 for a black pixel) and how sharp it is: the change between
    /// neighbouring pixels across and down, per unit of ink (a softer drawing spreads the same ink
    /// over gentler edges).
    private static func sharpness(_ image: UIImage) -> (ink: Double, edge: Double) {
        let pixels = gray(image), w = image.cgImage!.width, h = image.cgImage!.height
        var ink = 0.0, edges = 0.0
        for y in 0..<(h - 1) {
            for x in 0..<(w - 1) {
                let p = Double(pixels[y * w + x])
                ink += 1 - p / 255
                edges += (abs(p - Double(pixels[y * w + x + 1])) + abs(p - Double(pixels[(y + 1) * w + x]))) / 255
            }
        }
        return (ink, ink > 0 ? edges / ink : 0)
    }

    /// Two renders of the same glyphs differ by rounding at most: a few levels where two layers'
    /// soft edges share a pixel (4 of 255 measured), against 0.1 and more for a letter cut,
    /// missing or drawn twice.
    static let same = 5.0 / 255

    /// Each view in the glass's content as drawn: kind, frame, alpha, hidden, transform, part.
    static func layers(_ content: UIView) -> String {
        func line(_ view: UIView, _ depth: Int) -> [String] {
            var text = "\(String(repeating: "  ", count: depth))\(type(of: view)) frame \(view.frame) alpha \(view.alpha) hidden \(view.isHidden) transform \(view.transform)"
            if let label = view as? HostLabel { text += " part \(label.part) text '\(label.attributedText?.string ?? "")' scale \(label.contentScaleFactor)" }
            return [text] + view.subviews.flatMap { line($0, depth + 1) }
        }
        return line(content, 0).joined(separator: "\n")
    }

    static func gray(_ image: UIImage) -> [UInt8] {
        let cg = image.cgImage!
        let w = cg.width, h = cg.height
        var pixels = [UInt8](repeating: 0, count: w * h)
        let context = CGContext(data: &pixels, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0)!
        context.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        return pixels
    }

    /// How two renders differ over `region`: on average, or (`most`) at the pixel that differs
    /// most. `shift` moves `b` by whole pixels. Each render must hold ink there, or the test fails
    /// (two blank renders, or an empty region, compare as equal and would check nothing), unless
    /// `blankAllowed`: a comparison with a blank render, or of a region that may hold nothing.
    static func inkDifference(
        _ a: UIImage, _ b: UIImage, in region: CGRect, shift: (x: Int, y: Int) = (0, 0), most: Bool = false, blankAllowed: Bool = false,
        sourceLocation: SourceLocation = #_sourceLocation
    ) -> Double {
        let pa = gray(a), pb = gray(b)
        let w = a.cgImage!.width, h = a.cgImage!.height, scale = a.scale
        let x0 = max(1, Int((region.minX * scale).rounded(.down))), x1 = min(w - 1, Int((region.maxX * scale).rounded(.up)))
        let y0 = max(1, Int(region.minY * scale)), y1 = min(h - 1, Int(region.maxY * scale))
        var total = 0.0, largest = 0.0, count = 0, inkA = 0.0, inkB = 0.0
        for y in y0..<max(y0, y1) {
            for x in x0..<max(x0, x1) {
                let va = Double(pa[y * w + x]), vb = Double(pb[(y - shift.y) * w + x - shift.x])
                let d = abs(va - vb) / 255
                total += d
                largest = max(largest, d)
                count += 1
                (inkA, inkB) = (max(inkA, 1 - va / 255), max(inkB, 1 - vb / 255))
            }
        }
        if !blankAllowed, min(inkA, inkB) < Self.inked {
            Issue.record("a render compared holds no ink over \(region): \(inkA) and \(inkB) (two blank renders compare as equal)", sourceLocation: sourceLocation)
        }
        return most ? largest : (count > 0 ? total / Double(count) : 0)
    }

    /// The least ink a render compared must hold at its darkest pixel: any letter holds far more.
    static let inked = 0.1

    /// A rest that narrows under the small pill (Forward's slot), same text and row: the resting
    /// host is now drawn smaller, so the small pill takes over with its whole drawing.
    @Test func aRestThatNarrowsUnderTheSmallPillHandsTheHostOver() throws {
        let pill = pill(url: URL(string: "https://apple.com/"))
        pill.setCollapse(1)
        pill.setCollapseOutset(100, widening: 1, wideWidth: 500)
        #expect(pill.wideHostView == nil)
        pill.frame.size.width = 96
        pill.layoutIfNeeded()
        try #require(pill.restingHostScale < 1 || pill.restingHostFades, "the narrow rest draws the host smaller")
        let wide = try #require(pill.wideHostView)
        #expect(wide.alpha == 1 && pill.hostLabelView.alpha == 0)
    }

    /// The widened glass takes taps anywhere on it, and VoiceOver sees it whole.
    @Test func theWidenedGlassTakesTapsAndIsVoiceOversFrame() {
        let pill = pill()
        let outside = CGPoint(x: -10, y: ChromeGeometry.pillHeight / 2)
        #expect(!pill.point(inside: outside, with: nil))
        pill.setCollapseOutset(30)
        #expect(pill.point(inside: outside, with: nil))
        #expect(!pill.point(inside: CGPoint(x: -40, y: ChromeGeometry.pillHeight / 2), with: nil))
        let frame = pill.accessibilityFrame
        #expect(abs(frame.width - (226 + 60)) < 0.5)
        pill.setCollapseOutset(0)
        #expect(!pill.point(inside: outside, with: nil))
    }

    /// The focus rim follows the glass it draws around.
    @Test func theRimFollowsTheGlass() {
        let pill = pill()
        pill.setCollapseOutset(20)
        pill.setFocusProgress(1)
        #expect(pill.rimViewForTest.frame == pill.glassView.frame)
        pill.setCollapseOutset(0)
        #expect(pill.rimViewForTest.frame == pill.glassView.frame)
    }
}
#endif
