#if canImport(UIKit)
import BrowserCore
import DesignSystem
import Metal
import QuartzCore
import UIKit

/// The ink over the whole window, for one change of mode (docs/decisions.md, "Private pours in as ink").
/// The live screen under it is already in the new mode and takes every touch.
///
/// Coming, a picture of the screen left stands over the live one and ends at the surface; going, it lies
/// under the surface and darkens into ink at once. The surface, the picture's end and the ink under it hang
/// on one set of keyframes, run by the render server: a busy main thread holds no frame, and the seam
/// between picture and ink always lies inside the band the GPU draws. Every other moment (the clock, the
/// haptics, a change turned back) is read from the same `InkFill.Move`.
///
/// One view for a whole run: turned back midway it keeps its surface, takes a new picture and goes on.
public final class InkFillView: UIView {
    public private(set) var toPrivate: Bool
    /// The change is over and the view gone; never for one that was taken off before.
    private var finished: (() -> Void)?

    private var path: InkFill.Path
    private var move: InkFill.Move
    private var renderer: InkFillRenderer?
    var rendererForTests: InkFillRenderer? { renderer }
    /// The picture's window, and what moves with the surface: the ink and the band.
    private let clip = UIView()
    private let carried = CALayer()
    private let body = CAGradientLayer()
    private let veil = CALayer()
    private(set) var picture: UIView?
    /// Bumped by every change, so an earlier one's end does nothing.
    private var run = 0

    /// Whether the GPU's part is ready; nothing waits for it.
    public static var isReady: Bool { InkFillKit.ready != nil }

    /// At a quiet moment, or as a press that may change the mode begins. Off the main thread.
    public static func warm(now: Bool = false) {
        guard Motion.playsPaper else { return }
        InkFillKit.warm(now ? .userInitiated : .utility)
    }

    /// Nil where the GPU's part is not ready. `frame`: the whole window's.
    public init?(frame: CGRect, toPrivate: Bool, scale: CGFloat, mirrored: Bool) {
        guard let kit = InkFillKit.ready, frame.height > 0, frame.width > 0 else { return nil }
        self.toPrivate = toPrivate
        path = InkFill.Path(height: frame.height)
        move = InkFill.Move(from: toPrivate ? path.pours : path.drains, toPrivate: toPrivate, velocity: 0, start: 0)
        super.init(frame: frame)
        isUserInteractionEnabled = false
        accessibilityElementsHidden = true
        clipsToBounds = true
        clip.clipsToBounds = true
        clip.frame = bounds
        addSubview(clip)

        let ink = Palette.coal, width = bounds.width
        let seam = InkFill.Band.seam - InkFill.Band.above, whole = InkFill.Band.height - InkFill.Band.above
        // The ink from the picture's end down: whole a little past the band, then clear.
        body.colors = [ink.cgColor, ink.cgColor, ink.withAlphaComponent(0).cgColor]
        body.locations = [0, NSNumber(value: (whole - seam + 1) / (whole - seam + path.clearing)), 1]
        body.frame = CGRect(x: 0, y: seam, width: width, height: whole - seam + path.clearing)
        veil.backgroundColor = ink.cgColor
        veil.frame = CGRect(x: 0, y: seam, width: width, height: bounds.height * 1.5)
        veil.opacity = 0
        carried.anchorPoint = .zero
        for part in [veil, body] { carried.addSublayer(part) }
        layer.addSublayer(carried)
        let renderer = InkFillRenderer(
            kit: kit, height: bounds.height, scale: scale,
            colors: InkFill.Colors(ink: Self.rgb(ink), light: Self.rgb(Palette.coalInk)),
            look: InkFill.Look(), mirrored: mirrored, move: move
        )
        let band = renderer.layer
        band.frame = CGRect(x: 0, y: -InkFill.Band.above, width: width, height: InkFill.Band.height)
        // Once, before the first frame: changing it later can stall the next drawable.
        band.drawableSize = CGSize(width: (width * scale).rounded(), height: (InkFill.Band.height * scale).rounded())
        carried.addSublayer(band)
        self.renderer = renderer
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    isolated deinit { renderer?.stop() }

    /// The screen left, in the window's coordinates; nil for one that may not be shown (private locks as it is
    /// left): only ink drains then. `finished` runs when the change is
    /// over and the view gone.
    ///
    /// Returns false where nothing is left to move: turned back before anything was drawn.
    @discardableResult
    public func play(toPrivate: Bool, picture: UIView?, finished: @escaping () -> Void) -> Bool {
        let now = CACurrentMediaTime(), isFirst = move.start == 0
        let from = isFirst ? move.from : min(max(move.share(at: now), 0), 1)
        let speed = isFirst ? (toPrivate ? FixedChoices.inkPourSpeeds.starts : -FixedChoices.inkDrainSpeeds.starts) : move.speed(at: now)
        run += 1
        self.picture?.removeFromSuperview()
        self.picture = nil
        // Nothing of the surface is in the window: before its first frame, or as good as over.
        guard isFirst || (toPrivate ? from < path.drains : from > path.share(at: bounds.height)) else {
            removeFromSuperview()
            return false
        }
        var next = InkFill.Move(from: from, toPrivate: toPrivate, velocity: speed, start: now, rocked: isFirst ? nil : move.start)
        #if DEBUG
        next.pace = SpringDriver.debugTimeScale
        #endif
        self.toPrivate = toPrivate
        self.finished = finished
        move = next
        renderer?.set(next)
        PaperStage.take(motion: self)
        if let picture {
            picture.frame = bounds
            clip.addSubview(picture)
            self.picture = picture
        }
        pose(isFirst: isFirst)
        if isFirst { renderer?.start() }
        return true
    }

    // MARK: The one clock

    public var shareOnScreen: CGFloat { move.share(at: CACurrentMediaTime()) }

    /// Media time as the surface passes `y` of the window; nil when it does not (it is beyond it).
    public func time(passing y: CGFloat) -> CFTimeInterval? {
        move.time(passing: path.share(at: y)).map { move.start + $0 }
    }

    /// Media time as the ink over `y` has cleared to the page: a pour's.
    public func time(clearing y: CGFloat) -> CFTimeInterval? {
        time(passing: max(y - (InkFill.Band.height - InkFill.Band.above) - path.clearing, path.level(InkFill.Path.isFull)))
    }

    /// The two moments a hand can feel: the ink at the window's foot, and at its top. Nil for one that is behind.
    public var foot: CFTimeInterval? {
        // Its first shade is in the window as a pour starts.
        toPrivate ? (move.from <= path.pours ? move.start : nil) : time(passing: bounds.height - InkFill.Band.above / 2)
    }
    public var top: CFTimeInterval? {
        toPrivate ? time(passing: 0) : (move.from >= path.drains ? move.start : nil)
    }
    public var start: CFTimeInterval { move.start }

    /// How long it takes, from its start.
    public var duration: TimeInterval { move.time(passing: toPrivate ? InkFill.Path.isFull : path.isEmpty) ?? move.duration }

    // MARK: Keyframes

    private func pose(isFirst: Bool) {
        let duration = duration, seam = InkFill.Band.seam - InkFill.Band.above
        let shares = (0...96).map { move.share(at: move.start + duration * Double($0) / 96) }
        let levels = shares.map { path.level($0) }
        let height = bounds.height, own = run
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // cosmetic completion: the ink going; what is under it was live from the start.
        CATransaction.setCompletionBlock { [weak self] in
            guard let self, run == own, superview != nil else { return }
            end()
        }
        /// `value` for every sample, held at its end.
        func animate(_ layer: CALayer, _ keyPath: String, _ values: [CGFloat]) {
            let animation = CAKeyframeAnimation(keyPath: keyPath)
            animation.values = values
            animation.calculationMode = .linear
            // In the layer's own time: a window slowed for a film slows no animation twice.
            animation.beginTime = layer.convertTime(move.start, from: nil)
            animation.duration = layer.convertTime(move.start + duration, from: nil) - animation.beginTime
            animation.fillMode = .both
            animation.isRemovedOnCompletion = false
            animation.preferredFrameRateRange = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)
            layer.add(animation, forKey: "ink." + keyPath)
        }
        // The picture's window ends at the seam, or starts there; the picture stands still in it.
        let tops = levels.map { toPrivate ? $0 + seam - height : $0 + seam }
        clip.layer.anchorPoint = .zero
        clip.bounds = bounds
        clip.layer.position = CGPoint(x: 0, y: tops.last ?? 0)
        animate(clip.layer, "position.y", tops)
        if let picture {
            picture.layer.anchorPoint = .zero
            picture.layer.position = CGPoint(x: 0, y: -(tops.last ?? 0))
            animate(picture.layer, "position.y", tops.map { -$0 })
        }
        carried.position = CGPoint(x: 0, y: levels.last ?? 0)
        animate(carried, "position.y", levels)
        // Leaving, the picture is ink at once; a change turned back clears it as fast.
        let shade = isFirst ? 0 : CGFloat(veil.presentation()?.opacity ?? veil.opacity)
        // With no picture there is only ink, from the first frame.
        func ramp(_ from: CGFloat, _ to: CGFloat, over time: Double) -> [CGFloat] {
            if picture == nil { return Array(repeating: to, count: 97) }
            return (0...96).map { from + (to - from) * min(1, CGFloat(Double($0) / 96 * duration / time * move.pace)) }
        }
        veil.opacity = toPrivate ? 0 : 1
        animate(veil, "opacity", ramp(shade, toPrivate ? 0 : 1, over: 0.08))
        let dries = shares.map { path.body($0) }
        // Quicker, so no line shows where the band ends.
        let wets = isFirst && !toPrivate ? ramp(0, 1, over: 0.03) : Array(repeating: 1, count: dries.count)
        body.opacity = Float(dries.last ?? 1)
        animate(body, "opacity", zip(dries, wets).map { $0 * $1 })
        CATransaction.commit()
    }

    private func end() {
        let finished = finished
        self.finished = nil
        removeFromSuperview()
        finished?()
    }

    /// Off the screen, by itself or by its owner: no thread, no drawable and no picture stays.
    override public func willMove(toSuperview newSuperview: UIView?) {
        super.willMove(toSuperview: newSuperview)
        guard newSuperview == nil else { return }
        run += 1
        finished = nil
        picture?.removeFromSuperview()
        picture = nil
        guard let renderer else { return }
        self.renderer = nil
        renderer.stop()
        renderer.layer.removeFromSuperlayer()
        let r = renderer.record
        drawn = String(
            format: "frames=%d late=%d gapMs=%.1f firstMs=%.1f encodeMs=%.2f/%.2f gpuMs=%.2f/%.2f", r.frames, r.late, r.gap * 1000,
            (r.first - move.start) * 1000, r.encodeSum / Double(max(r.frames, 1)) * 1000, r.encodeMost * 1000,
            r.gpuSum / Double(max(r.frames, 1)) * 1000, r.gpuMost * 1000
        )
        InkFillKit.logger.debug("ink drawn: \(self.drawn, privacy: .public)")
    }

    /// What was drawn, for the signpost.
    public private(set) var drawn = ""

    private static func rgb(_ color: UIColor) -> SIMD3<Float> {
        var (r, g, b, a) = (CGFloat(0), CGFloat(0), CGFloat(0), CGFloat(0))
        color.getRed(&r, green: &g, blue: &b, alpha: &a)
        return SIMD3(Float(r), Float(g), Float(b))
    }
}
#endif
