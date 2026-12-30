#if canImport(UIKit)
import BrowserCore
import DesignSystem
import TabGalleryUI
import UIKit

/// The ground of the system's vertical bar (the Duo's outer screen): the full-height column beside the page
/// that holds the status items and the page buttons' group. The system draws nothing behind them.
///
/// The column is a surface from edge to edge, translucent in the theme's color (Paper by day, Deep Lagoon by
/// night, Coal in a private tab): a veil over the page's own edge color, with a little more of that color let
/// through beside the page, so the page meets a short ramp instead of a hard step.
///
/// The page never runs under the column; only its color does. Nothing moves behind the veil, so there is no
/// blur to pay for: one flat layer, one blended veil and a fixed gradient. Under Increase Contrast or Reduce
/// Transparency the veil is solid.
final class VerticalBarGround: UIView {
    /// The theme's color over the page's: textured Paper (Deep Lagoon by night), or Coal.
    private let veil = UIView()
    /// More of the page's color beside the page, fading into the column.
    private let seam = CAGradientLayer()
    /// The start screen's wash carried under the column, so it does not stop in a hard line at the page's edge
    /// (`setStartWash`).
    private let wash = CAGradientLayer()
    /// The start screen's top and bottom in the column; nil where none shows.
    private var washSpan: ClosedRange<CGFloat>?
    private var isPrivate = false
    private var pageColor: UIColor?
    /// How much of `pageColor` the seam starts at (`FixedChoices.verticalBarSeam`, or the
    /// start screen's full ramp, `verticalBarStartSeamBleed`).
    private var bleed = CGFloat(FixedChoices.verticalBarSeam.bleed)
    /// The page is on the column's leading (left) side.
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
        // No actions of its own: its colors change with the ground's (`apply`).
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

    /// The veil is solid (Increase Contrast, Reduce Transparency).
    var isSolid: Bool {
        traitCollection.accessibilityContrast == .high || UIAccessibility.isReduceTransparencyEnabled
    }

    /// How much of the theme's color the veil is (`FixedChoices.verticalBarVeil`); 1 when solid.
    var veilAlpha: CGFloat {
        guard !isSolid else { return 1 }
        let veil = FixedChoices.verticalBarVeil
        if isPrivate { return CGFloat(veil.coal) }
        return CGFloat(traitCollection.userInterfaceStyle == .dark ? veil.dark : veil.light)
    }

    /// Fills `column`, the bar's side of the screen; the page is on its left or its right.
    func place(column: CGRect, pageOnLeft: Bool) {
        if frame != column { frame = column }
        guard pageOnLeft != self.pageOnLeft else { return }
        self.pageOnLeft = pageOnLeft
        setNeedsLayout()
    }

    /// Paper (Deep Lagoon by night), or Coal while a private tab is on screen.
    func setPrivate(_ isPrivate: Bool) {
        guard isPrivate != self.isPrivate else { return }
        self.isPrivate = isPrivate
        apply()
    }

    /// The color at the page's edge, or nil where no page shows (the start screen, the switcher): the ground is
    /// then the theme's alone. `bleed`: how much of it the seam starts at.
    func setPageColor(_ color: UIColor?, bleed: Double = FixedChoices.verticalBarSeam.bleed) {
        guard color != pageColor || CGFloat(bleed) != self.bleed else { return }
        pageColor = color
        self.bleed = CGFloat(bleed)
        apply()
    }

    /// The start screen shows beside the column over `span` (its top and bottom in the column's
    /// coordinates): its wash continues under the column. Nil: no start screen beside it.
    func setStartWash(_ span: ClosedRange<CGFloat>?) {
        guard span != washSpan else { return }
        let shown = span != nil, wasShown = washSpan != nil
        washSpan = span
        setNeedsLayout()
        if shown != wasShown { apply() }
    }

    /// `color` over white, the web view's own backing: a page with a clear or translucent
    /// background shows as WebKit paints it.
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
        // Under the veil: the page's color, or the theme's own where no page shows.
        // Resolved here, so a dynamic color follows a change of appearance.
        let page = solid ? nil : pageColor.map { Self.opaque($0.resolvedColor(with: traitCollection)) }
        backgroundColor = solid ? nil : page ?? (isPrivate ? Palette.privateBarGround : Palette.background)
        seam.isHidden = page == nil
        wash.isHidden = washSpan == nil
        if washSpan != nil { wash.colors = EmptyTabView.glowColors(private: isPrivate, traits: traitCollection) }
        guard let page else { return }
        // An eased ramp: most of the bleed is in the first few points beside the page.
        let colors = [1, 0.42, 0.12, 0].map { page.withAlphaComponent(bleed * $0).cgColor }
        // Inside a UIKit animation the seam's colors take its duration, so the seam never shows the last page's
        // color after the ground has changed.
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
