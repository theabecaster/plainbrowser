#if canImport(UIKit)
import DesignSystem
import UIKit

/// The Stem mark drawn with Core Animation layers, so it can assemble on the splash: the stem and
/// ring draw like a written P, the dawn rises in the window, and the coral fold folds over along
/// its crease. Static elsewhere (the default-browser step, the empty-tab card).
///
/// It wears the chosen app icon's colors (`SplashTheme`, the generator's values), so the mark in
/// the app is the icon on the Home Screen: Dawn's cream paper, coral fold and dawn by default.
///
/// Every animation runs on the render server at up to 120 Hz; the main thread only starts them.
final class StemMarkView: UIView {
    private let geometry = StemGeometry()
    /// Fills the view; the whole mark's settle animates here, apart from the canvas's fit.
    private let stage = CALayer()
    /// The 1024 canvas, scaled to fit the mark's box into the view.
    private let canvas = CALayer()
    /// The assembly's timed steps (mask off, landing, done), cancelled by a skip.
    private(set) var pending: [Task<Void, Never>] = []
    private let viewLayer = CALayer()
    private let sky = CAGradientLayer()
    /// The sun's haze along the horizon, and the sun with its corona (`SunArt`).
    private let glow = CAGradientLayer()
    private let sun = CAGradientLayer()
    private let rim = CAShapeLayer()
    private let planet = CAGradientLayer()
    /// The ring and the flap; masked by the drawing stroke while the P is written.
    private let ringGroup = CALayer()
    private let paper = CALayer()
    private let flapShadow = CALayer()
    /// The fold as the icon has it.
    private let flap = CAGradientLayer()
    /// The ring's corner lying flat, while the P is written.
    private let corner = CALayer()
    private let paperMask = CAShapeLayer()
    /// The corner while it folds over: the splash's own fold.
    private var strips: SplashFoldStrips?
    private let drawMask = CALayer()
    private let stemStroke = CAShapeLayer()
    private let bowlStroke = CAShapeLayer()
    /// The ring's soft shadow on the paper under it, so cream paper holds its edge on cream paper.
    private let shade = CALayer()
    /// A soft glow of the icon's own field color around an ink ring (Paper), so the dark ring holds
    /// its edge on dark paper as it does on the icon's cream. Off for paper rings.
    private let halo = CALayer()
    private let shadowed: Bool
    /// The icon whose colors the mark wears.
    private(set) var theme: SplashTheme
    /// The paper's fills on the ring and on the flap's front: body, top-left light, warm lower right.
    private var paperFills: [(body: CAGradientLayer, light: CAGradientLayer, warm: CAGradientLayer)] = []

    /// Total length of `assemble()`: under the 1.2 s budget.
    static let assembleDuration: CFTimeInterval = 1.12

    /// - Parameters:
    ///   - shadowed: casts the ring's shadow on the paper under it (the intro's paper).
    ///   - theme: the app icon whose colors it wears (`SplashTheme.theme(for: AppIcons.current)`).
    init(shadowed: Bool = false, theme: SplashTheme = .dawn) {
        self.shadowed = shadowed
        self.theme = theme
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        isAccessibilityElement = true
        accessibilityLabel = "Plain"
        accessibilityTraits = .image
        build()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func layoutSubviews() {
        super.layoutSubviews()
        let box = StemGeometry.box
        let scale = min(bounds.width / box.width, bounds.height / box.height)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        stage.frame = bounds
        canvas.bounds = CGRect(x: 0, y: 0, width: 1024, height: 1024)
        canvas.anchorPoint = CGPoint(x: box.midX / 1024, y: box.midY / 1024)
        canvas.position = CGPoint(x: bounds.midX, y: bounds.midY)
        canvas.setAffineTransform(CGAffineTransform(scaleX: scale, y: scale))
        CATransaction.commit()
    }

    // MARK: Building

    private func build() {
        layer.addSublayer(stage)
        stage.addSublayer(canvas)
        let full = CGRect(x: 0, y: 0, width: 1024, height: 1024)
        let g = geometry
        let c = StemGeometry.center
        let r = StemGeometry.inner + 10

        // A shadow path, not the layers' alpha: no offscreen pass.
        let outline = CGMutablePath()
        outline.addPath(g.paper)
        outline.addPath(g.flap)
        halo.frame = full
        halo.shadowPath = outline
        halo.shadowRadius = 22
        halo.shadowOffset = .zero
        canvas.addSublayer(halo)
        if shadowed {
            shade.frame = full
            shade.shadowPath = outline
            shade.shadowColor = BrandArt.ink.cgColor
            shade.shadowOpacity = 0.14
            shade.shadowRadius = 40
            shade.shadowOffset = CGSize(width: 0, height: 22)
            canvas.addSublayer(shade)
        }

        // The view: sky, the sun's glow, the sun, the planet's mint rim and the planet.
        viewLayer.frame = full
        let windowMask = CAShapeLayer()
        windowMask.path = g.window
        viewLayer.mask = windowMask
        let viewBox = CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r)
        sky.frame = viewBox
        sky.locations = [0, 0.6, 1]
        sky.startPoint = CGPoint(x: 0.5, y: 0)
        sky.endPoint = CGPoint(x: 0.5, y: (g.horizonY - viewBox.minY) / viewBox.height)
        let sr = StemGeometry.sunRadius
        glow.frame = SunArt.hazeRect(center: g.sunCenter, radius: sr)
        sun.frame = SunArt.sunRect(center: g.sunCenter, radius: sr)
        let pr: CGFloat = 520
        let planetCenter = CGPoint(x: g.sunCenter.x, y: g.horizonY + pr)
        rim.path = CGPath(ellipseIn: CGRect(x: planetCenter.x - pr - 4, y: planetCenter.y - pr - 4,
                                            width: 2 * pr + 8, height: 2 * pr + 8), transform: nil)
        rim.opacity = 0.9
        rim.shadowOpacity = 0.9
        rim.shadowRadius = 6
        rim.shadowOffset = .zero
        planet.type = .radial
        planet.frame = CGRect(x: planetCenter.x - pr, y: planetCenter.y - pr, width: 2 * pr, height: 2 * pr)
        planet.cornerRadius = pr
        planet.masksToBounds = true
        // Centred on the sun (the planet's top), reaching the window's bottom.
        planet.startPoint = CGPoint(x: 0.5, y: 0)
        planet.endPoint = CGPoint(x: 0.5 + (viewBox.maxY - g.horizonY + 40) / (2 * pr), y: (viewBox.maxY - g.horizonY + 40) / (2 * pr))
        for sub in [sky, glow, sun, rim, planet] { viewLayer.addSublayer(sub) }
        canvas.addSublayer(viewLayer)

        // The paper: soft top-left light and warm lower right, like the icon's ring.
        ringGroup.frame = full
        paper.frame = full
        paperMask.path = g.paper
        paper.mask = paperMask
        for sub in paperFill(full) { paper.addSublayer(sub) }
        // The flap's contact shadow on the ring, under the lifted edge.
        flapShadow.frame = full
        flapShadow.shadowPath = g.flap
        flapShadow.shadowRadius = 9
        flapShadow.shadowOffset = CGSize(width: 3, height: 9)
        flapShadow.shadowOpacity = 0.32
        let onPaper = CALayer(), onPaperMask = CAShapeLayer()
        onPaper.frame = full
        onPaperMask.path = g.paper
        onPaper.mask = onPaperMask
        onPaper.addSublayer(flapShadow)
        ringGroup.addSublayer(paper)

        corner.frame = full
        let cornerMask = CAShapeLayer()
        cornerMask.path = SplashFoldArt.corner(from: SplashFold.bendsFrom - 2)
        corner.mask = cornerMask
        for sub in paperFill(full) { corner.addSublayer(sub) }
        ringGroup.addSublayer(corner)
        ringGroup.addSublayer(onPaper)

        // The paper's underside, from the crease to its free edge.
        flap.frame = full
        flap.locations = [0, 0.18, 0.6, 1]
        let edge = g.creasePoint - g.normal * (StemGeometry.outer - StemGeometry.creaseDistance)
        flap.startPoint = CGPoint(x: g.creasePoint.x / 1024, y: g.creasePoint.y / 1024)
        flap.endPoint = CGPoint(x: edge.x / 1024, y: edge.y / 1024)
        let flapMask = CAShapeLayer()
        flapMask.path = g.flap
        flap.mask = flapMask
        ringGroup.addSublayer(flap)
        canvas.addSublayer(ringGroup)

        // The stroke that writes the P: up the stem, then round the bowl, clockwise from the left.
        drawMask.frame = full
        let x = c.x - StemGeometry.outer + StemGeometry.stemWidth / 2
        let stemPath = CGMutablePath()
        stemPath.move(to: CGPoint(x: x, y: StemGeometry.box.maxY + 10))
        stemPath.addLine(to: CGPoint(x: x, y: c.y))
        stemStroke.path = stemPath
        stemStroke.lineWidth = StemGeometry.stemWidth + 24
        let bowl = UIBezierPath(arcCenter: c, radius: 270, startAngle: .pi, endAngle: 3 * .pi, clockwise: true)
        bowlStroke.path = bowl.cgPath
        bowlStroke.lineWidth = 150
        for stroke in [stemStroke, bowlStroke] {
            stroke.frame = full
            stroke.fillColor = nil
            stroke.strokeColor = UIColor.black.cgColor
            stroke.lineCap = .butt
            drawMask.addSublayer(stroke)
        }
        paint()
        showAssembled()
    }

    /// Paper's linear body, its top-left light and its warm lower right (colored by `paint()`).
    private func paperFill(_ full: CGRect) -> [CALayer] {
        let box = StemGeometry.box
        let body = CAGradientLayer()
        body.frame = full
        body.locations = [0, 0.5, 1]
        body.startPoint = CGPoint(x: box.minX / 1024, y: box.minY / 1024)
        body.endPoint = CGPoint(x: (box.minX + box.width * 0.35) / 1024, y: box.maxY / 1024)
        let light = CAGradientLayer()
        light.type = .radial
        let lr = StemGeometry.outer * 1.2
        light.frame = CGRect(x: box.minX + 60 - lr, y: box.minY + 40 - lr, width: 2 * lr, height: 2 * lr)
        light.startPoint = CGPoint(x: 0.5, y: 0.5)
        light.endPoint = CGPoint(x: 1, y: 1)
        let warm = CAGradientLayer()
        warm.type = .radial
        let wr = StemGeometry.outer * 1.6
        warm.frame = CGRect(x: box.maxX - wr, y: box.maxY - wr, width: 2 * wr, height: 2 * wr)
        warm.startPoint = CGPoint(x: 0.5, y: 0.5)
        warm.endPoint = CGPoint(x: 1, y: 1)
        paperFills.append((body, light, warm))
        return [body, light, warm]
    }

    /// Wears another icon's colors, at once (no animation).
    func apply(_ theme: SplashTheme) {
        guard theme != self.theme else { return }
        self.theme = theme
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        paint()
        // A corner on its way over wears the old colors: it is down at once.
        if strips != nil { land() }
        CATransaction.commit()
    }

    /// Every color of the mark, from `theme`: the icon's paper, fold and the view in its window.
    private func paint() {
        let t = theme
        sky.colors = t.sky.map(\.cgColor)
        glow.paint(SunArt.hazeStops(t.sunColors))
        sun.paint(SunArt.sunStops(t.sunColors))
        rim.fillColor = t.rim.cgColor
        rim.shadowColor = t.rim.cgColor
        planet.colors = t.planet.map(\.cgColor)
        flapShadow.shadowColor = t.flapShade.cgColor
        flap.colors = t.curl.map(\.cgColor)
        halo.shadowColor = t.field[0].cgColor
        halo.shadowOpacity = t.hasInkRing ? 0.7 : 0
        for fill in paperFills {
            fill.body.colors = t.paper.map(\.cgColor)
            fill.light.colors = [UIColor.white.withAlphaComponent(t.highlight).cgColor, UIColor.white.withAlphaComponent(0).cgColor]
            fill.warm.colors = [t.paperWarm.alpha(0.38).cgColor, t.paperWarm.alpha(0).cgColor]
        }
    }

    // MARK: From the splash

    /// The splash's pictures of the mark, over this one while it takes their place.
    private var worn: CALayer?

    /// Shows the splash's own pictures, where this mark's own parts lie.
    func wear(_ handover: SplashHandover) {
        let l = handover.layout, box = StemGeometry.box
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // One picture: faded each by itself, the dawn would show through the ring.
        let group = CALayer()
        group.frame = canvas.bounds
        for (picture, rect) in [(handover.art.view, l.viewRect), (handover.art.mark, l.tileRect)] {
            let layer = CALayer()
            layer.contents = picture.image
            layer.frame = CGRect(x: box.minX + (rect.minX - l.markRect.minX) / l.unit, y: box.minY + (rect.minY - l.markRect.minY) / l.unit,
                                 width: rect.width / l.unit, height: rect.height / l.unit)
            group.addSublayer(layer)
        }
        canvas.addSublayer(group)
        worn = group
        // Nothing of this mark shows past the pictures' edges until they go.
        for layer in [ringGroup, viewLayer, shade, halo] { layer.opacity = 0 }
        CATransaction.commit()
    }

    /// The splash's pictures fade off this mark, over `duration`.
    func shed(duration: CFTimeInterval) {
        guard let old = worn else { return }
        let now = CACurrentMediaTime()
        worn = nil
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        CATransaction.setCompletionBlock { old.removeFromSuperlayer() }
        for layer in [ringGroup, viewLayer, shade, halo] { layer.opacity = 1 }
        for layer in [shade, halo] { layer.add(basic("opacity", from: 0, to: 1, at: now, duration: duration), forKey: "shed") }
        old.add(basic("opacity", from: 1, to: 0, at: now, duration: duration, timing: CAMediaTimingFunction(name: .easeInEaseOut)), forKey: "shed")
        old.opacity = 0
        CATransaction.commit()
    }

    /// The side of the square this view must have for the mark to be `unit` points per canvas unit.
    static func side(unit: CGFloat) -> CGFloat { max(StemGeometry.box.width, StemGeometry.box.height) * unit }

    // MARK: States

    /// Removes every animation: the mark as the icon shows it.
    func showAssembled() {
        pending.forEach { $0.cancel() }
        pending = []
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for layer in [stage, canvas, viewLayer, sky, glow, sun, ringGroup, flap, flapShadow, stemStroke, bowlStroke, shade, halo] as [CALayer] {
            layer.removeAllAnimations()
        }
        ringGroup.mask = nil
        land()
        CATransaction.commit()
    }

    /// The corner folded, by this mark's own layers.
    private func land() {
        if let strips { for layer in [strips.paper, strips.shadow, strips.underside] { layer.removeFromSuperlayer() } }
        strips = nil
        paperMask.path = geometry.paper
        corner.opacity = 0
        flap.opacity = 1
        flapShadow.removeAllAnimations()
        flapShadow.opacity = 1
    }

    /// The screen's pixels to a canvas unit.
    private var pixelsPerUnit: CGFloat { max(canvas.affineTransform().a * hypot(transform.a, transform.b) * max(traitCollection.displayScale, 1), 0.1) }

    /// The fold's pictures at this mark's size on the screen, drawn off the main thread while the P is written.
    private func strips(theme: SplashTheme) -> Task<SplashBitmap?, Never> {
        let scale = pixelsPerUnit
        return Task.detached(priority: .userInitiated) { SplashFoldArt.drawStrips(theme: theme, unit: 1, scale: scale) }
    }

    /// Plays the corner's fold from `start` over `duration`: the splash's fold, in the canvas.
    private func fold(_ pictures: SplashBitmap, theme: SplashTheme, scale: CGFloat, at start: CFTimeInterval, duration: CFTimeInterval) {
        let made = SplashFoldStrips(pictures: pictures.image, theme: theme, unit: 1, pixel: 1 / scale)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        made.place(center: StemGeometry.center, bounds: canvas.bounds)
        ringGroup.insertSublayer(made.paper, above: corner)
        ringGroup.insertSublayer(made.shadow, below: flap)
        ringGroup.addSublayer(made.underside)
        strips = made
        corner.opacity = 0
        func progress(_ share: Double) -> Double { SplashFold.progress(at: share * SplashFold.duration) }
        made.play(at: start, duration: duration, eye: StemGeometry.center, rate: Self.frameRate, progress: progress)
        let resting = CAKeyframeAnimation(keyPath: "opacity")
        resting.values = (0...SplashFoldStrips.steps).map { SplashFold.resting(progress(Double($0) / Double(SplashFoldStrips.steps))) }
        resting.beginTime = start
        resting.duration = duration
        resting.fillMode = .backwards
        resting.preferredFrameRateRange = Self.frameRate
        flapShadow.opacity = 1
        flapShadow.add(resting, forKey: "fold")
        CATransaction.commit()
    }

    /// Plays the assembly once (about 1.1 s). `onLanded` runs when the fold lands, for a haptic.
    /// Under Reduce Motion it is a short fade-in of the finished mark instead.
    func assemble(onLanded: @escaping @MainActor () -> Void, completion: @escaping @MainActor () -> Void) {
        showAssembled()
        // The fold's pictures are drawn for the size it has on the screen.
        layoutIfNeeded()
        let now = CACurrentMediaTime()
        if Motion.prefersCrossfade {
            add(basic("opacity", from: 0, to: 1, at: now, duration: Motion.crossfadeDuration), to: stage)
            after(Motion.crossfadeDuration, completion)
            return
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // Write the P: stem up, then the bowl round from the left.
        ringGroup.mask = drawMask
        // The corner is a piece of its own from where it can bend.
        paperMask.path = Self.stillPaper
        corner.opacity = 1
        flap.opacity = 0
        flapShadow.opacity = 0
        CATransaction.commit()

        let write = CAMediaTimingFunction(controlPoints: 0.45, 0, 0.25, 1)
        let stem = basic("strokeEnd", from: 0, to: 1, at: now, duration: 0.2, timing: CAMediaTimingFunction(name: .easeIn))
        add(stem, to: stemStroke)
        add(basic("strokeEnd", from: 0, to: 1, at: now + 0.16, duration: 0.46, timing: write), to: bowlStroke)

        // The whole mark settles from slightly small.
        add(spring("transform.scale", from: 0.9, to: 1, at: now, duration: 1.0), to: stage, additive: true)

        // The dawn: the window lights from night, the sun rises, its glow blooms.
        add(basic("opacity", from: 0, to: 1, at: now + 0.18, duration: 0.4), to: viewLayer)
        let night = BrandArt.nightSky.map(\.cgColor)
        add(basic("colors", from: night, to: theme.sky.map(\.cgColor), at: now + 0.2, duration: 0.7, timing: write), to: sky)
        add(basic("position.y", from: sun.position.y + 96, to: sun.position.y, at: now + 0.28, duration: 0.72, timing: write), to: sun)
        add(basic("opacity", from: 0, to: 1, at: now + 0.45, duration: 0.55), to: glow)

        // The fold, starting as the bowl closes.
        let foldStart = now + 0.6, foldLength = 0.46
        let wearing = theme, drawn = strips(theme: wearing), scale = pixelsPerUnit
        // The ring's shadow comes as the paper lands.
        add(basic("opacity", from: 0, to: 1, at: foldStart, duration: 0.45), to: shade)
        add(basic("opacity", from: 0, to: 1, at: foldStart, duration: 0.45), to: halo)

        // The drawing mask is gone before the corner lifts out of the stroke's band.
        after(foldStart - now) { [weak self] in
            let pictures = await drawn.value
            guard let self, !Task.isCancelled else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            ringGroup.mask = nil
            CATransaction.commit()
            // Too late for a turn that can be seen, or in another icon's colors by now: the corner lies flat
            // until it is down.
            let start = CACurrentMediaTime(), left = foldStart + foldLength - start
            guard let pictures, left > 0.2, theme == wearing else { return }
            fold(pictures, theme: wearing, scale: scale, at: start, duration: left)
        }
        after(foldStart + foldLength - now) { [weak self] in
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            self?.land()
            CATransaction.commit()
        }
        after(foldStart + foldLength * SplashFold.landTime / SplashFold.duration - now, onLanded)
        after(Self.assembleDuration, completion)
    }

    /// The ring in a mark filling `rect` (a square, as `side(unit:)`): the dawn comes out from behind it.
    static func ring(in rect: CGRect) -> (center: CGPoint, radius: CGFloat) {
        let c = StemGeometry.center, box = StemGeometry.box, unit = min(rect.width / box.width, rect.height / box.height)
        return (CGPoint(x: rect.midX + (c.x - box.midX) * unit, y: rect.midY + (c.y - box.midY) * unit), StemGeometry.outer * unit)
    }

    /// The ring's paper up to where it can bend.
    private static let stillPaper = StemGeometry().paper
        .intersection(StemGeometry.polygon(SplashGeometry.side(of: SplashFold.bendsFrom, outward: false)))

    /// Runs `body` after `seconds` unless a skip (`showAssembled`) cancels it first.
    private func after(_ seconds: CFTimeInterval, _ body: @escaping @MainActor () async -> Void) {
        pending.append(Task { @MainActor in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            await body()
        })
    }

    static let frameRate = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)

    private func basic(
        _ keyPath: String, from: Any, to: Any, at time: CFTimeInterval, duration: CFTimeInterval,
        timing: CAMediaTimingFunction = CAMediaTimingFunction(name: .easeOut)
    ) -> CABasicAnimation {
        let animation = CABasicAnimation(keyPath: keyPath)
        animation.fromValue = from
        animation.toValue = to
        animation.beginTime = time
        animation.duration = duration
        animation.timingFunction = timing
        animation.fillMode = .backwards
        animation.preferredFrameRateRange = Self.frameRate
        return animation
    }

    private func spring(_ keyPath: String, from: CGFloat, to: CGFloat, at time: CFTimeInterval, duration: CFTimeInterval) -> CASpringAnimation {
        let animation = CASpringAnimation(perceptualDuration: duration, bounce: 0)
        animation.keyPath = keyPath
        animation.fromValue = from - to
        animation.toValue = 0
        animation.beginTime = time
        animation.duration = animation.settlingDuration
        animation.fillMode = .backwards
        animation.preferredFrameRateRange = Self.frameRate
        return animation
    }

    private func add(_ animation: CAAnimation, to layer: CALayer, additive: Bool = false) {
        if additive, let property = animation as? CAPropertyAnimation { property.isAdditive = true }
        layer.add(animation, forKey: (animation as? CAPropertyAnimation)?.keyPath)
    }
}
#endif
