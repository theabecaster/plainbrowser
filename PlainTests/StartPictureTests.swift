@testable import ShellUI
import TabGalleryUI
import UIKit
import XCTest

/// An empty tab's card drawn off screen (docs/decisions.md, "Empty-tab cards are drawn at rest"):
/// the resting copy takes the window's appearance it is given, Light, Dark and private Night,
/// drawn one after another as the shell does after an appearance change.
@MainActor
final class StartPictureTests: XCTestCase {
    private let size = CGSize(width: 402, height: 874)

    private func lightness(private isPrivate: Bool, style: UIUserInterfaceStyle) -> Double {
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
        return Double(Int(pixel[0]) + Int(pixel[1]) + Int(pixel[2])) / (3 * 255)
    }

    func testRestingCopyTakesTheAppearanceItIsGiven() {
        let light = lightness(private: false, style: .light)
        let dark = lightness(private: false, style: .dark)
        let lightAgain = lightness(private: false, style: .light)
        let night = lightness(private: true, style: .light)
        XCTAssertGreaterThan(light, 0.8, "Day paper")
        XCTAssertLessThan(dark, 0.3, "Night paper after a switch to Dark")
        XCTAssertGreaterThan(lightAgain, 0.8, "and back")
        XCTAssertLessThan(night, 0.3, "private is always Night")
    }
}
