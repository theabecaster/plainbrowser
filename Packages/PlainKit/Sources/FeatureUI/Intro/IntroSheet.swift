#if canImport(UIKit)
import BrowserCore
import DesignSystem
import Soundtrack
import UIKit

/// What the launch splash leaves the intro on a first run: its pictures and where they lie, so that
/// the mark on the screen goes on as the intro's own (docs/decisions.md, "First run: one logo").
struct SplashHandover {
    let art: SplashArt
    let layout: SplashLayout
    /// The splash's haptics, for the opening's own; nil when none may play.
    var haptics: HapticCuePlayer?
}

/// The icon's paper from the splash, lying over the intro's. It opens from behind the mark, a round
/// hole with its shadow on the paper below, until it has cleared the screen.
///
/// The hole (a circle's bounds, its corner radius and its shade) moves on the render
/// server, with no mask. What shows in the hole is the intro's own paper again, lying where the paper
/// under this view lies, so the view can go without a change.
final class IntroSheetView: UIView {
    let layout: SplashLayout
    /// The clock and the battery are light on this paper.
    let statusBarIsLight: Bool
    private var haptics: HapticCuePlayer?
    private let opening: IntroSheetOpening
    private let hole = UIView()
    private let ground = IntroPaper.makeGround()
    private let shade = CAGradientLayer()

    /// How dark the sheet's shadow is on the paper below, under the edge toward the light.
    private static let shadow = 0.3

    init(_ handover: SplashHandover) {
        layout = handover.layout
        opening = IntroSheetOpening(layout: handover.layout)
        haptics = handover.haptics
        statusBarIsLight = handover.art.theme.statusBarIsLight
        super.init(frame: CGRect(origin: .zero, size: handover.layout.size))
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        accessibilityElementsHidden = true
        let field = CALayer()
        field.contents = handover.art.field.image
        field.frame = bounds
        layer.addSublayer(field)
        if let picture = handover.art.grain {
            let grain = SplashGrainLayers(picture)
            grain.layout(layout)
            layer.addSublayer(grain.group)
        }
        hole.clipsToBounds = true
        ground.frame = bounds
        hole.addSubview(ground)
        shade.type = .radial
        let ink = SplashColor(0x0A0830)
        shade.colors = IntroSheetOpening.Shade.shares.map { ink.alpha(Self.shadow * $0).cgColor }
        hole.layer.addSublayer(shade)
        addSubview(hole)
        place(0)
        // Behind the mark, and not there at all before it opens.
        hole.layer.opacity = 0
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    private func place(_ share: Double) {
        let circle = opening.circle(at: share), dark = opening.shade(at: share)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // Its own coordinates are this view's, so the paper in it lies still.
        hole.bounds = circle
        hole.center = CGPoint(x: circle.midX, y: circle.midY)
        hole.layer.cornerRadius = circle.width / 2
        shade.frame = circle
        shade.startPoint = dark.center
        shade.endPoint = dark.corner
        shade.locations = dark.stops.map { NSNumber(value: $0) }
        shade.opacity = Float(dark.opacity)
        CATransaction.commit()
    }

    /// Opens the sheet; `completion` once it has cleared the screen, or has been taken away.
    func open(completion: @escaping () -> Void) {
        // Background work that holds the main thread waits, as it does for the splash.
        MainThreadQuiet.hold()
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self] in
            MainThreadQuiet.release()
            // Open: the last tap, a moment ago, may die away.
            self?.haptics = nil
            completion()
        }
        place(1)
        let steps = Int((FixedChoices.introSheetOpening * 120).rounded())
        let shares = (0...steps).map { Double($0) / Double(steps) }
        func move(_ layer: CALayer, _ key: String, _ value: (Double) -> Any) {
            let a = CAKeyframeAnimation(keyPath: key)
            a.values = shares.map(value)
            a.calculationMode = .linear
            a.duration = FixedChoices.introSheetOpening
            a.preferredFrameRateRange = LaunchSplashView.frameRate
            layer.add(a, forKey: "open " + key)
        }
        let opening = opening
        func middle(_ share: Double) -> NSValue { NSValue(cgPoint: opening.center(at: share)) }
        hole.layer.opacity = 1
        move(hole.layer, "bounds") { NSValue(cgRect: opening.circle(at: $0)) }
        move(hole.layer, "position", middle)
        move(hole.layer, "cornerRadius") { opening.radius(at: $0) }
        move(shade, "bounds") { NSValue(cgRect: CGRect(origin: .zero, size: opening.circle(at: $0).size)) }
        move(shade, "position", middle)
        move(shade, "startPoint") { NSValue(cgPoint: opening.shade(at: $0).center) }
        move(shade, "endPoint") { NSValue(cgPoint: opening.shade(at: $0).corner) }
        move(shade, "locations") { opening.shade(at: $0).stops.map { NSNumber(value: $0) } }
        move(shade, "opacity") { opening.shade(at: $0).opacity }
        CATransaction.commit()
        // From the first frame that shows it.
        haptics?.play(opening.haptics(), atHost: CACurrentMediaTime() + 1.0 / 60)
    }

    /// Reduce Motion: the icon's paper fades off the intro's, under the mark, which stays.
    func fade(completion: @escaping () -> Void) {
        haptics = nil
        UIView.animate(withDuration: Motion.crossfadeDuration, delay: 0, options: [.curveEaseInOut]) {
            self.alpha = 0
        } completion: { _ in completion() }
    }

    /// Taken away, with the intro or by a new window size, before it has opened: nothing more is felt.
    isolated deinit { haptics?.stop() }

    /// The share of the opening after which the clock is on the intro's paper.
    var clearsTop: Double { opening.share(reaching: layout.center.y) }
}
#endif
