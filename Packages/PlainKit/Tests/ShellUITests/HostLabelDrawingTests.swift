#if canImport(UIKit)
import BrowserCore
import DesignSystem
@testable import ShellUI
import Testing
import UIKit

/// A host label draws its line itself, at rest and in motion (`HostLabel.Canvas`, one
/// rasterizer for the line and its faded head): what UIKit's own label gave it must hold. Its
/// pixels at rest are a stock label's, whatever the script or direction; it draws again on every
/// trait that changes them; VoiceOver and the large content viewer get what a stock label gives.
@MainActor
struct HostLabelDrawingTests {
    private let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 600, height: 200))

    /// The crossover check's tolerance (`AddressPillCollapseTests.HostCheck.tolerance`): rounding.
    private static let tolerance = 8.0 / 255

    /// Where a host at rest may differ from a stock label past rounding: each host's worst pixel
    /// in run 16 (e6e38eefd, 2x and 3x) plus a margin, per the lead's ruling of 2026-12-11 (a
    /// residual below perception is bounded, and the strips beside dev's go to the lead). Emoji:
    /// 0.247 at 2x, 0.267 at 3x, the color glyph images resampled (their places equal). Arabic:
    /// 0.792 at 2x, 0.722 at 3x, one mark's pixels. Drawing the string straight into the layer,
    /// as a Core Text line, or by UILabel's own drawText in this label leaves misses of the same
    /// order (0.25 to 1). Every other host: rounding only.
    private static func allowed(_ name: String) -> Double {
        switch name {
        case "emoji", "emoji-sequence": 0.30
        case "arabic": 0.85
        default: tolerance
        }
    }

    /// Lines in each script and direction a host can be shown in, each at rest whole: the label's
    /// pixels and a stock label's with the same text, frame and scale, the line where both set it.
    @Test(arguments: [
        ("latin", "apple.com", false),
        ("emoji", "🍕🍕.ws", false),
        ("emoji-sequence", "👨‍👩‍👧.ws", false),
        ("cyrillic", "пример.рф", false),
        ("chinese", "例子.中国", false),
        ("arabic", "مثال.إختبار", false),
        ("hebrew-rtl", "דוגמה.ישראל", true),
        ("latin-rtl", "apple.com", true),
    ] as [(String, String, Bool)])
    func aHostAtRestDrawsAsAStockLabel(name: String, host: String, rightToLeft: Bool) throws {
        let font = UIFont.preferredFont(forTextStyle: .body)
        let text = NSAttributedString(string: host, attributes: [.font: font, .foregroundColor: UIColor.black])
        let stock = UILabel()
        stock.attributedText = text
        stock.textAlignment = .left
        let size = stock.intrinsicContentSize
        // As wide as the line, so it starts at the label's start in both; as tall as a stock
        // label sets it (a fraction of a pixel over whole, as in the pill).
        let frame = CGRect(x: 0, y: 0, width: ceil(size.width), height: size.height)
        let label = HostLabel(frame: frame)
        label.font = font
        label.textAlignment = .center
        label.contentMode = .center
        label.attributedText = text
        label.hostLength = text.length
        stock.frame = frame
        for view in [label, stock] {
            view.semanticContentAttribute = rightToLeft ? .forceRightToLeft : .unspecified
            window.addSubview(view)
        }
        defer {
            label.removeFromSuperview()
            stock.removeFromSuperview()
        }
        let drawing = try #require(label.drawing, "a host label draws its own line")
        try #require(label.fit == nil, "the line fits whole: \(drawing.inkWidth) in \(frame.width)")
        for scale: CGFloat in [2, 3] {
            let ours = Self.render(label, scale: scale), theirs = Self.render(stock, scale: scale)
            let (most, ink) = Self.compare(ours, theirs)
            if most > Self.allowed(name) {
                Attachment.record(try #require(ours.pngData()), named: "\(name)-\(Int(scale))x-host-label.png")
                Attachment.record(try #require(theirs.pngData()), named: "\(name)-\(Int(scale))x-stock-label.png")
                let measures = "frame \(frame) line height \(drawing.height) baseline \(drawing.baseline) size \(text.size()) "
                    + "stock text rect \(stock.textRect(forBounds: frame, limitedToNumberOfLines: 1)) line origin \(label.lineOrigin)"
                Attachment.record(measures, named: "\(name)-\(Int(scale))x-measures.txt")
            }
            #expect(ink > 0.3, "\(name) at \(scale)x: a render holds only \(ink) ink (both labels must draw)")
            #expect(most <= Self.allowed(name), "\(name) at \(scale)x: \(most) from a stock label's pixels")
        }
    }

    nonisolated private static let traitCases: [(String, String, String, Bool)] = [
        "text size", "bold text", "dark", "increased contrast", "tint", "display scale",
    ].flatMap { trait in
        [
            (trait, "faded", "https://www.a-registrable-domain-too-long-for-the-resting-pill.com/page", false),
            (trait, "warning", "http://registrable-domain-a-bit-long.com/", true),
        ]
    }

    /// A pill mid-crossover with a faded head being revealed (both a plain faded host and a
    /// warning host with both lead reveals): each trait that changes the line's pixels draws every
    /// host label again, copies every visible reveal again (at the new scale where the scale
    /// changed), keeps the shared crossover running, and renders the same pixels as a fresh pill
    /// built under the new traits. Text size, bold text, dark, increased contrast, the private
    /// tint, and the display's scale (a window moved to another screen).
    @Test(arguments: traitCases)
    func everyTraitThatChangesItsPixelsDrawsItAgain(trait: String, name: String, urlString: String, notSecure: Bool) throws {
        window.traitOverrides.userInterfaceStyle = .light
        window.traitOverrides.preferredContentSizeCategory = .large
        window.traitOverrides.legibilityWeight = .regular
        window.traitOverrides.accessibilityContrast = .normal
        let startScale = window.traitCollection.displayScale == 3 ? 3.0 : 2.0
        window.traitOverrides.displayScale = startScale
        let pill = AddressPill(frame: CGRect(x: 100, y: 80, width: 226, height: ChromeGeometry.pillHeight))
        window.addSubview(pill)
        defer { pill.removeFromSuperview() }
        window.updateTraitsIfNeeded()
        let url = try #require(URL(string: urlString))
        pill.display(url: url, notSecure: notSecure)
        pill.setReload(.reload)
        pill.setNeedsLayout()
        pill.layoutIfNeeded()
        try #require(pill.restingHostFades, "\(trait) (\(name)): the rest fades the host's head")
        pill.setCollapse(0.5)
        // Mid-crossover (the shared drawing shows only then; at either rest one label shows alone).
        var wideningE: CGFloat?
        for step in 5..<20 {
            let e = CGFloat(step) / 20
            pill.setCollapseOutset(1 + e * 160, widening: e, wideWidth: 560)
            if let crossover = pill.hostCrossoverForTest, crossover > 0.2, crossover < 0.8 {
                wideningE = e
                break
            }
        }
        let e = try #require(wideningE, "\(trait) (\(name)): never reached mid-crossover")
        let content = try #require(pill.hostLabelView.superview)
        func labels() -> [HostLabel] { content.subviews.compactMap { $0 as? HostLabel }.filter { !$0.isHidden } }
        func visibleReveals(_ container: UIView) -> [HostReveal] {
            container.subviews.compactMap { $0 as? HostReveal }.filter { !$0.isHidden }
        }
        func display() {
            window.updateTraitsIfNeeded()
            window.layoutIfNeeded()
            for label in labels() { label.layer.displayIfNeeded() }
        }
        display()
        try #require(pill.hostSharedForTest, "\(trait) (\(name)): crossover is not shared before trait change")
        try #require(pill.wideHostTailView != nil, "\(trait) (\(name)): the shared line is not shown mid-crossover")
        if notSecure {
            try #require(pill.restingHostDrawingView !== pill.hostLabelView, "\(trait) (\(name)): resting lead reveal not shown before trait change")
            try #require(pill.smallHostDrawingView != nil && pill.smallHostDrawingView !== pill.wideHostView,
                         "\(trait) (\(name)): small pill lead reveal not shown before trait change")
        }
        let before = Dictionary(uniqueKeysWithValues: labels().map { (ObjectIdentifier($0), $0.drawCountForTest) })
        let loadsBefore = pill.hostRevealLoadsForTest
        let revealLoadsBefore = Dictionary(
            uniqueKeysWithValues: content.subviews.compactMap { $0 as? HostReveal }.map { (ObjectIdentifier($0), $0.loadsForTest) }
        )
        let newScale: CGFloat = startScale == 3 ? 2 : 3
        switch trait {
        case "text size": window.traitOverrides.preferredContentSizeCategory = .extraLarge
        case "bold text": window.traitOverrides.legibilityWeight = .bold
        case "dark": window.traitOverrides.userInterfaceStyle = .dark
        case "increased contrast": window.traitOverrides.accessibilityContrast = .high
        case "tint":
            pill.isPrivateTint = true
            pill.setPrivate(true)
        default: window.traitOverrides.displayScale = newScale
        }
        display()
        // Require the shared crossover is still running with every expected reveal visible.
        try #require(pill.hostSharedForTest, "\(trait) (\(name)): crossover is no longer shared after trait change")
        try #require(pill.wideHostTailView != nil, "\(trait) (\(name)): the shared reveal disappeared after trait change")
        let crossoverAfter = try #require(pill.hostCrossoverForTest, "\(trait) (\(name)): crossover stopped after trait change")
        try #require(crossoverAfter > 0 && crossoverAfter < 1, "\(trait) (\(name)): crossover \(crossoverAfter) left mid-crossover")
        if trait == "tint" {
            #expect(pill.accessibilityLabel == "Private Address", "\(trait) (\(name)): pill did not enter private mode")
            var expectedMark: NSTextAttachment?
            pill.traitCollection.performAsCurrent {
                expectedMark = AddressPill.privateMarkedForTest("example.com", onPage: false)
                    .attribute(.attachment, at: 0, effectiveRange: nil) as? NSTextAttachment
            }
            let mark = try #require(expectedMark, "\(trait) (\(name)): could not build expected private mark")
            let restingText = try #require(pill.restingHostText, "\(trait) (\(name)): resting host text missing")
            let wideText = try #require(pill.wideHostView?.attributedText, "\(trait) (\(name)): wide host text missing")
            #expect(restingText.string.hasPrefix("\u{FFFC} "), "\(trait) (\(name)): resting text missing private mark: \(restingText.string)")
            #expect(restingText.attribute(.attachment, at: 0, effectiveRange: nil) is NSTextAttachment,
                    "\(trait) (\(name)): resting text index 0 has no attachment")
            #expect(wideText.string.hasPrefix("\u{FFFC} "), "\(trait) (\(name)): wide text missing private mark: \(wideText.string)")
            #expect((wideText.attribute(.attachment, at: 0, effectiveRange: nil) as? NSTextAttachment) === mark,
                    "\(trait) (\(name)): wide text index 0 is not the private mark attachment")
        }
        let expectsLeads = notSecure || pill.isPrivateTint
        if expectsLeads {
            try #require(pill.restingHostDrawingView !== pill.hostLabelView, "\(trait) (\(name)): resting lead reveal not shown after trait change")
            try #require(pill.smallHostDrawingView != nil && pill.smallHostDrawingView !== pill.wideHostView,
                         "\(trait) (\(name)): small pill lead reveal not shown after trait change")
        }
        var failing: [String] = []
        for label in labels() {
            let labelName = "'\(label.attributedText?.string ?? "")' \(label.part)"
            if label.drawCountForTest <= before[ObjectIdentifier(label)] ?? 0 { failing.append("\(labelName) did not draw again") }
            if trait == "display scale", label.contentScaleFactor != newScale { failing.append("\(labelName) at scale \(label.contentScaleFactor)") }
        }
        // The shared line and any lead reveals, copied from hidden labels: each copied again, at
        // the new scale where the scale changed.
        if pill.hostRevealLoadsForTest <= loadsBefore { failing.append("the shared line was not copied again") }
        if trait == "display scale", pill.hostRevealScaleForTest != newScale {
            failing.append("the shared line at scale \(pill.hostRevealScaleForTest)")
        }
        let activeReveals = visibleReveals(content)
        let expectedReveals = expectsLeads ? 3 : 1
        if activeReveals.count != expectedReveals {
            failing.append("expected \(expectedReveals) visible reveals, found \(activeReveals.count)")
        }
        for reveal in activeReveals {
            if reveal.loadsForTest <= revealLoadsBefore[ObjectIdentifier(reveal)] ?? 0 {
                failing.append("a visible HostReveal was not copied again")
            }
            if trait == "display scale", reveal.scaleForTest != newScale {
                failing.append("a visible HostReveal at scale \(reveal.scaleForTest)")
            }
        }
        #expect(failing.isEmpty, "\(trait) (\(name)): \(failing)")
        // Compare the mid-crossover render directly against a fresh pill built under the new traits
        // and driven to the same widening, so stale pixels from the old appearance cannot pass.
        let fresh = AddressPill(frame: CGRect(x: 100, y: 80, width: 226, height: ChromeGeometry.pillHeight))
        window.addSubview(fresh)
        defer { fresh.removeFromSuperview() }
        if trait == "tint" {
            fresh.isPrivateTint = true
            fresh.setPrivate(true)
        }
        window.updateTraitsIfNeeded()
        fresh.display(url: url, notSecure: notSecure)
        fresh.setReload(.reload)
        fresh.setNeedsLayout()
        fresh.layoutIfNeeded()
        fresh.setCollapse(0.5)
        fresh.setCollapseOutset(1 + e * 160, widening: e, wideWidth: 560)
        window.updateTraitsIfNeeded()
        window.layoutIfNeeded()
        try #require(fresh.wideHostTailView != nil, "\(trait) (\(name)): fresh pill has no shared reveal mid-crossover")
        let freshContent = try #require(fresh.hostLabelView.superview)
        if trait == "tint" {
            #expect(fresh.accessibilityLabel == "Private Address", "\(trait) (\(name)): fresh pill did not enter private mode")
            let freshResting = try #require(fresh.restingHostText, "\(trait) (\(name)): fresh resting host text missing")
            let freshWide = try #require(fresh.wideHostView?.attributedText, "\(trait) (\(name)): fresh wide host text missing")
            #expect(freshResting.string.hasPrefix("\u{FFFC} "), "\(trait) (\(name)): fresh resting text missing private mark: \(freshResting.string)")
            #expect(freshWide.string.hasPrefix("\u{FFFC} "), "\(trait) (\(name)): fresh wide text missing private mark: \(freshWide.string)")
        }
        #expect(visibleReveals(freshContent).count == expectedReveals,
                "\(trait) (\(name)): fresh pill had \(visibleReveals(freshContent).count) visible reveals, expected \(expectedReveals)")
        let renderScale = trait == "display scale" ? newScale : startScale
        let lightLetters = trait == "dark" || trait == "tint"
        let ours = Self.renderContent(content, scale: renderScale, lightLetters: lightLetters)
        let theirs = Self.renderContent(freshContent, scale: renderScale, lightLetters: lightLetters)
        try #require(ours.cgImage?.width == theirs.cgImage?.width && ours.cgImage?.height == theirs.cgImage?.height,
                     "\(trait) (\(name)): render sizes differ")
        let (most, ink) = Self.compare(ours, theirs)
        if most > Self.tolerance || ink <= 0.3 {
            Attachment.record(try #require(ours.pngData()), named: "trait-\(trait)-\(name)-pill.png")
            Attachment.record(try #require(theirs.pngData()), named: "trait-\(trait)-\(name)-fresh.png")
        }
        #expect(ink > 0.3, "\(trait) (\(name)): render holds only \(ink) ink")
        #expect(most <= Self.tolerance, "\(trait) (\(name)): mid-crossover pixels differ by \(most) from a fresh pill under the new traits")
    }

    /// VoiceOver and the large content viewer get from a host label what they get from a stock
    /// label with its text (the label draws its own line, its text is UIKit's), and the pill's
    /// own element still names the page.
    @Test func voiceOverAndTheLargeContentViewerAreAStockLabels() throws {
        let font = UIFont.preferredFont(forTextStyle: .body)
        for host in ["apple.com", "🍕🍕.ws", "مثال.إختبار"] {
            let text = NSAttributedString(string: host, attributes: [.font: font])
            let label = HostLabel(), stock = UILabel()
            for view in [label, stock] {
                view.attributedText = text
                view.frame = CGRect(x: 0, y: 0, width: 300, height: 22)
            }
            label.hostLength = text.length
            #expect(label.isAccessibilityElement == stock.isAccessibilityElement, "\(host)")
            #expect(label.accessibilityLabel == stock.accessibilityLabel, "\(host)")
            #expect(label.accessibilityValue == stock.accessibilityValue, "\(host)")
            #expect(label.accessibilityTraits == stock.accessibilityTraits, "\(host)")
            #expect(label.showsLargeContentViewer == stock.showsLargeContentViewer, "\(host)")
            #expect(label.largeContentTitle == stock.largeContentTitle, "\(host)")
            #expect(label.largeContentImage == stock.largeContentImage, "\(host)")
        }
        let pill = AddressPill(frame: CGRect(x: 100, y: 80, width: 226, height: ChromeGeometry.pillHeight))
        window.addSubview(pill)
        defer { pill.removeFromSuperview() }
        pill.display(url: URL(string: "https://www.apple.com/iphone"))
        pill.layoutIfNeeded()
        #expect(pill.accessibilityLabel == "Address")
        #expect(pill.accessibilityValue == "https://www.apple.com/iphone")
    }

    /// The label's layer as drawn at `scale`, on white.
    private static func render(_ view: UIView, scale: CGFloat) -> UIImage {
        view.contentScaleFactor = scale
        view.setNeedsDisplay()
        view.layer.displayIfNeeded()
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        return UIGraphicsImageRenderer(bounds: view.bounds, format: format).image { context in
            UIColor.white.setFill()
            context.fill(view.bounds)
            view.layer.render(in: context.cgContext)
        }
    }

    /// The glass's content as the screen's compositor draws it (its reveals composited without
    /// software edge antialiasing), at `scale`, without triggering any redraw on its labels.
    /// Light letters (dark mode, private tint) are rendered on black and inverted to dark on white.
    private static func renderContent(_ content: UIView, scale: CGFloat, lightLetters: Bool) -> UIImage {
        let reveals = content.subviews.compactMap { $0 as? HostReveal }
        for reveal in reveals { reveal.compositedForTest = true }
        defer { for reveal in reveals { reveal.compositedForTest = false } }
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        return UIGraphicsImageRenderer(bounds: content.bounds, format: format).image { context in
            (lightLetters ? UIColor.black : UIColor.white).setFill()
            context.fill(content.bounds)
            content.layer.render(in: context.cgContext)
            if lightLetters {
                UIColor.white.setFill()
                context.fill(content.bounds, blendMode: .difference)
            }
        }
    }

    /// The most two renders differ at a pixel, and the least ink either holds at its darkest (1
    /// black): two blank renders compare as equal, so a comparison needs both inked.
    private static func compare(_ a: UIImage, _ b: UIImage) -> (most: Double, ink: Double) {
        let pa = gray(a), pb = gray(b)
        var most = 0.0, inkA = 0.0, inkB = 0.0
        for (x, y) in zip(pa, pb) {
            most = max(most, abs(Double(x) - Double(y)) / 255)
            inkA = max(inkA, 1 - Double(x) / 255)
            inkB = max(inkB, 1 - Double(y) / 255)
        }
        return (most, min(inkA, inkB))
    }

    private static func gray(_ image: UIImage) -> [UInt8] {
        let cg = image.cgImage!
        let w = cg.width, h = cg.height
        var pixels = [UInt8](repeating: 0, count: w * h)
        let context = CGContext(data: &pixels, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0)!
        context.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        return pixels
    }
}
#endif
