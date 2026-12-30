#if canImport(UIKit)
import BrowserCore
import DesignSystem
import UIKit

/// The glass band across the top of a wide screen, behind the top bar. Expanded, it holds the row and the strip and the page starts under it;
/// while reading it shrinks to a slim band with the site's host.
///
/// It moves by transform and alpha only (`TopChromeGeometry.bandTranslation`). Expanded, it takes the taps between the controls so they never
/// reach the page under the glass.
final class TopBand: UIView {
    private static let label = String(localized: "Address")
    private static let privateLabel = String(localized: "Private Address")
    private static let collapsedHint = String(localized: "Shows the toolbar.")

    let glass = Glass.makeView(shape: .rounded(0), tint: Palette.bandGlassTint)
    /// The capsule and the text are siblings: through a collapse the capsule tracks the pill's shell and the text the pill's text, so the address
    /// reads as one pill shrinking.
    let hostCapsule = Glass.makeView(shape: .capsule, tint: Palette.glassTint)
    /// The pill's center, on the host's row. The capsule is placed by frame from it, never scaled: a capsule stretched by a transform has
    /// elliptical ends and a thickened rim.
    let hostSlot = UILayoutGuide()
    /// The pill's own drawing of the address, scaled as the pill is: never a wording or a fit of its own.
    let hostLabel = HostLabel()
    private var hostDrawing: AddressPill.HostDrawing?
    /// The last `apply`'s inputs, not the capsule's size: the size follows the text as it is now.
    private var hostShell: (progress: CGFloat, pill: CGSize, offset: CGFloat) = (0, .zero, 0)
    /// From the pill's center, untransformed (`AddressPill.hostTextOffset`).
    private var hostOffset = CGPoint.zero
    var onTap: () -> Void = {}
    /// The pointer moved onto the collapsed band, or a drag arrived at it.
    var onPointer: () -> Void = {}
    var onDragArrived: () -> Void = {}
    /// VoiceOver then reads the band as the address.
    private(set) var isCollapsed = false

    /// From the band's top (`TopChromeGeometry.hostCenterY`).
    var hostCenterY: NSLayoutConstraint!

    override init(frame: CGRect) {
        super.init(frame: frame)
        glass.translatesAutoresizingMaskIntoConstraints = false
        addSubview(glass)
        hostLabel.translatesAutoresizingMaskIntoConstraints = true
        hostLabel.textAlignment = .center
        hostLabel.contentMode = .center
        hostLabel.adjustsFontForContentSizeCategory = false
        hostLabel.isAccessibilityElement = false
        hostCapsule.translatesAutoresizingMaskIntoConstraints = true
        hostCapsule.isUserInteractionEnabled = false
        addLayoutGuide(hostSlot)
        hostCapsule.alpha = 0
        hostLabel.alpha = 0
        // In the glass, so they take its light or dark look over the page.
        glass.contentView.addSubview(hostCapsule)
        glass.contentView.addSubview(hostLabel)
        hostCenterY = hostSlot.centerYAnchor.constraint(equalTo: topAnchor)
        NSLayoutConstraint.activate([
            glass.topAnchor.constraint(equalTo: topAnchor),
            glass.bottomAnchor.constraint(equalTo: bottomAnchor),
            glass.leadingAnchor.constraint(equalTo: leadingAnchor),
            glass.trailingAnchor.constraint(equalTo: trailingAnchor),
            hostCenterY,
            hostSlot.widthAnchor.constraint(equalToConstant: 0),
            hostSlot.heightAnchor.constraint(equalToConstant: 0),
        ])
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapped)))
        addGestureRecognizer(UIHoverGestureRecognizer(target: self, action: #selector(hovered(_:))))
        addInteraction(UIDropInteraction(delegate: self))
        accessibilityIdentifier = "topBand"
        accessibilityTraits = .button
        isAccessibilityElement = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        placeHostCapsule()
    }

    /// Frame only: the glass redraws its shape for the new size, nothing lays out.
    private func placeHostCapsule() {
        let slot = hostSlot.layoutFrame
        let text = hostDrawing?.size ?? .zero
        var size = CGSize(
            width: text.width * TopChromeGeometry.compactScale + 2 * Self.hostPadding.width,
            height: text.height * TopChromeGeometry.compactScale + 2 * Self.hostPadding.height
        )
        if hostShell.progress > 0, hostShell.pill.width > 0 {
            size = TopChromeGeometry.hostShellSize(progress: hostShell.progress, pill: hostShell.pill, host: size)
        }
        let bounds = CGRect(origin: .zero, size: CGSize(width: max(0, size.width), height: max(0, size.height)))
        if hostCapsule.bounds != bounds { hostCapsule.bounds = bounds }
        let center = CGPoint(x: slot.midX, y: slot.midY)
        if hostCapsule.center != center { hostCapsule.center = center }
        if hostLabel.center != center { hostLabel.center = center }
        hostCapsule.transform = CGAffineTransform(translationX: 0, y: hostShell.offset)
        // On the pill's text while the pill shows, then settling on the capsule's center.
        let scale = TopChromeGeometry.hostScale(progress: hostShell.progress)
        let follow = scale * (1 - TopChromeGeometry.hostSettle(progress: hostShell.progress))
        hostLabel.transform = CGAffineTransform(translationX: hostOffset.x * follow, y: hostShell.offset + hostOffset.y * follow)
            .scaledBy(x: scale, y: scale)
    }

    static let hostPadding = CGSize(width: 14, height: 6)

    /// Whenever the pill's label lays out or moves (`AddressPill.onHostLayout`).
    func show(_ drawing: AddressPill.HostDrawing?, offset: CGPoint) {
        if offset != hostOffset {
            hostOffset = offset
            placeHostCapsule()
        }
        guard drawing != hostDrawing else { return }
        hostDrawing = drawing
        hostLabel.font = drawing?.font
        hostLabel.textColor = drawing?.color
        hostLabel.lineBreakMode = drawing?.lineBreakMode ?? .byTruncatingHead
        hostLabel.attributedText = drawing?.text
        hostLabel.hostLength = drawing?.hostLength
        hostLabel.bounds = CGRect(origin: .zero, size: drawing?.size ?? .zero)
        placeHostCapsule()
    }

    /// For VoiceOver on the collapsed band: `url`'s whole host after "Private" and the pill's lead.
    func describe(url: URL?, lead: PillLead?, isPrivate: Bool) {
        guard let domain = url?.host().map(TopBandHost.baseDomain) ?? url?.absoluteString, !domain.isEmpty else {
            accessibilityValue = nil
            return
        }
        let mode = lead.flatMap { $0 == .private ? nil : String(localized: "\($0.word) — ") } ?? ""
        accessibilityValue = (isPrivate ? String(localized: "Private") + "  " : "") + mode + domain
    }

    /// Private is drawn dark: glass picks light or dark content from what is behind it, so over a white page it would draw the host dark on Coal.
    func setPrivate(_ isPrivate: Bool) {
        let effect = UIGlassEffect(style: .regular)
        effect.tintColor = isPrivate ? Palette.privateBandGlassTint : Palette.bandGlassTint
        glass.effect = effect
        glass.contentView.backgroundColor = isPrivate ? Palette.privateBandLift : nil
        let capsule = UIGlassEffect(style: .regular)
        capsule.tintColor = isPrivate ? Palette.privateGlassTint : Palette.glassTint
        hostCapsule.effect = capsule
        Glass.setPrivateEdge(isPrivate, on: hostCapsule, framed: true)
        let style: UIUserInterfaceStyle = isPrivate ? .dark : .unspecified
        setPrivateLook(isPrivate)
        glass.overrideUserInterfaceStyle = style
        hostCapsule.overrideUserInterfaceStyle = style
        accessibilityLabel = isPrivate ? Self.privateLabel : Self.label
    }

    /// Places the band for collapse `progress`. The host's capsule and text are inside the glass, which rises by `translation`, so they move back
    /// down by it. `pillText`: from the pill's center, untransformed. The host's text lies on the pill's until the pill is gone, so the swap
    /// shows nothing.
    func apply(
        progress: CGFloat, translation: CGFloat, pillSize: CGSize = .zero, pillCenterOffset: CGFloat = 0,
        pillText: CGPoint = .zero
    ) {
        glass.transform = CGAffineTransform(translationX: 0, y: translation)
        let alpha = TopChromeGeometry.hostAlpha(progress: progress)
        let offset = -translation + pillCenterOffset
        hostShell = (progress, pillSize, offset)
        hostOffset = pillText
        placeHostCapsule()
        hostCapsule.alpha = alpha
        hostLabel.alpha = alpha
        let collapsed = progress >= 0.5
        guard collapsed != isCollapsed else { return }
        isCollapsed = collapsed
        isAccessibilityElement = collapsed
        accessibilityHint = collapsed ? Self.collapsedHint : nil
    }

    /// Below the glass's current area the page takes the touches.
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        point.y < glass.frame.maxY && super.point(inside: point, with: event)
    }

    /// The band's view keeps the expanded height.
    override var accessibilityFrame: CGRect {
        get { UIAccessibility.convertToScreenCoordinates(glass.frame.intersection(bounds), in: self) }
        set {}
    }

    override func accessibilityActivate() -> Bool {
        guard isCollapsed else { return false }
        onTap()
        return true
    }

    @objc private func tapped() {
        guard isCollapsed else { return }
        onTap()
    }

    @objc private func hovered(_ recognizer: UIHoverGestureRecognizer) {
        guard recognizer.state == .began, isCollapsed else { return }
        onPointer()
    }
}

/// The band itself takes no drop: the strip, the page or the field under the finger do once the bar is out.
extension TopBand: UIDropInteractionDelegate {
    func dropInteraction(_ interaction: UIDropInteraction, canHandle session: any UIDropSession) -> Bool {
        isCollapsed
    }

    func dropInteraction(_ interaction: UIDropInteraction, sessionDidEnter session: any UIDropSession) {
        guard isCollapsed else { return }
        onDragArrived()
    }

    func dropInteraction(_ interaction: UIDropInteraction, sessionDidUpdate session: any UIDropSession) -> UIDropProposal {
        UIDropProposal(operation: .cancel)
    }
}
#endif
