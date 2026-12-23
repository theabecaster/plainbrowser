@testable import ShellUI
import TabGalleryUI
import UIKit
import XCTest

/// An empty tab's card drawn off screen (docs/decisions.md, "Empty-tab cards are drawn at rest"):
/// the resting copy takes the window's appearance it is given, Light, Dark and private Pine,
/// drawn one after another as the shell does after an appearance change.
@MainActor
final class StartPictureTests: XCTestCase {
    private let size = CGSize(width: 402, height: 874)

    private func paper(private isPrivate: Bool, style: UIUserInterfaceStyle) -> [Double] {
        let traits = UITraitCollection(userInterfaceStyle: style)
        let copy = BrowserViewController.restingStartCopy(private: isPrivate, traits: traits, size: size) { copy in
            copy.buttonTitle = "Search"
            copy.bottomReserve = 200
            copy.restingInsets = UIEdgeInsets(top: 62, left: 0, bottom: 34, right: 0)
        }
        let format = UIGraphicsImageRendererFormat.preferred()
        format.scale = 1
        format.opaque = true
        let image = UIGraphicsImageRenderer(size: size, format: format).image { context in
            copy.layer.render(in: context.cgContext)
        }
        // The paper near the top, away from the mark and the glow.
        let cg = try! XCTUnwrap(image.cgImage)
        var pixel = [UInt8](repeating: 0, count: 4)
        let context = CGContext(
            data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        context.draw(cg, in: CGRect(x: -20, y: -(Double(cg.height) - 100), width: Double(cg.width), height: Double(cg.height)))
        return pixel.prefix(3).map(Double.init)
    }

    /// Each look's own paper, within its grain: navy and Pine are both dark, so brightness alone
    /// would pass one for the other.
    func testRestingCopyTakesTheAppearanceItIsGiven() {
        let day = [255.0, 246, 230], navy = [10.0, 33, 51], pine = [23.0, 54, 46]
        for (isPrivate, style, expected, name) in [
            (false, UIUserInterfaceStyle.light, day, "day paper"), (false, .dark, navy, "navy after a switch to Dark"),
            (false, .light, day, "day paper again"), (true, .light, pine, "Pine in a light app"), (true, .dark, pine, "Pine in a dark app"),
        ] {
            let got = paper(private: isPrivate, style: style)
            for (a, b) in zip(got, expected) { XCTAssertEqual(a, b, accuracy: 10, "\(name): \(got)") }
        }
    }
}
