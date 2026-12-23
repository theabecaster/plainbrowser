#if canImport(UIKit)
@testable import TabGalleryUI
import Testing
import UIKit

/// The switcher's bar at every text size: "Done" is whole (it read "D…" at the accessibility
/// sizes, 2026-12-21) or a check mark, and the bar stays in its room (343 pt on the narrowest
/// phone, 288 on one zoomed to 320).
@MainActor
struct GalleryBarTextFitTests {
    @Test(arguments: [
        UIContentSizeCategory.large, .extraExtraExtraLarge, .accessibilityMedium, .accessibilityExtraLarge,
        .accessibilityExtraExtraExtraLarge,
    ], [CGFloat(288), 343, 370, 402])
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
        #expect(bar.doneButton.accessibilityLabel == "Done")
        #expect(bar.doneButton.showsLargeContentViewer && bar.doneButton.largeContentTitle == "Done")
        // The same room again changes nothing.
        let form = bar.squeeze
        #expect(bar.fit(width: width) == size && bar.squeeze == form)
        if width == 402, category == .large { #expect(form == .none) }
        guard !form.doneIsMark else {
            #expect(bar.doneButton.configuration?.title == nil && bar.doneButton.configuration?.image != nil)
            // With room again the word comes back.
            _ = bar.fit(width: 700)
            #expect(bar.squeeze == .none && bar.doneButton.configuration?.title == "Done")
            return
        }
        let label = try #require(bar.doneButton.titleLabel)
        let needed = NSAttributedString(string: "Done", attributes: [.font: label.font!]).size().width
        #expect(label.bounds.width + 0.5 >= needed, "Done needs \(needed), has \(label.bounds.width)")
        let capped = UIFont.preferredFont(
            forTextStyle: .headline,
            compatibleWith: UITraitCollection(preferredContentSizeCategory: category > .extraExtraExtraLarge ? .extraExtraExtraLarge : category)
        )
        #expect(label.font.pointSize == capped.pointSize)
    }
}
#endif
