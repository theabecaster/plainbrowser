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
                Attachment.record(([measures] + label.headMappingsForTest).joined(separator: "\n"), named: "\(name)-\(Int(scale))x-mappings.txt")
                // Which of the canvas's text settings the stock label's context holds: each tried
                // alone, the miss it leaves (measurement only).
                var tried: [String] = []
                for (key, values) in [("direct", [1, 2]), ("text", [1, 2]), ("interpolation", [0, 1, 2, 3, 4]), ("position", [0, 1]), ("quantize", [0, 1]), ("smooth", [0, 1])] {
                    for value in values {
                        HostLabel.Canvas.settingsForTest = [key: value]
                        let (miss, _) = Self.compare(Self.render(label, scale: scale), theirs)
                        tried.append(String(format: "%@ %d: %.4f", key, value, miss))
                    }
                }
                HostLabel.Canvas.settingsForTest = [:]
                Attachment.record(tried.joined(separator: "\n"), named: "\(name)-\(Int(scale))x-settings.txt")
            }
            #expect(ink > 0.3, "\(name) at \(scale)x: a render holds only \(ink) ink (both labels must draw)")
            #expect(most <= Self.allowed(name), "\(name) at \(scale)x: \(most) from a stock label's pixels")
        }
    }

    /// A pill mid-crossover with a faded head unwinding (every kind of host drawing at once): each
    /// trait that changes the line's pixels draws every host label again, its head's unwinding
    /// drawings too, and a new screen scale is theirs as well. Text size, bold text, dark,
    /// increased contrast, the private tint, and the display's scale (a window moved to another
    /// screen).
    @Test(arguments: ["text size", "bold text", "dark", "increased contrast", "tint", "display scale"])
    func everyTraitThatChangesItsPixelsDrawsItAgain(trait: String) throws {
        window.traitOverrides.userInterfaceStyle = .light
        window.traitOverrides.preferredContentSizeCategory = .large
        window.traitOverrides.legibilityWeight = .regular
        window.traitOverrides.accessibilityContrast = .normal
        let startScale = window.traitCollection.displayScale == 3 ? 3.0 : 2.0
        window.traitOverrides.displayScale = startScale
        let pill = AddressPill(frame: CGRect(x: 100, y: 80, width: 226, height: ChromeGeometry.pillHeight))
        window.addSubview(pill)
        defer { pill.removeFromSuperview() }
        let url = URL(string: "https://www.a-registrable-domain-too-long-for-the-resting-pill.com/page")
        pill.display(url: url)
        pill.setReload(.reload)
        pill.setNeedsLayout()
        pill.layoutIfNeeded()
        try #require(pill.restingHostFades, "the rest fades the host's head")
        pill.setCollapse(0.5)
        // Mid-crossover (the shared drawing shows only then; at either rest one label shows alone).
        for step in 5..<20 {
            let e = CGFloat(step) / 20
            pill.setCollapseOutset(1 + e * 160, widening: e, wideWidth: 560)
            if let crossover = pill.hostCrossoverForTest, crossover > 0.2, crossover < 0.8 { break }
        }
        let content = try #require(pill.hostLabelView.superview)
        func labels() -> [HostLabel] { content.subviews.compactMap { $0 as? HostLabel }.filter { !$0.isHidden } }
        func display() {
            window.updateTraitsIfNeeded()
            window.layoutIfNeeded()
            for label in labels() {
                label.layer.displayIfNeeded()
                for view in label.subviews { view.layer.displayIfNeeded() }
            }
        }
        display()
        try #require(labels().contains { $0.headFade != nil && $0.headUnwindDrawCountForTest > 0 }, "no head unwinds mid-crossover")
        let before = Dictionary(uniqueKeysWithValues: labels().map { (ObjectIdentifier($0), ($0.drawCountForTest, $0.headUnwindDrawCountForTest)) })
        let newScale: CGFloat = startScale == 3 ? 2 : 3
        switch trait {
        case "text size": window.traitOverrides.preferredContentSizeCategory = .extraLarge
        case "bold text": window.traitOverrides.legibilityWeight = .bold
        case "dark": window.traitOverrides.userInterfaceStyle = .dark
        case "increased contrast": window.traitOverrides.accessibilityContrast = .high
        case "tint": pill.setPrivate(true)
        default: window.traitOverrides.displayScale = newScale
        }
        display()
        var failing: [String] = []
        for label in labels() {
            let name = "'\(label.attributedText?.string ?? "")' \(label.part)"
            let was = before[ObjectIdentifier(label)] ?? (0, 0)
            if label.drawCountForTest <= was.0 { failing.append("\(name) did not draw again") }
            if label.headFade != nil, label.headUnwindDrawCountForTest < was.1 + 2 { failing.append("\(name)'s head did not draw again") }
            if trait == "display scale" {
                if label.contentScaleFactor != newScale { failing.append("\(name) at scale \(label.contentScaleFactor)") }
                if label.headUnwindScalesForTest.contains(where: { $0 != newScale }) {
                    failing.append("\(name)'s head at scale \(label.headUnwindScalesForTest)")
                }
            }
        }
        #expect(failing.isEmpty, "\(trait): \(failing)")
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
