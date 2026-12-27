import CoreGraphics
#if canImport(QuartzCore)
import QuartzCore
#endif
#if canImport(SwiftUI)
import SwiftUI
#endif

/// The sun in the mark's dawn (Brand/identity.md), the one recipe every drawing of it uses: the
/// app icons (Brand/tools/gen_icon.py computes the same stops), the splash, the intro's dawn and
/// mark, the start screen's and the tab cards' mark, and the search widget.
///
/// A real low sun, not a glossy ball (owner, 2026-12-05: "looks too computer generated"): a warm
/// disc, centred, with no off-centre hot spot; a little deeper and redder toward its rim (limb
/// darkening, as a sun at the horizon looks); an edge that melts into a soft coral corona; and a
/// wide, low haze that lights the sky along the horizon.
///
/// It is two radial gradients and nothing else: the disc with its corona, and the haze, an
/// ellipse wider than it is tall. Each renderer draws them its own way (Core Graphics, a
/// `CAGradientLayer`, SwiftUI, SVG) from the same stops, so the sun costs what the old one did.
public nonisolated enum SunArt {
    /// An sRGB color, so the recipe runs off the main thread and outside UIKit.
    public struct RGBA: Equatable, Sendable {
        public var r, g, b, a: CGFloat

        public init(r: CGFloat, g: CGFloat, b: CGFloat, a: CGFloat = 1) {
            self.r = r
            self.g = g
            self.b = b
            self.a = a
        }

        public init(hex: UInt32, alpha: CGFloat = 1) {
            self.init(r: CGFloat((hex >> 16) & 0xFF) / 255, g: CGFloat((hex >> 8) & 0xFF) / 255,
                      b: CGFloat(hex & 0xFF) / 255, a: alpha)
        }

        /// `color` in sRGB (black if it cannot be converted).
        public init(_ color: CGColor) {
            // A `UIColor` made of red, green and blue is in sRGB already (the extended one holds the same
            // numbers from 0 to 1). The first conversion of a process takes 4 ms, before the first frame.
            let name = color.colorSpace?.name
            if name == CGColorSpace.sRGB || name == CGColorSpace.extendedSRGB, let c = color.components, c.count == 4,
               c.allSatisfy({ (0...1).contains($0) }) {
                self.init(r: c[0], g: c[1], b: c[2], a: c[3])
                return
            }
            let srgb = color.converted(to: SunArt.space, intent: .defaultIntent, options: nil) ?? color
            let c = srgb.components ?? [0, 0, 0, 1]
            if c.count >= 4 {
                self.init(r: c[0], g: c[1], b: c[2], a: c[3])
            } else {
                self.init(r: c.first ?? 0, g: c.first ?? 0, b: c.first ?? 0, a: c.count > 1 ? c[1] : 1)
            }
        }

        func mixed(with other: RGBA, by t: CGFloat) -> RGBA {
            RGBA(r: r + (other.r - r) * t, g: g + (other.g - g) * t, b: b + (other.b - b) * t, a: a + (other.a - a) * t)
        }

        func alpha(_ value: CGFloat) -> RGBA { RGBA(r: r, g: g, b: b, a: value) }

        public var cgColor: CGColor {
            CGColor(colorSpace: SunArt.space, components: [r, g, b, a]) ?? CGColor(gray: 0, alpha: a)
        }
    }

    /// A gradient stop: `location` is a share of the gradient's radius, 0 at the sun's centre.
    public struct Stop: Equatable, Sendable {
        public var location: CGFloat
        public var color: RGBA
    }

    /// The sun's three colors (the icon's): its core's warm white, its body, and its deep rim.
    /// `glow` scales the corona and the haze (1 for a dawn, less for Night's pale moon and the
    /// tinted icon).
    public struct Colors: Equatable, Sendable {
        public var core, middle, edge: RGBA
        public var glow: CGFloat

        public init(core: RGBA, middle: RGBA, edge: RGBA, glow: CGFloat = 1) {
            self.core = core
            self.middle = middle
            self.edge = edge
            self.glow = glow
        }

        /// From the first three of `colors` (core, middle, edge); two colors use their mix as the
        /// middle.
        public init(_ colors: [CGColor], glow: CGFloat = 1) {
            let c = colors.map(RGBA.init)
            let core = c.first ?? RGBA(hex: 0xFFF8E8), edge = c.last ?? RGBA(hex: 0xFF5A4C)
            self.init(core: core, middle: c.count > 2 ? c[1] : core.mixed(with: edge, by: 0.5), edge: edge, glow: glow)
        }
    }

    static let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    // MARK: The recipe (the same numbers as gen_icon.py's SUN_* and HAZE_*)

    /// The disc's gradient reaches this far, over the disc's radius: the corona's edge.
    public static let reach: CGFloat = 2.4
    /// The haze's radius over the disc's, and its ellipse's half width and half height over that.
    public static let hazeReach: CGFloat = 3.45
    public static let hazeAspect = CGSize(width: 1.7, height: 1.0)
    /// Where the disc's color is sampled, as a share of its radius.
    static let discSamples: [CGFloat] = [0, 0.35, 0.6, 0.78, 0.9, 0.97, 0.99]
    /// The edge and the corona: (share of the disc's radius, opacity).
    static let corona: [(CGFloat, CGFloat)] = [(1.0, 0.9), (1.03, 0.39), (1.1, 0.23), (1.3, 0.125), (1.6, 0.055), (1.95, 0.017), (reach, 0)]
    /// The haze's falloff: (share of its radius, opacity), a soft bell rather than a straight ramp.
    static let hazeFalloff: [(CGFloat, CGFloat)] = [(0, 1.0), (0.15, 0.8), (0.35, 0.45), (0.6, 0.17), (0.82, 0.05), (1, 0)]

    /// The disc and its corona, centre out, as shares of `reach` times the disc's radius.
    public static func sunStops(_ colors: Colors) -> [Stop] {
        let centre = colors.core.mixed(with: colors.middle, by: 0.4)
        let rim = colors.middle.mixed(with: colors.edge, by: 0.85)
        let bloom = colors.core.mixed(with: colors.middle, by: 0.2)
        func limb(_ x: CGFloat) -> RGBA {
            // 0 at the centre, 1 at the rim: the sun darkens mostly in its last few percent.
            let t = 1 - (max(0, 1 - x * x)).squareRoot()
            return t < 0.3 ? centre.mixed(with: colors.middle, by: t / 0.3) : colors.middle.mixed(with: rim, by: (t - 0.3) / 0.7)
        }
        var stops = discSamples.map { Stop(location: $0 / reach, color: limb($0).alpha(1)) }
        for (x, opacity) in corona {
            let color = rim.mixed(with: bloom, by: min(1, (x - 1) / 0.3) * 0.8)
            stops.append(Stop(location: x / reach, color: color.alpha(x == 1 ? opacity : opacity * colors.glow)))
        }
        return stops
    }

    /// The haze along the horizon, centre out, as shares of its radius.
    public static func hazeStops(_ colors: Colors) -> [Stop] {
        let color = colors.core.mixed(with: colors.middle, by: 0.2)
        return hazeFalloff.map { Stop(location: $0.0, color: color.alpha($0.1 * colors.glow)) }
    }

    /// The square the disc and its corona fill.
    public static func sunRect(center: CGPoint, radius: CGFloat) -> CGRect {
        let r = radius * reach
        return CGRect(x: center.x - r, y: center.y - r, width: 2 * r, height: 2 * r)
    }

    /// The box of the haze's ellipse.
    public static func hazeRect(center: CGPoint, radius: CGFloat) -> CGRect {
        let w = radius * hazeReach * hazeAspect.width, h = radius * hazeReach * hazeAspect.height
        return CGRect(x: center.x - w, y: center.y - h, width: 2 * w, height: 2 * h)
    }

    // MARK: Core Graphics

    /// Draws the haze, then the disc and its corona, centred on `center`.
    public static func draw(in ctx: CGContext, center: CGPoint, radius: CGFloat, colors: Colors, haze: Bool = true) {
        if haze, let gradient = gradient(hazeStops(colors)) {
            let box = hazeRect(center: center, radius: radius)
            ctx.saveGState()
            ctx.translateBy(x: center.x, y: center.y)
            ctx.scaleBy(x: box.width / 2, y: box.height / 2)
            ctx.drawRadialGradient(gradient, startCenter: .zero, startRadius: 0, endCenter: .zero, endRadius: 1, options: [])
            ctx.restoreGState()
        }
        if let gradient = gradient(sunStops(colors)) {
            ctx.drawRadialGradient(gradient, startCenter: center, startRadius: 0, endCenter: center,
                                   endRadius: radius * reach, options: [])
        }
    }

    static func gradient(_ stops: [Stop]) -> CGGradient? {
        CGGradient(colorsSpace: space, colors: stops.map(\.color.cgColor) as CFArray, locations: stops.map(\.location))
    }
}

#if canImport(QuartzCore)
public extension CAGradientLayer {
    /// Paints this layer with one of `SunArt`'s gradients, filling its bounds: a square for the
    /// sun (`SunArt.sunRect`), the haze's box for the haze (`SunArt.hazeRect`).
    nonisolated func paint(_ stops: [SunArt.Stop]) {
        type = .radial
        startPoint = CGPoint(x: 0.5, y: 0.5)
        endPoint = CGPoint(x: 1, y: 1)
        colors = stops.map(\.color.cgColor)
        locations = stops.map { NSNumber(value: Double($0.location)) }
    }
}
#endif

#if canImport(SwiftUI)
public extension SunArt {
    /// The disc and its corona for SwiftUI, around a sun of `radius` at the centre of its frame.
    static func swiftUISun(_ colors: Colors, radius: CGFloat) -> RadialGradient {
        RadialGradient(stops: sunStops(colors).map(\.swiftUI), center: .center, startRadius: 0, endRadius: radius * reach)
    }

    /// The haze for SwiftUI, filling a frame of `hazeRect`'s size.
    static func swiftUIHaze(_ colors: Colors) -> EllipticalGradient {
        EllipticalGradient(stops: hazeStops(colors).map(\.swiftUI), center: .center, startRadiusFraction: 0, endRadiusFraction: 0.5)
    }
}

extension SunArt.Stop {
    nonisolated var swiftUI: Gradient.Stop { Gradient.Stop(color: Color(cgColor: color.cgColor), location: location) }
}
#endif
