#if canImport(UIKit)
import BrowserCore
import DesignSystem
import UIKit

/// The page sheet's popover background on a wide screen: the card and its arrow as one paper
/// surface with one hairline edge, the same hairline the sheet's cards have.
///
/// Left to the system, a popover's arrow and rim are glass: around a Paper card they read as a
/// grey arrow and outline that match neither the paper nor the card's corner (owner, Duo inner,
/// dark). Giving the system popover a background color fixes the arrow but leaves no edge at all
/// over a page of the same paper (the start screen), since the system draws no rim then. So
/// Plain draws the whole shape: a rounded rectangle, concentric with the cards inside it, and the
/// arrow joined to it with soft shoulders and tip, filled with `Paper` and edged with
/// `Palette.paperHairline` (stronger with Increase Contrast). The popover's shadow stays the
/// system's, which UIKit draws around a custom background too.
///
/// The content draws nothing behind itself in a popover (`PageSheetController`), so the paper
/// here is the only background: no seam between arrow and card.
class PaperPopoverBackground: UIPopoverBackgroundView {
    /// Pine for a private page's sheet (`PinePopoverBackground`).
    class var isPrivate: Bool { false }

    /// The card's corner: concentric with the sheet's cards (`Radius.large`, inset `Spacing.l`).
    static let cornerRadius = Radius.large + Spacing.l

    private let fill = UIView()
    private let fillMask = CAShapeLayer()
    private let edge = CAShapeLayer()
    private var offset: CGFloat = 0
    private var direction: UIPopoverArrowDirection = .up

    override class func arrowHeight() -> CGFloat { CGFloat(FixedChoices.pageSheetPopoverArrow.height) }
    override class func arrowBase() -> CGFloat { CGFloat(FixedChoices.pageSheetPopoverArrow.base) }
    override class func contentViewInsets() -> UIEdgeInsets { .zero }

    override var arrowOffset: CGFloat {
        get { offset }
        set { offset = newValue; setNeedsLayout() }
    }

    override var arrowDirection: UIPopoverArrowDirection {
        get { direction }
        set { direction = newValue; setNeedsLayout() }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        if Self.isPrivate { setPrivateLook(true) }
        Paper.apply(to: fill, private: Self.isPrivate)
        fill.layer.mask = fillMask
        addSubview(fill)
        edge.fillColor = nil
        layer.addSublayer(edge)
        registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitAccessibilityContrast.self, UITraitDisplayScale.self]) {
            (view: PaperPopoverBackground, _) in view.updateColors()
        }
        updateColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func updateColors() {
        edge.strokeColor = Palette.paperHairline.resolvedColor(with: traitCollection).cgColor
        edge.lineWidth = 1 / max(1, traitCollection.displayScale)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let path = Self.outline(in: bounds, direction: direction, offset: offset)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        fill.frame = bounds
        fillMask.path = path
        edge.path = path
        edge.frame = bounds
        CATransaction.commit()
    }

    /// The arrow's tip in this view: where the popover grows from and shrinks back to
    /// (`PagePopoverMotion`). Without an arrow, the middle of the top edge.
    var arrowTip: CGPoint {
        switch direction {
        case .down: CGPoint(x: bounds.midX + offset, y: bounds.maxY)
        case .left: CGPoint(x: bounds.minX, y: bounds.midY + offset)
        case .right: CGPoint(x: bounds.maxX, y: bounds.midY + offset)
        default: CGPoint(x: bounds.midX + offset, y: bounds.minY)
        }
    }

    /// The card and its arrow as one closed shape in `bounds`. The arrow's center sits `offset`
    /// from the middle of its edge (UIKit's `arrowOffset`), so its tip stays on the button. Near
    /// a corner, that corner rounds less; closer still, the arrow's side runs straight on into the
    /// card's side (the corner cut on the arrow's slant), as UIKit's own popovers did.
    static func outline(in bounds: CGRect, direction: UIPopoverArrowDirection, offset: CGFloat) -> CGPath {
        let vertical = direction == .left || direction == .right
        // Built for an arrow on the top edge, in a frame where x runs along that edge, then
        // turned to the real edge.
        let along = vertical ? bounds.height : bounds.width
        let across = vertical ? bounds.width : bounds.height
        let shoulder = CGFloat(FixedChoices.pageSheetPopoverArrow.shoulder), tip = CGFloat(FixedChoices.pageSheetPopoverArrow.tip)
        var points: [(CGPoint, CGFloat)] = []
        if [.up, .down, .left, .right].contains(direction) {
            let height = arrowHeight(), half = arrowBase() / 2
            let center = min(max(along / 2 + offset, tip + 1), along - tip - 1)
            // Room between each side of the arrow's base and the card's side.
            let before = center - half, after = along - center - half
            if before >= shoulder + 2 {
                points += [(CGPoint(x: 0, y: height), min(cornerRadius, before - shoulder)),
                           (CGPoint(x: center - half, y: height), shoulder)]
            } else {
                points.append((CGPoint(x: 0, y: height * center / half), shoulder))
            }
            points.append((CGPoint(x: center, y: 0), tip))
            if after >= shoulder + 2 {
                points += [(CGPoint(x: center + half, y: height), shoulder),
                           (CGPoint(x: along, y: height), min(cornerRadius, after - shoulder))]
            } else {
                points.append((CGPoint(x: along, y: height * (along - center) / half), shoulder))
            }
        } else {
            points += [(CGPoint(x: 0, y: 0), cornerRadius), (CGPoint(x: along, y: 0), cornerRadius)]
        }
        points += [
            (CGPoint(x: along, y: across), cornerRadius),
            (CGPoint(x: 0, y: across), cornerRadius),
        ]
        let path = CGMutablePath()
        path.move(to: CGPoint(x: 0, y: across - cornerRadius - 1))
        for (index, (point, radius)) in points.enumerated() {
            let next = points[(index + 1) % points.count].0
            path.addArc(tangent1End: point, tangent2End: next, radius: radius)
        }
        path.closeSubpath()

        let turn: CGAffineTransform
        switch direction {
        case .down: turn = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: bounds.height)
        case .left: turn = CGAffineTransform(a: 0, b: 1, c: 1, d: 0, tx: 0, ty: 0)
        case .right: turn = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: bounds.width, ty: 0)
        default: turn = .identity
        }
        return path.copy(using: [turn]) ?? path
    }
}

/// The same shape in Pine, for the page sheet over a private page.
final class PinePopoverBackground: PaperPopoverBackground {
    override class var isPrivate: Bool { true }
}
#endif
