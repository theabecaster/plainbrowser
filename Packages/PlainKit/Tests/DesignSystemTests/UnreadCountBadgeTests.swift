#if canImport(UIKit)
@testable import DesignSystem
import Testing
import UIKit

/// The unread count's digits sit in the middle of their circle or capsule, by what is drawn
/// (owner, 2026-12-23: the number in the chat list was off center).
@MainActor
@Suite struct UnreadCountBadgeTests {
    @Test(arguments: ["2", "3", "7", "11", "28", "99+"], [UIContentSizeCategory.large, .accessibilityExtraExtraExtraLarge])
    func theDigitsAreInTheMiddle(text: String, category: UIContentSizeCategory) throws {
        let badge = UnreadCountBadge(color: .black)
        badge.traitOverrides.preferredContentSizeCategory = category
        badge.updateTraitsIfNeeded()
        badge.text = text
        let size = badge.intrinsicContentSize
        #expect(text.count == 1 ? size.width == size.height : size.width >= size.height)
        badge.frame = CGRect(origin: .zero, size: size)
        badge.layoutIfNeeded()
        let gaps = try #require(Self.gaps(badge))
        print("BADGE \(text) \(category.rawValue) \(size) left \(gaps.left) right \(gaps.right) top \(gaps.top) bottom \(gaps.bottom) px at 3x")
        #expect(abs(gaps.left - gaps.right) <= 1, "left \(gaps.left), right \(gaps.right) px")
        #expect(abs(gaps.top - gaps.bottom) <= 1, "top \(gaps.top), bottom \(gaps.bottom) px")
        // A circle or a capsule: nothing in the corners, the middle of each edge filled.
        let image = UIGraphicsImageRenderer(bounds: badge.bounds).image { badge.layer.render(in: $0.cgContext) }
        let filled = try #require(Self.filled(image))
        #expect(!filled(0.02, 0.02) && !filled(0.98, 0.02) && !filled(0.02, 0.98) && !filled(0.98, 0.98), "a corner is filled")
        #expect(filled(0.5, 0.05) && filled(0.5, 0.95), "the shape is not there")
        #expect(min(gaps.left, gaps.right) >= 6, "the digits keep clear of the edge")
    }

    /// The digits read on their fill by day, by night and in private, as drawn: 4.5:1 or more.
    @Test(arguments: ["light", "dark", "private"], [UIAccessibilityContrast.normal, .high])
    func theDigitsRead(look: String, contrast: UIAccessibilityContrast) throws {
        let badge = UnreadCountBadge(color: Palette.accentOnPaper, digits: Palette.onAccentOnPaper)
        badge.traitOverrides.preferredContentSizeCategory = .large
        badge.traitOverrides.accessibilityContrast = contrast
        if look == "private" { badge.setPrivateLook(true) } else { badge.overrideUserInterfaceStyle = look == "dark" ? .dark : .light }
        badge.updateTraitsIfNeeded()
        badge.text = "28"
        badge.frame = CGRect(origin: .zero, size: badge.intrinsicContentSize)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 6
        format.preferredRange = .standard
        let image = UIGraphicsImageRenderer(bounds: badge.bounds, format: format).image { _ in
            badge.traitCollection.performAsCurrent { badge.draw(badge.bounds) }
        }
        let source = try #require(image.cgImage)
        let width = source.width, height = source.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try #require(CGContext(
            data: &pixels, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.draw(source, in: CGRect(x: 0, y: 0, width: width, height: height))
        // The two colors with the most solid pixels are the fill and the digits.
        var counts: [[UInt8]: Int] = [:]
        for i in stride(from: 0, to: pixels.count, by: 4) where pixels[i + 3] == 255 { counts[Array(pixels[i ..< i + 3]), default: 0] += 1 }
        let two = counts.sorted { $0.value > $1.value }.prefix(2).map(\.key)
        try #require(two.count == 2)
        let ratio = Self.contrast(two[0], two[1])
        print("CONTRAST \(look) \(contrast.rawValue) fill \(two[0]) digits \(two[1]) \(ratio)")
        #expect(ratio >= 4.5, "\(look): \(ratio)")
    }

    private static func contrast(_ a: [UInt8], _ b: [UInt8]) -> Double {
        func luminance(_ c: [UInt8]) -> Double {
            let l = c.map { v -> Double in
                let s = Double(v) / 255
                return s <= 0.04045 ? s / 12.92 : pow((s + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * l[0] + 0.7152 * l[1] + 0.0722 * l[2]
        }
        let (x, y) = (luminance(a), luminance(b))
        return (max(x, y) + 0.05) / (min(x, y) + 0.05)
    }

    /// Whether the image has something at a place, from 0 to 1 across and down.
    private static func filled(_ image: UIImage) -> ((CGFloat, CGFloat) -> Bool)? {
        guard let source = image.cgImage else { return nil }
        let width = source.width, height = source.height
        var alpha = [UInt8](repeating: 0, count: width * height)
        guard let context = CGContext(
            data: &alpha, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue
        ) else { return nil }
        context.draw(source, in: CGRect(x: 0, y: 0, width: width, height: height))
        return { x, y in alpha[Int(y * CGFloat(height)) * width + Int(x * CGFloat(width))] > 128 }
    }

    /// White ink's distance to each edge, in pixels at 3x.
    private static func gaps(_ badge: UIView) -> (left: Int, right: Int, top: Int, bottom: Int)? {
        let width = Int((badge.bounds.width * 3).rounded()), height = Int((badge.bounds.height * 3).rounded())
        var pixels = [UInt8](repeating: 0, count: width * height)
        guard let context = CGContext(
            data: &pixels, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else { return nil }
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: 3, y: -3)
        badge.layer.contentsScale = 3
        badge.layer.render(in: context)
        var left = width, right = -1, top = height, bottom = -1
        for y in 0..<height {
            for x in 0..<width where pixels[y * width + x] > 100 {
                left = min(left, x); right = max(right, x); top = min(top, y); bottom = max(bottom, y)
            }
        }
        guard right >= 0 else { return nil }
        return (left, width - 1 - right, top, height - 1 - bottom)
    }
}
#endif
