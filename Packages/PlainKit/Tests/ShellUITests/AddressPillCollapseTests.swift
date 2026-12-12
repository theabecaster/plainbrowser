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
        // Each drawing as shown: mid-crossover the shared host (revealed whole) and a copy of
        // each lead stand in for the labels; a host with no lead has the shared host alone.
        func shared() -> Bool { pill.wideHostTailView != nil }
        func restAlpha() -> CGFloat { shared() && pill.restingHostDrawingView === host ? 1 - pill.hostCrossoverForTest! : pill.restingHostDrawingView.alpha }
        func wideAlpha() -> CGFloat { shared() && pill.smallHostDrawingView === pill.wideHostView ? pill.hostCrossoverForTest! : pill.smallHostDrawingView?.alpha ?? 0 }
        // Its first frame is the resting drawing: the small pill's barely there, at its end.
        #expect(restAlpha() > 0.99 && wideAlpha() < 0.01)
        let restEnd = host.frame.maxX
        #expect(abs(wide.frame.maxX - restEnd) < 1)
        var lastHost = restAlpha(), lastWide = wideAlpha()
        for step in 1...10 {
            let e = CGFloat(step) / 10
            pill.setCollapseOutset(CGFloat(step) * 16, widening: e, wideWidth: 560)
            // The resting drawing only leaving, the small pill's only coming; with leads, one lead
            // always whole, and the shared host always whole.
            #expect(restAlpha() <= lastHost && wideAlpha() >= lastWide, "at \(e)")
            if e < 1, pill.restingHostDrawingView !== host { #expect(max(restAlpha(), wideAlpha()) == 1, "at \(e)") }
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

    /// The warning's words are never cut at the glass's start ("ot Secure"): the leads cross
    /// over at the glass's leading edge, with the widening, so the small pill's words come in
    /// there whole while the resting symbol leaves, one of the two always drawn whole.
    @Test func theWarningsWordsAreNeverCutAtTheGlasssStart() throws {
        let pill = pill(url: URL(string: "http://a-fairly-long-example-site.com/"), notSecure: true)
        pill.setCollapse(1)
        var running = 0
        for step in 1..<40 {
            let e = CGFloat(step) / 40
            pill.setCollapseOutset(CGFloat(step) * 4, widening: e, wideWidth: 560)
            let words = try #require(pill.smallHostDrawingView)
            let symbol = pill.restingHostDrawingView
            guard words !== pill.wideHostView, symbol !== pill.hostLabelView else { continue }
            running += 1
            #expect(words.frame.minX >= pill.hostInsetForTest - 0.5, "at \(e): the words start at \(words.frame.minX)")
            #expect(abs(words.alpha - min(1, 2 * e)) < 0.001 && abs(symbol.alpha - min(1, 2 * (1 - e))) < 0.001, "at \(e)")
            #expect(max(words.alpha, symbol.alpha) == 1, "at \(e): neither lead whole")
        }
        try #require(running > 30, "the leads crossed over on \(running) frames")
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
            /// As shown, with these views moved together by `x` and `y` points (out of place).
            case moved([UIView], x: CGFloat, y: CGFloat)
            /// One label alone, opaque, its line from character `from` on drawn plain (its host
            /// neither cut nor faded), centred at `center` and transformed so.
            case placed(HostLabel, center: CGPoint, transform: CGAffineTransform, from: Int)
        }

        func render(_ mode: Mode = .asShown, scale: CGFloat = 3) -> UIImage {
            // As a frame's commit does: the layout a change asked for, before the layers draw (a
            // glass that narrowed lays its content out again only then).
            content.window?.layoutIfNeeded()
            let labels = content.subviews.compactMap { $0 as? HostLabel }
            // The shared line's reveal (not a label): hidden where one label is drawn alone.
            let others = content.subviews.filter { $0 is HostReveal }
            let saved = labels.map { ($0.isHidden, $0.alpha, $0.part, $0.contentScaleFactor, $0.transform, $0.center, $0.plainLineForTest) }
            let savedOthers = others.map { ($0.isHidden, $0.transform) }
            func alone(_ only: HostLabel) {
                for label in labels { label.isHidden = label !== only }
                for view in others { view.isHidden = true }
                only.alpha = 1
                only.part = .whole
            }
            switch mode {
            case .asShown: break
            case .only(let only):
                alone(only)
            case .alsoWhole(let label):
                label.isHidden = false
                label.alpha = 1
                label.part = .whole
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
            // The shared line's strips as the screen's compositor shows them (`compositedForTest`).
            let reveals = content.subviews.compactMap { $0 as? HostReveal }
            for reveal in reveals { reveal.compositedForTest = true }
            defer { for reveal in reveals { reveal.compositedForTest = false } }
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
            for (view, state) in zip(others, savedOthers) { (view.isHidden, view.transform) = state }
            for (label, state) in zip(labels, saved) {
                (label.isHidden, label.alpha, label.part, label.transform, label.center, label.plainLineForTest) =
                    (state.0, state.1, state.2, state.4, state.5, state.6)
                if label.contentScaleFactor != state.3 {
                    label.contentScaleFactor = state.3
                    label.setNeedsDisplay()
                }
            }
            Self.display(labels)
            return image
        }

        /// Each label's drawing, as a frame's display pass does.
        static func display(_ labels: [HostLabel]) {
            for label in labels { label.layer.displayIfNeeded() }
        }
    }

    /// Mid-crossover, over the host the two drawings share (from the cut after the leads to the
    /// glass's end): how far the frame is from what it must be, worked out here independently of
    /// how the pill draws it: the small pill's line alone, drawn plain from the first shared
    /// character, placed as the spec has it at `widening` (from the labels as laid out,
    /// untransformed: the ends together from the resting end to the small pill's centred in the
    /// glass, never past the glass's end less the host's inset, the baselines from the resting
    /// one's to the small pill's, the letters from the resting size to the small pill's), and
    /// its head revealed at the glass's leading edge: the leads start at the edge (from the
    /// resting line's start to the small pill's, each as far from the glass's leading edge as at
    /// its rest) or where the line puts them once it fits, their width going from the resting
    /// lead's to the small pill's with the widening, and the host is cut after them and faded
    /// over the fade's width, narrowing to nothing as its head comes whole into the glass. A host
    /// drawn twice anywhere (heavier), a letter cut, missing or out of place, or a fade in the
    /// wrong place, each differs by far more than rounding.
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

    @MainActor
    private struct HostCheck {
        /// Where the shared host starts being checked in the glass's content (the cut, or the
        /// host's start where it is whole), and the first shared character.
        let start: CGFloat
        let index: Int
        /// The spec's geometry: where the text's leading edge is (the inset it keeps from the
        /// glass's leading edge), where the line would start whole, the cut, and how much of the
        /// host's head it hides.
        let edge: CGFloat
        let lineStart: CGFloat
        let cut: CGFloat
        let hidden: CGFloat
        let fade: CGFloat
        /// The most any pixel differs from the reference, and where.
        let most: Double
        let mostAt: CGFloat
        /// The reference's ink there (a drawing the render left out would compare as equal).
        let ink: Double
        /// How far the crossover has gone, as the spec has it (the widening), and as reported.
        let crossover: CGFloat
        let reported: CGFloat
        /// What it compared: the reference (the small pill's line placed plain) and the opacity
        /// the spec wants at each pixel column, recorded where a check fails.
        let reference: UIImage
        let alphas: [Double]

        /// Rounding: each layer's 8-bit drawing and its resampling.
        static let tolerance = 8.0 / 255
        /// Mid-crossover the fade is drawn in strips a point wide (`HostReveal`): a strip's
        /// opacity is the ramp at its middle, a step of a strip's share of the fade from the next.
        /// The fade narrows as the head comes whole, so a strip is a larger share of a narrow fade
        /// (run 21: 0.105 at a 3.6 pt fade, e 0.4, 3x). A column's mean lies within half a step of
        /// the smooth ramp (run 19: within 0.024); a pixel at a glyph's edge, resampled from two
        /// strips' columns, can be a whole step off it (run 19: 0.094 at most). So the bound is a
        /// strip's share of the fade as it is in that frame, plus rounding and 0.01.
        static func stepped(fade: CGFloat) -> Double {
            let strip = CGFloat(FixedChoices.pillHostRevealStrip)
            let width = max(min(fade, CGFloat(FixedChoices.pillHostFadeWidth)), strip)
            return tolerance + Double(strip / width) + 0.01
        }

        init?(
            pill: AddressPill, renderer: Renderer, frame: UIImage, widening e: CGFloat, wideWidth: CGFloat = 560, scale: CGFloat = 3,
            cutError: CGFloat = 0
        ) {
            guard let wide = pill.wideHostView as? HostLabel, pill.wideHostTailView != nil,
                  let host = pill.hostLabelView as? HostLabel, let crossover = pill.hostCrossoverForTest,
                  case .from(let index) = pill.hostRevealSourceForTest.part,
                  let restFit = host.drawing, let wideFit = wide.drawing,
                  let restLength = host.attributedText?.length, let wideLength = wide.attributedText?.length else { return nil }
            let restIndex = restLength - (wideLength - index)
            guard let hostCaret = wide.caretX(index), let restHostCaret = host.caretX(restIndex) else { return nil }
            let content = renderer.content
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
            let wideScaleNow = size / wideScale, restScaleNow = size / restScale
            let widePlaced = placement(center: wideCenter, half: wideHalf, baseline: wide.drawnBaselineOffset, scale: wideScaleNow)
            let reference = renderer.render(.placed(wide, center: wideCenter, transform: widePlaced, from: index), scale: scale)
            (self.crossover, self.reported) = (e, crossover)
            // Each lead: from the label's start where its head fades, else from the centred line.
            func lead(_ label: HostLabel, _ fit: HostLabel.Fit, _ at: Int) -> (start: CGFloat, width: CGFloat) {
                if fit.fades { return (0, fit.leadWidth) }
                let start = fit.centredOrigin(in: label.bounds.width)
                return (start, (label.caretX(at) ?? start) - start)
            }
            let restLead = lead(host, restFit, restIndex), wideLead = lead(wide, wideFit, index)
            // The leading edge: from where the resting host started in the glass as the widening
            // began to the small pill's inset, as far as the widening has gone.
            let restLeft = pill.restingHostLeftForTest, inset = pill.hostInsetForTest
            let edge = restLeft + (inset - restLeft) * e
            let leadWidth = restScaleNow * restLead.width * (1 - e) + wideScaleNow * wideLead.width * e
            let hostOnGlass = wideCenter.x + widePlaced.tx + widePlaced.a * (hostCaret - wide.bounds.width / 2)
            let lineStart = hostOnGlass - leadWidth
            let cut = max(edge, lineStart) + leadWidth + cutError
            let hidden = cut - hostOnGlass
            let fadeWidth = CGFloat(FixedChoices.pillHostFadeWidth)
            let restHidden = restLead.start + restLead.width - restHostCaret
            let fade = fadeWidth * min(1, max(hidden, 0) / min(fadeWidth, max(restHidden, 0.5)))
            (self.edge, self.lineStart, self.cut, self.hidden, self.fade) = (edge, lineStart, cut, hidden, fade)
            func alpha(at x: CGFloat) -> Double {
                guard hidden > 0 else { return 1 }
                return Double(fade > 0.001 ? min(max((x - cut) / fade, 0), 1) : (x >= cut ? 1 : 0))
            }
            let start = max(cut, hostOnGlass)
            self.start = start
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

        /// Mid-crossover (strictly between its ends) the stepped fade's bound; at either end the
        /// rounding alone. And the crossover reported is the widening.
        func holds() -> Bool {
            let bound = crossover > 0 && crossover < 1
                ? Self.stepped(fade: hidden > 0 ? fade : CGFloat(FixedChoices.pillHostFadeWidth))
                : Self.tolerance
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
            String(format: "shared from %d, edge %.2f, line %.2f, cut %.2f (hides %.2f, fade %.2f): most %.4f at %.2f, ink %.3f, crossover %.3f (spec %.3f)",
                   index, edge, lineStart, cut, hidden, fade, most, mostAt, ink, reported, crossover)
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

    /// The text always fills the pill as it widens (the lead's rule, 2026-12-11): at every frame
    /// mid-crossover, the first glyph drawn sits within the fade's width of the host's leading
    /// inset in the glass (from its resting start, past Page Appearance's room, to the small
    /// pill's `Spacing.l`, as the widening goes), wherever the line does not fit whole (where it
    /// fits, where the line starts whole); never before it. The head is revealed at the glass's leading edge as it widens, so
    /// no part of the pill is left empty while the text hugs its end. Read from the rendered
    /// frames (the first column with ink), on a 3x and a 2x screen.
    @Test(arguments: [
        ("https://www.registrable-domain-a-bit-long.com/page", false, "long", 226),
        ("http://registrable-domain-a-bit-long.com/", true, "warning", 226),
        ("http://localhost/", true, "short-warning", 190),
        ("https://www.a-registrable-domain-too-long-for-the-resting-pill.com/page", false, "faded", 226),
    ] as [(String, Bool, String, CGFloat)])
    func theHeadIsRevealedAtTheGlasssLeadingEdge(url: String, notSecure: Bool, name: String, width: CGFloat) throws {
        let pill = pill(width: width, url: URL(string: url), notSecure: notSecure)
        pill.setCollapse(0.5)
        let host = try #require(pill.hostLabelView as? HostLabel)
        let content = try #require(host.superview)
        let renderer = Renderer(content: content)
        pill.setCollapseOutset(1.16, widening: 0.001, wideWidth: 560)
        let labels = content.subviews.compactMap { $0 as? HostLabel }
        let screenScale = host.contentScaleFactor
        let inset = pill.hostInsetForTest, fadeWidth = CGFloat(FixedChoices.pillHostFadeWidth)
        var seen = 0, cutSeen = 0
        for scale: CGFloat in [3, 2] {
            for label in labels {
                label.contentScaleFactor = scale
                label.setNeedsDisplay()
            }
            var notes: [String] = [], failing: [String] = []
            for e in stride(from: CGFloat(0.02), to: 1, by: 0.02) {
                pill.setCollapseOutset(1 + e * 160, widening: e, wideWidth: 560)
                let frame = renderer.render(scale: scale)
                guard let check = HostCheck(pill: pill, renderer: renderer, frame: frame, widening: e, scale: scale) else { continue }
                seen += 1
                // The first column with ink (a glyph's edge: more than a tenth).
                let gray = Self.gray(frame)
                let w = frame.cgImage!.width, h = frame.cgImage!.height
                let first = (0..<w).first { px in (0..<h).contains { py in 1 - Double(gray[py * w + px]) / 255 > 0.1 } }
                let firstX = first.map { CGFloat($0) / scale } ?? .infinity
                let cut = check.lineStart < check.edge
                if cut { cutSeen += 1 }
                // The inset goes from the host's resting start (past Page Appearance's room) to the
                // small pill's (`Spacing.l`) with the widening; never nearer the glass's edge.
                let latest = cut ? check.edge + fadeWidth : max(check.edge + fadeWidth, check.lineStart)
                let line = String(format: "e %.2f: first ink %.2f, edge %.2f, line %.2f (%@), allowed %.2f to %.2f",
                                  e, firstX, check.edge, check.lineStart, cut ? "cut" : "whole", check.edge, latest)
                notes.append(line)
                // (A glyph's ink starts up to a point and a half past its origin: its side bearing,
                // read in whole pixels — run 21, 2x: 1.53 to 1.58 pt for the warning symbol.)
                if firstX < min(check.edge, inset) - 0.5 || firstX > latest + 1.5 + 1 / scale { failing.append(line) }
            }
            Attachment.record(notes.joined(separator: "\n"), named: "\(name)-leading-edge-\(Int(scale))x.txt")
            #expect(failing.isEmpty, "\(name) at \(scale)x: the text leaves the pill's start empty: \(failing)")
        }
        for label in labels {
            label.contentScaleFactor = screenScale
            label.setNeedsDisplay()
        }
        #expect(seen > 0, "no frame mid-crossover")
        if name != "short-warning" { #expect(cutSeen > 0, "no frame with the line cut at the edge") }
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
                checks.append("e \(e): \(check.description)")
                if !check.holds() {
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
            var beforeNote = ""
            // Before the shared host the resting drawing itself (its lead, drawn by its stand-in).
            // (Nothing lies before a host shared from its first letter.)
            if check.start > 0 {
                let before = CGRect(x: 0, y: 0, width: check.start, height: all.height)
                let pb = Self.gray(rest)
                let w = rest.cgImage!.width, h = rest.cgImage!.height
                let x0 = max(1, Int((before.minX * scale).rounded(.down))), x1 = min(w - 1, Int((before.maxX * scale).rounded(.up)))
                let y0 = max(1, Int(before.minY * scale)), y1 = min(h - 1, Int(before.maxY * scale))
                var restInk = 0.0
                for py in y0..<max(y0, y1) {
                    for px in x0..<max(x0, x1) {
                        restInk = max(restInk, 1 - Double(pb[py * w + px]) / 255)
                    }
                }
                func recordBeforeFailure() throws -> CGFloat {
                    let pa = Self.gray(start)
                    var worst = -1.0, worstX: CGFloat = 0
                    for px in x0..<max(x0, x1) {
                        let contentX = (CGFloat(px) + 0.5) / scale
                        for py in y0..<max(y0, y1) {
                            let d = abs(Double(pa[py * w + px]) - Double(pb[py * w + px])) / 255
                            if d > worst { (worst, worstX) = (d, contentX) }
                        }
                    }
                    Attachment.record(try #require(start.pngData()), named: "\(name)-start-before-\(Int(scale))x-frame.png")
                    Attachment.record(try #require(rest.pngData()), named: "\(name)-start-before-\(Int(scale))x-rest.png")
                    return worstX
                }
                if restInk < Self.inked {
                    // The resting host starts at the glass's leading edge, so before it lies Page
                    // Appearance's empty room and both renders may be blank there.
                    let beforeDiff = Self.inkDifference(start, rest, in: before, most: true, blankAllowed: true)
                    var worstX: CGFloat = 0
                    if beforeDiff > Self.same { worstX = try recordBeforeFailure() }
                    #expect(beforeDiff <= Self.same,
                            "the start before the shared host, at \(scale)x: \(String(format: "diff %.4f at %.2f (start %.2f, cut %.2f, edge %.2f)", beforeDiff, worstX, check.start, check.cut, check.edge))")
                } else {
                    // The leads move with the leading edge from the crossover's first frame (a
                    // fifth of a pixel at e 0.002), so the first frame is judged like the host
                    // after it: nearer the resting drawing than that drawing moved one pixel
                    // (run 22: max-pixel 0.05-0.16 from that move).
                    let soft = Self.inkDifference(start, rest, in: before, blankAllowed: true)
                    let moved = [(1, 0), (-1, 0), (0, 1), (0, -1)].map { Self.inkDifference(rest, rest, in: before, shift: $0, blankAllowed: true) }
                    beforeNote = "; before the host: \(soft) against a pixel off \(moved)"
                    var worstX: CGFloat = 0
                    if !moved.allSatisfy({ soft < $0 }) { worstX = try recordBeforeFailure() }
                    #expect(moved.allSatisfy { soft < $0 },
                            "the start before the shared host, at \(scale)x: \(soft) against a pixel off \(moved), \(String(format: "worst at %.2f (start %.2f, cut %.2f, edge %.2f)", worstX, check.start, check.cut, check.edge))")
                }
            }
            let end = try hostEnd().maxX
            let region = CGRect(x: check.start, y: 0, width: end - check.start, height: all.height)
            let soft = Self.inkDifference(start, rest, in: region)
            let moved = [(1, 0), (-1, 0), (0, 1), (0, -1)].map { Self.inkDifference(rest, rest, in: region, shift: $0) }
            Attachment.record("the crossover's first frame (e \(e), crossover \(check.crossover)) against the resting drawing: \(soft); "
                              + "the resting drawing a pixel off: \(moved)\(beforeNote)", named: "\(name)-start-softness-\(Int(scale))x.txt")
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
            let tail = try #require(pill.wideHostTailView)
            let lead = try #require(pill.smallHostDrawingView)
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
        // A fade 3 pt early or late (a sixth of its width) fails too, wherever the head is cut.
        var tried = 0
        for e in stride(from: CGFloat(0.02), to: 1, by: 0.02) where tried < 3 {
            pill.setCollapseOutset(1 + e * 160, widening: e, wideWidth: 560)
            let frame = renderer.render()
            guard let good = HostCheck(pill: pill, renderer: renderer, frame: frame, widening: e), good.hidden > 3 else { continue }
            tried += 1
            for error: CGFloat in [-3, 3] {
                let bad = try #require(HostCheck(pill: pill, renderer: renderer, frame: frame, widening: e, cutError: error))
                #expect(bad.most > 0.05, "the check passed a fade \(error) pt off at \(e): \(bad.description)")
            }
        }
        if pill.restingHostFades { #expect(tried > 0, "no frame cut the head far enough to test the fade's check") }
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
        // Moving and fading only: nothing draws again while the widening goes on, the shared
        // line's image made once and its head revealed by the strips' opacities alone.
        pill.setCollapseOutset(2, widening: 0.01, wideWidth: 560)
        Renderer.display(labels)
        let draws = labels.map(\.drawCountForTest)
        let loads = pill.hostRevealLoadsForTest
        var fades: Set<[Float]> = []
        for e in es + es.reversed() {
            pill.setCollapseOutset(1 + e * 160, widening: e, wideWidth: 560)
            Renderer.display(labels)
            if pill.wideHostTailView != nil { fades.insert(pill.hostRevealOpacitiesForTest) }
        }
        for (label, before) in zip(labels, draws) {
            #expect(label.drawCountForTest == before, "a label drew again mid-widening")
        }
        #expect(pill.hostRevealLoadsForTest <= loads + 1, "the shared line's image was made again mid-widening")
        if pill.restingHostFades {
            #expect(fades.count > 3, "the head's fade never moved: \(fades.count) looks")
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
