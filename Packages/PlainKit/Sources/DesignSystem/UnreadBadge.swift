#if canImport(UIKit)
import UIKit

/// The system's unread red, as iOS draws an app icon's badge and a bar button's indicator: one
/// red in both appearances and on Night, never Plain's accent (it means "unread", nothing else).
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

/// A red count over a glyph, as an app icon's badge: white digits in a red capsule at least as
/// wide as it is tall ("3", "12", "99+"). The start screen's Messages shortcut wears it.
public final class UnreadCountBadge: UIView {
    private let label = UILabel()

    public override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = UnreadMark.color
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        label.textColor = .white
        label.textAlignment = .center
        label.adjustsFontForContentSizeCategory = true
        // The caption's size up to the largest standard text size: a badge never grows past the
        // glyph it sits on.
        label.maximumContentSizeCategory = .extraExtraExtraLarge
        label.font = UIFontMetrics(forTextStyle: .caption2).scaledFont(for: .systemFont(ofSize: 12, weight: .semibold))
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: centerXAnchor),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            label.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 5),
            heightAnchor.constraint(equalTo: label.heightAnchor, constant: 4),
            widthAnchor.constraint(greaterThanOrEqualTo: heightAnchor),
            // As tight as the digits allow ("3" is a circle, "12" a short capsule).
            {
                let tight = widthAnchor.constraint(equalTo: label.widthAnchor, constant: 10)
                tight.priority = .defaultHigh
                return tight
            }(),
        ])
        isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    public override func layoutSubviews() {
        super.layoutSubviews()
        layer.cornerRadius = bounds.height / 2
    }

    /// The count to show, or nil for none.
    public var text: String? {
        get { isHidden ? nil : label.text }
        set {
            label.text = newValue
            isHidden = newValue == nil
        }
    }
}
#endif
