#if canImport(UIKit)
import QuartzCore
import UIKit

extension Motion {
    /// The fold into private and out of it, and the turn to another profile's cards: half a second
    /// at most, so it reads as paper and is over before the next thing done; the new mode takes
    /// taps from the first frame, so nobody waits for it.
    public static let paperDuration: TimeInterval = 0.5

    /// The fold's light and shade: enough to lift the sheet off the page, no more.
    /// - `castShade`, `castWidth`: the bend's own shade on the page it opens, close under it.
    /// - `shadowShade`, `shadowRadius`: the flap's soft shadow on the page it lies over.
    /// - `lightReach`: how far from the bend its light runs, as a share of half the fold's way.
    /// - `edgeWidth`: the sheet's edge, one thin line (owner, 2026-12-22: not a thick one).
    static let paperFold = (
        castShade: CGFloat(0.34), castWidth: CGFloat(72), shadowShade: CGFloat(0.42), shadowRadius: CGFloat(22),
        lightReach: CGFloat(0.7), edgeWidth: CGFloat(1)
    )

    /// The cards' turn: a `step` of the wheel (radians) carries one list off and the next one in;
    /// the `eye` stands twice the longer side away, so cards lean without bulging; `stepBack`
    /// keeps the wheel's edge behind the screen; `fade` has each list gone before it reaches the
    /// side, so two lists never lie over each other.
    static let cardsTurn = (step: CGFloat(1.1), eye: CGFloat(2), stepBack: CGFloat(0.06), fade: CGFloat(1.4))

    /// Whether a change may move as paper. Reduce Motion, Low Power Mode and a hot phone keep the
    /// crossfade, as does anything changed while the private shield is leaving.
    public static var playsPaper: Bool {
        #if DEBUG
        if let debugPlaysPaper { return debugPlaysPaper }
        #endif
        let process = ProcessInfo.processInfo
        return !prefersCrossfade && !crossfadesAtOnce && !process.isLowPowerModeEnabled
            && process.thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue
    }

    #if DEBUG
    /// Tests: a test can turn on neither Low Power Mode nor heat, and a test Mac may be hot.
    static var debugPlaysPaper: Bool?
    #endif
}

/// One paper figure at a time: the private fold and the cards' turn say what changed, so the frame
/// that opens for frameless mode never starts beside one, and goes when one starts.
@MainActor
public protocol PaperFigure: UIView {
    /// Another figure starts: no paper of this one is drawn any more. What moves with it goes on.
    func yieldPaper()
}

/// Paper that moves on a screen of its own (the start screen's parts going under and coming up).
/// It never waits for a figure: a figure goes for it.
@MainActor
public protocol PaperMover: AnyObject {
    /// On its way, or bound to start.
    var isPaperMoving: Bool { get }
}

@MainActor
public enum PaperStage {
    private static weak var figure: PaperFigure?
    private static weak var motion: PaperMotion?
    private static weak var mover: PaperMover?
    /// The launch splash, for as long as it lives: Plain's start is a paper figure too.
    public static weak var opening: AnyObject?

    /// Whether `figure` may draw its paper now; false while a fold or a turn is on screen, the start
    /// screen's paper moves, or Plain is still opening.
    public static func take(_ figure: PaperFigure) -> Bool {
        guard motion?.superview == nil, mover?.isPaperMoving != true, opening == nil else { return false }
        self.figure = figure
        return true
    }

    static func take(_ motion: PaperMotion) {
        self.motion = motion
        clear()
    }

    /// `mover` starts to move.
    public static func take(_ mover: PaperMover) {
        self.mover = mover
        clear()
    }

    private static func clear() {
        figure?.yieldPaper()
        figure = nil
    }
}

/// A picture of what was there, moving as a sheet of paper over what is there now: `PaperFold`
/// (into private and out of it) and `CardsTurn` (another profile's cards). Core Animation only:
/// transforms and opacities sampled once and run by the render server, so a busy main thread
/// never holds a frame. The live views under it are already the new ones and take every touch.
///
/// One number says where a change is, its `share`: 0 at one end, 1 at the other. The way back runs
/// the same poses from 1 to 0, and a change caught midway starts from the share on screen.
public class PaperMotion: UIView {
    /// Carries the share, so a change that takes over can read where this one is.
    private let probe = CALayer()
    private let starts = StartListener()
    private var shares: [CGFloat] = []
    private var start: CGFloat = 0
    private var end: CGFloat = 1
    public private(set) var duration: TimeInterval = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        accessibilityElementsHidden = true
        layer.addSublayer(probe)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// Where the change is on screen now; its start while it has not been drawn yet.
    public var shareOnScreen: CGFloat { probe.presentation().map { $0.position.x / 1000 } ?? start }

    /// Plays from `start` to `end`; a shorter way takes less time. `finished` never runs for a
    /// motion that was removed (`removeFromSuperview`) before its end.
    public func play(from start: CGFloat, to end: CGFloat, finished: @escaping () -> Void) {
        self.start = start
        self.end = end
        // Turned back before it was drawn: nothing to show.
        guard abs(end - start) > 0.001 else {
            removeFromSuperview()
            return finished()
        }
        PaperStage.take(self)
        duration = Motion.paperDuration * Double(max(0.3, abs(end - start)).squareRoot())
        shares = (0...60).map { start + (end - start) * Self.eased(CGFloat($0) / 60) }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // cosmetic completion: the picture going; what is under it was live from the start.
        CATransaction.setCompletionBlock { [weak self] in
            guard let self, superview != nil else { return }
            removeFromSuperview()
            finished()
        }
        run(probe, "position") { NSValue(cgPoint: CGPoint(x: $0 * 1000, y: 0)) }
        pose()
        CATransaction.commit()
    }

    /// How much of the whole way it goes.
    public var distance: CGFloat { abs(end - start) }

    /// Runs `body` as the motion's first frame goes to the screen, with the media clock's time of any
    /// of its moments: the work of the change comes before it, so the call to `play` is too early.
    public func onStart(_ body: @escaping @MainActor (_ time: (TimeInterval) -> CFTimeInterval) -> Void) {
        starts.bodies.append { [weak self] in
            guard let self, superview != nil else { return }
            let layer = probe
            let begun = layer.animation(forKey: Self.key("position"))?.beginTime ?? 0
            let start = begun > 0 ? begun : layer.convertTime(CACurrentMediaTime(), from: nil)
            body { layer.convertTime(start + $0, to: nil) }
        }
    }

    /// Adds the motion's animations (`run`, `place`).
    func pose() {}

    /// When the change passes `share`, from its start; nil when it does not (it started beyond it).
    public func time(passing share: CGFloat) -> TimeInterval? {
        guard let first = shares.first, let last = shares.last, first != last else { return nil }
        guard let index = shares.firstIndex(where: { last > first ? $0 >= share : $0 <= share }), index > 0 else { return nil }
        return duration * Double(index) / Double(shares.count - 1)
    }

    /// `value` of every share as one keyframe animation, held at its end until the motion goes.
    func run(_ layer: CALayer, _ keyPath: String, _ value: (CGFloat) -> Any) {
        let animation = CAKeyframeAnimation(keyPath: keyPath)
        animation.values = shares.map(value)
        animation.calculationMode = .linear
        animation.duration = duration
        animation.fillMode = .both
        animation.isRemovedOnCompletion = false
        animation.preferredFrameRateRange = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)
        if layer === probe { animation.delegate = starts }
        layer.add(animation, forKey: Self.key(keyPath))
    }

    static func key(_ keyPath: String) -> String { "paperMotion." + keyPath }

    func place(_ view: UIView, _ point: (CGFloat) -> CGPoint) {
        view.layer.position = point(end)
        run(view.layer, "position") { NSValue(cgPoint: point($0)) }
    }

    /// Off at once under the finger, a soft landing: the bezier (0.4, 0.1, 0.35, 1).
    static func eased(_ time: CGFloat) -> CGFloat {
        func bezier(_ u: CGFloat, _ a: CGFloat, _ b: CGFloat) -> CGFloat {
            let v = 1 - u
            return 3 * v * v * u * a + 3 * v * u * u * b + u * u * u
        }
        if time <= 0 { return 0 }
        if time >= 1 { return 1 }
        var low: CGFloat = 0, high: CGFloat = 1
        for _ in 0..<24 {
            let mid = (low + high) / 2
            if bezier(mid, 0.4, 0.35) < time { low = mid } else { high = mid }
        }
        return bezier((low + high) / 2, 0.1, 1)
    }
}

/// Into private and out of it: the regular page is a sheet that folds away from the mark's corner
/// (top right) along a straight crease to the far one, private under it; leaving, it folds back.
/// Share 0 is the regular page flat, 1 is private. A straight crease needs no mesh: the flap is
/// the mirror of the paper it left (Brand/identity.md), so everything is a shift of turned,
/// clipped layers.
public final class PaperFold: PaperMotion {
    let picture: UIView
    public let toPrivate: Bool
    private let crease: Crease
    /// The whole page's, in the fold's own coordinates.
    private let page: CGRect

    /// The crease across a page of `size`, corner to corner (mirrored right to left).
    public struct Crease {
        let center: CGPoint
        let normal: CGVector
        let reach: CGFloat

        public init(size: CGSize, mirrored: Bool) {
            center = CGPoint(x: size.width / 2, y: size.height / 2)
            let half = CGFloat(0.5).squareRoot()
            normal = CGVector(dx: mirrored ? -half : half, dy: -half)
            reach = (size.width + size.height) * half / 2
        }

        /// The share at which the crease passes `point` of the page.
        public func share(passing point: CGPoint) -> CGFloat {
            let along = (point.x - center.x) * normal.dx + (point.y - center.y) * normal.dy
            return min(1, max(0, (1 - along / reach) / 2))
        }

        func offset(_ share: CGFloat) -> CGFloat { reach * (1 - 2 * share) }
        func point(_ share: CGFloat) -> CGPoint {
            CGPoint(x: center.x + normal.dx * offset(share), y: center.y + normal.dy * offset(share))
        }
    }

    /// `picture`: what was there, where it was (its frame is the fold's): the regular page, or on the
    /// way out the bare private ground. `top`: how much of the page lies under a band of glass; the
    /// sheet starts below it, or the glass draws the paper passing under it as a muddy smear.
    public init(picture: UIView, toPrivate: Bool, mirrored: Bool, under top: CGFloat = 0) {
        self.picture = picture
        page = CGRect(origin: .zero, size: picture.bounds.size)
        self.toPrivate = toPrivate
        crease = Crease(size: picture.bounds.size, mirrored: mirrored)
        super.init(frame: picture.frame.inset(by: UIEdgeInsets(top: top, left: 0, bottom: 0, right: 0)))
        bounds.origin.y = top
        clipsToBounds = true
        // The fold's from here on: it goes with it, also when the fold ends before it is drawn.
        addSubview(picture)
    }

    public func play(from share: CGFloat? = nil, finished: @escaping () -> Void) {
        play(from: share ?? (toPrivate ? 0 : 1), to: toPrivate ? 1 : 0, finished: finished)
    }

    public func time(passing point: CGPoint) -> TimeInterval? { time(passing: crease.share(passing: point)) }

    /// The sheet's two moments a hand can feel: it leaves its place (the first corner turns, or the
    /// crease opens), and it lands (the crease at the far corner, or the page flat again), as the
    /// last of it still shows. Nil for one a change turned back midway has behind it.
    public var leaves: TimeInterval? { time(passing: toPrivate ? CGFloat(0.03) : 0.97) }
    public var lands: TimeInterval? { time(passing: toPrivate ? CGFloat(0.99) : 0.01) }

    override func pose() {
        let look = Motion.paperFold
        let crease = crease
        let size = crease.reach * 4
        let angle = atan2(crease.normal.dy, crease.normal.dx)
        let turn = CGAffineTransform(rotationAngle: angle), unturn = turn.inverted()
        /// A clip that ends (`before`) or starts at the crease.
        func half(before: Bool) -> UIView {
            let view = UIView(frame: CGRect(x: 0, y: 0, width: size, height: size))
            view.clipsToBounds = true
            view.layer.anchorPoint = CGPoint(x: before ? 1 : 0, y: 0.5)
            view.transform = turn
            addSubview(view)
            place(view, crease.point)
            return view
        }
        /// In as the sheet lifts, out as it lies flat again.
        func lifted(_ share: CGFloat) -> CGFloat { min(1, min(share, 1 - share) * 8) }

        // The page left: the paper before the crease as the sheet folds away, private beyond the
        // crease as the sheet comes back over it.
        let left = half(before: toPrivate)
        left.addSubview(picture)
        picture.transform = unturn
        let edge = toPrivate ? size : 0
        place(picture) { CGPoint(x: edge - crease.offset($0), y: size / 2) }

        // The sheet's shade on what lies beyond the crease.
        let black = UIColor.black
        let cast = FoldGradientView(
            [black.withAlphaComponent(look.castShade), black.withAlphaComponent(look.castShade * 0.3), .clear], at: [0, 0.35, 1]
        )
        cast.bounds = CGRect(x: 0, y: 0, width: look.castWidth, height: size)
        cast.layer.anchorPoint = CGPoint(x: 0, y: 0.5)
        cast.transform = turn
        addSubview(cast)
        place(cast, crease.point)
        run(cast.layer, "opacity", lifted)

        // The flap: the sheet's underside, mirrored over the crease, over its own soft shadow.
        let holder = half(before: true)
        let mirror = unturn.concatenating(CGAffineTransform(scaleX: -1, y: 1))
        func mirrored(_ share: CGFloat) -> CGPoint { CGPoint(x: size + crease.offset(share), y: size / 2) }
        let shadow = UIView(frame: page)
        shadow.layer.shadowPath = CGPath(rect: page, transform: nil)
        shadow.layer.shadowColor = black.cgColor
        shadow.layer.shadowRadius = look.shadowRadius
        shadow.layer.shadowOffset = .zero
        shadow.layer.shadowOpacity = Float(look.shadowShade)
        shadow.transform = mirror
        holder.addSubview(shadow)
        place(shadow, mirrored)
        run(shadow.layer, "opacity", lifted)
        let flap = UIView(frame: page)
        flap.clipsToBounds = true
        Paper.applyPineUnderside(to: flap, traits: superview?.traitCollection ?? traitCollection)
        flap.transform = mirror
        holder.addSubview(flap)
        place(flap, mirrored)
        // A soft light along the bend, on the paper so its grain shows through.
        let light = FoldGradientView([Palette.pineUnderside[0].withAlphaComponent(0), Palette.pineUnderside[0].withAlphaComponent(0.9)], at: [0, 1])
        light.bounds = CGRect(x: 0, y: 0, width: crease.reach * look.lightReach, height: size)
        light.layer.anchorPoint = CGPoint(x: 1, y: 0.5)
        light.transform = mirror.inverted()
        flap.addSubview(light)
        place(light) { crease.point($0) }

        // The sheet's edge at the bend: one thin line.
        let line = UIView(frame: CGRect(x: 0, y: 0, width: look.edgeWidth, height: size))
        line.backgroundColor = Palette.pineInk
        line.layer.anchorPoint = CGPoint(x: 1, y: 0.5)
        line.transform = turn
        addSubview(line)
        place(line, crease.point)
        run(line.layer, "opacity", lifted)
    }
}

/// Another profile's cards, among equals: both lists lie on one wheel, and it turns sideways a
/// step. Share 0 is the profile earlier in the menu's order, 1 the later one.
public final class CardsTurn: PaperMotion {
    private let picture: UIView
    private weak var incoming: UIView?
    private let forward: Bool
    private let mirrored: Bool
    private var sunk: [(view: UIView, depth: CGFloat)] = []

    /// `picture`: the cards left, `incoming`'s size, over `incoming`, the live cards.
    public init(picture: UIView, over incoming: UIView, forward: Bool) {
        self.picture = picture
        self.incoming = incoming
        self.forward = forward
        mirrored = incoming.effectiveUserInterfaceLayoutDirection == .rightToLeft
        super.init(frame: incoming.frame)
        addSubview(picture)
    }

    public func play(from share: CGFloat? = nil, finished: @escaping () -> Void) {
        play(from: share ?? (forward ? 0 : 1), to: forward ? 1 : 0, finished: finished)
    }

    /// Half the way: both lists as far from the middle.
    public var middle: TimeInterval? { time(passing: CGFloat(0.5)) }

    override public func willMove(toSuperview newSuperview: UIView?) {
        super.willMove(toSuperview: newSuperview)
        guard newSuperview == nil else { return }
        for keyPath in ["transform", "opacity"] { incoming?.layer.removeAnimation(forKey: Self.key(keyPath)) }
        for (view, depth) in sunk { view.layer.zPosition = depth }
        sunk = []
    }

    override func pose() {
        guard let incoming, let host = incoming.superview else { return }
        // Core Animation sorts siblings by depth: what is under the cards goes far back while they
        // turn, or half a card falls behind it.
        for view in host.subviews.prefix(while: { $0 !== incoming }) {
            sunk.append((view, view.layer.zPosition))
            view.layer.zPosition = -20000
        }
        turn(picture.layer, later: !forward)
        turn(incoming.layer, later: forward)
    }

    private func turn(_ layer: CALayer, later: Bool) {
        let look = Motion.cardsTurn
        let width = bounds.width
        let radius = width / 2 / tan(look.step / 2)
        let side: CGFloat = mirrored ? -1 : 1
        run(layer, "transform") { share in
            var t = CATransform3DIdentity
            t.m34 = -1 / (max(width, bounds.height) * look.eye)
            // Back while it turns, so the wheel's edge never comes nearer than the cards at rest.
            let swell = sin(.pi * share)
            t = CATransform3DTranslate(t, 0, 0, -(radius * (1 / cos(look.step / 2) - 1) + width * look.stepBack) * swell - radius)
            t = CATransform3DRotate(t, side * look.step * (later ? 1 - share : -share), 0, 1, 0)
            t = CATransform3DTranslate(t, 0, 0, radius)
            // A little of its depth, to sort by, just behind the controls over the cards.
            t = CATransform3DConcat(t, CATransform3DMakeScale(1, 1, 0.01))
            return NSValue(caTransform3D: CATransform3DConcat(t, CATransform3DMakeTranslation(0, 0, -20)))
        }
        run(layer, "opacity") { share in
            let away = later ? 1 - share : share
            return max(0, 1 - away * look.fade)
        }
    }
}

/// Hears that a motion's animations started: Core Animation says so once their first frame is sent.
private final class StartListener: NSObject, CAAnimationDelegate {
    var bodies: [@MainActor () -> Void] = []

    func animationDidStart(_ anim: CAAnimation) {
        let bodies = bodies
        self.bodies = []
        for body in bodies { body() }
    }
}

private final class FoldGradientView: UIView {
    override class var layerClass: AnyClass { CAGradientLayer.self }

    init(_ colors: [UIColor], at stops: [Double]) {
        super.init(frame: .zero)
        guard let gradient = layer as? CAGradientLayer else { return }
        gradient.colors = colors.map(\.cgColor)
        gradient.locations = stops.map { NSNumber(value: $0) }
        gradient.startPoint = CGPoint(x: 0, y: 0.5)
        gradient.endPoint = CGPoint(x: 1, y: 0.5)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
}
#endif
