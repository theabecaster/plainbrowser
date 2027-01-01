#if canImport(UIKit)
import BrowserCore
import DesignSystem
import TabGalleryUI
import UIKit

/// The ground of the system's vertical bar (the Duo's outer screen), behind which the system draws nothing: a veil of the theme's color over the
/// page's own edge color, with a little more of that color let through beside the page.
///
/// The page never runs under the column, so there is no blur to pay for. Under Increase Contrast or Reduce Transparency the veil is solid.
final class VerticalBarGround: UIView {
    private let veil = UIView()
    private let seam = CAGradientLayer()
    /// The start screen's wash carried under the column, so it does not stop in a hard line at the page's edge.
    private let wash = CAGradientLayer()
    /// Nil where no start screen shows.
    private var washSpan: ClosedRange<CGFloat>?
    private var isPrivate = false
    private var pageColor: UIColor?
    /// How much of `pageColor` the seam starts at.
    private var bleed = CGFloat(FixedChoices.verticalBarSeam.bleed)
    private var pageOnLeft = true

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        accessibilityIdentifier = "verticalBarGround"
        veil.frame = bounds
        veil.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        Paper.apply(to: veil)
        addSubview(veil)
        // Its colors change with the ground's (`apply`).
        seam.actions = [
            "bounds": NSNull(), "position": NSNull(), "startPoint": NSNull(), "endPoint": NSNull(),
            "colors": NSNull(), "hidden": NSNull(),
        ]
        wash.actions = seam.actions
        wash.locations = EmptyTabView.glowLocations
        wash.isHidden = true
        layer.addSublayer(wash)
        layer.addSublayer(seam)
        registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitAccessibilityContrast.self]) {
            (view: VerticalBarGround, _) in view.apply()
        }
        // Reduce Transparency is a setting, not a trait.
        NotificationCenter.default.addObserver(
            self, selector: #selector(reduceTransparencyChanged),
            name: UIAccessibility.reduceTransparencyStatusDidChangeNotification, object: nil
        )
        apply()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    @objc private func reduceTransparencyChanged() { apply() }

    /// Increase Contrast, Reduce Transparency.
    var isSolid: Bool {
        traitCollection.accessibilityContrast == .high || UIAccessibility.isReduceTransparencyEnabled
    }

    var veilAlpha: CGFloat {
        guard !isSolid else { return 1 }
        let veil = FixedChoices.verticalBarVeil
        if isPrivate { return CGFloat(veil.coal) }
        return CGFloat(traitCollection.userInterfaceStyle == .dark ? veil.dark : veil.light)
    }

    func place(column: CGRect, pageOnLeft: Bool) {
        if frame != column { frame = column }
        guard pageOnLeft != self.pageOnLeft else { return }
        self.pageOnLeft = pageOnLeft
        setNeedsLayout()
    }

    func setPrivate(_ isPrivate: Bool) {
        guard isPrivate != self.isPrivate else { return }
        self.isPrivate = isPrivate
        apply()
    }

    /// Nil where no page shows: the ground is then the theme's alone. `bleed`: how much of the color the seam starts at.
    func setPageColor(_ color: UIColor?, bleed: Double = FixedChoices.verticalBarSeam.bleed) {
        guard color != pageColor || CGFloat(bleed) != self.bleed else { return }
        pageColor = color
        self.bleed = CGFloat(bleed)
        apply()
    }

    /// `span`: the start screen's top and bottom in the column's coordinates; nil: none beside it.
    func setStartWash(_ span: ClosedRange<CGFloat>?) {
        guard span != washSpan else { return }
        let shown = span != nil, wasShown = washSpan != nil
        washSpan = span
        setNeedsLayout()
        if shown != wasShown { apply() }
    }

    /// Over white, the web view's own backing.
    static func opaque(_ color: UIColor) -> UIColor {
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        guard color.getRed(&red, green: &green, blue: &blue, alpha: &alpha) else { return .white }
        guard alpha < 1 else { return color }
        return UIColor(
            red: red * alpha + 1 - alpha, green: green * alpha + 1 - alpha, blue: blue * alpha + 1 - alpha, alpha: 1
        )
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let width = min(bounds.width, CGFloat(FixedChoices.verticalBarSeam.width))
        let frame = CGRect(x: pageOnLeft ? 0 : bounds.width - width, y: 0, width: width, height: bounds.height)
        if seam.frame != frame { seam.frame = frame }
        seam.startPoint = CGPoint(x: pageOnLeft ? 0 : 1, y: 0.5)
        seam.endPoint = CGPoint(x: pageOnLeft ? 1 : 0, y: 0.5)
        if let span = washSpan {
            let frame = CGRect(x: 0, y: span.lowerBound, width: bounds.width, height: span.upperBound - span.lowerBound)
            if wash.frame != frame { wash.frame = frame }
        }
    }

    private func apply() {
        let solid = isSolid
        // Coal's paper is drawn dark in a light app too.
        veil.overrideUserInterfaceStyle = isPrivate ? .dark : .unspecified
        let ground = isPrivate ? Paper.privateBackground : Paper.background
        if veil.backgroundColor !== ground { veil.backgroundColor = ground }
        veil.alpha = veilAlpha
        // Resolved here, so a dynamic color follows a change of appearance.
        let page = solid ? nil : pageColor.map { Self.opaque($0.resolvedColor(with: traitCollection)) }
        backgroundColor = solid ? nil : page ?? (isPrivate ? Palette.privateBarGround : Palette.background)
        seam.isHidden = page == nil
        wash.isHidden = washSpan == nil
        if washSpan != nil { wash.colors = EmptyTabView.glowColors(private: isPrivate, traits: traitCollection) }
        guard let page else { return }
        // Eased: most of the bleed is in the first few points beside the page.
        let colors = [1, 0.42, 0.12, 0].map { page.withAlphaComponent(bleed * $0).cgColor }
        // With the ground's duration, so the seam never shows the last page's color after the ground has changed.
        let duration = UIView.inheritedAnimationDuration
        if duration > 0, let old = seam.colors, window != nil {
            let fade = CABasicAnimation(keyPath: "colors")
            fade.fromValue = seam.presentation()?.colors ?? old
            fade.toValue = colors
            fade.duration = duration
            fade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            seam.add(fade, forKey: "colors")
        } else {
            seam.removeAnimation(forKey: "colors")
        }
        seam.colors = colors
        seam.locations = [0, 0.3, 0.65, 1]
    }
}
#endif
