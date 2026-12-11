#if canImport(UIKit)
import BrowserCore
import DesignSystem
@testable import ShellUI
import Testing
import UIKit

/// Captures only (`TEST_RUNNER_PLAIN_HOST_STRIPS=1`): the pill's host through the widening, for
/// reading by eye beside another build's (the same file runs on both). For each host (Latin long,
/// Latin faded, warning, Arabic, emoji), light and dark, 2x and 3x: one PNG, the pill rendered at
/// each widening below it, stacked. Uses only the pill's long-standing API.
@MainActor
struct HostStripCaptureTests {
    private let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 700, height: 200))

    static let widenings: [CGFloat] = [0, 0.3, 0.5, 0.6, 0.7, 0.8, 0.85, 0.9, 0.95, 1]

    @Test(
        .enabled(if: ProcessInfo.processInfo.environment["PLAIN_HOST_STRIPS"] == "1"),
        arguments: [
            ("latin", "https://www.registrable-domain-a-bit-long.com/page", false),
            ("faded", "https://www.a-registrable-domain-too-long-for-the-resting-pill.com/page", false),
            ("warning", "http://registrable-domain-a-bit-long.com/", true),
            ("arabic", "https://مثال.إختبار/", false),
            ("emoji", "https://🍕🍕.ws/", false),
        ] as [(String, String, Bool)]
    )
    func captureTheHostThroughTheWidening(name: String, url: String, notSecure: Bool) throws {
        for style in [UIUserInterfaceStyle.light, .dark] {
            window.traitOverrides.userInterfaceStyle = style
            let pill = AddressPill(frame: CGRect(x: 20, y: 40, width: 226, height: ChromeGeometry.pillHeight))
            window.addSubview(pill)
            defer { pill.removeFromSuperview() }
            pill.display(url: URL(string: url), notSecure: notSecure)
            pill.setReload(.reload)
            pill.setNeedsLayout()
            pill.layoutIfNeeded()
            pill.setCollapse(0.5)
            for scale: CGFloat in [2, 3] {
                var frames: [UIImage] = []
                for e in Self.widenings {
                    pill.setCollapseOutset(1 + e * 160, widening: e, wideWidth: 560)
                    frames.append(render(pill, scale: scale, dark: style == .dark))
                }
                pill.setCollapseOutset(1, widening: 0, wideWidth: 560)
                let size = CGSize(width: 920, height: frames.reduce(0) { $0 + $1.size.height })
                let format = UIGraphicsImageRendererFormat()
                format.scale = scale
                let strip = UIGraphicsImageRenderer(size: size, format: format).image { _ in
                    var y: CGFloat = 0
                    for frame in frames {
                        frame.draw(at: CGPoint(x: 0, y: y))
                        y += frame.size.height
                    }
                }
                let png = try #require(strip.pngData())
                Attachment.record(png, named: "strip-\(name)-\(style == .dark ? "dark" : "light")-\(Int(scale))x.png")
            }
        }
    }

    /// The pill's glass content as a frame shows it (every layer at this scale), on the window's
    /// own background, 920 points wide with the pill 340 in (the widened glass fits either way;
    /// the strips are cropped to their ink when read).
    private func render(_ pill: AddressPill, scale: CGFloat, dark: Bool) -> UIImage {
        func set(_ view: UIView) {
            if view.contentScaleFactor != scale {
                view.contentScaleFactor = scale
                view.setNeedsDisplay()
            }
            for sub in view.subviews { set(sub) }
        }
        set(pill)
        window.layoutIfNeeded()
        func display(_ view: UIView) {
            view.layer.displayIfNeeded()
            for sub in view.subviews { display(sub) }
        }
        display(pill)
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        let bounds = CGRect(x: 0, y: 0, width: 920, height: ChromeGeometry.pillHeight + 16)
        return UIGraphicsImageRenderer(bounds: bounds, format: format).image { context in
            (dark ? UIColor.black : UIColor.white).setFill()
            context.fill(bounds)
            context.cgContext.translateBy(x: 340, y: 8)
            pill.layer.render(in: context.cgContext)
        }
    }
}
#endif
