#if canImport(UIKit)
import DesignSystem
import UIKit
import WebEngine
import XCTest
@testable import TabGalleryUI

/// Site icons are drawn in their own shape: no box, a contrast plate only for a one-tone mark that
/// would vanish on its ground, a faint plate under the letter (docs/decisions.md, "Site icons in
/// their own shape").
@MainActor
final class SiteIconViewTests: XCTestCase {
    private var windows: [UIWindow] = []

    override func tearDown() {
        windows.removeAll()
        super.tearDown()
    }

    private func icon(_ style: SiteIconStyle?, dark: Bool, host: String? = "github.com") -> SiteIconView {
        let view = SiteIconView(side: 22, iconSide: 16)
        // In a window of that appearance, as in a list; the trait override applies at once.
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 100, height: 100))
        window.overrideUserInterfaceStyle = dark ? .dark : .light
        window.addSubview(view)
        view.traitOverrides.userInterfaceStyle = dark ? .dark : .light
        windows.append(window)
        let image = UIGraphicsImageRenderer(size: CGSize(width: 16, height: 16)).image { _ in }
        view.show(icon: style == nil ? nil : image, style: style, host: host, isPrivate: false, isBlank: false)
        // Trait changes reach the view at its next update pass.
        window.layoutIfNeeded()
        view.layoutIfNeeded()
        return view
    }

    func testColoredIconsAndSquaresHaveNoBoxInEitherAppearance() {
        for dark in [false, true] {
            XCTAssertNil(icon(.glyph, dark: dark).debugPlateColor, "a colored mark stands alone (dark: \(dark))")
            XCTAssertNil(icon(.tile, dark: dark).debugPlateColor, "a full square is its own shape (dark: \(dark))")
        }
    }

    func testOneToneMarksGetAPlateOnlyWhereTheyWouldVanish() {
        XCTAssertNil(icon(.darkGlyph, dark: false).debugPlateColor, "a black logo by day: bare")
        XCTAssertNotNil(icon(.darkGlyph, dark: true).debugPlateColor, "a black logo at night: a light plate")
        XCTAssertNil(icon(.lightGlyph, dark: true).debugPlateColor, "a white logo at night: bare (it was boxed dark)")
        XCTAssertNotNil(icon(.lightGlyph, dark: false).debugPlateColor, "a white logo by day: a dark plate")
    }

    func testTheLetterSitsOnAFaintPlateAndASymbolOnNone() {
        let letter = icon(nil, dark: true)
        let expected = Palette.iconLetterFill.resolvedColor(with: letter.traitCollection)
        XCTAssertEqual(letter.debugPlateColor, expected)
        XCTAssertNil(icon(nil, dark: false, host: nil).debugPlateColor, "the globe or magnifier stands alone")
    }
}
#endif
