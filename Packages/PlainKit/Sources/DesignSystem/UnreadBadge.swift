#if canImport(UIKit)
import CoreText
import UIKit

/// The system's unread red, as iOS draws an app icon's badge and a bar button's indicator: one
/// red in both appearances and on Pine, never Plain's accent (it means "unread", nothing else).
public enum UnreadMark {
    public static let color = UIColor.systemRed
}

/// A red dot on a glyph: something unread behind it (the pill's Messages glyph, More, the side
/// pane's Messages segment). It takes no touches and no VoiceOver focus: the control it sits on
/// says the count in words. Placed by its owner at the glyph's top trailing corner.
public final class UnreadDot: UIView {
    public init(diameter: CGFloat) {
        super.init(frame: CGRect(x: 0, y: 0, width: diameter, height: diameter))
        backgroundColor = UnreadMark.color
        layer.cornerRadius = diameter / 2
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// Shows or hides the dot: it scales in from nothing and fades out, quickly (Reduce Motion: a
    /// fade). Outside a window, at once.
    public func setShown(_ shown: Bool, animated: Bool) {
        guard shown != isOn else { return }
        isOn = shown
        guard animated, window != nil, UIView.areAnimationsEnabled else {
            isHidden = !shown
            alpha = shown ? 1 : 0
            transform = .identity
            return
        }
        if shown, isHidden {
            alpha = 0
            isHidden = false
            if !Motion.prefersCrossfade { transform = CGAffineTransform(scaleX: 0.2, y: 0.2) }
        }
        UIView.animate(Motion.quick, changes: {
            self.alpha = shown ? 1 : 0
            self.transform = .identity
        }, completion: Motion.ensured(Motion.quickSpring) { [weak self] in
            guard let self, !self.isOn else { return }
            self.isHidden = true
        })
    }

    /// Whether the dot is wanted (it may still be fading).
    public private(set) var isOn = false
}

/// A count, as an app icon's badge: digits on a circle, a capsule from two digits on ("3",
/// "12", "99+"). The start screen's Messages shortcut wears it in red, a chat's row in the accent.
///
/// The digits are drawn as shapes, not set in a label: their ink sits in the exact middle. A label
/// centers the line's box, whose room for descenders and each digit's own side room pull it off,
/// and text is moved to a whole pixel as it is drawn.
public final class UnreadCountBadge: UIView {
    private var digits: CGPath?
    private var size = CGSize.zero
    private let color: UIColor
    private let digitColor: UIColor

    public init(color: UIColor = UnreadMark.color, digits: UIColor = .white) {
        self.color = color
        digitColor = digits
        super.init(frame: .zero)
        backgroundColor = .clear
        contentMode = .redraw
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        for axis in [NSLayoutConstraint.Axis.horizontal, .vertical] {
            setContentHuggingPriority(.required, for: axis)
            setContentCompressionResistancePriority(.required, for: axis)
        }
        isHidden = true
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (badge: Self, _) in badge.measure() }
        registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitAccessibilityContrast.self, PrivateLook.self]) { (badge: Self, _) in
            badge.setNeedsDisplay()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// The count to show, or nil for none.
    public var text: String? {
        didSet {
            isHidden = text == nil
            if text != oldValue { measure() }
        }
    }

    public override var intrinsicContentSize: CGSize { size }

    private func measure() {
        guard let text else { return digits = nil }
        // The caption's size up to the largest standard text size: a badge never grows past what
        // it sits beside.
        let category = min(traitCollection.preferredContentSizeCategory, .extraExtraExtraLarge)
        let font = UIFontMetrics(forTextStyle: .caption2).scaledFont(
            for: .systemFont(ofSize: 12, weight: .semibold), compatibleWith: UITraitCollection(preferredContentSizeCategory: category)
        )
        let path = Self.shape(of: text, in: font), ink = path.boundingBoxOfPath
        digits = path
        let height = (font.pointSize * 1.5).rounded()
        size = CGSize(width: text.count == 1 ? height : max(height, (ink.width + font.pointSize * 0.9).rounded(.up)), height: height)
        invalidateIntrinsicContentSize()
        setNeedsDisplay()
    }

    public override func draw(_ rect: CGRect) {
        guard let digits, let context = UIGraphicsGetCurrentContext() else { return }
        let round = min(bounds.width, bounds.height) / 2
        context.setFillColor(color.cgColor)
        context.addPath(CGPath(roundedRect: bounds, cornerWidth: round, cornerHeight: round, transform: nil))
        context.fillPath()
        let ink = digits.boundingBoxOfPath
        context.translateBy(x: bounds.midX - ink.midX, y: bounds.midY + ink.midY)
        context.scaleBy(x: 1, y: -1)
        context.addPath(digits)
        context.setFillColor(digitColor.cgColor)
        context.fillPath()
    }

    private static func shape(of text: String, in font: UIFont) -> CGPath {
        let path = CGMutablePath()
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [.font: font]))
        for run in CTLineGetGlyphRuns(line) as? [CTRun] ?? [] {
            let count = CTRunGetGlyphCount(run)
            var glyphs = [CGGlyph](repeating: 0, count: count), places = [CGPoint](repeating: .zero, count: count)
            CTRunGetGlyphs(run, CFRange(), &glyphs)
            CTRunGetPositions(run, CFRange(), &places)
            for (glyph, place) in zip(glyphs, places) {
                guard let shape = CTFontCreatePathForGlyph(font, glyph, nil) else { continue }
                path.addPath(shape, transform: CGAffineTransform(translationX: place.x, y: place.y))
            }
        }
        return path
    }
}
#endif
