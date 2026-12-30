#if canImport(UIKit)
import QuartzCore
import UIKit

extension Motion {
    /// The turn to another profile's cards; the new cards take taps from the first frame.
    public static let paperDuration: TimeInterval = 0.5

    /// The cards' turn: a `step` of the wheel (radians) carries one list off and the next one in;
    /// the `eye` stands twice the longer side away; `stepBack` keeps the wheel's edge behind the
    /// screen; `fade` has each list gone before it reaches the side, so two lists never lie over
    /// each other.
    static let cardsTurn = (step: CGFloat(1.1), eye: CGFloat(2), stepBack: CGFloat(0.06), fade: CGFloat(1.4))

    /// Whether a change may move as paper: not under Reduce Motion, in Low Power Mode, on a hot
    /// phone, or while the private shield is leaving, which keep the crossfade.
    public static var playsPaper: Bool {
        #if DEBUG
        if let debugPlaysPaper { return debugPlaysPaper }
        #endif
        let process = ProcessInfo.processInfo
        return !prefersCrossfade && !crossfadesAtOnce && !process.isLowPowerModeEnabled
            && process.thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue
    }

    #if DEBUG
    /// Tests can turn on neither Low Power Mode nor heat, and a test Mac may be hot.
    static var debugPlaysPaper: Bool?
    #endif
}

/// One paper figure at a time: the frame that opens for frameless mode never starts beside one, and
/// goes when one starts.
@MainActor
public protocol PaperFigure: UIView {
    /// Another figure starts: no paper of this one is drawn any more. What moves with it goes on.
    func yieldPaper()
}

/// Paper that moves on a screen of its own (the start screen's parts). It never waits for a figure:
/// a figure goes for it.
@MainActor
public protocol PaperMover: AnyObject {
    /// On its way, or bound to start.
    var isPaperMoving: Bool { get }
}

@MainActor
public enum PaperStage {
    private static weak var figure: PaperFigure?
    private static weak var motion: UIView?
    private static weak var mover: PaperMover?
    /// The launch splash, for as long as it lives: Plain's start is a paper figure too.
    public static weak var opening: AnyObject?

    /// Whether `figure` may draw its paper now.
    public static func take(_ figure: PaperFigure) -> Bool {
        guard motion?.superview == nil, mover?.isPaperMoving != true, opening == nil else { return false }
        self.figure = figure
        return true
    }

    /// `motion` starts to move over the screen, for as long as it is in it.
    public static func take(motion: UIView) {
        self.motion = motion
        clear()
    }

    public static func take(_ mover: PaperMover) {
        self.mover = mover
        clear()
    }

    private static func clear() {
        figure?.yieldPaper()
        figure = nil
    }
}

/// A picture of what was there, moving as paper over what is there now. Core Animation only, so a
/// busy main thread never holds a frame. The live views under it are already the new ones and take
/// every touch.
///
/// Its `share` says where a change is, 0 to 1. The way back runs the same poses from 1 to 0, and a
/// change caught midway starts from the share on screen.
public class PaperMotion: UIView {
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
    /// motion removed before its end.
    public func play(from start: CGFloat, to end: CGFloat, finished: @escaping () -> Void) {
        self.start = start
        self.end = end
        guard abs(end - start) > 0.001 else {
            removeFromSuperview()
            return finished()
        }
        PaperStage.take(motion: self)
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

    /// Runs `body` as the motion's first frame goes to the screen, with the media clock's time of
    /// any of its moments: the work of the change comes before it, so the call to `play` is too
    /// early.
    public func onStart(_ body: @escaping @MainActor (_ time: (TimeInterval) -> CFTimeInterval) -> Void) {
        starts.bodies.append { [weak self] in
            guard let self, superview != nil else { return }
            let layer = probe
            let begun = layer.animation(forKey: Self.key("position"))?.beginTime ?? 0
            let start = begun > 0 ? begun : layer.convertTime(CACurrentMediaTime(), from: nil)
            body { layer.convertTime(start + $0, to: nil) }
        }
    }

    /// Adds the motion's animations (`run`).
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

    /// The bezier (0.4, 0.1, 0.35, 1).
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

/// Another profile's cards: both lists lie on one wheel, and it turns sideways a step. Share 0 is
/// the profile earlier in the menu's order.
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
#endif
