#if canImport(UIKit)
@testable import TabGalleryUI
import Testing
import UIKit

/// The switcher's bar at every text size: "Done" is whole, on the narrowest screen too, and the
/// bar stays on it (it read "D…" at the accessibility sizes, 2026-12-21).
@MainActor
struct GalleryBarTextFitTests {
    @Test(arguments: [
        UIContentSizeCategory.large, .extraExtraExtraLarge, .accessibilityMedium, .accessibilityExtraLarge,
        .accessibilityExtraExtraExtraLarge,
    ], [CGFloat(375), 402])
    func doneIsWhole(category: UIContentSizeCategory, width: CGFloat) throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: width, height: 800))
        window.traitOverrides.preferredContentSizeCategory = category
        window.isHidden = false
        defer { window.isHidden = true }
        let bar = GalleryBottomBar()
        bar.showsPrivateButton = true
        window.addSubview(bar)
        window.layoutIfNeeded()
        let size = bar.fit(width: width)
        bar.frame = CGRect(origin: CGPoint(x: (width - size.width) / 2, y: 0), size: size)
        bar.layoutIfNeeded()
        #expect(size.width <= width, "the bar is \(size.width) pt wide")
        let label = try #require(bar.doneButton.titleLabel)
        let needed = NSAttributedString(string: "Done", attributes: [.font: label.font!]).size().width
        #expect(label.bounds.width + 0.5 >= needed, "Done needs \(needed), has \(label.bounds.width)")
        let capped = UIFont.preferredFont(
            forTextStyle: .headline,
            compatibleWith: UITraitCollection(preferredContentSizeCategory: category > .extraExtraExtraLarge ? .extraExtraExtraLarge : category)
        )
        #expect(label.font.pointSize == capped.pointSize)
        #expect(bar.doneButton.showsLargeContentViewer && bar.doneButton.largeContentTitle == "Done")
    }
}
#endif
