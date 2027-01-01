#if canImport(UIKit)
import UIKit

/// The one way to make Liquid Glass (docs/ui-reference.md): only on floating controls, never glass
/// on glass. Under Reduce Transparency the system swaps in an opaque material itself.
///
/// Floating controls that sit together go in one `makeContainer` view, so they tint as one and
/// merge where they meet.
public enum Glass {
    public enum Shape {
        case capsule
        case rounded(CGFloat)
    }

    /// A glass background for a floating control. Put the control's content in `contentView`.
    /// - Parameter interactive: the glass reacts to touches (a control that is itself the button).
    /// - Parameter tint: the color mixed into the glass; `Palette.glassTint` unless the control
    ///   floats over a surface that already has it.
    public static func makeView(
        shape: Shape = .capsule, interactive: Bool = false, tint: UIColor = Palette.glassTint
    ) -> UIVisualEffectView {
        let effect = UIGlassEffect(style: .regular)
        effect.tintColor = tint
        effect.isInteractive = interactive
        let view = UIVisualEffectView(effect: effect)
        switch shape {
        case .capsule: view.cornerConfiguration = .capsule()
        case .rounded(let radius): view.cornerConfiguration = .uniformCorners(radius: .fixed(radius))
        }
        return view
    }

    /// Private's lift and the line at the edge of a floating control: over a black page its black
    /// glass and the system's own rim cannot be seen. Hidden outside private.
    /// - Parameter framed: the glass is placed by its frame: the line goes along by its mask, and
    ///   lays nothing out as the glass is resized with a scroll.
    public static func setPrivateEdge(_ isPrivate: Bool, on glass: UIVisualEffectView, framed: Bool = false) {
        let shown = glass.contentView.subviews.lazy.compactMap { $0 as? GlassEdge }.first
        guard isPrivate else {
            shown?.isHidden = true
            return
        }
        if let shown {
            shown.isHidden = false
            return
        }
        let edge = GlassEdge(frame: glass.contentView.bounds)
        edge.cornerConfiguration = glass.cornerConfiguration
        glass.contentView.insertSubview(edge, at: 0)
        // Beside content in a layout it needs constraints: a mask made before the glass had its
        // width leaves the line short of the capsule's end.
        guard !framed else { return }
        edge.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            edge.leadingAnchor.constraint(equalTo: glass.contentView.leadingAnchor),
            edge.trailingAnchor.constraint(equalTo: glass.contentView.trailingAnchor),
            edge.topAnchor.constraint(equalTo: glass.contentView.topAnchor),
            edge.bottomAnchor.constraint(equalTo: glass.contentView.bottomAnchor),
        ])
    }

    /// The line comes and goes with glass that does (`setPrivateEdge`).
    public static func setPrivateEdge(alpha: CGFloat, on glass: UIVisualEffectView) {
        for case let edge as GlassEdge in glass.contentView.subviews { edge.alpha = alpha }
    }

    /// A container that renders the glass views inside its `contentView` as one surface. It takes
    /// no touches itself, so it can cover the whole screen.
    /// - Parameter spacing: how close two glass shapes come before they start to merge.
    public static func makeContainer(spacing: CGFloat) -> UIVisualEffectView {
        let effect = UIGlassContainerEffect()
        effect.spacing = spacing
        return PassthroughEffectView(effect: effect)
    }
}

final class GlassEdge: UIView {
    override init(frame: CGRect) {
        super.init(frame: frame)
        autoresizingMask = [.flexibleWidth, .flexibleHeight]
        backgroundColor = Palette.privateGlassLift
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        layer.borderWidth = 2.0 / 3
        layer.borderColor = Palette.privateGlassEdge.cgColor
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
}

/// A visual effect view that passes touches on its empty area through to the views below.
private final class PassthroughEffectView: UIVisualEffectView {
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let hit = super.hitTest(point, with: event)
        return hit === self || hit === contentView ? nil : hit
    }
}
#endif
