#if canImport(UIKit)
import BrowserCore
@testable import DesignSystem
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
            /// One label alone, opaque, its line drawn for `part` (`plain` draws the host neither
            /// cut nor faded), centred at `center` and transformed so.
            case placed(HostLabel, center: CGPoint, transform: CGAffineTransform, part: HostLabel.Part, plain: Bool)
        }

        func render(_ mode: Mode = .asShown, scale: CGFloat = 3, clear: Bool = false) -> UIImage {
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
            case .placed(let label, let center, let transform, let part, let plain):
                alone(label)
                label.part = part
                label.plainLineForTest = plain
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
            // Private's lift and edge line are the glass's, not the text's: their light is no ink.
            let edges = content.subviews.filter { $0 is GlassEdge && !$0.isHidden }
            for edge in edges { edge.isHidden = true }
            defer { for edge in edges { edge.isHidden = false } }
            let format = UIGraphicsImageRendererFormat()
            format.scale = scale
            let image = UIGraphicsImageRenderer(bounds: content.bounds, format: format).image { context in
                if !clear {
                    (lightLetters ? UIColor.black : UIColor.white).setFill()
                    context.fill(content.bounds)
                }
                content.layer.render(in: context.cgContext)
                if !clear, lightLetters {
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

        /// One label alone, opaque and whole, rendered in its own bounds at `scale`.
        func renderLocal(_ label: HostLabel, scale: CGFloat = 3) -> UIImage {
            content.window?.layoutIfNeeded()
            let saved = (label.isHidden, label.alpha, label.part, label.contentScaleFactor, label.plainLineForTest)
            label.isHidden = false
            label.alpha = 1
            label.part = .whole
            label.plainLineForTest = false
            if label.contentScaleFactor != scale {
                label.contentScaleFactor = scale
                label.setNeedsDisplay()
            }
            label.layer.displayIfNeeded()
            let format = UIGraphicsImageRendererFormat()
            format.scale = scale
            let image = UIGraphicsImageRenderer(bounds: label.bounds, format: format).image { context in
                (lightLetters ? UIColor.black : UIColor.white).setFill()
                context.fill(label.bounds)
                label.layer.render(in: context.cgContext)
                if lightLetters {
                    UIColor.white.setFill()
                    context.fill(label.bounds, blendMode: .difference)
                }
            }
            (label.isHidden, label.alpha, label.part, label.plainLineForTest) = (saved.0, saved.1, saved.2, saved.4)
            if label.contentScaleFactor != saved.3 {
                label.contentScaleFactor = saved.3
                label.setNeedsDisplay()
            }
            label.layer.displayIfNeeded()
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
    /// At either rest of the widening (`e <= 0` or `e >= 1`, no crossover running) one specific
    /// label alone shows, whole, all reveals are hidden, its pixels match that label alone, and its
    /// placement matches the spec (the independent resting origin at `e == 0`; centred in the glass
    /// with its end within `content - hostInsetForTest` at `e == 1`). Nil where it holds.
    @MainActor
    private static func restMiss(
        _ pill: AddressPill, _ renderer: Renderer, _ frame: UIImage, widening e: CGFloat, restingOrigin: CGFloat, restingBaseline: CGFloat, scale: CGFloat = 3
    ) -> String? {
        guard e <= 0 || e >= 1 else { return "widening \(e): restMiss called mid-crossover" }
        let reveals = renderer.content.subviews.compactMap { $0 as? HostReveal }
        if reveals.contains(where: { !$0.isHidden }) {
            return "widening \(e): a HostReveal is visible at rest"
        }
        let alone: HostLabel
        if e >= 1 {
            guard let crossover = pill.hostCrossoverForTest, abs(crossover - 1) < 0.000_1 else {
                return "widening \(e): crossover \(String(describing: pill.hostCrossoverForTest)), expected 1"
            }
            guard let wide = pill.wideHostView as? HostLabel else { return "widening \(e): no small pill's label to rest on" }
            alone = wide
        } else {
            guard let host = pill.hostLabelView as? HostLabel else { return "widening \(e): no resting label" }
            alone = host
        }
        let shown = pill.shownHostLabelsForTest
        if shown.count != 1 || shown.first !== alone {
            return "widening \(e): shows \(shown.count) labels, not the \(e >= 1 ? "small pill's" : "resting") one alone"
        }
        let transform = alone.transform
        let isIdentity = abs(transform.a - 1) < 0.000_1 && abs(transform.b) < 0.000_1 && abs(transform.c) < 0.000_1
            && abs(transform.d - 1) < 0.000_1 && abs(transform.tx) < 0.000_1 && abs(transform.ty) < 0.000_1
        let halfPixel = 0.5 / min(scale, max(alone.traitCollection.displayScale, 1)) + 0.001
        let drawnBaseline = alone.center.y + transform.ty + transform.d * alone.drawnBaselineOffset
        if e >= 1 {
            if !isIdentity {
                return "widening \(e): small pill's host transform \(transform) is not identity"
            }
            let content = renderer.content.bounds.width
            let end = alone.frame.maxX - transform.a * alone.drawnTrailingInset
            if abs(alone.frame.midX - content / 2) >= 0.5 {
                return "widening \(e): small pill's host midX \(alone.frame.midX) not centred in \(content)"
            }
            if end > content - pill.hostInsetForTest + 0.5 {
                return "widening \(e): small pill's host end \(end) past \(content - pill.hostInsetForTest)"
            }
            let expectedBaseline = renderer.content.bounds.midY + alone.drawnBaselineOffset
            if abs(drawnBaseline - expectedBaseline) > halfPixel {
                return "widening \(e): small pill's host baseline \(drawnBaseline) differs from spec \(expectedBaseline)"
            }
        } else {
            if !isIdentity {
                return "widening \(e): resting host transform \(transform) is not identity"
            }
            if abs(alone.frame.minX - restingOrigin) > 1 / scale + 0.001 {
                return "widening \(e): resting host minX \(alone.frame.minX) differs from resting origin \(restingOrigin)"
            }
            if abs(drawnBaseline - restingBaseline) > halfPixel {
                return "widening \(e): resting host baseline \(drawnBaseline) differs from resting baseline \(restingBaseline)"
            }
        }
        let miss = inkDifference(frame, renderer.render(.only(alone), scale: scale), in: renderer.content.bounds, most: true)
        return miss <= same ? nil : "widening \(e): \(miss) from the \(e >= 1 ? "small pill's" : "resting") label alone"
    }

    /// The first pixel column holding ink (> 0.1) in `image`, or nil if blank.
    private static func firstInkedColumn(_ image: UIImage) -> Int? {
        let pixels = gray(image)
        let w = image.cgImage!.width, h = image.cgImage!.height
        return (0..<w).first { px in (0..<h).contains { py in 1 - Double(pixels[py * w + px]) / 255 > 0.1 } }
    }

    /// Horizontal span in points from the first inked column to the last inked column (> 0.1).
    private static func inkedSpan(_ image: UIImage) -> CGFloat {
        let pixels = gray(image)
        let w = image.cgImage!.width, h = image.cgImage!.height
        guard let first = (0..<w).first(where: { px in (0..<h).contains { py in 1 - Double(pixels[py * w + px]) / 255 > 0.1 } }),
              let last = (0..<w).reversed().first(where: { px in (0..<h).contains { py in 1 - Double(pixels[py * w + px]) / 255 > 0.1 } }),
              last >= first else { return 0 }
        return CGFloat(last - first + 1) / image.scale
    }

    /// Where `host` starts in the glass at widening 0, read independently from its rendered pixels:
    /// the first inked column in `.only(host)` less the first inked column in `host`'s own bounds
    /// (cancelling any glyph side bearing or faded head's ramp).
    @MainActor
    private static func restingOrigin(of host: HostLabel, in renderer: Renderer, scale: CGFloat) throws -> CGFloat {
        let inGlass = renderer.render(.only(host), scale: scale)
        let inLabel = renderer.renderLocal(host, scale: scale)
        let glassX = try #require(firstInkedColumn(inGlass), "the resting host rendered no ink in the glass")
        let labelX = try #require(firstInkedColumn(inLabel), "the resting host rendered no ink in its bounds")
        return CGFloat(glassX - labelX) / scale
    }

    /// `image` drawn into `bounds` at `image.scale`, shifted by `(dx, dy)` points, on white.
    private static func shifted(_ image: UIImage, by dx: CGFloat, y dy: CGFloat = 0, in bounds: CGRect) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = image.scale
        return UIGraphicsImageRenderer(bounds: bounds, format: format).image { context in
            UIColor.white.setFill()
            context.fill(bounds)
            image.draw(at: CGPoint(x: dx, y: dy))
        }
    }

    /// Premultiplied sRGB RGBA bytes of `image`, top row first.
    static func rgba(_ image: UIImage) -> [UInt8] {
        let cg = image.cgImage!
        let w = cg.width, h = cg.height
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let context = CGContext(
            data: &pixels, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
            space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        context.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        return pixels
    }

    @MainActor
    private struct HostCheck {
        /// Where the shared host starts being checked in the glass's content (the cut, or the
        /// host's start where it is whole), and the first shared character.
        let start: CGFloat
        let index: Int
        /// The spec's geometry: where the text's leading edge is (the inset it keeps from the
        /// glass's leading edge), where the line would start whole, where the leads start, the cut,
        /// how much of the host's head it hides, the fade width, and the text's end and baseline.
        let edge: CGFloat
        let lineStart: CGFloat
        let leadStart: CGFloat
        let cut: CGFloat
        let hidden: CGFloat
        let fade: CGFloat
        let end: CGFloat
        let base: CGFloat
        /// The most any pixel differs from the reference inside the fade band (`cut - strip` to
        /// `cut + fade + strip`) and over all other columns, and where each lies.
        let fadeMost: Double
        let fadeMostAt: CGFloat
        let otherMost: Double
        let otherMostAt: CGFloat
        var most: Double { max(fadeMost, otherMost) }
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
        /// Cap on the fade-band bound: a 1-pt fade is one strip, a step of the whole ramp only
        /// across those columns, never loosening the rest of the host.
        static let fadeCap = 0.35
        /// Mid-crossover the fade is drawn in strips a point wide (`HostReveal`): a strip's
        /// opacity is the ramp at its middle, a step of a strip's share of the fade from the next.
        /// The fade narrows as the head comes whole, so a strip is a larger share of a narrow fade
        /// (run 21: 0.105 at a 3.6 pt fade, e 0.4, 3x). A column's mean lies within half a step of
        /// the smooth ramp (run 19: within 0.024); a pixel at a glyph's edge, resampled from two
        /// strips' columns, can be a whole step off it (run 19: 0.094 at most). So the fade-band
        /// bound is a strip's share of the fade as it is in that frame, plus rounding and 0.01,
        /// capped at `fadeCap`; all other columns stay within `tolerance + 0.01`.
        static func stepped(fade: CGFloat) -> Double {
            let strip = CGFloat(FixedChoices.pillHostRevealStrip)
            let width = max(min(fade, CGFloat(FixedChoices.pillHostFadeWidth)), strip)
            return min(fadeCap, tolerance + Double(strip / width) + 0.01)
        }

        init?(
            pill: AddressPill, renderer: Renderer, frame: UIImage, widening e: CGFloat, restingOrigin: CGFloat,
            wideWidth: CGFloat = 560, scale: CGFloat = 3, cutError: CGFloat = 0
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
            let reference = renderer.render(.placed(wide, center: wideCenter, transform: widePlaced, part: .from(index), plain: true), scale: scale)
            (self.crossover, self.reported) = (e, crossover)
            // Each lead: from the label's start where its head fades, else from the centred line.
            func lead(_ label: HostLabel, _ fit: HostLabel.Fit, _ at: Int) -> (start: CGFloat, width: CGFloat) {
                if fit.fades { return (0, fit.leadWidth) }
                let start = fit.centredOrigin(in: label.bounds.width)
                return (start, (label.caretX(at) ?? start) - start)
            }
            let restLead = lead(host, restFit, restIndex), wideLead = lead(wide, wideFit, index)
            // The leading edge: from where the resting host started in the glass before any widening
            // (measured independently at widening 0) to the small pill's inset, as far as the
            // widening has gone.
            let restLeft = restingOrigin, inset = pill.hostInsetForTest
            let edge = restLeft + (inset - restLeft) * e
            let leadWidth = restScaleNow * restLead.width * (1 - e) + wideScaleNow * wideLead.width * e
            let hostOnGlass = wideCenter.x + widePlaced.tx + widePlaced.a * (hostCaret - wide.bounds.width / 2)
            let lineStart = hostOnGlass - leadWidth
            let leadStart = max(edge, lineStart)
            let cut = leadStart + leadWidth + cutError
            let hidden = cut - hostOnGlass
            let fadeWidth = CGFloat(FixedChoices.pillHostFadeWidth)
            let restHidden = restLead.start + restLead.width - restHostCaret
            let fade = fadeWidth * min(1, max(hidden, 0) / min(fadeWidth, max(restHidden, 0.5)))
            (self.edge, self.lineStart, self.leadStart, self.cut, self.hidden, self.fade, self.end, self.base) =
                (edge, lineStart, leadStart, cut, hidden, fade, end, base)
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
            let strip = CGFloat(FixedChoices.pillHostRevealStrip)
            let fadeBand = (cut - strip)...(cut + fade + strip)
            var fadeMost = 0.0, fadeMostAt = start
            var otherMost = 0.0, otherMostAt = start
            var ink = 0.0
            for px in max(0, Int((start * scale).rounded(.up)))..<w {
                let contentX = (CGFloat(px) + 0.5) / scale
                let shown = alpha(at: contentX)
                let inFade = fadeBand.contains(contentX)
                for py in 0..<h {
                    let wanted = (1 - Double(b[py * w + px]) / 255) * shown
                    let got = 1 - Double(a[py * w + px]) / 255
                    ink = max(ink, wanted)
                    let diff = abs(got - wanted)
                    if inFade {
                        if diff > fadeMost { (fadeMost, fadeMostAt) = (diff, contentX) }
                    } else {
                        if diff > otherMost { (otherMost, otherMostAt) = (diff, contentX) }
                    }
                }
            }
            (self.fadeMost, self.fadeMostAt, self.otherMost, self.otherMostAt, self.ink) =
                (fadeMost, fadeMostAt, otherMost, otherMostAt, ink)
        }

        /// Mid-crossover (strictly between its ends) the fade band takes the capped stepped bound
        /// and every other column stays within rounding + 0.01; at either end rounding alone. And
        /// the crossover reported is the widening.
        func holds() -> Bool {
            let isMid = crossover > 0 && crossover < 1
            let fadeBound = isMid
                ? Self.stepped(fade: hidden > 0 ? fade : CGFloat(FixedChoices.pillHostFadeWidth))
                : Self.tolerance
            let otherBound = isMid ? Self.tolerance + 0.01 : Self.tolerance
            return fadeMost <= fadeBound && otherMost <= otherBound && ink > 0.3 && abs(crossover - reported) < 0.000_1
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
            String(format: "shared from %d, edge %.2f, line %.2f, cut %.2f (hides %.2f, fade %.2f): fade %.4f at %.2f, other %.4f at %.2f, ink %.3f, crossover %.3f (spec %.3f)",
                   index, edge, lineStart, cut, hidden, fade, fadeMost, fadeMostAt, otherMost, otherMostAt, ink, reported, crossover)
        }
    }

    /// Mid-crossover, over the leads region (from `edge` to `cut`): compares the rendered frame
    /// against an independent reference built by placing the resting lead and small pill's lead
    /// alone at the spec's `leadStart` and scale, applying each lead's spec alpha and end fade
    /// before the cut, and compositing them over each other on white.
    @MainActor
    private struct LeadCheck {
        let edge: CGFloat
        let leadStart: CGFloat
        let cut: CGFloat
        let leadFade: CGFloat
        let fadeMost: Double
        let fadeMostAt: CGFloat
        let otherMost: Double
        let otherMostAt: CGFloat
        let ink: Double
        let crossover: CGFloat
        let reported: CGFloat
        let reference: UIImage

        init?(
            pill: AddressPill, renderer: Renderer, frame: UIImage, widening e: CGFloat, restingOrigin: CGFloat, scale: CGFloat = 3
        ) {
            guard let wide = pill.wideHostView as? HostLabel, pill.wideHostTailView != nil,
                  let host = pill.hostLabelView as? HostLabel, let crossover = pill.hostCrossoverForTest,
                  case .from(let index) = pill.hostRevealSourceForTest.part,
                  let restFit = host.drawing, let wideFit = wide.drawing,
                  let restLength = host.attributedText?.length, let wideLength = wide.attributedText?.length else { return nil }
            let restIndex = restLength - (wideLength - index)
            guard restIndex > 0 || index > 0, let hostCaret = wide.caretX(index) else { return nil }
            let content = renderer.content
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
            let restTransform = placement(center: host.center, half: restHalf, baseline: host.drawnBaselineOffset, scale: restScaleNow)
            let wideTransform = placement(center: wideCenter, half: wideHalf, baseline: wide.drawnBaselineOffset, scale: wideScaleNow)
            func lead(_ label: HostLabel, _ fit: HostLabel.Fit, _ at: Int) -> (start: CGFloat, width: CGFloat) {
                if fit.fades { return (0, fit.leadWidth) }
                let start = fit.centredOrigin(in: label.bounds.width)
                return (start, max(0, (label.caretX(at) ?? start) - start))
            }
            let restLead = lead(host, restFit, restIndex), wideLead = lead(wide, wideFit, index)
            let inset = pill.hostInsetForTest
            let edge = restingOrigin + (inset - restingOrigin) * e
            let leadWidth = restScaleNow * restLead.width * (1 - e) + wideScaleNow * wideLead.width * e
            let hostOnGlass = wideCenter.x + wideTransform.tx + wideTransform.a * (hostCaret - wide.bounds.width / 2)
            let lineStart = hostOnGlass - leadWidth
            let leadStart = max(edge, lineStart)
            let cut = leadStart + leadWidth
            func onGlass(center: CGFloat, width: CGFloat, _ t: CGAffineTransform, _ x: CGFloat) -> CGFloat {
                center + t.tx + t.a * (x - width / 2)
            }
            let restLeadPlaced = restTransform.concatenating(
                CGAffineTransform(translationX: leadStart - onGlass(center: host.center.x, width: host.bounds.width, restTransform, restLead.start), y: 0)
            )
            let wideLeadPlaced = wideTransform.concatenating(
                CGAffineTransform(translationX: leadStart - onGlass(center: wideCenter.x, width: wide.bounds.width, wideTransform, wideLead.start), y: 0)
            )
            let restImage = renderer.render(
                .placed(host, center: host.center, transform: restLeadPlaced, part: .before(restIndex), plain: false),
                scale: scale, clear: true
            )
            let wideImage = renderer.render(
                .placed(wide, center: wideCenter, transform: wideLeadPlaced, part: .before(index), plain: false),
                scale: scale, clear: true
            )
            let restRGBA = AddressPillCollapseTests.rgba(restImage), wideRGBA = AddressPillCollapseTests.rgba(wideImage)
            let w = frame.cgImage!.width, h = frame.cgImage!.height
            let fadeWidth = CGFloat(FixedChoices.pillHostFadeWidth)
            let restOver = leadStart + restScaleNow * restLead.width - cut
            let wideOver = leadStart + wideScaleNow * wideLead.width - cut
            let restLeadFade = min(fadeWidth, max(restOver, 0))
            let wideLeadFade = min(fadeWidth, max(wideOver, 0))
            let restAlpha = Double(min(1, 2 * (1 - e)))
            let wideAlpha = Double(min(1, 2 * e))
            func leadShown(at x: CGFloat, over: CGFloat, fade: CGFloat) -> Double {
                guard over > 0 else { return 1 }
                return Double(fade > 0.001 ? min(max((cut - x) / fade, 0), 1) : (x < cut ? 1 : 0))
            }
            var out = [UInt8](repeating: 255, count: w * h * 4)
            for px in 0..<w {
                let contentX = (CGFloat(px) + 0.5) / scale
                let mR = restAlpha * leadShown(at: contentX, over: restOver, fade: restLeadFade)
                let mW = wideAlpha * leadShown(at: contentX, over: wideOver, fade: wideLeadFade)
                for py in 0..<h {
                    let o = (py * w + px) * 4
                    let rR = Double(restRGBA[o]) / 255 * mR
                    let rG = Double(restRGBA[o + 1]) / 255 * mR
                    let rB = Double(restRGBA[o + 2]) / 255 * mR
                    let rA = Double(restRGBA[o + 3]) / 255 * mR
                    let wR = Double(wideRGBA[o]) / 255 * mW
                    let wG = Double(wideRGBA[o + 1]) / 255 * mW
                    let wB = Double(wideRGBA[o + 2]) / 255 * mW
                    let wA = Double(wideRGBA[o + 3]) / 255 * mW
                    let c1R = rR + (1 - rA)
                    let c1G = rG + (1 - rA)
                    let c1B = rB + (1 - rA)
                    out[o] = UInt8((min(max(wR + c1R * (1 - wA), 0), 1) * 255).rounded())
                    out[o + 1] = UInt8((min(max(wG + c1G * (1 - wA), 0), 1) * 255).rounded())
                    out[o + 2] = UInt8((min(max(wB + c1B * (1 - wA), 0), 1) * 255).rounded())
                    out[o + 3] = 255
                }
            }
            let space = CGColorSpace(name: CGColorSpace.sRGB)!
            let refCG: CGImage = out.withUnsafeMutableBytes { buffer in
                let context = CGContext(
                    data: buffer.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                    space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                )!
                return context.makeImage()!
            }
            let reference = UIImage(cgImage: refCG, scale: scale, orientation: .up)
            self.reference = reference
            (self.edge, self.leadStart, self.cut, self.leadFade) = (edge, leadStart, cut, max(restLeadFade, wideLeadFade))
            (self.crossover, self.reported) = (e, crossover)
            let a = AddressPillCollapseTests.gray(frame), b = AddressPillCollapseTests.gray(reference)
            let strip = CGFloat(FixedChoices.pillHostRevealStrip)
            let fadeBand = (cut - self.leadFade - strip)...(cut + strip)
            var fadeMost = 0.0, fadeMostAt = edge
            var otherMost = 0.0, otherMostAt = edge
            var ink = 0.0
            let fromPx = max(0, Int((edge * scale).rounded(.down)))
            let toPx = min(w, Int((cut * scale).rounded(.up)))
            for px in fromPx..<max(fromPx, toPx) {
                let contentX = (CGFloat(px) + 0.5) / scale
                guard contentX >= edge, contentX < cut else { continue }
                let inFade = fadeBand.contains(contentX)
                for py in 0..<h {
                    let wanted = 1 - Double(b[py * w + px]) / 255
                    let got = 1 - Double(a[py * w + px]) / 255
                    ink = max(ink, wanted)
                    let diff = abs(got - wanted)
                    if inFade {
                        if diff > fadeMost { (fadeMost, fadeMostAt) = (diff, contentX) }
                    } else {
                        if diff > otherMost { (otherMost, otherMostAt) = (diff, contentX) }
                    }
                }
            }
            (self.fadeMost, self.fadeMostAt, self.otherMost, self.otherMostAt, self.ink) =
                (fadeMost, fadeMostAt, otherMost, otherMostAt, ink)
        }

        func holds() -> Bool {
            let isMid = crossover > 0 && crossover < 1
            let fadeBound = isMid
                ? HostCheck.stepped(fade: leadFade > 0 ? leadFade : CGFloat(FixedChoices.pillHostFadeWidth))
                : HostCheck.tolerance
            let otherBound = isMid ? HostCheck.tolerance + 0.01 : HostCheck.tolerance
            return fadeMost <= fadeBound && otherMost <= otherBound && ink > 0.2 && abs(crossover - reported) < 0.000_1
        }

        func record(_ frame: UIImage, named name: String) {
            guard let framePNG = frame.pngData(), let referencePNG = reference.pngData() else { return }
            Attachment.record(framePNG, named: "\(name)-lead-frame.png")
            Attachment.record(referencePNG, named: "\(name)-lead-reference.png")
        }

        var description: String {
            String(format: "lead edge %.2f, start %.2f, cut %.2f (fade %.2f): fade %.4f at %.2f, other %.4f at %.2f, ink %.3f, crossover %.3f (spec %.3f)",
                   edge, leadStart, cut, leadFade, fadeMost, fadeMostAt, otherMost, otherMostAt, ink, reported, crossover)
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
        let content = try #require(host.superview)
        let renderer = Renderer(content: content)
        let measureScale = max(host.contentScaleFactor, 1)
        let restingOrigin = try Self.restingOrigin(of: host, in: renderer, scale: measureScale)
        let restingBaseline = host.center.y + host.drawnBaselineOffset
        for scale: CGFloat in [3, 2] {
            // At widening 0 (before any widening): the resting label alone at the resting origin.
            pill.setCollapseOutset(0)
            content.window?.layoutIfNeeded()
            #expect(Self.restMiss(pill, renderer, renderer.render(scale: scale), widening: 0, restingOrigin: restingOrigin, restingBaseline: restingBaseline, scale: scale) == nil,
                    "at widening 0, at \(scale)x")
            // Before the widening (none at all): the resting label alone.
            pill.setCollapseOutset(1, widening: 0, wideWidth: 560)
            #expect(pill.shownHostLabelsForTest.map(ObjectIdentifier.init) == [ObjectIdentifier(host)], "before the widening")
            let all = renderer.content.bounds
            #expect(Self.inkDifference(renderer.render(scale: scale), renderer.render(.only(host), scale: scale), in: all, most: true) <= Self.same,
                    "before the widening, at \(scale)x")
            // Every interior widening keeps the shared crossover running at `e`; only `e == 1` rests.
            var restsSeen: Set<Bool> = [], failing: [String] = []
            for step in 1...100 {
                let e = CGFloat(step) / 100
                pill.setCollapseOutset(1 + e * 160, widening: e, wideWidth: 560)
                guard let crossover = pill.hostCrossoverForTest else {
                    failing.append("e \(e): no crossover reported")
                    continue
                }
                if step == 1 {
                    #expect(abs(restingOrigin - pill.restingHostLeftForTest) <= 1 / measureScale,
                            "resting origin \(restingOrigin) vs restingHostLeftForTest \(pill.restingHostLeftForTest)")
                }
                if step < 100 {
                    if abs(crossover - e) >= 0.000_1 {
                        failing.append("e \(e): crossover \(crossover), expected \(e)")
                    }
                    if pill.wideHostTailView == nil || !pill.hostSharedForTest {
                        failing.append("e \(e): shared reveal missing mid-crossover")
                    } else if case .from = pill.hostRevealSourceForTest.part {
                        // Shared crossover active.
                    } else {
                        failing.append("e \(e): hostRevealSourceForTest has no shared part")
                    }
                    continue
                }
                restsSeen.insert(crossover >= 1)
                if let miss = Self.restMiss(pill, renderer, renderer.render(scale: scale), widening: e, restingOrigin: restingOrigin, restingBaseline: restingBaseline, scale: scale) {
                    failing.append("e \(e): \(miss)")
                }
            }
            #expect(restsSeen.contains(true), "the collapsed bar's rest seen at \(scale)x")
            #expect(failing.isEmpty, "at \(scale)x: \(failing)")
        }
        #expect(pill.hostSharedForTest, "the two drawings share a part")
        pill.setCollapseOutset(0)
        content.window?.layoutIfNeeded()
        #expect(Self.restMiss(pill, renderer, renderer.render(scale: measureScale), widening: 0, restingOrigin: restingOrigin, restingBaseline: restingBaseline, scale: measureScale) == nil,
                "after the widening")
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
    func theHeadIsRevealedAtTheGlasssLeadingEdge(url: String, notSecure: Bool, name: String, width: CGFloat) async throws {
        let pill = pill(width: width, url: URL(string: url), notSecure: notSecure)
        pill.setCollapse(0.5)
        let host = try #require(pill.hostLabelView as? HostLabel)
        let content = try #require(host.superview)
        let renderer = Renderer(content: content)
        let screenScale = host.contentScaleFactor
        let measureScale = max(screenScale, 1)
        let restingOrigin = try Self.restingOrigin(of: host, in: renderer, scale: measureScale)
        pill.setCollapseOutset(1.16, widening: 0.001, wideWidth: 560)
        #expect(abs(restingOrigin - pill.restingHostLeftForTest) <= 1 / measureScale,
                "\(name): resting origin \(restingOrigin) vs restingHostLeftForTest \(pill.restingHostLeftForTest)")
        let labels = content.subviews.compactMap { $0 as? HostLabel }
        let fadeWidth = CGFloat(FixedChoices.pillHostFadeWidth)
        var seen = 0, cutSeen = 0
        for scale: CGFloat in [3, 2] {
            for label in labels {
                label.contentScaleFactor = scale
                label.setNeedsDisplay()
            }
            var notes: [String] = [], failing: [String] = []
            for step in 1..<50 {
                await Task.yield() // between frames: the run's other main-actor tests go on (see aLongHostCrossesOverDrawnOnce)
                let e = CGFloat(step) / 50
                pill.setCollapseOutset(1 + e * 160, widening: e, wideWidth: 560)
                let frame = renderer.render(scale: scale)
                guard let reported = pill.hostCrossoverForTest, abs(reported - e) < 0.000_1 else {
                    failing.append("e \(e): crossover \(String(describing: pill.hostCrossoverForTest)), expected \(e)")
                    continue
                }
                guard let check = HostCheck(pill: pill, renderer: renderer, frame: frame, widening: e, restingOrigin: restingOrigin, scale: scale) else {
                    failing.append("e \(e): HostCheck nil mid-crossover")
                    continue
                }
                seen += 1
                // The first column with ink (a glyph's edge: more than a tenth).
                let firstX = Self.firstInkedColumn(frame).map { CGFloat($0) / scale } ?? .infinity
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
                if firstX < check.edge - 0.5 || firstX > latest + 1.5 + 1 / scale { failing.append(line) }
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
    func aLongHostCrossesOverDrawnOnce(url: String, notSecure: Bool, name: String, width: CGFloat) async throws {
        let pill = pill(width: width, url: URL(string: url), notSecure: notSecure)
        if name != "short-warning" {
            try #require(pill.restingHostScale < 1 || pill.restingHostFades, "the rest draws the host smaller")
        }
        if name == "faded" { try #require(pill.restingHostFades, "the rest fades the host's head") }
        pill.setCollapse(0.5)
        let host = pill.hostLabelView as! HostLabel
        let content = try #require(host.superview)
        let renderer = Renderer(content: content)
        let screenScale = host.contentScaleFactor
        let measureScale = max(screenScale, 1)
        // Independent resting origin measured from `.only(host)` at widening 0, before any widening.
        let restingOrigin = try Self.restingOrigin(of: host, in: renderer, scale: measureScale)
        let restingBaseline = host.center.y + host.drawnBaselineOffset
        // Over the host's last 60 points (its end is shared): the drawings' ink, compared.
        func hostEnd() throws -> CGRect {
            let wide = try #require(pill.wideHostView)
            let end = wide.frame.maxX - wide.transform.a * ((wide as? HostLabel)?.drawnTrailingInset ?? 0)
            return CGRect(x: end - 60, y: 0, width: 60, height: content.bounds.height)
        }
        // Every frame, forward and back, finer at the start and the end, on a 3x and a 2x screen
        // (each label drawn at that scale, as on that screen).
        let es: [CGFloat] = [0.001, 0.02, 0.05] + (1...9).map { CGFloat($0) / 10 } + [0.95, 0.98, 1]
        pill.setCollapseOutset(1.16, widening: 0.001, wideWidth: 560)
        #expect(abs(restingOrigin - pill.restingHostLeftForTest) <= 1 / measureScale,
                "\(name): resting origin \(restingOrigin) vs restingHostLeftForTest \(pill.restingHostLeftForTest)")
        let labels = content.subviews.compactMap { $0 as? HostLabel }
        defer {
            for label in labels {
                label.contentScaleFactor = screenScale
                label.setNeedsDisplay()
            }
        }
        var zeroBefore3x: UIImage?
        for scale: CGFloat in [3, 2] {
            for label in labels {
                label.contentScaleFactor = scale
                label.setNeedsDisplay()
            }
            // The resting glass before any widening (widening 0, outset 0).
            pill.setCollapseOutset(0)
            content.window?.layoutIfNeeded()
            #expect(Self.restMiss(pill, renderer, renderer.render(scale: scale), widening: 0, restingOrigin: restingOrigin, restingBaseline: restingBaseline, scale: scale) == nil,
                    "the rest before widening, at \(scale)x")
            // The glass as the bar collapses, before any widening: the resting drawing alone.
            pill.setCollapseOutset(1, widening: 0, wideWidth: 560)
            content.window?.layoutIfNeeded()
            let zeroBefore = renderer.render(scale: scale)
            if scale == 3 { zeroBefore3x = zeroBefore }
            var checks: [String] = [], failing: [String] = []
            for (index, e) in (es + es.reversed().dropFirst()).enumerated() {
                // Each frame's rendering and pixel checks hold the main thread for a while (Debug):
                // between frames the other main-actor tests of the run go on. Held for 20 s and
                // more at a time, they ran past their own limits (SwitchToOpenTabTests' 60 s,
                // MessagesAdapterTests' 30 s waits; sampled on test Mac 1, ci-green-3).
                await Task.yield()
                pill.setCollapseOutset(1 + e * 160, widening: e, wideWidth: 560)
                let frame = renderer.render(scale: scale)
                if index < es.count, scale == 3 {
                    Attachment.record(try #require(frame.pngData()), named: String(format: "%@-crossover-e%03d.png", name, Int((e * 100).rounded())))
                }
                if e >= 1 {
                    let miss = Self.restMiss(pill, renderer, frame, widening: e, restingOrigin: restingOrigin, restingBaseline: restingBaseline, scale: scale)
                    checks.append("e \(e): \(miss ?? "at rest, one label alone")")
                    if let miss { failing.append("e \(e): \(miss)") }
                    continue
                }
                guard let reported = pill.hostCrossoverForTest, abs(reported - e) < 0.000_1 else {
                    let msg = "e \(e): crossover \(String(describing: pill.hostCrossoverForTest)), expected \(e)"
                    checks.append(msg)
                    failing.append(msg)
                    continue
                }
                guard let check = HostCheck(pill: pill, renderer: renderer, frame: frame, widening: e, restingOrigin: restingOrigin, scale: scale) else {
                    let msg = "e \(e): HostCheck nil mid-crossover"
                    checks.append(msg)
                    failing.append(msg)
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
                if notSecure {
                    guard let lead = LeadCheck(pill: pill, renderer: renderer, frame: frame, widening: e, restingOrigin: restingOrigin, scale: scale) else {
                        failing.append("e \(e): LeadCheck nil mid-crossover")
                        continue
                    }
                    checks.append("e \(e): \(lead.description)")
                    if !lead.holds() {
                        if failing.count < 2 || e == 0.5 { lead.record(frame, named: String(format: "%@-miss-%dx-e%03d", name, Int(scale), Int((e * 100).rounded()))) }
                        failing.append("e \(e): \(lead.description)")
                    }
                }
            }
            Attachment.record(checks.joined(separator: "\n"), named: "\(name)-crossover-checks-\(Int(scale))x.txt")
            #expect(failing.isEmpty, "the crossover differs from its reference at \(scale)x: \(failing)")
            // The ends: at widening 0 and widening 1, one specific label alone at its spec placement (`restMiss`).
            pill.setCollapseOutset(0)
            content.window?.layoutIfNeeded()
            #expect(Self.restMiss(pill, renderer, renderer.render(scale: scale), widening: 0, restingOrigin: restingOrigin, restingBaseline: restingBaseline, scale: scale) == nil,
                    "the start rest, at \(scale)x")
            pill.setCollapseOutset(161, widening: 1, wideWidth: 560)
            let wide = try #require(pill.wideHostView as? HostLabel)
            // Over the glass as wide as it is now, the whole host inside it.
            let now = content.bounds
            #expect(wide.frame.minX >= now.minX - 0.5 && wide.frame.maxX <= now.maxX + 0.5, "the end's host inside the glass, at \(scale)x")
            #expect(Self.restMiss(pill, renderer, renderer.render(scale: scale), widening: 1, restingOrigin: restingOrigin, restingBaseline: restingBaseline, scale: scale) == nil,
                    "the end, at \(scale)x")
            // Endpoint-only mutation: translating the shown label down 2 pt only at e = 1 must fail restMiss.
            let savedWideTransform = wide.transform
            let savedWideCenter = wide.center
            wide.transform = savedWideTransform.concatenating(CGAffineTransform(translationX: 0, y: 2))
            let badEndTransform = Self.restMiss(
                pill, renderer, renderer.render(scale: scale), widening: 1,
                restingOrigin: restingOrigin, restingBaseline: restingBaseline, scale: scale
            )
            wide.transform = savedWideTransform
            #expect(badEndTransform != nil, "restMiss passed a 2 pt downward transform translation at e = 1, at \(scale)x")
            wide.center.y = savedWideCenter.y + 2
            let badEndCenter = Self.restMiss(
                pill, renderer, renderer.render(scale: scale), widening: 1,
                restingOrigin: restingOrigin, restingBaseline: restingBaseline, scale: scale
            )
            wide.center = savedWideCenter
            #expect(badEndCenter != nil, "restMiss passed a 2 pt downward center translation at e = 1, at \(scale)x")
            // The handover into the crossover, its first frame: start from collapsed rest
            // (widening 0), render it there and capture all resting geometry before stepping to
            // the first positive widening, so the shared drawing is checked from collapsed rest
            // to 0.002 and the expected displacement never reads post-step label state.
            pill.setCollapseOutset(1, widening: 0, wideWidth: 560)
            content.window?.layoutIfNeeded()
            let zeroBeforeStep = renderer.render(scale: scale)
            let restCenter0 = host.center
            let restWidth0 = host.bounds.width
            let restHalf0 = restWidth0 / 2 - host.drawnTrailingInset
            let restEnd0 = restCenter0.x + restHalf0
            let restBaseOffset0 = host.drawnBaselineOffset
            let restBase0 = restCenter0.y + restBaseOffset0
            let restGlassWidth0 = content.bounds.width
            let restScale0 = host.fit?.scale ?? 1
            let restDrawing0 = host.drawing
            let restLength0 = host.attributedText?.length ?? 0
            let restLeadStart0 = restCenter0.x - restWidth0 / 2
                + (restDrawing0.map { $0.fades ? 0 : $0.centredOrigin(in: restWidth0) } ?? 0)
            let restInset0 = pill.hostInsetForTest
            let restHostStart0 = restLength0 - (host.hostLength ?? 0)
            let restLeadWidthAtHostStart0: CGFloat
            if let restDrawing0 {
                if restDrawing0.fades {
                    restLeadWidthAtHostStart0 = restDrawing0.leadWidth
                } else {
                    let s = restDrawing0.centredOrigin(in: restWidth0)
                    restLeadWidthAtHostStart0 = max(0, (host.caretX(restHostStart0) ?? s) - s)
                }
            } else {
                restLeadWidthAtHostStart0 = 0
            }
            var first: CGFloat?
            for e in stride(from: CGFloat(0.002), to: 1, by: 0.002) {
                pill.setCollapseOutset(1 + e * 160, widening: e, wideWidth: 560)
                if (pill.hostCrossoverForTest ?? 0) > 0 { first = e; break }
            }
            let e = try #require(first, "the crossover never started, at \(scale)x")
            let frameBounds = content.bounds
            let start = renderer.render(scale: scale), rest = renderer.render(.only(host), scale: scale)
            let check = try #require(HostCheck(pill: pill, renderer: renderer, frame: start, widening: e, restingOrigin: restingOrigin, scale: scale))
            let wideAtStep = try #require(pill.wideHostView as? HostLabel)
            // Expected displacement computed only from values captured at widening 0 before the
            // step (and the wide label's own untransformed layout), never from post-step `host.center`.
            func expectedStepReferences() throws -> (host: UIImage, before: UIImage) {
                let glass = restGlassWidth0 + 2 * (e * 160)
                let restCenterX: CGFloat
                if abs(restCenter0.x - restGlassWidth0 / 2) <= 0.5 {
                    restCenterX = glass / 2
                } else if restCenter0.x > restGlassWidth0 / 2 {
                    restCenterX = max(glass / 2, restCenter0.x)
                } else {
                    restCenterX = min(glass / 2, restCenter0.x + (glass - restGlassWidth0))
                }
                let wideHalf = wideAtStep.bounds.width / 2 - wideAtStep.drawnTrailingInset
                let restEnd = restCenterX + restHalf0
                let wideEnd = glass / 2 + wideHalf
                let specEnd = min(restEnd + (wideEnd - restEnd) * e, glass - restInset0)
                let specBase = restBase0 + (wideAtStep.drawnBaselineOffset - restBaseOffset0) * e
                let wideScale = wideAtStep.fit?.scale ?? 1
                let size = restScale0 + (wideScale - restScale0) * e
                let restScaleNow = size / restScale0
                let wideScaleNow = size / wideScale
                let wideLength = wideAtStep.attributedText?.length ?? 0
                let restIndex = restLength0 - (wideLength - check.index)
                let restLeadWidth: CGFloat
                if let restDrawing0 {
                    if restDrawing0.fades {
                        restLeadWidth = restDrawing0.leadWidth
                    } else if restIndex == restHostStart0 {
                        restLeadWidth = restLeadWidthAtHostStart0
                    } else {
                        let s = restDrawing0.centredOrigin(in: restWidth0)
                        restLeadWidth = max(0, (host.caretX(restIndex) ?? s) - s)
                    }
                } else {
                    restLeadWidth = 0
                }
                let wideLeadWidth: CGFloat
                if let wideFit = wideAtStep.drawing {
                    if wideFit.fades {
                        wideLeadWidth = wideFit.leadWidth
                    } else {
                        let s = wideFit.centredOrigin(in: wideAtStep.bounds.width)
                        wideLeadWidth = max(0, (wideAtStep.caretX(check.index) ?? s) - s)
                    }
                } else {
                    wideLeadWidth = 0
                }
                let edge = restingOrigin + (restInset0 - restingOrigin) * e
                let leadWidth = restScaleNow * restLeadWidth * (1 - e) + wideScaleNow * wideLeadWidth * e
                let wideCaret = try #require(wideAtStep.caretX(check.index))
                let widePlacedTx = specEnd - (glass / 2 + wideScaleNow * wideHalf)
                let hostOnGlass = glass / 2 + widePlacedTx + wideScaleNow * (wideCaret - wideAtStep.bounds.width / 2)
                let specLeadStart = max(edge, hostOnGlass - leadWidth)
                return (
                    Self.shifted(zeroBeforeStep, by: specEnd - restEnd0, y: specBase - restBase0, in: frameBounds),
                    Self.shifted(zeroBeforeStep, by: specLeadStart - restLeadStart0, y: specBase - restBase0, in: frameBounds)
                )
            }
            let (expectedHost, expectedBefore) = try expectedStepReferences()
            var beforeNote = ""
            // Before the shared host the resting drawing itself (its lead, drawn by its stand-in).
            // (Nothing lies before a host shared from its first letter.)
            if check.start > 0 {
                let before = CGRect(x: 0, y: 0, width: check.start, height: frameBounds.height)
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
                    let beforeZeroDiff = Self.inkDifference(start, expectedBefore, in: before, most: true, blankAllowed: true)
                    #expect(beforeZeroDiff <= Self.same,
                            "the start before the shared host vs zeroBefore, at \(scale)x: \(beforeZeroDiff)")
                } else {
                    // The leads move with the leading edge from the crossover's first frame (a
                    // fifth of a pixel at e 0.002), so the first frame is judged like the host
                    // after it: nearer the resting drawing than that drawing moved one pixel
                    // (run 22: max-pixel 0.05-0.16 from that move).
                    let soft = Self.inkDifference(start, rest, in: before, blankAllowed: true)
                    let moved = [(1, 0), (-1, 0), (0, 1), (0, -1)].map { Self.inkDifference(rest, rest, in: before, shift: $0, blankAllowed: true) }
                    let beforeZero = Self.inkDifference(start, expectedBefore, in: before, blankAllowed: true)
                    let beforeZeroMoved = [(1, 0), (-1, 0), (0, 1), (0, -1)].map {
                        Self.inkDifference(expectedBefore, expectedBefore, in: before, shift: $0, blankAllowed: true)
                    }
                    beforeNote = "; before the host: \(soft) against a pixel off \(moved); vs zeroBefore: \(beforeZero) against \(beforeZeroMoved)"
                    var worstX: CGFloat = 0
                    if !moved.allSatisfy({ soft < $0 }) { worstX = try recordBeforeFailure() }
                    #expect(moved.allSatisfy { soft < $0 },
                            "the start before the shared host, at \(scale)x: \(soft) against a pixel off \(moved), \(String(format: "worst at %.2f (start %.2f, cut %.2f, edge %.2f)", worstX, check.start, check.cut, check.edge))")
                    #expect(beforeZeroMoved.allSatisfy { beforeZero < $0 },
                            "the start before the shared host vs zeroBefore, at \(scale)x: \(beforeZero) against a pixel off \(beforeZeroMoved)")
                }
            }
            let end = try hostEnd().maxX
            let region = CGRect(x: check.start, y: 0, width: end - check.start, height: frameBounds.height)
            let soft = Self.inkDifference(start, rest, in: region)
            let moved = [(1, 0), (-1, 0), (0, 1), (0, -1)].map { Self.inkDifference(rest, rest, in: region, shift: $0) }
            let vsZero = Self.inkDifference(start, expectedHost, in: region)
            let zeroMoved = [(1, 0), (-1, 0), (0, 1), (0, -1)].map { Self.inkDifference(expectedHost, expectedHost, in: region, shift: $0) }
            Attachment.record("the crossover's first frame (e \(e), crossover \(check.crossover)) against the resting drawing: \(soft); "
                              + "the resting drawing a pixel off: \(moved); vs shifted zeroBefore: \(vsZero) against \(zeroMoved)\(beforeNote)",
                              named: "\(name)-start-softness-\(Int(scale))x.txt")
            #expect(moved.allSatisfy { soft < $0 }, "the crossover's first frame, at \(scale)x: \(soft) against a pixel off \(moved)")
            #expect(zeroMoved.allSatisfy { vsZero < $0 },
                    "the crossover's first frame vs shifted zeroBefore, at \(scale)x: \(vsZero) against a pixel off \(zeroMoved)")
            // Localized check: over the first shared glyph's columns (from check.start to the next
            // 6 pt), the max-pixel difference against the registered rest must stay within the
            // one-pixel-move rule computed over that small region.
            let firstGlyph = CGRect(x: check.start, y: 0, width: min(6, max(0, end - check.start)), height: frameBounds.height)
            let localMax = Self.inkDifference(start, expectedHost, in: firstGlyph, most: true)
            let localMoved = [(1, 0), (-1, 0), (0, 1), (0, -1)].map {
                Self.inkDifference(expectedHost, expectedHost, in: firstGlyph, shift: $0, most: true)
            }
            #expect(localMoved.allSatisfy { localMax < $0 },
                    "the first shared glyph vs shifted zeroBefore, at \(scale)x: \(localMax) against a pixel off \(localMoved)")
            // Mutation (b): erasing the first shared glyph must fail the localized check.
            let eraseFormat = UIGraphicsImageRendererFormat()
            eraseFormat.scale = scale
            let eraseRect = CGRect(
                x: floor(firstGlyph.minX * scale) / scale, y: 0,
                width: ceil(firstGlyph.maxX * scale) / scale - floor(firstGlyph.minX * scale) / scale,
                height: frameBounds.height
            )
            let erasedFirstGlyph = UIGraphicsImageRenderer(bounds: frameBounds, format: eraseFormat).image { context in
                start.draw(at: .zero)
                UIColor.white.setFill()
                context.fill(eraseRect)
            }
            let erasedMax = Self.inkDifference(erasedFirstGlyph, expectedHost, in: firstGlyph, most: true, blankAllowed: true)
            #expect(!localMoved.allSatisfy { erasedMax < $0 },
                    "the localized first-glyph check passed an erased first shared glyph at \(scale)x: \(erasedMax) vs \(localMoved)")
            // Mutation: translating both the resting label and every reveal by 1 pt together must fail vs zeroBefore.
            let reveals = content.subviews.filter { $0 is HostReveal }
            let shiftedBoth = renderer.render(.moved([host] + reveals, x: 1, y: 0), scale: scale)
            let badVsZero = Self.inkDifference(shiftedBoth, expectedHost, in: region)
            #expect(!zeroMoved.allSatisfy { badVsZero < $0 },
                    "the first-frame zeroBefore check passed a common 1 pt shift of host and reveals at \(scale)x: \(badVsZero) vs \(zeroMoved)")
            // Mutation (a): moving hostLabel.center and every reveal down 1 pt BEFORE building the
            // step's reference must fail (expectedHost must not move with post-step host.center.y).
            let savedHostCenter = host.center
            let savedRevealCenters = reveals.map(\.center)
            let mutatedExpectedHost: UIImage
            let droppedFrame: UIImage
            do {
                defer {
                    host.center = savedHostCenter
                    for (reveal, center) in zip(reveals, savedRevealCenters) { reveal.center = center }
                }
                host.center.y = savedHostCenter.y + 1
                for reveal in reveals { reveal.center.y += 1 }
                (mutatedExpectedHost, _) = try expectedStepReferences()
                droppedFrame = renderer.render(scale: scale)
            }
            let badVerticalVsZero = Self.inkDifference(droppedFrame, mutatedExpectedHost, in: region)
            let mutatedZeroMoved = [(1, 0), (-1, 0), (0, 1), (0, -1)].map {
                Self.inkDifference(mutatedExpectedHost, mutatedExpectedHost, in: region, shift: $0)
            }
            #expect(!mutatedZeroMoved.allSatisfy { badVerticalVsZero < $0 },
                    "the first-frame zeroBefore check passed host.center and every reveal moved down 1 pt at \(scale)x: \(badVerticalVsZero) vs \(mutatedZeroMoved)")
            // Mutation at a narrow fade (fade < 6 pt), at both 3x and 2x: good holds, every fault fails holds().
            if pill.restingHostFades {
                let wideLabel = try #require(pill.wideHostView as? HostLabel)
                let pixel = 1 / scale
                var narrowFound = false
                for step in 1..<100 {
                    await Task.yield() // between frames: the run's other main-actor tests go on (see aLongHostCrossesOverDrawnOnce)
                    let ne = CGFloat(step) / 100
                    pill.setCollapseOutset(1 + ne * 160, widening: ne, wideWidth: 560)
                    let narrowFrame = renderer.render(scale: scale)
                    guard let good = HostCheck(pill: pill, renderer: renderer, frame: narrowFrame, widening: ne, restingOrigin: restingOrigin, scale: scale),
                          good.hidden > 0, good.fade < 6 else { continue }
                    narrowFound = true
                    #expect(good.holds(), "narrow-fade good check failed at \(ne), \(scale)x: \(good.description)")
                    let tail = try #require(pill.wideHostTailView)
                    let lead = try #require(pill.smallHostDrawingView)
                    let modes: [(Renderer.Mode, String)] = [
                        (.alsoWhole(wideLabel), "drawn twice"),
                        (.moved([tail], x: pixel, y: 0), "a pixel out of place"),
                        (.moved([lead, tail], x: 0, y: pixel), "drawn a pixel low"),
                        (.moved([lead, tail], x: -pixel, y: 0), "drawn a pixel left"),
                    ]
                    for (mode, kind) in modes {
                        let bad = try #require(
                            HostCheck(pill: pill, renderer: renderer, frame: renderer.render(mode, scale: scale),
                                      widening: ne, restingOrigin: restingOrigin, scale: scale)
                        )
                        #expect(!bad.holds(), "narrow-fade check passed a host \(kind) at \(ne), \(scale)x: \(bad.description)")
                    }
                    break
                }
                #expect(narrowFound, "\(name) at \(scale)x: no narrow-fade frame (fade < 6 pt) found for mutation")
            }
            // Warning lead mutations: shifting only wideLeadReveal left or snapping it to the final inset must fail.
            if notSecure {
                let midE: CGFloat = 0.5
                pill.setCollapseOutset(1 + midE * 160, widening: midE, wideWidth: 560)
                let goodFrame = renderer.render(scale: scale)
                let goodLead = try #require(
                    LeadCheck(pill: pill, renderer: renderer, frame: goodFrame, widening: midE, restingOrigin: restingOrigin, scale: scale),
                    "\(name) at \(scale)x: no LeadCheck at mid-crossover"
                )
                #expect(goodLead.holds(), "\(name) at \(scale)x: good lead check failed: \(goodLead.description)")
                let wideLeadLabel = try #require(pill.smallHostDrawingView as? HostLabel)
                let wideLeadReveal = try #require(
                    content.subviews.compactMap { $0 as? HostReveal }.first { $0.source?.label == ObjectIdentifier(wideLeadLabel) },
                    "\(name) at \(scale)x: could not locate wideLeadReveal"
                )
                let shiftedLeadFrame = renderer.render(.moved([wideLeadReveal], x: -1, y: 0), scale: scale)
                let shiftedLead = try #require(
                    LeadCheck(pill: pill, renderer: renderer, frame: shiftedLeadFrame, widening: midE, restingOrigin: restingOrigin, scale: scale)
                )
                #expect(!shiftedLead.holds(), "\(name) at \(scale)x: LeadCheck passed wideLeadReveal shifted 1 pt left: \(shiftedLead.description)")
                let snappedFrame = renderer.render(.moved([wideLeadReveal], x: pill.hostInsetForTest - goodLead.leadStart, y: 0), scale: scale)
                let snappedLead = try #require(
                    LeadCheck(pill: pill, renderer: renderer, frame: snappedFrame, widening: midE, restingOrigin: restingOrigin, scale: scale)
                )
                #expect(!snappedLead.holds(), "\(name) at \(scale)x: LeadCheck passed wideLeadReveal snapped to inset: \(snappedLead.description)")
                let snappedFirstX = Self.firstInkedColumn(snappedFrame).map { CGFloat($0) / scale } ?? .infinity
                #expect(snappedFirstX < goodLead.edge - 0.5,
                        "\(name) at \(scale)x: snapped wideLeadReveal first ink \(snappedFirstX) did not violate leading-edge lower bound \(goodLead.edge - 0.5)")
            }
        }
        // The check itself fails a host drawn twice, a pixel out of place, or both of the small
        // pill's drawings a pixel out of place together, mid-crossover and near its ends.
        for label in labels {
            label.contentScaleFactor = 3
            label.setNeedsDisplay()
        }
        let wideLabel = try #require(pill.wideHostView as? HostLabel)
        let pixel = 1.0 / 3
        let running = stride(from: CGFloat(0.02), to: 1, by: 0.02).filter { e in
            pill.setCollapseOutset(1 + e * 160, widening: e, wideWidth: 560)
            return (pill.hostCrossoverForTest ?? 0) > 0 && (pill.hostCrossoverForTest ?? 1) < 1
        }
        try #require(!running.isEmpty, "no frame mid-crossover")
        for e in [running.first!, running[running.count / 2], running.last!] {
            await Task.yield() // between frames: the run's other main-actor tests go on (see aLongHostCrossesOverDrawnOnce)
            pill.setCollapseOutset(1 + e * 160, widening: e, wideWidth: 560)
            let good = try #require(HostCheck(pill: pill, renderer: renderer, frame: renderer.render(), widening: e, restingOrigin: restingOrigin))
            #expect(good.holds(), "the check failed a good frame at \(e): \(good.description)")
            let tail = try #require(pill.wideHostTailView)
            let lead = try #require(pill.smallHostDrawingView)
            let modes: [(Renderer.Mode, String)] = [
                (.alsoWhole(wideLabel), "drawn twice"),
                (.moved([tail], x: pixel, y: 0), "a pixel out of place"),
                (.moved([lead, tail], x: 0, y: pixel), "drawn a pixel low"),
                (.moved([lead, tail], x: -pixel, y: 0), "drawn a pixel left"),
            ]
            for (mode, kind) in modes {
                let bad = try #require(HostCheck(pill: pill, renderer: renderer, frame: renderer.render(mode), widening: e, restingOrigin: restingOrigin))
                #expect(!bad.holds(), "the check passed a host \(kind) at \(e): \(bad.description)")
            }
        }
        // A fade 3 pt early or late (a sixth of its width) fails too, wherever the head is cut.
        var tried = 0
        for e in stride(from: CGFloat(0.02), to: 1, by: 0.02) where tried < 3 {
            await Task.yield() // between frames: the run's other main-actor tests go on (see aLongHostCrossesOverDrawnOnce)
            pill.setCollapseOutset(1 + e * 160, widening: e, wideWidth: 560)
            let frame = renderer.render()
            guard let good = HostCheck(pill: pill, renderer: renderer, frame: frame, widening: e, restingOrigin: restingOrigin),
                  good.hidden > 3 else { continue }
            #expect(good.holds(), "the check failed a good faded frame at \(e): \(good.description)")
            tried += 1
            for error: CGFloat in [-3, 3] {
                let bad = try #require(HostCheck(pill: pill, renderer: renderer, frame: frame, widening: e, restingOrigin: restingOrigin, cutError: error))
                #expect(!bad.holds(), "the check passed a fade \(error) pt off at \(e): \(bad.description)")
            }
        }
        if pill.restingHostFades { #expect(tried > 0, "no frame cut the head far enough to test the fade's check") }
        // Back to the collapse's start after a whole widening and back: the frame as it was.
        pill.setCollapseOutset(1, widening: 0, wideWidth: 560)
        content.window?.layoutIfNeeded()
        let zeroBounds = content.bounds
        let zeroBefore = try #require(zeroBefore3x)
        let zeroAfter = renderer.render()
        #expect(Self.inkDifference(zeroAfter, zeroBefore, in: zeroBounds, most: true) <= Self.same, "the resting frame after a whole widening")
        let restAlone = renderer.render(.only(host))
        if Self.inkDifference(zeroAfter, restAlone, in: zeroBounds, most: true) > Self.same {
            Attachment.record(try #require(zeroAfter.pngData()), named: "\(name)-rest-frame.png")
            Attachment.record(try #require(restAlone.pngData()), named: "\(name)-rest-alone.png")
            Attachment.record(Self.layers(content), named: "\(name)-rest-layers.txt")
        }
        #expect(Self.inkDifference(zeroAfter, restAlone, in: zeroBounds, most: true) <= Self.same, "the resting drawing alone")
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
            for onCoal in [false, true] {
                let a = try #require(AddressPill.compactLeadText(for: url, lead: lead, font: font, onCoal: onCoal))
                let b = try #require(AddressPill.compactLeadText(for: url, lead: lead, font: font, onCoal: onCoal))
                #expect(a.isEqual(to: b), "two \(lead) texts of one host differ (night: \(onCoal))")
            }
        }
    }

    /// Two labels that split a line at any character they allow between them draw it exactly as
    /// one label draws it whole: every glyph once and whole, where letters touch or reach past
    /// their room ("ff", "fj", "/"), with a symbol in the lead, in a font that joins "fi" into
    /// one glyph (never split inside it), and in a line of two fonts. Each part draws nothing of
    /// the other's.
    @Test(arguments: ["words", "symbol", "none", "ligatures", "mixed"])
    func twoPartsOfALineDrawEveryGlyphOnce(lead: String) async throws {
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
                await Task.yield() // between splits: the run's other main-actor tests go on (see aLongHostCrossesOverDrawnOnce)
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

    /// Starting the crossover cold while fully collapsed (a whole host whose resting width narrows
    /// under the collapsed bar): the host's strips are loaded once to the full extent the crossover
    /// can need, never reloaded as it expands from 1 to 0, and every interior frame passes HostCheck.
    @Test func aColdStartAtFullCollapseLoadsTheHostOnce() throws {
        let url = try #require(URL(string: "https://www.registrable-domain-a-bit-long.com/page"))
        let reference = pill(width: 226, url: url)
        reference.setCollapse(0.5)
        reference.setCollapseOutset(1, widening: 0, wideWidth: 560)
        reference.layoutIfNeeded()
        let referenceHost = try #require(reference.hostLabelView as? HostLabel)
        let scale = max(referenceHost.contentScaleFactor, 1)
        let expectedRest = try Self.restingOrigin(
            of: referenceHost, in: Renderer(content: try #require(referenceHost.superview)), scale: scale
        )
        reference.removeFromSuperview()

        let pill = pill(width: 420, url: url)
        try #require(pill.restingHostScale == 1 && !pill.restingHostFades, "the host starts whole at rest")
        let host = try #require(pill.hostLabelView as? HostLabel)
        let content = try #require(host.superview)
        let renderer = Renderer(content: content)
        pill.setCollapse(1)
        pill.setCollapseOutset(161, widening: 1, wideWidth: 560)
        pill.layoutIfNeeded()
        try #require(pill.wideHostView == nil, "a whole host starts no crossover at full collapse")
        // Narrow the resting width while collapsed so the host now fades at rest and needs crossover.
        pill.frame.size.width = 226
        pill.setNeedsLayout()
        pill.layoutIfNeeded()
        window.updateTraitsIfNeeded()
        pill.layoutIfNeeded()
        try #require(pill.restingHostFades, "the narrowed rest fades the host")
        try #require(pill.wideHostView != nil, "narrowing under full collapse starts the crossover")
        // Capture the load count after the narrowed pill finishes layout and display at e = 1:
        // `applyHostWidening` prepares `hostReveal` at full collapse, so it must already be > 0
        // and stay unchanged after every later expansion frame.
        pill.setCollapseOutset(161, widening: 1, wideWidth: 560)
        pill.layoutIfNeeded()
        _ = renderer.render(scale: scale)
        let loadsBefore = pill.hostRevealLoadsForTest
        try #require(loadsBefore > 0, "the host reveal was not loaded at full collapse (e = 1)")
        var failing: [String] = []
        for step in stride(from: 49, through: 0, by: -1) {
            let e = CGFloat(step) / 50
            pill.setCollapseOutset(step == 0 ? 1 : 1 + e * 160, widening: e, wideWidth: 560)
            if step == 0 {
                pill.layoutIfNeeded()
                #expect(pill.hostRevealLoadsForTest == loadsBefore,
                        "hostReveal reloaded at e = 0: \(pill.hostRevealLoadsForTest - loadsBefore) extra loads (from \(loadsBefore) to \(pill.hostRevealLoadsForTest))")
                continue
            }
            let frame = renderer.render(scale: scale)
            #expect(pill.hostRevealLoadsForTest == loadsBefore,
                    "hostReveal reloaded at e = \(e): \(pill.hostRevealLoadsForTest - loadsBefore) extra loads (from \(loadsBefore) to \(pill.hostRevealLoadsForTest))")
            guard let check = HostCheck(pill: pill, renderer: renderer, frame: frame, widening: e, restingOrigin: expectedRest, scale: scale) else {
                failing.append("e \(e): HostCheck nil")
                continue
            }
            if !check.holds() {
                if failing.count < 2 { check.record(frame, named: String(format: "cold-start-miss-e%03d", Int((e * 100).rounded()))) }
                failing.append("e \(e): \(check.description)")
            }
        }
        let measuredRest = try Self.restingOrigin(of: host, in: renderer, scale: scale)
        #expect(abs(measuredRest - expectedRest) <= 1 / scale, "measured rest \(measuredRest) vs \(expectedRest)")
        #expect(pill.hostRevealLoadsForTest == loadsBefore,
                "hostReveal reloaded during expansion: \(pill.hostRevealLoadsForTest - loadsBefore) extra loads (from \(loadsBefore) to \(pill.hostRevealLoadsForTest))")
        #expect(failing.isEmpty, "interior frames failed HostCheck on cold-start expansion: \(failing)")
    }

    /// Beginning the crossover while fully collapsed still starts the leading edge from the
    /// resting origin (never from the widened glass's centred label), and resizing the resting
    /// width mid-crossover moves the edge to follow the new rest.
    @Test func theEdgeStartsFromTheRestWhateverTheGlassWasWhenTheCrossoverBegan() throws {
        let url = try #require(URL(string: "http://example-site.com/"))
        let pill = pill(width: 340, url: url, notSecure: true)
        pill.setReload(.hidden)
        pill.setPageAppearance(.hidden, isOwn: false, menu: nil, animated: false)
        pill.setNeedsLayout()
        pill.layoutIfNeeded()
        try #require(pill.restingHostText?.string.contains("Not Secure") == true, "the full warning fits whole at the starting rest")
        try #require(pill.restingHostScale == 1 && !pill.restingHostFades)
        let host = try #require(pill.hostLabelView as? HostLabel)
        let content = try #require(host.superview)
        let renderer = Renderer(content: content)
        let scale = max(host.contentScaleFactor, 1)
        let inset = pill.hostInsetForTest

        // Collapse fully while whole, then narrow the resting width so crossover begins while collapsed.
        pill.setCollapse(1)
        pill.setCollapseOutset(161, widening: 1, wideWidth: 560)
        pill.layoutIfNeeded()
        try #require(pill.wideHostView == nil)
        pill.frame.size.width = 190
        pill.setNeedsLayout()
        pill.layoutIfNeeded()
        try #require(pill.wideHostView != nil, "narrowing under full collapse starts the crossover")

        // Expand to e = 0.02 without having visited widening 0 since narrowing.
        let eStart: CGFloat = 0.02
        pill.setCollapseOutset(1 + eStart * 160, widening: eStart, wideWidth: 560)
        let reportedLeft1 = pill.restingHostLeftForTest
        let frameAtStart = renderer.render(scale: scale)
        let check1 = try #require(
            HostCheck(pill: pill, renderer: renderer, frame: frameAtStart, widening: eStart, restingOrigin: reportedLeft1, scale: scale)
        )
        #expect(check1.holds(), "cold-start frame at e = 0.02 failed HostCheck: \(check1.description)")

        // Measure the independent resting origin at widening 0 after the narrowing.
        pill.setCollapseOutset(0)
        pill.layoutIfNeeded()
        let restingOrigin1 = try Self.restingOrigin(of: host, in: renderer, scale: scale)
        #expect(abs(reportedLeft1 - restingOrigin1) <= 1 / scale,
                "cold-start restingHostLeft \(reportedLeft1) differed from independent resting origin \(restingOrigin1)")
        #expect(abs(check1.edge - restingOrigin1) <= 0.5,
                "edge at e = 0.02 (\(check1.edge)) was not within 0.5 pt of independent resting origin \(restingOrigin1)")

        // Now resize the resting width mid-crossover (while the crossover stays active) and verify
        // the edge immediately follows the new rest without returning to widening 0 first.
        let eMid: CGFloat = 0.2
        pill.setCollapseOutset(1 + eMid * 160, widening: eMid, wideWidth: 560)
        pill.frame.size.width = 240
        pill.setNeedsLayout()
        pill.layoutIfNeeded()
        try #require(pill.wideHostView != nil, "crossover stays active at the resized resting width")
        let reportedLeft2 = pill.restingHostLeftForTest
        let frameAfterResize = renderer.render(scale: scale)
        let check2 = try #require(
            HostCheck(pill: pill, renderer: renderer, frame: frameAfterResize, widening: eMid, restingOrigin: reportedLeft2, scale: scale)
        )
        #expect(check2.holds(), "resized mid-crossover frame failed HostCheck: \(check2.description)")

        pill.setCollapseOutset(0)
        pill.layoutIfNeeded()
        let restingOrigin2 = try Self.restingOrigin(of: host, in: renderer, scale: scale)
        #expect(abs(restingOrigin2 - restingOrigin1) > 10,
                "resizing the rest did not move its origin enough: \(restingOrigin1) -> \(restingOrigin2)")
        #expect(abs(reportedLeft2 - restingOrigin2) <= 1 / scale,
                "mid-crossover restingHostLeft \(reportedLeft2) did not follow new resting origin \(restingOrigin2)")
        let expectedEdge2 = restingOrigin2 + (inset - restingOrigin2) * eMid
        #expect(abs(check2.edge - expectedEdge2) <= 0.5,
                "mid-crossover edge \(check2.edge) did not follow new rest's edge \(expectedEdge2)")
    }

    /// A private pill showing long Hebrew search words crosses over whole (never through the
    /// left-to-right shared host reveal), and mid-crossover the frame's ink spans the whole query.
    @Test func aPrivateHebrewSearchCrossesOverWhole() throws {
        let query = "שלום עולם חיפוש ארוך בעברית בשורת הכתובת"
        let pill = AddressPill(frame: CGRect(x: 20, y: 80, width: 226, height: ChromeGeometry.pillHeight))
        window.addSubview(pill)
        defer { pill.removeFromSuperview() }
        pill.isPrivateTint = true
        pill.setPrivate(true)
        pill.fitsNarrowRow = true
        pill.searchQuery = { _ in query }
        pill.display(url: URL(string: "https://www.google.com/search?q=x"))
        pill.setReload(.reload)
        pill.setNeedsLayout()
        pill.layoutIfNeeded()
        try #require(pill.restingHostFades || pill.restingHostScale < 1, "the resting pill cannot draw the Hebrew query whole")
        let host = try #require(pill.hostLabelView as? HostLabel)
        let content = try #require(host.superview)
        let renderer = Renderer(content: content, lightLetters: true)
        let scale = max(host.contentScaleFactor, 1)

        // Draw the bare query alone at the host's font to measure its standalone inked width.
        let standalone = UILabel()
        standalone.attributedText = NSAttributedString(
            string: query, attributes: [.font: try #require(host.font), .foregroundColor: UIColor.black]
        )
        let querySize = standalone.intrinsicContentSize
        standalone.frame = CGRect(x: 0, y: 0, width: ceil(querySize.width), height: ceil(querySize.height))
        window.addSubview(standalone)
        defer { standalone.removeFromSuperview() }
        standalone.contentScaleFactor = scale
        standalone.setNeedsDisplay()
        standalone.layer.displayIfNeeded()
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        let queryAlone = UIGraphicsImageRenderer(bounds: standalone.bounds, format: format).image { context in
            UIColor.white.setFill()
            context.fill(standalone.bounds)
            standalone.layer.render(in: context.cgContext)
        }
        let querySpan = Self.inkedSpan(queryAlone)
        try #require(querySpan > 100, "the standalone Hebrew query rendered too little ink: \(querySpan)")

        pill.setCollapse(1)
        // Find an interior widening where the whole-crossfade fallback is mid-crossover with the
        // small pill's drawing fully opaque inside the glass (`crossover >= 0.5`).
        // Pick `crossover >= 0.89` (still strictly mid-crossover) so the resting label's alpha
        // (`<= 0.22`) is below the band threshold and cannot mask missing glyphs in `wide`.
        var midE: CGFloat?
        for step in 1..<20 {
            let e = CGFloat(step) / 20
            pill.setCollapseOutset(240 * e, widening: e, wideWidth: 706)
            if let crossover = pill.hostCrossoverForTest, crossover >= 0.89, crossover < 1 {
                midE = e
                break
            }
        }
        let e = try #require(midE, "the private Hebrew search never reached mid-crossover")
        let wide = try #require(pill.wideHostView as? HostLabel)
        #expect(!pill.hostSharedForTest, "at \(e): private Hebrew search must use the whole-crossfade fallback")
        #expect(pill.wideHostTailView == nil, "at \(e): hostReveal must stay hidden in the fallback")
        let revealsHidden = content.subviews.compactMap { $0 as? HostReveal }.allSatisfy { $0.isHidden }
        #expect(revealsHidden, "at \(e): every HostReveal must stay hidden in the fallback")
        #expect(pill.hostRevealSourceForTest.part == .whole,
                "at \(e): hostRevealSourceForTest must report no shared part")
        let frame = renderer.render(scale: scale)
        let wideAlone = renderer.render(.only(wide), scale: scale)
        let frameSpan = Self.inkedSpan(frame)
        let wideSpan = Self.inkedSpan(wideAlone)
        #expect(frameSpan >= 0.9 * querySpan,
                "at \(e): frame ink span \(frameSpan) covered less than 90% of query width \(querySpan)")
        #expect(frameSpan >= 0.9 * wideSpan,
                "at \(e): frame ink span \(frameSpan) covered less than 90% of wide drawing width \(wideSpan)")
        // Compare the query's region column by column against an independent standalone render of
        // the fixture's `query` string at the host font, scaled by `wide`'s current scale and
        // registered by its rightmost inked column (RTL query sits at the right end of the line).
        let crossover = try #require(pill.hostCrossoverForTest)
        let fallbackAlpha = Double(min(1, 2 * crossover))
        #expect(abs(wide.alpha - CGFloat(fallbackAlpha)) < 0.000_1,
                "at \(e): wide alpha \(wide.alpha) differed from fallback spec \(fallbackAlpha)")
        let wideText = try #require(wide.attributedText)
        let hostLength = try #require(wide.hostLength)
        let prefixLength = wideText.length - hostLength
        try #require(prefixLength > 0, "at \(e): private Hebrew search missing private prefix")
        try #require(wide.drawing != nil, "at \(e): wide host label has no drawing")
        let firstWidePx = try #require(Self.firstInkedColumn(wideAlone), "at \(e): wideAlone rendered no ink")
        struct QueryBands {
            let firstQueryPx: Int
            let lastQueryPx: Int
            let checked: Int
            let missing: [String]
            let maxMissingRun: Int
            var present: Int { checked - missing.count }
            var presentFraction: Double { checked > 0 ? Double(present) / Double(checked) : 0 }
            var passes: Bool { checked >= 20 && presentFraction >= 0.8 && maxMissingRun <= 1 }
        }
        func lastInkedColumn(_ image: UIImage) -> Int? {
            let pixels = Self.gray(image)
            let w = image.cgImage!.width, h = image.cgImage!.height
            return (0..<w).reversed().first { px in
                (0..<h).contains { py in 1 - Double(pixels[py * w + px]) / 255 > Self.inked }
            }
        }
        func checkQuery(in candidate: UIImage, validatePlacement: Bool = false) throws -> QueryBands {
            let queryFont = try #require(wide.font)
            let refLabel = HostLabel()
            refLabel.overrideUserInterfaceStyle = .light
            refLabel.font = queryFont
            refLabel.attributedText = NSAttributedString(
                string: query, attributes: [.font: queryFont, .foregroundColor: UIColor.label]
            )
            refLabel.hostLength = (query as NSString).length
            let refSize = refLabel.intrinsicContentSize
            refLabel.frame = CGRect(x: 0, y: 0, width: ceil(refSize.width) + 2, height: ceil(refSize.height) + 2)
            window.addSubview(refLabel)
            defer { refLabel.removeFromSuperview() }
            refLabel.updateTraitsIfNeeded()
            refLabel.contentScaleFactor = scale
            refLabel.layoutIfNeeded()
            var refLocal = UIImage()
            refLabel.traitCollection.performAsCurrent {
                refLabel.setNeedsDisplay()
                refLabel.layer.displayIfNeeded()
                let refLocalFormat = UIGraphicsImageRendererFormat()
                refLocalFormat.scale = scale
                refLocal = UIGraphicsImageRenderer(bounds: refLabel.bounds, format: refLocalFormat).image { context in
                    UIColor.white.setFill()
                    context.fill(refLabel.bounds)
                    refLabel.layer.render(in: context.cgContext)
                }
            }
            let refLocalLastPx = try #require(lastInkedColumn(refLocal), "at \(e): standalone query reference rendered no ink")
            let candidateLastPx = try #require(lastInkedColumn(candidate), "at \(e): candidate frame rendered no ink")
            let refScale = wide.transform.a * (wide.drawing?.scale ?? 1)
            try #require(refScale > 0, "at \(e): non-positive wide scale \(refScale)")
            let drawW = refLocal.size.width * refScale
            let drawH = refLocal.size.height * refScale
            let drawX = CGFloat(candidateLastPx + 1) / scale - CGFloat(refLocalLastPx + 1) / scale * refScale
            let drawY = (content.bounds.height - drawH) / 2
            let placedFormat = UIGraphicsImageRendererFormat()
            placedFormat.scale = scale
            let queryRef = UIGraphicsImageRenderer(bounds: content.bounds, format: placedFormat).image { context in
                UIColor.white.setFill()
                context.fill(content.bounds)
                refLocal.draw(in: CGRect(x: drawX, y: drawY, width: drawW, height: drawH))
            }
            let refPixels = Self.gray(queryRef)
            let refW = queryRef.cgImage!.width, refH = queryRef.cgImage!.height
            let firstQueryPx = try #require(Self.firstInkedColumn(queryRef), "at \(e): query reference rendered no ink")
            let lastQueryPx = try #require(lastInkedColumn(queryRef), "at \(e): query reference had no last inked column")
            if validatePlacement {
                try #require(firstQueryPx > firstWidePx,
                             "at \(e): query reference did not exclude private prefix (\(firstQueryPx) <= \(firstWidePx))")
                try #require(Self.inkedSpan(queryRef) >= 0.9 * querySpan * refScale,
                             "at \(e): query reference span \(Self.inkedSpan(queryRef)) covered less than 90% of scaled query width \(querySpan * refScale)")
            }
            let gotPixels = Self.gray(candidate)
            let bandPx = max(1, Int((2 * scale).rounded()))
            var checked = 0
            var missing: [String] = []
            var missingRun = 0
            var maxMissingRun = 0
            var x = firstQueryPx
            while x <= lastQueryPx {
                let xEnd = min(lastQueryPx + 1, x + bandPx)
                var refInk = 0.0, gotInk = 0.0
                for px in x..<xEnd {
                    for py in 0..<refH {
                        let idx = py * refW + px
                        refInk = max(refInk, 1 - Double(refPixels[idx]) / 255)
                        gotInk = max(gotInk, 1 - Double(gotPixels[idx]) / 255)
                    }
                }
                if refInk > Self.inked {
                    checked += 1
                    let required = fallbackAlpha * 0.5 * refInk
                    if gotInk < required {
                        missing.append(String(format: "x %.1f..%.1f: got %.3f < %.3f (ref %.3f, alpha %.2f)",
                                              CGFloat(x) / scale, CGFloat(xEnd) / scale, gotInk, required, refInk, fallbackAlpha))
                        missingRun += 1
                        maxMissingRun = max(maxMissingRun, missingRun)
                    } else {
                        missingRun = 0
                    }
                }
                x = xEnd
            }
            return QueryBands(firstQueryPx: firstQueryPx, lastQueryPx: lastQueryPx, checked: checked, missing: missing, maxMissingRun: maxMissingRun)
        }
        let bands = try checkQuery(in: frame, validatePlacement: true)
        try #require(bands.checked >= 20, "at \(e): too few inked 2-pt query bands checked (\(bands.checked))")
        #expect(bands.passes,
                "at \(e): Hebrew query missing ink in \(bands.missing.count) of \(bands.checked) 2-pt bands (\(Int((bands.presentFraction * 100).rounded()))% present, max missing run \(bands.maxMissingRun)): \(bands.missing.prefix(5))")
        // Shared-failure mutation: clearing a single interior word (or ~10% interior run when
        // there are no spaces) of the production query's attributes before building the reference
        // and rendering the frame must fail the consecutive missing-band run bound.
        let shortWordBands: QueryBands = try {
            let querySlice = (wideText.string as NSString).substring(with: NSRange(location: prefixLength, length: hostLength))
            var wordRanges: [NSRange] = []
            var wordStart: String.Index?
            for idx in querySlice.indices {
                if querySlice[idx].isWhitespace {
                    if let start = wordStart {
                        wordRanges.append(NSRange(start..<idx, in: querySlice))
                        wordStart = nil
                    }
                } else if wordStart == nil {
                    wordStart = idx
                }
            }
            if let start = wordStart {
                wordRanges.append(NSRange(start..<querySlice.endIndex, in: querySlice))
            }
            let localRange: NSRange
            if wordRanges.count >= 3 {
                localRange = wordRanges[wordRanges.count / 2]
            } else {
                let count = querySlice.count
                let runLen = min(max(2, Int((Double(count) * 0.1).rounded())), max(1, count - 2))
                let startOffset = min(max(1, Int((Double(count) * 0.45).rounded())), max(1, count - runLen - 1))
                let start = querySlice.index(querySlice.startIndex, offsetBy: startOffset)
                let end = querySlice.index(start, offsetBy: runLen)
                localRange = NSRange(start..<end, in: querySlice)
            }
            let shortRange = NSRange(location: prefixLength + localRange.location, length: localRange.length)
            let mutatedText = NSMutableAttributedString(attributedString: wideText)
            mutatedText.addAttribute(.foregroundColor, value: UIColor.clear, range: shortRange)
            wide.attributedText = mutatedText
            wide.setNeedsDisplay()
            wide.layer.displayIfNeeded()
            defer {
                wide.attributedText = wideText
                wide.setNeedsDisplay()
                wide.layer.displayIfNeeded()
            }
            let shortWordFrame = renderer.render(scale: scale)
            return try checkQuery(in: shortWordFrame)
        }()
        #expect(!shortWordBands.passes,
                "at \(e): column-band check passed a frame whose production query had an interior word cleared (\(shortWordBands.present) of \(shortWordBands.checked) bands present, max missing run \(shortWordBands.maxMissingRun))")
        // Shared-failure mutation: clearing the interior third of the production query's attributes
        // before building the reference and rendering the frame must fail the check.
        let transparentBands: QueryBands = try {
            let mutatedText = NSMutableAttributedString(attributedString: wideText)
            let third = hostLength / 3
            let interiorRange = NSRange(location: prefixLength + third, length: third)
            mutatedText.addAttribute(.foregroundColor, value: UIColor.clear, range: interiorRange)
            wide.attributedText = mutatedText
            wide.setNeedsDisplay()
            wide.layer.displayIfNeeded()
            defer {
                wide.attributedText = wideText
                wide.setNeedsDisplay()
                wide.layer.displayIfNeeded()
            }
            let transparentFrame = renderer.render(scale: scale)
            return try checkQuery(in: transparentFrame)
        }()
        #expect(!transparentBands.passes,
                "at \(e): column-band check passed a frame whose production query had its interior third cleared (\(transparentBands.present) of \(transparentBands.checked) bands present)")
        // Mutation: whiting out the middle third of the query in the frame must fail.
        let queryMinX = CGFloat(bands.firstQueryPx) / scale
        let queryMaxX = CGFloat(bands.lastQueryPx + 1) / scale
        let queryWidth = queryMaxX - queryMinX
        let middleThird = CGRect(x: queryMinX + queryWidth / 3, y: 0, width: queryWidth / 3, height: content.bounds.height)
        let frameFormat = UIGraphicsImageRendererFormat()
        frameFormat.scale = scale
        let whitedOut = UIGraphicsImageRenderer(bounds: content.bounds, format: frameFormat).image { context in
            frame.draw(at: .zero)
            UIColor.white.setFill()
            context.fill(middleThird)
        }
        let mutatedBands = try checkQuery(in: whitedOut)
        #expect(!mutatedBands.passes,
                "at \(e): column-band check passed a frame with the middle third of the Hebrew query whited out (\(mutatedBands.present) of \(mutatedBands.checked) bands present)")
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
