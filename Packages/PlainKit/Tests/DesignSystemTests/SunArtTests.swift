import CoreGraphics
import Foundation
import Testing
@testable import DesignSystem

/// The sun's one recipe (`SunArt`): a soft disc with a corona, no glossy hot spot, and the same
/// stops as the app icon's art (Brand/tools/gen_icon.py writes them into each icon's view.svg).
struct SunArtTests {
    private let dawn = SunArt.Colors(
        core: SunArt.RGBA(hex: 0xFFF8E8), middle: SunArt.RGBA(hex: 0xFF9A78), edge: SunArt.RGBA(hex: 0xFF5A4C)
    )

    /// A color in sRGB is read as it is, without a conversion; it gives what the conversion gives.
    /// One from another space is still converted.
    @Test func aColorKeepsItsNumbers() throws {
        let numbers: [CGFloat] = [1, 154.0 / 255, 120.0 / 255, 1]
        for name in [CGColorSpace.sRGB, CGColorSpace.extendedSRGB] {
            let space = try #require(CGColorSpace(name: name))
            let color = try #require(CGColor(colorSpace: space, components: numbers))
            let read = SunArt.RGBA(color)
            #expect([read.r, read.g, read.b, read.a] == numbers)
            let converted = try #require(color.converted(to: SunArt.space, intent: .defaultIntent, options: nil)?.components)
            #expect(zip(converted, numbers).allSatisfy { abs($0 - $1) < 0.001 })
        }
        let wide = try #require(CGColorSpace(name: CGColorSpace.displayP3))
        let green = SunArt.RGBA(try #require(CGColor(colorSpace: wide, components: [0.3, 0.8, 0.3, 1])))
        #expect(abs(green.r - 0.3) > 0.02, "a wide color is converted")
    }

    @Test func theDiscIsOpaqueAndItsCoronaFadesOut() {
        let stops = SunArt.sunStops(dawn)
        #expect(stops.first?.location == 0)
        #expect(stops.last?.location == 1)
        #expect(stops.last?.color.a == 0)
        #expect(zip(stops, stops.dropFirst()).allSatisfy { $0.location < $1.location })
        // Inside the disc (its radius is 1 / reach of the gradient's) every stop is opaque.
        for stop in stops where stop.location < 1 / SunArt.reach { #expect(stop.color.a == 1) }
        // Past the rim the corona only fades.
        let corona = stops.filter { $0.location >= 1 / SunArt.reach }
        #expect(zip(corona, corona.dropFirst()).allSatisfy { $0.color.a > $1.color.a })
    }

    /// Limb darkening, not a specular highlight: the centre is the lightest point and the disc
    /// only deepens toward its rim.
    @Test func theDiscDeepensTowardItsRim() {
        let disc = SunArt.sunStops(dawn).filter { $0.location < 1 / SunArt.reach }
        let light = disc.map { 0.2126 * $0.color.r + 0.7152 * $0.color.g + 0.0722 * $0.color.b }
        #expect(zip(light, light.dropFirst()).allSatisfy { $0 > $1 })
    }

    @Test func theGlowScalesTheCoronaAndTheHazeButNotTheDisc() {
        var dim = dawn
        dim.glow = 0.5
        let full = SunArt.sunStops(dawn), half = SunArt.sunStops(dim)
        for (a, b) in zip(full, half) {
            if a.location < 1 / SunArt.reach { #expect(a.color == b.color) }
        }
        #expect(SunArt.hazeStops(dim).first?.color.a == 0.5)
    }

    @Test func theHazeIsWiderThanItIsTall() {
        let box = SunArt.hazeRect(center: .zero, radius: 10)
        #expect(box.width > box.height)
        #expect(SunArt.sunRect(center: .zero, radius: 10).width == 2 * 10 * SunArt.reach)
    }

    /// The icon's view.svg has the same sun and haze stops as the app draws, to the byte.
    @Test func theIconHasTheSameSun() throws {
        let brand = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Brand")
        let svg = try String(contentsOf: brand.appendingPathComponent("AppIcon.icon/Assets/view.svg"), encoding: .utf8)
        #expect(Self.stops(id: "sun", in: svg) == SunArt.sunStops(dawn).map(Self.svg))
        #expect(Self.stops(id: "glow", in: svg) == SunArt.hazeStops(dawn).map(Self.svg))
    }

    private static func svg(_ stop: SunArt.Stop) -> String {
        func byte(_ v: CGFloat) -> String { String(format: "%02X", Int((max(0, min(1, v)) * 255).rounded())) }
        let c = stop.color
        return String(format: "%.4f ", stop.location) + "#" + byte(c.r) + byte(c.g) + byte(c.b) + String(format: " %.3f", c.a)
    }

    private static func stops(id: String, in svg: String) -> [String] {
        guard let start = svg.range(of: "<radialGradient id=\"\(id)\""),
              let end = svg.range(of: "</radialGradient>", range: start.upperBound..<svg.endIndex) else { return [] }
        let body = String(svg[start.upperBound..<end.lowerBound])
        let regex = /<stop offset="([0-9.]+)" stop-color="(#[0-9A-F]{6})" stop-opacity="([0-9.]+)"\/>/
        return body.matches(of: regex).map { "\($0.1) \($0.2) \($0.3)" }
    }
}
