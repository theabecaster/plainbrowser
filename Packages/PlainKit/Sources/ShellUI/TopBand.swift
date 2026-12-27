#if canImport(UIKit)
import BrowserCore
import DesignSystem
import UIKit

/// The glass band across the top of a wide screen (the Duo's inner screen), behind the top bar.
///
/// Safari's model there (docs/research/safari-duo-top.md): expanded, a glass band holds the row
/// and the strip and the page starts under it; while reading it shrinks to a slim band holding only
/// the site's host, and the page's top boundary is its bottom edge, never the controls. The address
/// pill floats on it in its own glass; the buttons beside it are bare glyphs (`ButtonBar.isBare`).
///
/// It moves by transform and alpha only: the glass rises from the expanded chrome's bottom to the
/// collapsed band's (`TopChromeGeometry.bandTranslation`), and the host fades in on the status row
/// as the pill's text shrinks into it. A tap on the collapsed band brings the bar back
/// (`onTap`), a push up hides it all (`TabSwipe`); expanded, the band takes the taps between the controls so they never reach the page
/// under the glass. Taps below the glass's current bottom go to the page.
final class TopBand: UIView {
    /// Looked up once: the band sets them while a page scrolls.
    private static let label = String(localized: "Address")
    private static let privateLabel = String(localized: "Private Address")
    private static let collapsedHint = String(localized: "Shows the toolbar.")

    /// One rectangle of Liquid Glass, the page's width (`Glass.makeView`).
    let glass = Glass.makeView(shape: .rounded(0), tint: Palette.bandGlassTint)
    /// The address while reading: a small glass capsule (Safari's "smaller version" of the field,
    /// owner) behind the address as the resting pill words it. Bare text on the band read as
    /// an empty status bar (design review). The capsule and the text are siblings: through a
    /// collapse the capsule tracks the pill's shell from its size down to its own while the text
    /// tracks the pill's text, so the address reads as one pill shrinking (design review, round 2).
    let hostCapsule = Glass.makeView(shape: .capsule, tint: Palette.glassTint)
    /// The point the host's capsule and text are centered on: the pill's center, on the host's row.
    /// The capsule itself is placed by frame from it at every step
    /// (`apply`), drawn at its true size, never scaled: a capsule stretched by a transform had
    /// elliptical ends and a rim thickened at its ends, dark slivers outside the pill through the
    /// collapse (owner, 2026-11-30: "the black box around it ... the corner radius looks weird").
    let hostSlot = UILayoutGuide()
    /// The pill's own drawing of the address, scaled as the pill is, as the phone's small pill is
    /// (`show`): the same words, font and room, never a wording or a fit of its own. It had both: the
    /// pill upright on the Duo rests on "apple.com", the band drew "…toreconnect.apple.com" under it,
    /// past the capsule's ends (owner, 2026-12-26).
    let hostLabel = HostLabel()
    private var hostDrawing: AddressPill.HostDrawing?
    /// The capsule's size and vertical offset from the last `apply`, kept for the next layout.
    /// The step's inputs, not its size: a new address or text size recomputes the size from the
    /// text as it is then.
    private var hostShell: (progress: CGFloat, pill: CGSize, offset: CGFloat) = (0, .zero, 0)
    /// The pill's text's center from the pill's center, untransformed (`AddressPill.hostTextOffset`).
    private var hostOffset = CGPoint.zero
    /// A tap on the collapsed band.
    var onTap: () -> Void = {}
    /// The pointer moved onto the collapsed band (iPad), or a drag arrived at it: like a tap,
    /// the bar comes back, the tab strip with it, so a drop can land on the strip.
    var onPointer: () -> Void = {}
    var onDragArrived: () -> Void = {}
    /// The bar is collapsed: a tap brings it back, and VoiceOver reads the band as the address.
    private(set) var isCollapsed = false

    /// The host's center from the band's top (`TopChromeGeometry.hostCenterY`), and its center X
    /// on the pill's (set with the layout).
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
        // In the glass, so they take the glass's light or dark look over the page.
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

    /// The host's capsule at its true size for this step (the pill's shell shrinking to its own,
    /// `TopChromeGeometry.hostShellSize`), centered on its slot and moved by the step's offset: a
    /// real capsule at every frame, its ends half its height, its rim its own width. Frame only:
    /// the glass redraws its shape for the new size, nothing lays out.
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

    /// Around the host inside its capsule: about Safari's (its capsule is 23 pt high around
    /// 12 to 13 pt text).
    static let hostPadding = CGSize(width: 14, height: 6)

    /// The address as the pill draws it now, asked for whenever the pill's label lays out
    /// or moves (`AddressPill.onHostLayout`): a new page, a mode, another fit, another text size.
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

    /// What VoiceOver reads on the collapsed band: `url`'s whole host (`TopBandHost.baseDomain`), after
    /// "Private" in a private tab and the pill's lead ("Reader — ", "Translated — ", "Not Secure — ").
    func describe(url: URL?, lead: PillLead?, isPrivate: Bool) {
        guard let domain = url?.host().map(TopBandHost.baseDomain) ?? url?.absoluteString, !domain.isEmpty else {
            accessibilityValue = nil
            return
        }
        let mode = lead.flatMap { $0 == .private ? nil : String(localized: "\($0.word) — ") } ?? ""
        accessibilityValue = (isPrivate ? String(localized: "Private") + "  " : "") + mode + domain
    }

    /// The glass tint: Paper, or Coal while a private tab is on screen, drawn dark
    /// like the pill and the buttons (`AddressPill.setPrivate`): glass picks light or dark content
    /// from what is behind it, so over a white page it would draw the host dark on Coal.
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

    /// Places the band for collapse `progress` (transform and alpha only): the glass rises by
    /// `translation`; the host's capsule and text sit where the pill's shell and text are
    /// (`pillCenterOffset` from the host's row, the pill's untransformed `pillSize`), the capsule
    /// shrinking from the pill's size to its own and the text with the pill, while they
    /// fade in as the pill fades out. They are inside the glass, so they move back down by
    /// `translation`. `pillText`: the pill's text center from the pill's center, untransformed
    /// (`AddressPill.hostTextOffset`), so until the pill is gone the host's text, the same drawing
    /// at the same scale, lies on the pill's and the swap shows nothing; from there
    /// it settles on its capsule's center (`TopChromeGeometry.hostSettle`).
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
        // Collapsed, VoiceOver reads the band as the address and a double tap brings the bar back.
        isAccessibilityElement = collapsed
        accessibilityHint = collapsed ? Self.collapsedHint : nil
    }

    /// Only the glass's current area takes touches: below it (a collapsing band) the page does.
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        point.y < glass.frame.maxY && super.point(inside: point, with: event)
    }

    /// The glass as drawn (the band's view keeps the expanded height): VoiceOver's outline of the
    /// collapsed band, and the bar's visible bottom for UI tests (`StickyHeaderTests`).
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

    /// The pointer arriving on the slim band brings the bar back, as the pointer at the top of a
    /// Mac's full-screen window does.
    @objc private func hovered(_ recognizer: UIHoverGestureRecognizer) {
        guard recognizer.state == .began, isCollapsed else { return }
        onPointer()
    }
}

/// A drag over the collapsed band brings the bar and the strip out; the band itself takes no drop
/// (the strip, the page or the field under the finger do once the bar is out).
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
