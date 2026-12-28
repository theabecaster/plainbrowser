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
    private var started: (() -> Void)?

    private var path: InkFill.Path
    /// The change under way, or the one about to start (`isWaiting`).
    private var move: InkFill.Move
    /// The one the screen shows.
    private var onScreen: InkFill.Move?
    private var isWaiting = false
    /// It has its start: `start` and the times read from it hold.
    public var isUnderWay: Bool { onScreen != nil && !isWaiting }
    /// Started before the new mode is on the screen under it (`screenIsReady`), which is hidden whole until then.
    public private(set) var holds = false
    /// A drain's picture is dimmed, and the new screen not there yet.
    private var stood = false
    /// Media time it was there; only of a change that held.
    private var ready: CFTimeInterval?
    private var renderer: InkFillRenderer?
    var rendererForTests: InkFillRenderer? { renderer }
    /// The picture's window, and what moves with the surface: the ink and the band.
    private let clip = UIView()
    private let carried = CALayer()
    private let body = CAGradientLayer()
    private let veil = CALayer()
    private(set) var picture: UIView?
    /// A pour over a page: ink that lies on the page itself, under the bars, until the window is full; then
    /// it thins evenly (its owner puts it there, it goes with the ink).
    private(set) var ground: UIView?
    /// What of the window the picture's window covers, as it moves (tests).
    var coverForTests: CGRect { clip.layer.presentation()?.frame ?? clip.frame }
    /// How much of the ink over the whole of what lies below the surface is there (tests).
    var veilForTests: Float { veil.presentation()?.opacity ?? veil.opacity }
    /// Where that ink begins in the window, as the screen has it (tests).
    var veilTopForTests: CGFloat? {
        guard let veil = veil.presentation(), let carried = carried.presentation() else { return nil }
        return carried.position.y + veil.frame.minY
    }
    /// Bumped by every change, so an earlier one's end does nothing.
    private var run = 0

    /// Whether the GPU's part is ready; nothing waits for it.
    public static var isReady: Bool { InkFillKit.ready != nil }

    /// How often `warm(now:)` was asked for (tests).
    public static var askedForTests: Int { InkFillKit.asked }

    /// At a quiet moment, or as a press that may change the mode begins. Off the main thread.
    public static func warm(now: Bool = false) {
        guard Motion.playsPaper else { return }
        InkFillKit.note(isAway: UIApplication.shared.applicationState == .background)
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
    /// left): only ink drains then. `started` runs as the motion starts, which is as the screen it belongs to
    /// is committed: everything a tap does comes before that, and none of it is taken from the way.
    /// `ground`: over the page a pour comes to, in its place already.
    /// `finished` runs when the change is over and the view gone.
    /// `holds`: the new mode is still to be put under it, which takes a tap some 60 ms. A pour starts now, all
    /// ink below its surface; a drain's picture dims now, and turns to ink with the new screen (`screenIsReady`).
    ///
    /// Returns false where nothing is left to move: turned back before anything was drawn.
    @discardableResult
    public func play(
        toPrivate: Bool, picture: UIView?, ground: UIView? = nil, holds: Bool = false, started: @escaping () -> Void = {}, finished: @escaping () -> Void
    ) -> Bool {
        self.picture?.removeFromSuperview()
        self.picture = nil
        self.ground?.removeFromSuperview()
        self.ground = ground
        let now = CACurrentMediaTime()
        if let onScreen {
            let share = onScreen.share(at: now)
            guard toPrivate ? share < path.drains : share > path.share(at: bounds.height) else { return leave() }
        } else if self.toPrivate != toPrivate {
            return leave()
        }
        run += 1
        self.holds = holds && onScreen == nil
        ready = nil
        self.toPrivate = toPrivate
        self.started = started
        self.finished = finished
        move = next(at: now)
        PaperStage.take(motion: self)
        if let picture {
            picture.frame = bounds
            clip.addSubview(picture)
            self.picture = picture
        }
        if onScreen == nil {
            renderer?.set(move)
            renderer?.drawFirst()
        }
        isWaiting = true
        setNeedsLayout()
        return true
    }

    /// The new mode is on the screen under a change that `holds`. `keepsPicture`: false where the screen left
    /// may not be shown after all.
    public func screenIsReady(ground: UIView? = nil, keepsPicture: Bool = true) {
        guard holds, superview != nil else {
            ground?.removeFromSuperview()
            return
        }
        holds = false
        self.ground = ground
        if !keepsPicture {
            picture?.removeFromSuperview()
            picture = nil
        }
        // Not drawn yet: it starts as any other.
        guard !isWaiting else { return }
        ready = CACurrentMediaTime()
        guard toPrivate else { return drains() }
        // The keyframes are laid anew: the end of the ones they replace is not the ink's.
        run += 1
        pose(isFirst: false)
    }

    /// The rest of the darkening and the surface's way down go to the screen in one commit, with the new screen
    /// under them: a main thread held before it shows a dimmed page, one held after it holds nothing.
    private func drains() {
        guard stood else { return }
        run += 1
        onScreen = nil
        isWaiting = true
        setNeedsLayout()
    }

    /// Nothing of the surface is in the window: before its first frame, or as good as over.
    private func leave() -> Bool {
        ground?.removeFromSuperview()
        ground = nil
        removeFromSuperview()
        return false
    }

    /// The change asked for, starting at `now` from what is on the screen then.
    private func next(at now: CFTimeInterval) -> InkFill.Move {
        var next: InkFill.Move
        if let onScreen {
            next = InkFill.Move(from: min(max(onScreen.share(at: now), 0), 1), toPrivate: toPrivate, velocity: onScreen.speed(at: now),
                                start: now, rocked: onScreen.start)
        } else {
            next = InkFill.Move(from: toPrivate ? path.pours : path.drains, toPrivate: toPrivate,
                                velocity: toPrivate ? FixedChoices.inkPourSpeeds.starts : -FixedChoices.inkDrainSpeeds.starts, start: now)
        }
        #if DEBUG
        next.pace = SpringDriver.debugTimeScale
        if onScreen == nil { next.velocity *= next.pace }
        #endif
        return next
    }

    /// The last layout of the turn, just before it is committed (the ink lies over all of the browser): the
    /// motion starts here.
    override public func layoutSubviews() {
        super.layoutSubviews()
        guard isWaiting, window != nil else { return }
        isWaiting = false
        let begins = onScreen == nil, isFirst = begins && !stood
        move = next(at: CACurrentMediaTime())
        // The new screen is not under it yet: the surface stands out of sight.
        let stands = !toPrivate && isFirst && holds
        // Over a picture still light the band at the window's top came as a black bar: the surface waits
        // until it is whole ink.
        let shade = isFirst ? 0 : Double(veil.presentation()?.opacity ?? veil.opacity)
        let lead = !toPrivate && begins && !stands && picture != nil ? Self.darkens * max(0, 1 - shade) / move.pace : 0
        move.start += stands ? 60 : lead
        renderer?.set(move)
        if stands { dim() } else { pose(isFirst: isFirst, lead: lead) }
        onScreen = move
        if isFirst { renderer?.start() }
        guard !stands else { return }
        let started = started
        self.started = nil
        started?()
    }

    // MARK: The one clock

    public var shareOnScreen: CGFloat { move.share(at: CACurrentMediaTime()) }

    /// Media time as the surface passes `y` of the window; nil when it does not (it is beyond it).
    public func time(passing y: CGFloat) -> CFTimeInterval? {
        move.time(passing: path.share(at: y)).map { move.start + $0 }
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
    public var duration: TimeInterval {
        let whole = move.time(passing: toPrivate ? InkFill.Path.isFull : path.isEmpty) ?? move.duration
        return ground == nil ? whole : max(whole, fills + FixedChoices.inkThins / move.pace)
    }

    /// From the start until the window is full of ink: the surface and the band under it are out over the top.
    private var fills: TimeInterval { move.time(passing: path.fills) ?? 0 }

    // MARK: Keyframes

    /// The time a picture takes to be ink.
    private static let darkens = 0.08

    /// How dark it gets while the new screen is still to come: an answer to the tap, and never a black screen,
    /// however long the work takes.
    private static let dims: Float = 0.5

    /// A drain that holds: the picture, whole and evenly, dims.
    private func dim() {
        stood = true
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let top = path.level(path.drains)
        clip.frame = bounds
        picture?.frame = clip.bounds
        carried.position = CGPoint(x: 0, y: top)
        // All of it at once: the band, which stands whole at the window's top already, waits.
        veil.frame.origin.y = -top
        renderer?.layer.opacity = 0
        body.opacity = 0
        veil.opacity = Self.dims
        shade(from: 0, to: Self.dims, over: Self.darkens * Double(Self.dims) / move.pace)
        CATransaction.commit()
    }

    /// The ink over the whole picture, from `since`.
    private func shade(from: Float, to: Float, over time: TimeInterval, since: CFTimeInterval = CACurrentMediaTime()) {
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = from
        fade.toValue = to
        // In the layer's own time, as the keyframes.
        fade.beginTime = veil.convertTime(since, from: nil)
        fade.duration = veil.convertTime(since + time, from: nil) - fade.beginTime
        fade.fillMode = .both
        fade.preferredFrameRateRange = InkFillRenderer.frameRates
        veil.add(fade, forKey: "ink.opacity")
    }

    /// `lead`: how long before the surface moves the picture still darkens.
    private func pose(isFirst: Bool, lead: TimeInterval = 0) {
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
        /// `value` for every sample, held at its end, and at its start before it but for one that `waits`.
        func animate(_ layer: CALayer, _ keyPath: String, _ values: [CGFloat], waits: Bool = false) {
            let animation = CAKeyframeAnimation(keyPath: keyPath)
            animation.values = values
            animation.calculationMode = .linear
            // In the layer's own time: a window slowed for a film slows no animation twice.
            animation.beginTime = layer.convertTime(move.start, from: nil)
            animation.duration = layer.convertTime(move.start + duration, from: nil) - animation.beginTime
            animation.fillMode = waits ? .forwards : .both
            animation.isRemovedOnCompletion = false
            animation.preferredFrameRateRange = InkFillRenderer.frameRates
            layer.add(animation, forKey: "ink." + keyPath)
        }
        // The picture's window ends at the seam, or starts there; the picture stands still in it.
        // Twice the window's height: with the surface still under the window's foot it reaches past its top.
        let tops = levels.map { toPrivate ? $0 + seam - height * 2 : $0 + seam }
        clip.layer.anchorPoint = .zero
        clip.bounds = CGRect(x: 0, y: 0, width: bounds.width, height: height * 2)
        clip.layer.position = CGPoint(x: 0, y: tops.last ?? 0)
        animate(clip.layer, "position.y", tops, waits: lead > 0)
        if let picture {
            picture.layer.anchorPoint = .zero
            picture.layer.position = CGPoint(x: 0, y: -(tops.last ?? 0))
            animate(picture.layer, "position.y", tops.map { -$0 }, waits: lead > 0)
        }
        veil.frame.origin.y = seam
        renderer?.layer.opacity = 1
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
        let veils: [CGFloat] = if toPrivate, holds || ready != nil {
            // Ink over the mode left, until the new one is under it.
            (0...96).map { step in
                guard let ready else { return 1 }
                let since = move.start + duration * Double(step) / 96 - ready
                return CGFloat(1 - min(max(since * move.pace / Self.darkens, 0), 1))
            }
        } else {
            ramp(shade, toPrivate ? 0 : 1, over: Self.darkens)
        }
        if lead > 0 {
            // Whole ink as the band shows, however long this commit took to come this far.
            self.shade(from: Float(shade), to: 1, over: lead, since: move.start - lead)
            /// What a layer has until the surface moves. Its keyframes hold nothing before their start (`waits`): their
            /// first value came through this one, though it was added after them (filmed 2026-12-26).
            func waits(_ layer: CALayer, _ keyPath: String, _ value: CGFloat, past: TimeInterval = 0.002) {
                let hold = CABasicAnimation(keyPath: keyPath)
                hold.fromValue = value
                hold.toValue = value
                hold.beginTime = layer.convertTime(move.start - lead, from: nil)
                // A little past it: no frame between the two is left without a value.
                hold.duration = layer.convertTime(move.start + past, from: nil) - hold.beginTime
                hold.fillMode = .backwards
                layer.add(hold, forKey: "ink.lead." + keyPath)
            }
            // The band and the ink's own edge are not seen before the picture is ink. It lies over the picture's
            // end, so until it is there picture and shade reach the window's top: a strip of the new screen
            // stood light above them.
            // Its hold ends as the surface starts: the keyframes of picture and clip come through theirs from
            // then on, and the shade, which has none for its place, covers the top a little longer.
            for part in [body, renderer?.layer].compactMap({ $0 }) { waits(part, "opacity", 0, past: 0) }
            waits(clip.layer, "position.y", 0)
            if let picture { waits(picture.layer, "position.y", 0) }
            waits(veil, "position.y", veil.position.y - (tops.first ?? 0))
        } else {
            animate(veil, "opacity", veils)
        }
        /// From 1 to 0 over `time`, once the window is full.
        func thins(over time: Double) -> [CGFloat] {
            let fills = fills
            return (0...96).map { step in
                let t = min(max((Double(step) / 96 * duration - fills) * move.pace / time, 0), 1)
                return CGFloat(1 - t * t * (3 - 2 * t))
            }
        }
        let depth: [CGFloat] = if !toPrivate {
            // Quicker than the veil, so no line shows where the band ends.
            ramp(isFirst ? 0 : CGFloat(body.presentation()?.opacity ?? body.opacity), 1, over: 0.03)
        } else if ground != nil {
            // Its gradient is out of the way before the page is seen: what comes up, comes up evenly.
            thins(over: 0.04)
        } else {
            shares.map { path.body($0) }
        }
        body.opacity = Float(depth.last ?? 1)
        animate(body, "opacity", depth)
        if let ground {
            let thins = thins(over: FixedChoices.inkThins)
            ground.layer.opacity = Float(thins.last ?? 0)
            animate(ground.layer, "opacity", thins)
        }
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
        isWaiting = false
        started = nil
        finished = nil
        picture?.removeFromSuperview()
        picture = nil
        ground?.removeFromSuperview()
        ground = nil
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
