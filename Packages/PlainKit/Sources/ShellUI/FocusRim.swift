#if canImport(UIKit)
import DesignSystem
import UIKit

/// The search field's gradient border (`Palette.focusRim`). As the field opens it comes out of the
/// place the finger touched, softly, and runs to both ends in its own time (`Motion.fieldBorder`):
/// the field is most of the way there before the eye finds the border. Closing, it fades with the
/// field over about 130 ms, so it is never seen on the pill as it lands. The render server plays both,
/// and at rest it is a plain stroke with nothing over it.
final class FocusRim: UIView {
    /// How the border comes in.
    enum Entrance { case bloom, fade, atOnce }

    private let art = GradientView()
    private let stroke = CALayer()
    /// What the border shows through on its way.
    private(set) var veil = CALayer()
    /// Where the finger touched, as a share of the field's width from its left.
    var origin: CGFloat = 0.5
    var colors: [CGColor] = [] { didSet { art.gradient.colors = colors } }
    /// The open field's width: how far the border runs, whatever size it is drawn at now.
    var openWidth: CGFloat = 0
    var movingLayers: [CALayer] { [layer, art.layer, stroke, veil] }
    private(set) var entrance = Entrance.bloom
    private var progress: CGFloat = 0
    private var isMoving = false
    /// The progress the field began to leave from: the border fades with it. Nil while it comes, or
    /// stands.
    private var leavesFrom: CGFloat?
    /// A finger has the field: an end of its way is not a rest.
    private var isHeld = false
    /// The opening has been asked for and its motion has not begun.
    private var growthWaits = false
    private var growthStart: CFTimeInterval = 0
    static let growthKey = "plain.rim.growth"
    private var isGrowing: Bool { veil.animation(forKey: Self.growthKey) != nil }

    static let width: CGFloat = 2
    /// The veil's soft end: a third of a phone's field, so no end of the line is ever seen.
    static let softEnd: CGFloat = 72

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        art.gradient.startPoint = CGPoint(x: 0, y: 0.5)
        art.gradient.endPoint = CGPoint(x: 1, y: 0.5)
        stroke.borderColor = UIColor.black.cgColor
        stroke.borderWidth = Self.width
        art.layer.mask = stroke
        addSubview(art)
        veil.contents = Self.veilPicture
        // The soft ends keep their width; only the solid middle stretches.
        veil.contentsCenter = CGRect(x: 0.49, y: 0, width: 0.02, height: 1)
        alpha = 0
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// Clear, solid, clear: one row of pixels, made with the pill and never in a tap.
    private static let veilPicture: CGImage? = {
        let solid = 4, soft = Int(softEnd), width = 2 * soft + solid
        let pixels = (0..<width).map { x -> UInt8 in
            let t = min(1, (Double(min(x, width - 1 - x)) + 0.5) / Double(soft))
            return UInt8((255 * t * t * (3 - 2 * t)).rounded())
        }
        guard let data = CGDataProvider(data: Data(pixels.flatMap { [0, 0, 0, $0] }) as CFData) else { return nil }
        return CGImage(
            width: width, height: 1, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: data, decode: nil, shouldInterpolate: true, intent: .defaultIntent
        )
    }()

    static func entrance(highContrast: Bool, plain: Bool) -> Entrance {
        highContrast ? .atOnce : plain ? .fade : .bloom
    }

    /// The field starts to open, from rest or turned around: a border still seen comes back as it
    /// went; one that is gone runs again from the finger.
    func comes() {
        isHeld = false
        if let from = leavesFrom, progress > 0, Self.leaving(progress, from: from) > 0 { return }
        guard leavesFrom != nil || progress == 0 else { return }
        leavesFrom = nil
        growthWaits = true
    }

    /// The field starts to close, or a finger takes it, at `progress`.
    func leaves(from progress: CGFloat, held: Bool = false) {
        isHeld = held
        growthWaits = false
        if leavesFrom == nil { leavesFrom = max(progress, 0.01) }
    }

    /// The border's opacity on the way out: gone with a fifth of the way left, which the field reaches
    /// in 130 ms of its 300. Any shorter it reads as a blink.
    static func leaving(_ progress: CGFloat, from: CGFloat) -> CGFloat {
        min(max((progress / from - 0.2) / 0.7, 0), 1)
    }

    /// Runs the border from the finger to both ends, from `start` in media time. The render server
    /// has it whole from here: typing, or a busy main thread, holds none of it up.
    /// `atCommit`: from the coming commit instead, as the glass it belongs to.
    func grow(at start: CFTimeInterval, atCommit: Bool = false) {
        guard entrance == .bloom, growthWaits || (isGrowing && growthStart > CACurrentMediaTime()) else { return }
        growthWaits = false
        growthStart = start
        let (x1, y1, x2, y2) = Motion.fieldBorderCurve
        grow(
            from: 0, over: Motion.fieldBorder, begin: atCommit ? 0 : veil.convertTime(start, from: nil),
            timing: CAMediaTimingFunction(controlPoints: Float(x1), Float(y1), Float(x2), Float(y2))
        )
    }

    private func grow(from width: CGFloat, over duration: TimeInterval, begin: CFTimeInterval, timing: CAMediaTimingFunction) {
        let growth = CABasicAnimation(keyPath: "bounds.size.width")
        growth.fromValue = width
        growth.toValue = veil.bounds.width
        growth.duration = duration
        growth.timingFunction = timing
        growth.beginTime = begin
        growth.fillMode = .backwards
        growth.preferredFrameRateRange = SpringDriver.fullFrameRateRange
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self] in
            guard let self, !self.isGrowing else { return }
            self.updateMask()
        }
        veil.add(growth, forKey: Self.growthKey)
        updateMask()
        CATransaction.commit()
    }

    /// `next`: 0 resting, 1 open. `moving`: a motion's ends are read or played, not a rest.
    func setProgress(_ next: CGFloat, moving: Bool) {
        let next = min(max(next, 0), 1)
        // Asked as it leaves either end, not at every step: a setting may change while it is open.
        if progress == 0 || progress == 1, next != progress {
            entrance = Self.entrance(
                highContrast: traitCollection.accessibilityContrast == .high,
                plain: Motion.prefersCrossfade || ProcessInfo.processInfo.isLowPowerModeEnabled
            )
        }
        progress = next
        isMoving = moving
        if !moving, !isHeld, next == 1 { leavesFrom = nil }
        if !moving, !isHeld, next == 0 {
            leavesFrom = nil
            veil.removeAnimation(forKey: Self.growthKey)
        }
        switch entrance {
        case .fade: alpha = next
        // Whole in the first frames; it does not pop as the field lands closed.
        case .atOnce: alpha = min(1, next / 0.1)
        case .bloom: alpha = leavesFrom.map { Self.leaving(next, from: $0) } ?? (next > 0 || moving ? 1 : 0)
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // The veil stands whole over the open field; its growth is an animation of its own (`grow`).
        let reach = max(origin, 1 - origin) * max(openWidth, bounds.width) + Self.softEnd
        let widens = isGrowing && abs(veil.bounds.width - 2 * reach) > 0.5
        veil.bounds = CGRect(x: 0, y: 0, width: 2 * reach, height: max(veil.bounds.height, bounds.height))
        // The window changed under it: it runs on to the new ends in the time it had left.
        if widens, let seen = veil.presentation()?.bounds.width {
            let left = growthStart + Motion.fieldBorder - CACurrentMediaTime()
            if left > 0.02 { grow(from: seen, over: left, begin: 0, timing: CAMediaTimingFunction(name: .easeOut)) }
        }
        veil.position = CGPoint(x: origin * bounds.width, y: bounds.midY)
        updateMask()
        CATransaction.commit()
        drawStroke()
    }

    private func updateMask() {
        let mask = entrance == .bloom && isGrowing ? veil : nil
        if layer.mask !== mask { layer.mask = mask }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        drawStroke()
    }

    /// The stroke follows the glass's size; drawn only while it shows (the focus), so the bar's
    /// collapse, which never shows it, never draws it. A border of a layer, not a path: its ends
    /// stay round at every size the render server draws between two steps.
    func drawStroke() {
        guard alpha > 0 || isMoving, stroke.frame != bounds else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        art.frame = bounds
        stroke.frame = bounds
        stroke.cornerRadius = bounds.height / 2
        CATransaction.commit()
    }
}
#endif
