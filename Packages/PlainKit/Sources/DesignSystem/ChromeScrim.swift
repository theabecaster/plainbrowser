#if canImport(UIKit)
import UIKit

/// A soft paper glow under a floating control's glass, so its text and symbols read over any
/// page (ux-audit item 3; docs/polish-backlog.md, "Hard edge look"). Liquid Glass shows the page
/// through itself almost unblurred, so body text ran under "Not Secure — host" and the buttons.
/// The shell's bar and pill have it, and the tab gallery's bar over a dense grid of cards.
///
/// It is local, never a band: the shape of each glass shape, its edge softened over `feather`
/// points, and nothing past it, so the capsules still float apart over a colored page. The
/// glass above it then shows mostly paper. It
/// sits inside the control, behind its glass, so it moves, scales and fades with the control
/// (the collapse, the hide, the gallery) with no work of its own per frame. One layer shadow with
/// a fixed path: no offscreen pass.
///
/// Its values are Plain's (`FixedChoices.chromeGlowFeather`, `chromeGlowInset`,
/// `chromeGlowOpacity`); the control that owns it passes them in.
public final class ChromeScrim: UIView {
    /// The glass shapes to glow under, in this view's coordinates.
    public var shapes: [CGRect] = [] {
        didSet { if shapes != oldValue { updatePath() } }
    }
    /// The private tint's ground in place of Paper.
    public var isPrivate = false {
        didSet { if isPrivate != oldValue { resolveColor() } }
    }

    /// Drawn this far inside the glass edge, so the softening stays under the glass's own rim.
    private let inset: CGFloat
    /// Under the glass the page shows only faintly; at the edge the glow fades out. The inner
    /// screen's top band turns this ground off (`setScrimShown`), so the lighter glass shows its
    /// refraction there; on phones and the outer screen legibility wins.
    private let opacity: (light: CGFloat, dark: CGFloat)

    /// - Parameters:
    ///   - feather: the softening at the glass edge (the shadow's blur radius).
    ///   - inset: how far inside the glass edge the glow is drawn.
    ///   - opacity: the glow's opacity in light and dark appearance.
    public init(feather: Double, inset: Double, opacity: (light: Double, dark: Double)) {
        self.inset = CGFloat(inset)
        self.opacity = (CGFloat(opacity.light), CGFloat(opacity.dark))
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        layer.shadowOffset = .zero
        layer.shadowRadius = CGFloat(feather)
        layer.shadowOpacity = 1
        resolveColor()
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (scrim: ChromeScrim, _) in scrim.resolveColor() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func resolveColor() {
        let ground = isPrivate ? Palette.privateBackground : Palette.background
        let alpha = traitCollection.userInterfaceStyle == .dark ? opacity.dark : opacity.light
        layer.shadowColor = ground.resolvedColor(with: traitCollection).withAlphaComponent(alpha).cgColor
    }

    private func updatePath() {
        let path = UIBezierPath()
        for shape in shapes where !shape.isEmpty {
            let rect = shape.insetBy(dx: inset, dy: inset)
            path.append(UIBezierPath(roundedRect: rect, cornerRadius: min(rect.height, rect.width) / 2))
        }
        layer.shadowPath = path.cgPath
    }
}
#endif
