#if canImport(UIKit)
import DesignSystem
import UIKit

/// A glyph button that can wear the unread dot at its symbol's top trailing corner, where iOS
/// puts a bar button's indicator badge: the pill's Messages glyph.
final class GlyphDotButton: UIButton {
    var dot: UnreadDot? {
        didSet {
            oldValue?.removeFromSuperview()
            if let dot { addSubview(dot) }
            setNeedsLayout()
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard let dot, let image = imageView else { return }
        UnreadDot.place(dot, on: image.frame, in: self)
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
