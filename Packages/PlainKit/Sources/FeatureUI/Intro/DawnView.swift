#if canImport(UIKit)
import DesignSystem
import SwiftUI
import UIKit

/// The intro's dawn: the Stem mark's view (a sky, a coral sun and the curve of a deep-blue planet
/// with its mint atmosphere) seen through a window in the paper. The window changes shape at each
/// step and the sun rises a little more each time, so the day breaks as the intro goes on.
///
/// All Core Animation: frames move in one UIKit spring and the sky's colors in a matching layer
/// animation, so the render server runs them at up to 120 Hz and the main thread only starts them.
final class DawnView: UIView {
    /// The sun's radius in the lowest band.
    static let smallestSun: CGFloat = 10

    /// One arrangement of the dawn.
    struct Scene: Equatable {
        /// The window, in this view's coordinates.
        var frame: CGRect
        var cornerRadius: CGFloat
        /// How far the sun is up: 0 just peeking over the planet, 1 well up in a morning sky, -1
        /// under the horizon.
        var rise: CGFloat
        /// The horizon, as a share of the window's height from its top.
        var horizon: CGFloat = 0.72
        /// The sun stays left of this (in the window's coordinates): in a band it would otherwise
        /// rise into the top row's trailing controls (the haptic music's glyph, before Skip).
        var sunMaxX: CGFloat = .infinity
    }

    private let opening = UIView()
    private let sky = GradientView()
    /// The sun's haze along the horizon, and the sun with its corona (`SunArt`).
    private let glow = GradientView()
    private let sun = GradientView()
    private let rim = UIView()
    private let planet = GradientView()
    private(set) var scene: Scene?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        opening.clipsToBounds = true
        opening.layer.cornerCurve = .continuous
        addSubview(opening)

        sky.gradient.locations = [0, 0.6, 1]
        sky.gradient.startPoint = CGPoint(x: 0.5, y: 0)
        sky.gradient.endPoint = CGPoint(x: 0.5, y: 1)
        glow.gradient.paint(SunArt.hazeStops(BrandArt.sunColors))
        sun.gradient.paint(SunArt.sunStops(BrandArt.sunColors))
        rim.backgroundColor = BrandArt.rim
        rim.layer.shadowColor = BrandArt.rim.cgColor
        rim.layer.shadowOpacity = 0.8
        rim.layer.shadowRadius = 5
        rim.layer.shadowOffset = .zero
        planet.gradient.type = .radial
        planet.gradient.colors = BrandArt.planet.map(\.cgColor)
        planet.gradient.startPoint = CGPoint(x: 0.5, y: 0)
        planet.gradient.endPoint = CGPoint(x: 0.75, y: 0.25)
        planet.clipsToBounds = true
        for view in [sky, glow, sun, rim, planet] { opening.addSubview(view) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Moves the dawn to `scene`. Animated, it is one soft spring (a 0.2 s crossfade under Reduce
    /// Motion).
    func apply(_ scene: Scene, animation: Animation? = nil) {
        guard scene != self.scene else { return }
        let first = self.scene == nil
        self.scene = scene
        let colors = Self.sky(scene)
        guard let animation, !first else {
            // Another window while the dawn still opens: that way was measured for the old one.
            stopOpening()
            UIView.performWithoutAnimation { layout(scene) }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            sky.gradient.colors = colors
            CATransaction.commit()
            return
        }
        if Motion.prefersCrossfade {
            Motion.crossfade(self) {
                self.layout(scene)
                self.sky.gradient.colors = colors
            }
            return
        }
        let fade = CABasicAnimation(keyPath: "colors")
        fade.fromValue = (sky.gradient.presentation() ?? sky.gradient).colors
        fade.toValue = colors
        fade.duration = 0.9
        fade.timingFunction = CAMediaTimingFunction(controlPoints: 0.4, 0, 0.2, 1)
        fade.preferredFrameRateRange = StemMarkView.frameRate
        sky.gradient.add(fade, forKey: "colors")
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        sky.gradient.colors = colors
        CATransaction.commit()
        Motion.animate(animation) { self.layout(scene) }
    }

    /// Opens out of the mark (`DawnOpening`), whole on the render server. Everything is added to the
    /// layers' own values, so a step that comes meanwhile goes on from where it is.
    func open(_ opening: DawnOpening) {
        let moments = opening.moments(), target = opening.target
        scene = target
        let way = moments.map { Self.parts($0.scene, sun: $0.sun) }, end = Self.parts(target)
        UIView.performWithoutAnimation { layout(target) }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        func play(_ layer: CALayer, _ key: String, _ values: [Any]) {
            let a = CAKeyframeAnimation(keyPath: key)
            a.values = values
            a.calculationMode = .linear
            a.duration = DawnOpening.duration
            a.isAdditive = true
            a.preferredFrameRateRange = StemMarkView.frameRate
            layer.add(a, forKey: Self.openingKey + key)
        }
        func move(_ view: UIView, _ part: (Parts) -> CGRect) {
            let last = part(end)
            play(view.layer, "position", way.map { NSValue(cgPoint: CGPoint(x: part($0).midX - last.midX, y: part($0).midY - last.midY)) })
            play(view.layer, "bounds.size", way.map { NSValue(cgSize: CGSize(width: part($0).width - last.width, height: part($0).height - last.height)) })
        }
        move(self.opening, \.opening)
        play(self.opening.layer, "cornerRadius", way.map { $0.corner - end.corner })
        move(sky, \.sky)
        move(glow, \.glow)
        move(sun, \.sun)
        move(planet, \.planet)
        move(rim, \.rim)
        play(planet.layer, "cornerRadius", way.map { ($0.planet.width - end.planet.width) / 2 })
        play(rim.layer, "cornerRadius", way.map { ($0.rim.width - end.rim.width) / 2 })
        play(glow.layer, "opacity", way.map { $0.glowAlpha - end.glowAlpha })
        play(sun.layer, "opacity", way.map { $0.sunAlpha - end.sunAlpha })
        let colors = CABasicAnimation(keyPath: "colors")
        var dawn = target
        dawn.rise = 0
        colors.fromValue = Self.sky(dawn)
        colors.duration = 0.9
        colors.timingFunction = CAMediaTimingFunction(controlPoints: 0.4, 0, 0.2, 1)
        colors.preferredFrameRateRange = StemMarkView.frameRate
        sky.gradient.colors = Self.sky(target)
        sky.gradient.add(colors, forKey: "colors")
        CATransaction.commit()
    }

    private static let openingKey = "open "

    private func stopOpening() {
        for view in [opening, sky, glow, sun, planet, rim] {
            for key in view.layer.animationKeys() ?? [] where key.hasPrefix(Self.openingKey) { view.layer.removeAnimation(forKey: key) }
        }
    }

    /// Where everything lies in one scene.
    private struct Parts {
        var opening, sky, planet, rim, sun, glow: CGRect
        var corner, glowAlpha, sunAlpha: CGFloat
    }

    private func layout(_ scene: Scene) {
        let parts = Self.parts(scene)
        opening.frame = parts.opening
        opening.layer.cornerRadius = parts.corner
        sky.frame = parts.sky
        planet.frame = parts.planet
        planet.layer.cornerRadius = parts.planet.width / 2
        rim.frame = parts.rim
        rim.layer.cornerRadius = parts.rim.width / 2
        sun.frame = parts.sun
        glow.frame = parts.glow
        glow.alpha = parts.glowAlpha
        sun.alpha = parts.sunAlpha
    }

    private static func parts(_ scene: Scene, sun shown: CGFloat = 1) -> Parts {
        let size = scene.frame.size
        let horizonY = size.height * scene.horizon
        // The planet is a wide, shallow curve: a huge circle whose top is the horizon.
        let radius = max(size.width, 320) * 1.5
        let planetCenter = CGPoint(x: size.width * 0.4, y: horizonY + radius)
        let planet = CGRect(x: planetCenter.x - radius, y: planetCenter.y - radius, width: 2 * radius, height: 2 * radius)
        // The sun: small in a narrow band, larger in a tall window; it climbs with `rise`.
        let sunRadius = min(max(min(size.height, size.width) * 0.09, Self.smallestSun), 34)
        let climb = -0.3 * sunRadius + (horizonY * 0.5 + 0.3 * sunRadius) * scene.rise
        let sunCenter = CGPoint(x: min(size.width * 0.7, scene.sunMaxX - sunRadius), y: horizonY - climb)
        return Parts(
            opening: scene.frame, sky: CGRect(origin: .zero, size: size), planet: planet, rim: planet.insetBy(dx: -2.5, dy: -2.5),
            sun: SunArt.sunRect(center: sunCenter, radius: sunRadius), glow: SunArt.hazeRect(center: sunCenter, radius: sunRadius),
            corner: scene.cornerRadius, glowAlpha: (0.55 + 0.35 * scene.rise) * shown, sunAlpha: shown
        )
    }

    /// The sky lightens from dawn toward morning as the sun rises.
    private static func sky(_ scene: Scene) -> [CGColor] {
        let dawn = BrandArt.dawnSky
        let morning = BrandArt.morningSky
        let t = min(max(scene.rise, 0), 1)
        return zip(dawn, morning).map { $0.mix(with: $1, by: t).cgColor }
    }
}

/// A view whose layer is a gradient, so its frame moves in UIKit animations.
private final class GradientView: UIView {
    override class var layerClass: AnyClass { CAGradientLayer.self }
    var gradient: CAGradientLayer { layer as! CAGradientLayer }
}

private extension UIColor {
    func mix(with other: UIColor, by t: CGFloat) -> UIColor {
        var (r1, g1, b1, a1): (CGFloat, CGFloat, CGFloat, CGFloat) = (0, 0, 0, 0)
        var (r2, g2, b2, a2): (CGFloat, CGFloat, CGFloat, CGFloat) = (0, 0, 0, 0)
        getRed(&r1, green: &g1, blue: &b1, alpha: &a1)
        other.getRed(&r2, green: &g2, blue: &b2, alpha: &a2)
        return UIColor(red: r1 + (r2 - r1) * t, green: g1 + (g2 - g1) * t, blue: b1 + (b2 - b1) * t, alpha: a1 + (a2 - a1) * t)
    }
}
#endif
