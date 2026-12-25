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

/// The icon's paper from the splash, lying over the intro's. It opens outward from the mark's ring,
/// a round hole with a lit edge and its shadow on the paper below, until it has cleared the screen.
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

    /// How dark the sheet's shadow is on the paper below, at the sheet's edge.
    private static let shadow = 0.34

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
        // The light is at the top left: the sheet's shadow falls deeper under that edge.
        shade.startPoint = CGPoint(x: 0.512, y: 0.516)
        shade.endPoint = CGPoint(x: 1.02, y: 1.024)
        let ink = SplashColor(0x0A0830)
        shade.colors = [ink.alpha(0), ink.alpha(Self.shadow * 0.25), ink.alpha(Self.shadow)].map(\.cgColor)
        hole.layer.addSublayer(shade)
        hole.layer.borderColor = SplashColor(0xFFFFFF, alpha: 0.55).cgColor
        hole.layer.borderWidth = 0.7
        addSubview(hole)
        place(opening.start)
        // Not there before it opens: the mark does not cover all of it.
        hole.layer.opacity = 0
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// The shadow's stops: a dozen points wide, whatever the hole's size.
    private static func edge(at r: CGFloat) -> [NSNumber] {
        let near = min(14 / r, 0.3)
        return [NSNumber(value: 1 - near), NSNumber(value: 1 - near * 0.4), 1]
    }

    private func place(_ circle: CGRect) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // Its own coordinates are this view's, so the paper in it lies still.
        hole.bounds = circle
        hole.center = CGPoint(x: circle.midX, y: circle.midY)
        hole.layer.cornerRadius = circle.width / 2
        shade.frame = circle
        shade.locations = Self.edge(at: circle.width / 2)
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
        place(opening.end)
        let steps = Int((FixedChoices.introSheetOpening * 120).rounded())
        let circles = (0...steps).map { opening.circle(at: Double($0) / Double(steps)) }
        func move(_ layer: CALayer, _ key: String, _ value: (CGRect) -> Any) {
            let a = CAKeyframeAnimation(keyPath: key)
            a.values = circles.map(value)
            a.calculationMode = .linear
            a.duration = FixedChoices.introSheetOpening
            a.preferredFrameRateRange = LaunchSplashView.frameRate
            layer.add(a, forKey: "open " + key)
        }
        let corner = CABasicAnimation(keyPath: "opacity")
        corner.fromValue = 0
        corner.duration = FixedChoices.introCornerFade
        hole.layer.opacity = 1
        hole.layer.add(corner, forKey: "corner")
        move(hole.layer, "bounds") { NSValue(cgRect: $0) }
        move(hole.layer, "cornerRadius") { $0.width / 2 }
        move(shade, "bounds") { NSValue(cgRect: CGRect(origin: .zero, size: $0.size)) }
        move(shade, "locations") { Self.edge(at: $0.width / 2) }
        CATransaction.commit()
        // From the first frame that shows it.
        haptics?.play(opening.haptics(), atHost: CACurrentMediaTime() + 1.0 / 60)
    }

    /// Taken away, with the intro or by a new window size, before it has opened: nothing more is felt.
    isolated deinit { haptics?.stop() }

    /// The share of the opening after which the clock is on the intro's paper.
    var clearsTop: Double { opening.share(reaching: layout.center.y) }
}
#endif
