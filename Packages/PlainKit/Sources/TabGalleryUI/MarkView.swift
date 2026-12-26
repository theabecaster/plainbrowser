#if canImport(UIKit)
import DesignSystem
import PerfSignposts
import UIKit

/// Plain's Stem mark, drawn in the app (Brand/identity.md): a thick paper ring around a dawn (a
/// coral sun rising over the rim of a deep-blue planet), a short paper stem down its left side so a
/// P hides in it, and the ring's top-right edge folded in, coral side up. Layers only, built once
/// per size, so showing it costs nothing. With `isSpinnable`, a finger spins it around the ring and
/// it keeps turning with the flick's momentum: the start screen answers a touch.
/// Private (`isPrivate`), its window is Coal with a closed eye in place of the dawn.
public final class MarkView: UIView {
    /// Whether a finger can spin it.
    public var isSpinnable = false {
        didSet { spinGesture.isEnabled = isSpinnable }
    }

    /// The private mark: the same paper and fold, with Coal and a closed eye in the window (Plain
    /// isn't looking), as the private symbol has (Brand/tools/gen_private_symbol.swift).
    public var isPrivate = false {
        didSet {
            guard isPrivate != oldValue else { return }
            applyWindow()
        }
    }

    private let spinner = UIView()
    private let paper = CAShapeLayer()
    private let dawn = CALayer()
    private let dawnMask = CAShapeLayer()
    private let sky = CAGradientLayer()
    /// The sun's haze along the horizon, and the sun with its corona (`SunArt`).
    private let haze = CAGradientLayer()
    private let sun = CAGradientLayer()
    private let planet = CAGradientLayer()
    private let planetMask = CAShapeLayer()
    private let atmosphere = CAShapeLayer()
    /// The private window: Coal, the closed lid and its lashes. Made the first time it is asked for.
    private lazy var eye = PrivateWindow()
    private var hasEye = false
    private let fold = CAGradientLayer()
    private let foldMask = CAShapeLayer()
    /// The fold's contact shadow, on the paper alone (`MarkGeometry.foldShadows`).
    private let foldShade = CALayer()
    private let foldShadeMask = CAShapeLayer()
    private let foldShadows = MarkGeometry.foldShadows.map { _ in CALayer() }
    private let spinGesture = UIPanGestureRecognizer()
    private var laidOutSize: CGSize = .zero
    /// The ring's center in this view, the spin's pivot.
    private var ringCenter: CGPoint = .zero

    private var angle: CGFloat = 0
    private var angularVelocity: CGFloat = 0
    private var lastTouchAngle: CGFloat = 0
    private var link: UIUpdateLink?
    private var lastTime: TimeInterval?
    /// How much spin is left after one second: a flick turns for about two seconds.
    private static let spinFriction: CGFloat = 0.12

    /// The mark's proportions, from the icon (Brand/tools/gen_icon.py): width over height.
    public static let aspect = MarkGeometry.aspect

    override public init(frame: CGRect) {
        super.init(frame: frame)
        isAccessibilityElement = false
        addSubview(spinner)
        spinner.isUserInteractionEnabled = false

        paper.fillColor = Palette.Mark.paper.cgColor
        paper.shadowColor = Palette.Mark.shadow.cgColor
        paper.shadowOpacity = 0.2
        paper.shadowOffset = CGSize(width: 0, height: 3)
        paper.shadowRadius = 6

        sky.colors = Palette.Mark.sky.map(\.cgColor)
        sky.locations = [0, 0.5, 0.82]
        haze.paint(SunArt.hazeStops(BrandArt.sunColors))
        sun.paint(SunArt.sunStops(BrandArt.sunColors))
        planet.colors = Palette.Mark.planet.map(\.cgColor)
        planet.mask = planetMask
        atmosphere.fillColor = UIColor.clear.cgColor
        atmosphere.strokeColor = Palette.Mark.atmosphere.cgColor
        fold.colors = Palette.Mark.fold.map(\.cgColor)
        fold.locations = MarkGeometry.foldStops.map { NSNumber(value: Double($0)) }
        fold.mask = foldMask
        foldShade.mask = foldShadeMask
        for layer in foldShadows {
            layer.shadowColor = Palette.Mark.foldShade.cgColor
            foldShade.addSublayer(layer)
        }

        dawn.mask = dawnMask
        for layer in [sky, haze, sun, planet, atmosphere] { dawn.addSublayer(layer) }
        spinner.layer.addSublayer(dawn)
        spinner.layer.addSublayer(paper)
        spinner.layer.addSublayer(foldShade)
        spinner.layer.addSublayer(fold)

        spinGesture.addTarget(self, action: #selector(spun(_:)))
        spinGesture.isEnabled = false
        addGestureRecognizer(spinGesture)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override public func layoutSubviews() {
        super.layoutSubviews()
        let size = bounds.size
        guard size != laidOutSize, size.width > 0, size.height > 0 else { return }
        laidOutSize = size
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        buildLayers(in: size)
        CATransaction.commit()
    }

    private func applyWindow() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for layer in [sky, haze, sun, planet, atmosphere] { layer.isHidden = isPrivate }
        if isPrivate, !hasEye {
            hasEye = true
            dawn.addSublayer(eye.layer)
            eye.fit(dawn.bounds.width / 2)
        }
        if isPrivate || hasEye { eye.layer.isHidden = !isPrivate }
        CATransaction.commit()
    }

    /// The geometry in the icon's own units (a 600 x 620 box: ring radius 300, band 90, the stem
    /// one band wide down the left), scaled to fit `size`.
    private func buildLayers(in size: CGSize) {
        let box = MarkGeometry.box
        let unit = min(size.width / box.width, size.height / box.height)
        let origin = CGPoint(x: (size.width - box.width * unit) / 2, y: (size.height - box.height * unit) / 2)
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: origin.x + x * unit, y: origin.y + y * unit) }
        let center = p(300, 300)
        ringCenter = center
        let outer = MarkGeometry.outer * unit, inner = 210 * unit

        spinner.layer.anchorPoint = CGPoint(x: center.x / size.width, y: center.y / size.height)
        spinner.bounds = CGRect(origin: .zero, size: size)
        spinner.center = center

        // Paper: the ring and the stem, less the corner folded over the crease.
        let ring = UIBezierPath(arcCenter: center, radius: outer, startAngle: 0, endAngle: 2 * .pi, clockwise: true).cgPath
        let hole = UIBezierPath(arcCenter: center, radius: inner, startAngle: 0, endAngle: 2 * .pi, clockwise: true).cgPath
        let stem = UIBezierPath(
            roundedRect: CGRect(origin: p(0, 300), size: CGSize(width: 90 * unit, height: 320 * unit)),
            byRoundingCorners: [.bottomLeft, .bottomRight], cornerRadii: CGSize(width: 10 * unit, height: 10 * unit)
        ).cgPath
        let band = ring.subtracting(hole).union(stem)
        // The corner past the crease is folded over: the icon's own fold (`MarkGeometry`).
        let cut = band.subtracting(MarkGeometry.beyondCrease(center: center, unit: unit))
        paper.path = cut
        paper.shadowPath = cut

        // The flap is the folded-over paper: the removed corner mirrored across the crease.
        let flap = MarkGeometry.polygon(MarkGeometry.flap(center: center, unit: unit))
        let flapBox = flap.boundingBoxOfPath
        fold.frame = flapBox
        var toFold = CGAffineTransform(translationX: -flapBox.minX, y: -flapBox.minY)
        foldMask.path = flap.copy(using: &toFold)
        // The coral runs from the crease out to the free edge.
        func inFlap(_ q: CGPoint) -> CGPoint { CGPoint(x: (q.x - flapBox.minX) / flapBox.width, y: (q.y - flapBox.minY) / flapBox.height) }
        fold.startPoint = inFlap(MarkGeometry.creasePoint(center: center, unit: unit))
        fold.endPoint = inFlap(MarkGeometry.freeEdge(center: center, unit: unit))
        // Its shadow, down and right from the light at the top left. None in the window: the dawn is far behind the ring.
        foldShade.frame = CGRect(origin: .zero, size: size)
        foldShadeMask.frame = foldShade.bounds
        foldShadeMask.path = cut
        for (layer, shadow) in zip(foldShadows, MarkGeometry.foldShadows) {
            layer.frame = foldShade.bounds
            layer.shadowPath = flap
            layer.shadowOffset = CGSize(width: shadow.dx * unit, height: shadow.dy * unit)
            layer.shadowRadius = shadow.deviation * unit
            layer.shadowOpacity = Float(shadow.opacity)
        }

        // The dawn inside the ring.
        let disc = CGRect(x: center.x - inner, y: center.y - inner, width: inner * 2, height: inner * 2)
        dawn.frame = disc
        let local = CGRect(origin: .zero, size: disc.size)
        dawnMask.path = UIBezierPath(ovalIn: local).cgPath
        if isPrivate { eye.fit(inner) }
        sky.frame = local
        let horizon = inner * 1.3
        let sunRadius = inner * 0.28
        let sunCenter = CGPoint(x: inner, y: horizon - sunRadius * 0.25)
        sun.frame = SunArt.sunRect(center: sunCenter, radius: sunRadius)
        haze.frame = SunArt.hazeRect(center: CGPoint(x: inner, y: horizon), radius: sunRadius)
        let planetRadius = inner * 3
        let planetCircle = CGRect(x: inner - planetRadius, y: horizon, width: planetRadius * 2, height: planetRadius * 2)
        planet.frame = local
        planetMask.path = UIBezierPath(ovalIn: planetCircle).cgPath
        atmosphere.frame = local
        atmosphere.lineWidth = max(1, inner * 0.03)
        atmosphere.path = UIBezierPath(ovalIn: planetCircle.insetBy(dx: -atmosphere.lineWidth / 2, dy: -atmosphere.lineWidth / 2)).cgPath
    }

    // MARK: Spin

    private func touchAngle(_ gesture: UIGestureRecognizer) -> CGFloat {
        let point = gesture.location(in: self)
        return atan2(point.y - ringCenter.y, point.x - ringCenter.x)
    }

    @objc private func spun(_ gesture: UIPanGestureRecognizer) {
        switch gesture.state {
        case .began:
            stopSpinning()
            lastTouchAngle = touchAngle(gesture)
            Signposts.signposter.emitEvent(Signposts.startMarkSpin)
        case .changed:
            let now = touchAngle(gesture)
            var delta = now - lastTouchAngle
            if delta > .pi { delta -= 2 * .pi } else if delta < -.pi { delta += 2 * .pi }
            lastTouchAngle = now
            setAngle(angle + delta)
        case .ended, .cancelled:
            // The flick's speed around the pivot: the finger's velocity across the radius.
            let point = gesture.location(in: self)
            let rx = point.x - ringCenter.x, ry = point.y - ringCenter.y
            let velocity = gesture.velocity(in: self)
            angularVelocity = (rx * velocity.y - ry * velocity.x) / max(rx * rx + ry * ry, 400)
            if !Motion.prefersCrossfade, abs(angularVelocity) > 0.3 { startSpinning() }
        default:
            break
        }
    }

    private func setAngle(_ value: CGFloat) {
        angle = value.truncatingRemainder(dividingBy: 2 * .pi)
        spinner.transform = CGAffineTransform(rotationAngle: angle)
    }

    private func startSpinning() {
        guard link == nil else { return }
        let link = UIUpdateLink(view: self)
        link.addAction { [weak self] _, info in self?.step(to: info.modelTime) }
        link.preferredFrameRateRange = SpringDriver.frameRateRange
        link.requiresContinuousUpdates = true
        link.isEnabled = true
        self.link = link
        lastTime = nil
    }

    private func step(to time: TimeInterval) {
        let delta = lastTime.map { min(time - $0, 1.0 / 30) } ?? 0
        lastTime = time
        guard delta > 0 else { return }
        setAngle(angle + angularVelocity * delta)
        angularVelocity *= pow(Self.spinFriction, delta)
        if abs(angularVelocity) < 0.05 { stopSpinning() }
    }

    private func stopSpinning() {
        link?.isEnabled = false
        link = nil
        lastTime = nil
    }

    override public func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { stopSpinning() }
    }
}

/// The private mark's window: Coal, lighter at the top, with the closed eye in Coal's ink.
private final class PrivateWindow {
    let layer = CALayer()
    fileprivate let ground = CAGradientLayer()
    fileprivate let lid = CAShapeLayer()
    fileprivate let lashes = CAShapeLayer()

    init() {
        ground.colors = [Palette.coalUnderside[0].cgColor, Palette.coalDeep.cgColor]
        layer.addSublayer(ground)
        for stroke in [lid, lashes] {
            stroke.fillColor = nil
            stroke.strokeColor = Palette.coalInk.cgColor
            stroke.lineCap = .round
            layer.addSublayer(stroke)
        }
    }

    /// Draws for a window of radius `r`, in the generator's proportions.
    func fit(_ r: CGFloat) {
        layer.frame = CGRect(x: 0, y: 0, width: 2 * r, height: 2 * r)
        for part in [ground, lid, lashes] { part.frame = layer.bounds }
        let line = r * 0.115, across = r * 0.64, sag = r * 0.22
        let radius = (across * across + sag * sag) / (2 * sag)
        let center = CGPoint(x: r, y: r * 1.06 - radius)
        let spread = asin(across / radius)
        lid.lineWidth = line
        lid.path = UIBezierPath(arcCenter: center, radius: radius, startAngle: .pi / 2 + spread, endAngle: .pi / 2 - spread, clockwise: false).cgPath
        let strokes = CGMutablePath()
        for share: CGFloat in [-0.62, 0, 0.62] {
            let at = spread * share, lean = at * 1.1, length = r * 0.17 + line / 2
            let from = CGPoint(x: center.x + radius * sin(at), y: center.y + radius * cos(at))
            strokes.move(to: from)
            strokes.addLine(to: CGPoint(x: from.x + sin(lean) * length, y: from.y + cos(lean) * length))
        }
        lashes.lineWidth = line * 0.72
        lashes.path = strokes
    }
}

// MARK: - Pressed into the paper

extension MarkView {
    /// Standing as drawn: a mark a finger has turned has no imprint of itself.
    var isUpright: Bool { angle == 0 && link == nil }

    /// What the mark presses into the paper, in its own points (`StartReliefArt`): the window low
    /// with the dawn in it, the ring over it, the fold highest.
    var reliefStamps: [StartReliefArt.Stamp] {
        guard let cut = paper.path, let window = dawnMask.path, let hill = planetMask.path, let flap = foldMask.path else { return [] }
        func placed(_ path: CGPath, _ origin: CGPoint) -> CGPath {
            var move = CGAffineTransform(translationX: origin.x, y: origin.y)
            return path.copy(using: &move) ?? path
        }
        let disc = placed(window, dawn.frame.origin)
        let inner = dawn.bounds.width / 2
        if isPrivate {
            // The closed eye, drawn in the window's own points.
            let strokes = [(eye.lid, CGFloat(0.72)), (eye.lashes, 0.66)].compactMap { line, level in
                line.path.map { StartReliefArt.Stamp.stroke(placed($0, dawn.frame.origin), width: line.lineWidth, level: level) }
            }
            return [.fill(disc, level: 0.30)] + strokes + [.fill(cut, level: 1), .fill(placed(flap, fold.frame.origin), level: 1.42)]
        }
        return [
            .fill(disc, level: 0.30),
            .dome(
                center: CGPoint(x: dawn.frame.minX + sun.frame.midX, y: dawn.frame.minY + sun.frame.midY),
                radius: inner * 0.28, foot: 0.30, rise: 0.34
            ),
            .fill(placed(hill, dawn.frame.origin).intersection(disc), level: 0.62),
            .fill(cut, level: 1),
            .fill(placed(flap, fold.frame.origin), level: 1.42),
        ]
    }

    /// The mark's colors in the order they come through: the fold, the ring, then the dawn from its
    /// hill up. The shadows come last, as the mark lies flat.
    var reliefTracks: [StartRelief.Track] {
        if isPrivate {
            return [
                .color(fold, rank: 1), .color(foldShade, rank: 1), .color(paper, rank: 0.85), .color(eye.lid, rank: 0.75), .color(eye.lashes, rank: 0.7),
                .color(eye.ground, rank: 0.58),
                StartRelief.Track(layer: paper, path: "shadowOpacity", full: Double(paper.shadowOpacity)) { $0.settled },
            ]
        }
        return [
            .color(fold, rank: 1), .color(foldShade, rank: 1), .color(paper, rank: 0.85), .color(planet, rank: 0.75), .color(atmosphere, rank: 0.75),
            .color(sun, rank: 0.68), .color(haze, rank: 0.6), .color(sky, rank: 0.58),
            StartRelief.Track(layer: paper, path: "shadowOpacity", full: Double(paper.shadowOpacity)) { $0.settled },
        ]
    }
}
#endif
