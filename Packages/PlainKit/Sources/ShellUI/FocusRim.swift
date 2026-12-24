#if canImport(UIKit)
import DesignSystem
import UIKit

/// The search field's gradient border (`Palette.focusRim`). As the field opens it comes out of the
/// place the finger touched, softly, to both ends, and is whole as the field arrives; closing is
/// the same backwards. It takes the sheet's own progress, so the render server plays it with the
/// rest (`movingLayers`), and at rest it is a plain stroke with nothing over it.
final class FocusRim: UIView {
    /// How the border comes in.
    enum Entrance { case bloom, fade, atOnce }

    private let art = GradientView()
    private let stroke = CAShapeLayer()
    /// What the border shows through on its way.
    private(set) var veil = CALayer()
    /// Where the finger touched, as a share of the field's width from its left.
    var origin: CGFloat = 0.5
    var colors: [CGColor] = [] { didSet { art.gradient.colors = colors } }
    var movingLayers: [CALayer] { [layer, veil] }
    private(set) var entrance = Entrance.bloom
    private var progress: CGFloat = 0

    static let width: CGFloat = 2
    /// The veil's soft end: a third of a phone's field, so no end of the line is ever seen.
    static let softEnd: CGFloat = 72

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        art.gradient.startPoint = CGPoint(x: 0, y: 0.5)
        art.gradient.endPoint = CGPoint(x: 1, y: 0.5)
        stroke.fillColor = nil
        stroke.strokeColor = UIColor.black.cgColor
        stroke.lineWidth = Self.width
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

    /// `next`: 0 resting, 1 open. `moving`: a motion's ends are read or played, so the veil stays on
    /// there too: a closing one is placed at 0 while its keyframes still draw the border.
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
        switch entrance {
        case .fade: alpha = next
        // Whole in the first frames; it does not pop as the field lands closed.
        case .atOnce: alpha = min(1, next / 0.1)
        case .bloom: alpha = next > 0 ? 1 : 0
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if entrance == .bloom {
            // Squared: the field is most of the way there in 100 ms, and the border would be
            // whole before anyone saw where it came from.
            let reach = next * next * (max(origin, 1 - origin) * bounds.width + Self.softEnd)
            veil.bounds = CGRect(x: 0, y: 0, width: 2 * reach, height: bounds.height)
            veil.position = CGPoint(x: origin * bounds.width, y: bounds.midY)
        }
        let mask = entrance == .bloom && (moving || (next > 0 && next < 1)) ? veil : nil
        if layer.mask !== mask { layer.mask = mask }
        CATransaction.commit()
        drawStroke()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        drawStroke()
    }

    /// The stroke follows the glass's size; drawn only while it shows (the focus), so the bar's
    /// collapse, which never shows it, never draws it.
    func drawStroke() {
        guard alpha > 0, stroke.frame != bounds else { return }
        let shape = bounds.insetBy(dx: Self.width / 2, dy: Self.width / 2)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        art.frame = bounds
        stroke.frame = bounds
        stroke.path = UIBezierPath(roundedRect: shape, cornerRadius: shape.height / 2).cgPath
        CATransaction.commit()
    }
}
#endif
