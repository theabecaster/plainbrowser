#if canImport(UIKit)
import BrowserCore
import DesignSystem
import UIKit

/// The launch splash's window: above the browser's and the intro's. The first touch ends the
/// splash and does nothing else: the app underneath is built and interactive, but a tap on
/// something that cannot be seen must not act on it (a tap on the search sheet's empty space
/// would close the search). Touches after that one go straight through while the splash fades.
final class SplashWindow: UIWindow {
    var onTouch: (() -> Void)?
    /// The event time of the touch that ended the splash; UIKit may hit-test one touch twice.
    private var ending: TimeInterval?

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard let ending else {
            ending = event?.timestamp ?? 0
            onTouch?()
            return rootViewController?.view
        }
        return event?.timestamp == ending ? rootViewController?.view : nil
    }
}

/// Holds the splash and gives the status bar the right text color for the icon's field while
/// the splash is up.
final class SplashViewController: UIViewController {
    let splash: LaunchSplashView
    private var lightStatusBar: Bool

    init(art: SplashArt, fold: SplashFoldArt?, imprint: SplashImprintArt? = nil) {
        splash = LaunchSplashView(art: art, fold: fold, imprint: imprint)
        lightStatusBar = art.theme.statusBarIsLight
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func loadView() { view = splash }
    override var preferredStatusBarStyle: UIStatusBarStyle { lightStatusBar ? .lightContent : .darkContent }
    override var preferredStatusBarUpdateAnimation: UIStatusBarAnimation { .fade }

    /// The status bar takes the app's text color while the opening clears the top of the screen,
    /// so it is already right when the splash's window goes. Left to the window's removal, iOS
    /// kept the icon field's dark text over a dark app for ~0.3 s (design review, 2026-12-07).
    func handStatusBar(light: Bool, duration: TimeInterval) {
        guard light != lightStatusBar else { return }
        lightStatusBar = light
        UIView.animate(withDuration: duration) { self.setNeedsStatusBarAppearanceUpdate() }
    }
    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { .all }
}

/// The paper's grain: its tile, repeated over the screen from the mark's corner (`SplashGrain`).
final class SplashGrainLayers {
    let group = CAReplicatorLayer()
    private let row = CAReplicatorLayer(), tile = CALayer()

    init(_ picture: SplashBitmap) {
        tile.contents = picture.image
        // Its pixels are the screen's.
        tile.magnificationFilter = .nearest
        row.addSublayer(tile)
        group.addSublayer(row)
    }

    func layout(_ layout: SplashLayout) {
        let side = CGFloat(SplashGrain.side) / layout.scale, from = layout.markRect.origin
        let left = (from.x / side).rounded(.up), above = (from.y / side).rounded(.up)
        group.frame = CGRect(origin: .zero, size: layout.size)
        tile.frame = CGRect(x: from.x - left * side, y: from.y - above * side, width: side, height: side)
        row.instanceCount = Int(((layout.size.width - tile.frame.minX) / side).rounded(.up))
        row.instanceTransform = CATransform3DMakeTranslation(side, 0, 0)
        group.instanceCount = Int(((layout.size.height - tile.frame.minY) / side).rounded(.up))
        group.instanceTransform = CATransform3DMakeTranslation(0, side, 0)
    }
}

/// The splash: the chosen icon's world, three pictures drawn once (`SplashArt`) in three layers.
/// Core Animation shows it from the first frame; for the dive the GPU renderer's layer takes its
/// place (`show(_:)`), its first frame the same pixels. When the renderer isn't ready in time,
/// Core Animation plays the plain iris instead (`playIris`).
///
/// Layers (bottom to top), all in `cover`, which is what the iris scales:
/// - `field`: the icon's background, stretched over the screen;
/// - `grain`: the paper's grain on it, one tile laid side by side;
/// - `dawn`: the dawn in the window;
/// - `depth`: the opening's shadow and lit rim (the iris only; `SplashIrisArt`);
/// - `mark`: the ring, the stem and the fold, on the pixel grid.
///
/// When the splash folds, the fold's layers (`FoldLayers`) lie under `mark`, which waits hidden:
/// the corner flat, then turning over (`playFold`), then `mark` in their place.
///
/// When it opens with the imprint (`ImprintLayers`), the dawn and the fold's pictures wait clear and
/// the light on the pressed-up paper lies over them, until the mark bursts through (`playRise`).
/// The field and its grain never change.
final class LaunchSplashView: UIView {
    let art: SplashArt
    private(set) var layout: SplashLayout?
    /// The window changed size (a rotation, a fold) after the splash was laid out.
    var onResize: (() -> Void)?

    let cover = CALayer()
    private let field = CALayer()
    private let dawn = CALayer()
    private let depth = CALayer()
    private var grain: SplashGrainLayers?
    /// The mark still in the paper (nil: the splash opens with the mark as it is).
    private let imprint: ImprintLayers?
    /// When the mark will lie flat, once the rise is scheduled.
    private var landing: CFTimeInterval?
    /// The renderer's layer, put in before the landing and seen from then on.
    private weak var waiting: CALayer?
    private let mark = CALayer()
    /// The imprint's two pictures once more, for the light as the paper is pulled (`SplashRise.pull`).
    private let pulled = (shade: CALayer(), sheen: CALayer())
    /// The shadow of the mark while it is up (`SplashRise.shadow`).
    private let cast = CALayer()
    private let castOutside = CAShapeLayer()
    /// The fold before the dive (nil when its pictures missed the first frame, or Reduce Motion).
    private let fold: FoldLayers?

    /// The light on the mark pressed up from under the paper.
    private final class ImprintLayers {
        let frame: CGRect
        let leaves: Double
        let shade = CALayer(), sheen = CALayer()

        init(_ art: SplashImprintArt, theme: SplashTheme) {
            frame = art.pictures.frame
            leaves = SplashImprintArt.sheenLeaves(theme)
            shade.contents = art.pictures.shade
            sheen.contents = art.pictures.sheen
        }
    }

    /// The fold's layers: the mark without its fold, the fold's contact shadow, and the corner
    /// turning about the crease, paper in front and coral behind (`SplashFoldArt`). In `group`, so
    /// they go together the moment `mark` takes their place.
    private final class FoldLayers {
        let group = CALayer()
        /// All of them again: what comes up in the rise. `group` is the fold's to hide.
        let whole = CALayer()
        let base = CALayer()
        let shadow = CALayer()
        let flap = CATransformLayer()
        let front = CALayer()
        let back = CALayer()

        init(_ art: SplashFoldArt) {
            base.contents = art.base.image
            shadow.contents = art.shadow.image
            front.contents = art.front.image
            back.contents = art.back.image
            shadow.opacity = 0
            for layer in [base, shadow, front, back] { layer.contentsGravity = .resize }
            // The back shows through when the corner has turned past a quarter: double-sided, so
            // its far side, mirrored over the crease, is the fold. The front is one-sided, just
            // above it.
            back.isDoubleSided = true
            front.isDoubleSided = false
            front.zPosition = 0.01
            flap.addSublayer(back)
            flap.addSublayer(front)
            for layer in [base, shadow, flap] as [CALayer] { whole.addSublayer(layer) }
            group.addSublayer(whole)
        }

        func layout(_ layout: SplashLayout, scale: CGFloat) {
            let tile = layout.tileRect, cap = SplashFoldArt.capFrame(scale: scale)
            group.frame = CGRect(origin: .zero, size: layout.size)
            whole.frame = group.frame
            base.frame = tile
            shadow.frame = tile
            // The flap turns about the crease: its anchor is on the crease, its layers where the
            // corner lies flat.
            let crease = SplashLayout.point(StemGeometry().creasePoint, from: layout.markRect.origin)
            let corner = cap.offsetBy(dx: layout.markRect.minX, dy: layout.markRect.minY)
            flap.bounds = CGRect(origin: .zero, size: layout.size)
            flap.anchorPoint = CGPoint(x: crease.x / layout.size.width, y: crease.y / layout.size.height)
            flap.position = crease
            front.frame = corner
            back.frame = corner
        }

        /// The flap turned `angle` about the crease, seen in perspective.
        static func turn(_ angle: Double) -> CATransform3D {
            let axis = StemGeometry().axis
            var perspective = CATransform3DIdentity
            perspective.m34 = -1 / CGFloat(SplashFold.eye)
            return CATransform3DConcat(CATransform3DMakeRotation(CGFloat(angle), axis.x, axis.y, 0), perspective)
        }
    }

    /// `imprint`: only with the fold's pictures, for it is the mark with its corner flat.
    init(art: SplashArt, fold: SplashFoldArt?, imprint: SplashImprintArt? = nil) {
        self.art = art
        self.fold = fold.map(FoldLayers.init)
        self.imprint = fold == nil ? nil : imprint.map { ImprintLayers($0, theme: art.theme) }
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        accessibilityElementsHidden = true
        backgroundColor = .clear
        field.contents = art.field.image
        dawn.contents = art.view.image
        mark.contents = art.mark.image
        depth.opacity = 0
        for layer in [field, dawn, depth] { layer.contentsGravity = .resize }
        cover.addSublayer(field)
        if let picture = art.grain {
            let grain = SplashGrainLayers(picture)
            cover.addSublayer(grain.group)
            self.grain = grain
        }
        if self.imprint != nil {
            // The field's own color, dark: never gray.
            let tint = art.theme.field.reduce(SIMD3<Double>.zero) { $0 + SIMD3($1.r, $1.g, $1.b) } / Double(art.theme.field.count) * 0.2
            cast.shadowColor = SplashColor(r: tint.x, g: tint.y, b: tint.z, a: 1).cgColor
            cast.shadowOpacity = 1
            // Only on the paper round the mark: while the paper still covers it, nothing darkens it.
            cast.mask = castOutside
            cover.addSublayer(cast)
        }
        cover.addSublayer(dawn)
        cover.addSublayer(depth)
        if let fold = self.fold {
            cover.addSublayer(fold.group)
            // Hidden until the corner has landed.
            mark.opacity = 0
        }
        mark.contentsGravity = .resize
        cover.addSublayer(mark)
        if let imprint = self.imprint {
            // Under the corner's paper side, and coral: not there until the corner turns (`playFold`).
            self.fold?.back.opacity = 0
            cover.addSublayer(imprint.shade)
            cover.addSublayer(imprint.sheen)
            for (again, first) in [(pulled.shade, imprint.shade), (pulled.sheen, imprint.sheen)] {
                again.contents = first.contents
                again.contentsScale = first.contentsScale
                again.contentsGravity = first.contentsGravity
                cover.addSublayer(again)
            }
            for track in riseTracks { track.layer.opacity = Float(track.value(0)) }
        }
        layer.addSublayer(cover)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.width > 0, bounds.height > 0 else { return }
        let next = SplashLayout(size: bounds.size, scale: art.scale)
        if let layout {
            if layout != next { onResize?() }
            return
        }
        layout = next
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // bounds + position, not frame: the iris scales the cover about the opening's pivot.
        cover.bounds = bounds
        cover.anchorPoint = CGPoint(x: next.pivot.x / bounds.width, y: next.pivot.y / bounds.height)
        cover.position = next.pivot
        field.frame = bounds
        dawn.frame = next.viewRect
        mark.frame = next.tileRect
        fold?.layout(next, scale: art.scale)
        grain?.layout(next)
        if let imprint {
            let frame = imprint.frame.offsetBy(dx: next.markRect.minX, dy: next.markRect.minY)
            imprint.shade.frame = frame
            imprint.sheen.frame = frame
            pulled.shade.frame = frame
            pulled.sheen.frame = frame
            // Room for the shadow at its widest.
            let room: CGFloat = 48
            cast.frame = next.markRect.insetBy(dx: -room, dy: -room)
            var place = CGAffineTransform(translationX: room, y: room).scaledBy(x: next.unit, y: next.unit)
                .translatedBy(x: -StemGeometry.box.minX, y: -StemGeometry.box.minY)
            cast.shadowPath = SplashImprintArt.flat.copy(using: &place)
            let outside = CGMutablePath()
            outside.addRect(cast.bounds)
            if let shape = cast.shadowPath { outside.addPath(shape) }
            castOutside.frame = cast.bounds
            castOutside.contentsScale = art.scale
            castOutside.path = outside
            castOutside.fillRule = .evenOdd
            // What comes up grows about the ring's centre.
            for layer in lifted {
                let frame = layer.frame
                layer.anchorPoint = CGPoint(x: (next.center.x - frame.minX) / frame.width, y: (next.center.y - frame.minY) / frame.height)
                layer.position = next.center
            }
        }
        CATransaction.commit()
    }

    // MARK: The rise

    /// The field shows its grain.
    var hasGrain: Bool { grain != nil }

    /// The mark is still in the paper.
    var hasImprint: Bool { imprint != nil }

    private typealias RiseTrack = (layer: CALayer, value: (Double) -> Double)

    /// What comes nearer as the mark comes up, the light on its edges too.
    private var lifted: [CALayer] {
        guard let imprint, let fold else { return [] }
        return [cast, dawn, fold.whole, imprint.shade, imprint.sheen, pulled.shade, pulled.sheen]
    }

    /// The opacities that change as the mark comes up, by the seconds since its start.
    private var riseTracks: [RiseTrack] {
        guard let imprint, let fold else { return [] }
        let leaves = imprint.leaves
        return [
            (imprint.shade, { SplashRise.relief(at: $0) }),
            (imprint.sheen, { SplashRise.relief(at: $0) * (1 - leaves * SplashRise.ring(at: $0)) }),
            (pulled.shade, { SplashRise.pull(at: $0) }),
            (pulled.sheen, { SplashRise.pull(at: $0) }),
            // The ring and its flat corner as one picture: faded each by itself, their shared edge
            // showed as a line where the fold will be.
            (fold.whole, { SplashRise.ring(at: $0) }),
            (dawn, { SplashRise.dawn(at: $0) }),
            (cast, { SplashRise.shadow(at: $0).opacity }),
        ]
    }

    /// The mark strains at the paper from `start` and bursts up out of it, scheduled whole on the render server. It
    /// ends as the splash's still first frame, its corner flat.
    func playRise(at start: CFTimeInterval, slow k: Double) {
        guard imprint != nil, landing == nil else { return }
        let length = SplashRise.duration * k
        landing = start + length
        // Close enough together to keep every step of the press.
        let count = Int((SplashRise.duration * 240).rounded())
        let times = (0...count).map { SplashRise.duration * Double($0) / Double(count) }
        func play(_ layer: CALayer, _ key: String, _ value: (Double) -> Any) {
            let rise = CAKeyframeAnimation(keyPath: key)
            rise.values = times.map(value)
            rise.calculationMode = .linear
            rise.beginTime = start
            rise.duration = length
            rise.fillMode = .backwards
            rise.preferredFrameRateRange = Self.frameRate
            layer.add(rise, forKey: "rise " + key)
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for track in riseTracks {
            play(track.layer, "opacity", track.value)
            track.layer.opacity = Float(track.value(SplashRise.duration))
        }
        for layer in lifted { play(layer, "transform.scale") { 1 + (SplashRise.scale - 1) * SplashRise.height(at: $0) } }
        play(cast, "shadowRadius") { SplashRise.shadow(at: $0).radius }
        play(cast, "shadowOffset") { NSValue(cgSize: SplashRise.shadow(at: $0).offset) }
        CATransaction.commit()
    }

    var hasFold: Bool { fold != nil }

    /// The fold, scheduled whole on the render server: the corner turns over from `start` on the
    /// intro mark's curve, its contact shadow comes in as it nears the ring, and at the turn's end
    /// `mark` (the same pixels, and the picture the renderer's first frame is) takes the fold's
    /// place in one frame. `completion` runs on the main thread when it has landed.
    func playFold(at start: CFTimeInterval, slow k: Double, completion: @escaping () -> Void) {
        guard let fold, layout != nil else { return completion() }
        let length = SplashFold.duration * k
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        CATransaction.setCompletionBlock(completion)

        let turn = CAKeyframeAnimation(keyPath: "transform")
        turn.values = SplashFold.angles.map { NSValue(caTransform3D: FoldLayers.turn($0)) }
        let c = SplashFold.curve
        turn.timingFunction = CAMediaTimingFunction(controlPoints: Float(c.x1), Float(c.y1), Float(c.x2), Float(c.y2))
        turn.beginTime = start
        turn.duration = length
        turn.fillMode = .backwards
        turn.preferredFrameRateRange = Self.frameRate
        fold.flap.add(turn, forKey: "fold")
        fold.flap.transform = FoldLayers.turn(.pi)
        if fold.back.opacity == 0 {
            fold.back.add(hold("opacity", 0, from: CACurrentMediaTime(), until: start), forKey: "fold")
            fold.back.opacity = 1
        }

        let shadow = CAKeyframeAnimation(keyPath: "opacity")
        shadow.values = [0, 0, 1, 1]
        shadow.keyTimes = [0, NSNumber(value: SplashFold.shadowFrom), NSNumber(value: SplashFold.landTime / SplashFold.duration), 1]
        shadow.timingFunctions = [CAMediaTimingFunction(name: .linear), CAMediaTimingFunction(name: .easeOut), CAMediaTimingFunction(name: .linear)]
        shadow.beginTime = start
        shadow.duration = length
        shadow.fillMode = .backwards
        shadow.preferredFrameRateRange = Self.frameRate
        fold.shadow.add(shadow, forKey: "fold")
        fold.shadow.opacity = 1

        // The swap: the fold's layers hold until the turn's end, the mark stays hidden until
        // then. Both end at the same media time, so one frame has the one and the next the other.
        let now = CACurrentMediaTime()
        fold.group.add(hold("opacity", 1, from: now, until: start + length), forKey: "fold")
        fold.group.opacity = 0
        mark.add(hold("opacity", 0, from: now, until: start + length), forKey: "fold")
        mark.opacity = 1
        CATransaction.commit()
    }

    /// A value held from `from` until `until`, then the model value.
    private func hold(_ key: String, _ value: Any, from: CFTimeInterval, until: CFTimeInterval) -> CABasicAnimation {
        let a = CABasicAnimation(keyPath: key)
        a.fromValue = value
        a.toValue = value
        a.beginTime = from
        a.duration = max(until - from, 0.001)
        a.fillMode = .backwards
        return a
    }

    /// The iris's own pictures, once drawn: the field with its hole (hidden under the ring, so
    /// the change can't be seen) and the opening's depth. While the mark still rises there is no ring to
    /// hide it: the whole field stays until the landing.
    func setIrisArt(_ iris: SplashIrisArt) {
        let now = CACurrentMediaTime()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if let landing, landing > now {
            field.add(hold("contents", art.field.image, from: now, until: landing), forKey: "whole")
        }
        field.contents = iris.field.image
        depth.contents = iris.depth.image
        depth.frame = iris.depthRect
        CATransaction.commit()
    }

    static let underKey = "under"

    var hasIrisArt: Bool { depth.contents != nil }

    /// Lays the renderer's identical first frame over the Core Animation splash; while the mark still
    /// rises, at its landing. The still splash stays under it until the dive opens the hole, taken away by
    /// the render server: the renderer's layer can be empty for some frames after it comes in, and the app
    /// showed through then. On a first run, without a dive, it stays. Then the renderer's thread starts.
    ///
    /// `isOn`: whether the splash is still on. Laying the app out can end it (a window that changed size):
    /// then the renderer is let go, nothing of it is shown, and the answer is false.
    func show(_ renderer: SplashRenderer, while isOn: () -> Bool) -> Bool {
        let asked = CACurrentMediaTime()
        // The turn's other changes first, and the layout they need: the swap goes out alone, with times
        // read just before.
        CATransaction.flush()
        guard isOn() else {
            renderer.discard()
            return false
        }
        let begin = CACurrentMediaTime()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.addSublayer(renderer.layer)
        if let landing, landing > begin {
            // Its first frame is the mark landed: seen from the landing on, in one frame, as the
            // fold's own swap is.
            waiting = renderer.layer
            renderer.layer.add(hold("opacity", 0, from: begin, until: landing), forKey: "landing")
        }
        if renderer.dives {
            // Later than chosen for, it still gets the time a swap has at least before the start.
            let until = max(renderer.t0, begin + FixedChoices.splashRendererLead / 2)
            cover.add(hold("opacity", 1, from: begin, until: until), forKey: Self.underKey)
            cover.opacity = 0
        }
        CATransaction.commit()
        // Out now, not with the turn's end: a layer change of this turn may hold a transaction open, and
        // this one would wait inside it. The renderer draws on its own from `start()` on, so a main thread
        // blocked until then would bring the renderer's layer in late, and empty.
        CATransaction.flush()
        guard isOn() else {
            renderer.discard()
            return false
        }
        renderer.presentFirstFrame()
        renderer.noteSwap(CACurrentMediaTime() - asked)
        renderer.start()
        return true
    }

    /// Ended while the mark still rises: the renderer's picture, the mark landed, never comes in, not
    /// even in the short fade. True when one was waiting.
    func staysInCoreAnimation() -> Bool {
        guard let waiting, let landing, CACurrentMediaTime() < landing else { return false }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        cover.removeAnimation(forKey: Self.underKey)
        cover.opacity = 1
        waiting.isHidden = true
        CATransaction.commit()
        self.waiting = nil
        return true
    }

    /// The Core Animation iris, scheduled whole on the render server: the dawn clears, the cover
    /// (field, mark and the opening's depth) scales about the pivot until the opening has cleared
    /// the screen. `k` is the debug slow-motion factor.
    func playIris(t0: CFTimeInterval, slow k: Double, completion: @escaping () -> Void) {
        guard let layout else { return completion() }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        CATransaction.setCompletionBlock(completion)

        let start = SplashTimeline.diveStart * k, length = (SplashTimeline.duration - SplashTimeline.diveStart) * k
        let iris = CAKeyframeAnimation(keyPath: "transform.scale")
        iris.values = SplashTimeline.zoomKeyframes(end: Double(layout.zoomEnd))
        iris.calculationMode = .linear
        iris.beginTime = t0 + start
        iris.duration = length
        iris.fillMode = .backwards
        iris.preferredFrameRateRange = Self.frameRate
        cover.add(iris, forKey: "iris")
        cover.transform = CATransform3DMakeScale(layout.zoomEnd, layout.zoomEnd, 1)
        // The pictures soften at large scale; by then the edge is leaving the screen, so the last
        // bit fades.
        cover.add(basic("opacity", from: 1, to: 0, at: t0 + start + length * 0.85, duration: length * 0.15, .linear), forKey: "fade")
        cover.opacity = 0

        dawn.add(basic("opacity", from: 1, to: 0, at: t0, duration: SplashTimeline.dawnClear * k, .easeInEaseOut), forKey: "clear")
        dawn.opacity = 0
        // The grain lies over the whole screen, the opening too: it goes while the dawn still fills that.
        grain?.group.add(basic("opacity", from: 1, to: 0, at: t0, duration: SplashTimeline.dawnClear * k, .easeInEaseOut), forKey: "clear")
        grain?.group.opacity = 0

        // The depth: in as the dawn clears, there while the opening is small, lifting as it opens.
        let end = SplashTimeline.depthOut * k
        let shade = CAKeyframeAnimation(keyPath: "opacity")
        shade.values = [0, 1, 1, 0]
        shade.keyTimes = [0, NSNumber(value: SplashTimeline.depthIn * k / end), NSNumber(value: start / end), 1]
        shade.timingFunctions = [CAMediaTimingFunction(name: .easeInEaseOut), CAMediaTimingFunction(name: .linear),
                                 CAMediaTimingFunction(name: .easeIn)]
        shade.beginTime = t0
        shade.duration = end
        shade.fillMode = .backwards
        depth.add(shade, forKey: "depth")
        CATransaction.commit()
    }

    /// Reduce Motion: the splash fades off the app.
    func crossfade(t0: CFTimeInterval, duration: CFTimeInterval, completion: @escaping () -> Void) {
        CATransaction.begin()
        CATransaction.setCompletionBlock(completion)
        layer.add(basic("opacity", from: 1, to: 0, at: t0, duration: duration, .easeInEaseOut), forKey: "fade")
        layer.opacity = 0
        CATransaction.commit()
    }

    /// Ends whatever is playing with a short fade from what is on screen now.
    func fadeOut(duration: CFTimeInterval, completion: @escaping () -> Void) {
        let now = layer.presentation()?.opacity ?? layer.opacity
        CATransaction.begin()
        CATransaction.setCompletionBlock(completion)
        layer.removeAnimation(forKey: "fade")
        layer.add(basic("opacity", from: CGFloat(now), to: 0, at: 0, duration: duration, .easeOut), forKey: "skip")
        layer.opacity = 0
        CATransaction.commit()
    }

    static let frameRate = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)

    private func basic(_ key: String, from: CGFloat, to: CGFloat, at start: CFTimeInterval, duration: CFTimeInterval,
                       _ timing: CAMediaTimingFunctionName) -> CABasicAnimation {
        let a = CABasicAnimation(keyPath: key)
        a.fromValue = from
        a.toValue = to
        a.beginTime = start
        a.duration = duration
        a.timingFunction = CAMediaTimingFunction(name: timing)
        a.fillMode = .backwards
        a.preferredFrameRateRange = Self.frameRate
        return a
    }
}
#endif
