#if canImport(UIKit)
import DesignSystem
import UIKit

/// A glyph button that can wear the unread dot at its symbol's top trailing corner, where iOS
/// puts a bar button's indicator badge: the pill's Messages glyph.
///
/// The dot lives in another view (`setDot(_:host:)`), held to the button by constraints: inside
/// the pill's interactive glass a button's own content is drawn in the glass's adaptive style,
/// which on Night turned the system red to a dark maroon (captures, 2026-12-07). The dot's holder
/// takes the button's opacity, so it fades with it.
final class GlyphDotButton: UIButton {
    private let holder = UIView()
    private(set) var dot: UnreadDot?
    private var dotX: NSLayoutConstraint?
    private var dotY: NSLayoutConstraint?

    /// Puts `dot` in `host`, a view that holds the button too (the glass's content).
    func setDot(_ dot: UnreadDot, host: UIView) {
        holder.isUserInteractionEnabled = false
        holder.isAccessibilityElement = false
        holder.frame = host.bounds
        holder.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        holder.alpha = alpha
        host.addSubview(holder)
        dot.translatesAutoresizingMaskIntoConstraints = false
        holder.addSubview(dot)
        let x = dot.centerXAnchor.constraint(equalTo: centerXAnchor)
        let y = dot.centerYAnchor.constraint(equalTo: centerYAnchor)
        NSLayoutConstraint.activate([
            x, y,
            dot.widthAnchor.constraint(equalToConstant: dot.bounds.width),
            dot.heightAnchor.constraint(equalToConstant: dot.bounds.height),
        ])
        dotX = x
        dotY = y
        self.dot = dot
        setNeedsLayout()
    }

    override var alpha: CGFloat {
        didSet { holder.alpha = alpha }
    }

    /// The dot's offset from the button's center: the symbol's top trailing corner, pulled in a
    /// quarter of the dot so it overlaps the symbol's edge as the system's indicator does.
    override func layoutSubviews() {
        super.layoutSubviews()
        guard let dot, let image = imageView?.frame, !image.isEmpty else { return }
        let inset = dot.bounds.width * 0.25
        let rtl = effectiveUserInterfaceLayoutDirection == .rightToLeft
        let x = ((rtl ? image.minX + inset : image.maxX - inset) - bounds.midX).rounded()
        let y = (image.minY + inset - bounds.midY).rounded()
        if dotX?.constant != x { dotX?.constant = x }
        if dotY?.constant != y { dotY?.constant = y }
    }
}

extension UnreadDot {
    /// Centers `dot` on the top trailing corner of `glyph` (a symbol's frame in `container`),
    /// pulled in a little so it overlaps the symbol's edge as the system's indicator does.
    static func place(_ dot: UnreadDot, on glyph: CGRect, in container: UIView) {
        guard !glyph.isEmpty else { return }
        let inset = dot.bounds.width * 0.25
        let rtl = container.effectiveUserInterfaceLayoutDirection == .rightToLeft
        let x = rtl ? glyph.minX + inset : glyph.maxX - inset
        let center = CGPoint(x: x, y: glyph.minY + inset)
        if dot.center != center { dot.center = center }
        container.bringSubviewToFront(dot)
    }
}
#endif
