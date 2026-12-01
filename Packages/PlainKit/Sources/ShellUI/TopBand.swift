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
/// (`onTap`); expanded, the band takes the taps between the controls so they never reach the page
/// under the glass. Taps below the glass's current bottom go to the page.
final class TopBand: UIView {
    /// One rectangle of Liquid Glass, the page's width (`Glass.makeView`).
    let glass = Glass.makeView(shape: .rounded(0), tint: Palette.bandGlassTint)
    /// The address while reading: a small glass capsule (Safari's "smaller version" of the field,
    /// owner) behind the site's host, without "www." ("apple.com"). Bare text on the band read as
    /// an empty status bar (design review). The capsule and the text are siblings: through a
    /// collapse the capsule tracks the pill's shell from its size down to its own while the text
    /// tracks the pill's text, so the address reads as one pill shrinking (design review, round 2).
    let hostCapsule = Glass.makeView(shape: .capsule, tint: Palette.glassTint)
    let hostLabel = UILabel()
    /// A tap on the collapsed band.
    var onTap: () -> Void = {}
    /// The pointer moved onto the collapsed band (iPad), or a drag arrived at it: like a tap,
    /// the bar comes back, the tab strip with it, so a drop can land on the strip.
    var onPointer: () -> Void = {}
    var onDragArrived: () -> Void = {}
    /// The bar is collapsed: a tap brings it back, and VoiceOver reads the band as the address.
    private(set) var isCollapsed = false
    private var host: String?

    /// The host's center from the band's top (`TopChromeGeometry.hostCenterY`), and its center X
    /// on the pill's (set with the layout).
    var hostCenterY: NSLayoutConstraint!

    override init(frame: CGRect) {
        super.init(frame: frame)
        glass.translatesAutoresizingMaskIntoConstraints = false
        addSubview(glass)
        hostLabel.translatesAutoresizingMaskIntoConstraints = false
        hostLabel.textAlignment = .center
        hostLabel.lineBreakMode = .byTruncatingHead
        hostLabel.adjustsFontForContentSizeCategory = false
        hostLabel.textColor = Palette.textPrimary
        hostLabel.isAccessibilityElement = false
        hostCapsule.translatesAutoresizingMaskIntoConstraints = false
        hostCapsule.isUserInteractionEnabled = false
        hostCapsule.alpha = 0
        hostLabel.alpha = 0
        // In the glass, so they take the glass's light or dark look over the page.
        glass.contentView.addSubview(hostCapsule)
        glass.contentView.addSubview(hostLabel)
        hostCenterY = hostCapsule.centerYAnchor.constraint(equalTo: topAnchor)
        NSLayoutConstraint.activate([
            glass.topAnchor.constraint(equalTo: topAnchor),
            glass.bottomAnchor.constraint(equalTo: bottomAnchor),
            glass.leadingAnchor.constraint(equalTo: leadingAnchor),
            glass.trailingAnchor.constraint(equalTo: trailingAnchor),
            hostCenterY,
            hostCapsule.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: Spacing.l),
            hostCapsule.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -Spacing.l),
            hostLabel.centerXAnchor.constraint(equalTo: hostCapsule.centerXAnchor),
            hostLabel.centerYAnchor.constraint(equalTo: hostCapsule.centerYAnchor),
            hostCapsule.widthAnchor.constraint(equalTo: hostLabel.widthAnchor, constant: 2 * Self.hostPadding.width),
            hostCapsule.heightAnchor.constraint(equalTo: hostLabel.heightAnchor, constant: 2 * Self.hostPadding.height),
        ])
        updateFont()
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (band: TopBand, _) in band.updateFont() }
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapped)))
        addGestureRecognizer(UIHoverGestureRecognizer(target: self, action: #selector(hovered(_:))))
        addInteraction(UIDropInteraction(delegate: self))
        accessibilityIdentifier = "topBand"
        accessibilityTraits = .button
        isAccessibilityElement = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// Around the host inside its capsule: about Safari's (its capsule is 23 pt high around
    /// 12 to 13 pt text).
    static let hostPadding = CGSize(width: 14, height: 6)

    /// The host's font: the pill's (Body, capped like it at the largest non-accessibility size)
    /// times `TopChromeGeometry.compactScale`, so the pill's text shrinks exactly into it.
    private func updateFont() {
        let traits = UITraitCollection(preferredContentSizeCategory: min(
            traitCollection.preferredContentSizeCategory, .extraExtraExtraLarge
        ))
        let body = UIFont.preferredFont(forTextStyle: .body, compatibleWith: traits)
        let size = (body.pointSize * TopChromeGeometry.compactScale).rounded()
        // The pill's weight too, so the crossfade between the two texts is invisible.
        hostLabel.font = .systemFont(ofSize: size, weight: .regular)
    }

    /// Shows `url`'s host while reading (`TopBandHost.baseDomain`), after the pill's lead as the
    /// pill says it (`PillLead`: "Reader — ", "Translated — ", "Not Secure — "), and in a private
    /// tab after the private mark and "Private", so the address keeps its words as it shrinks.
    func display(url: URL?, lead: PillLead?, isPrivate: Bool) {
        let domain = url?.host().map(TopBandHost.baseDomain) ?? url?.absoluteString
        host = domain
        guard let domain, !domain.isEmpty else {
            hostLabel.attributedText = nil
            accessibilityValue = nil
            return
        }
        let font = hostLabel.font ?? .systemFont(ofSize: 13)
        let text = NSMutableAttributedString()
        if isPrivate {
            let configuration = UIImage.SymbolConfiguration(font: font, scale: .small)
            if let symbol = UIImage(systemName: "hand.raised.fill", withConfiguration: configuration)?
                .withTintColor(Palette.privateAccent, renderingMode: .alwaysOriginal) {
                let mark = NSTextAttachment(image: symbol)
                mark.bounds = CGRect(
                    x: 0, y: ((font.capHeight - symbol.size.height) / 2).rounded(),
                    width: symbol.size.width, height: symbol.size.height
                )
                text.append(NSAttributedString(attachment: mark))
                text.append(NSAttributedString(string: " "))
            }
            text.append(NSAttributedString(string: String(localized: "Private"), attributes: [
                .foregroundColor: Palette.privateAccent,
                .font: UIFont.systemFont(ofSize: font.pointSize, weight: .semibold),
            ]))
            text.append(NSAttributedString(string: "  "))
        }
        if let lead, lead != .private {
            text.append(NSAttributedString(
                string: String(localized: "\(lead.word) — "), attributes: [.foregroundColor: Palette.textSecondary]
            ))
        }
        text.append(NSAttributedString(string: domain, attributes: [.foregroundColor: Palette.textPrimary]))
        hostLabel.attributedText = text
        // With a lead (Private, a mode, Not Secure) a long host loses its middle, never the words
        // before it; alone it loses its head, as the pill's does.
        hostLabel.lineBreakMode = isPrivate || lead != nil ? .byTruncatingMiddle : .byTruncatingHead
        accessibilityValue = text.string.replacingOccurrences(of: "\u{FFFC} ", with: "")
    }

    /// The glass tint: Paper, or Night while a private tab is on screen, drawn dark
    /// like the pill and the buttons (`AddressPill.setPrivate`): glass picks light or dark content
    /// from what is behind it, so over a white page it would draw the host dark on Night.
    func setPrivate(_ isPrivate: Bool) {
        let effect = UIGlassEffect(style: .regular)
        effect.tintColor = isPrivate ? Palette.privateBandGlassTint : Palette.bandGlassTint
        glass.effect = effect
        let capsule = UIGlassEffect(style: .regular)
        capsule.tintColor = isPrivate ? Palette.privateGlassTint : Palette.glassTint
        hostCapsule.effect = capsule
        let style: UIUserInterfaceStyle = isPrivate ? .dark : .unspecified
        overrideUserInterfaceStyle = style
        glass.overrideUserInterfaceStyle = style
        hostCapsule.overrideUserInterfaceStyle = style
        accessibilityLabel = isPrivate ? "Private Address" : "Address"
    }

    /// Places the band for collapse `progress` (transform and alpha only): the glass rises by
    /// `translation`; the host's capsule and text sit where the pill's shell and text are
    /// (`pillCenterOffset` from the host's row, the pill's untransformed `pillSize`), the capsule
    /// shrinking from the pill's size to its own and the text from the pill's text size, while they
    /// fade in as the pill fades out. They are inside the glass, so they move back down by
    /// `translation`. `pillText`: the pill's text center from the pill's center as drawn now and
    /// its font size (`AddressPill.hostTextPlacement`), so until the pill is gone the host's text
    /// has the pill's text's exact place, baseline and size, and the swap shows nothing; from there
    /// it settles on its capsule's center (`TopChromeGeometry.hostSettle`).
    func apply(
        progress: CGFloat, translation: CGFloat, pillSize: CGSize = .zero, pillCenterOffset: CGFloat = 0,
        pillText: (offset: CGPoint, fontSize: CGFloat)? = nil
    ) {
        glass.transform = CGAffineTransform(translationX: 0, y: translation)
        let alpha = TopChromeGeometry.hostAlpha(progress: progress)
        let offset = -translation + pillCenterOffset
        let hostSize = hostLabel.font?.pointSize ?? 0
        let ratio = pillText.map { $0.fontSize > 0 && hostSize > 0 ? $0.fontSize / hostSize : 1 / TopChromeGeometry.compactScale }
            ?? 1 / TopChromeGeometry.compactScale
        let scale = TopChromeGeometry.hostScale(progress: progress, textRatio: ratio)
        let follow = 1 - TopChromeGeometry.hostSettle(progress: progress)
        let textOffset = pillText?.offset ?? .zero
        hostLabel.transform = CGAffineTransform(translationX: textOffset.x * follow, y: offset + textOffset.y * follow)
            .scaledBy(x: scale, y: scale)
        let own = hostCapsule.bounds.size
        var shell = CGAffineTransform(translationX: 0, y: offset)
        if alpha > 0, own.width > 0, own.height > 0, pillSize.width > 0 {
            let size = TopChromeGeometry.hostShellSize(progress: progress, pill: pillSize, host: own)
            shell = shell.scaledBy(x: size.width / own.width, y: size.height / own.height)
        }
        hostCapsule.transform = shell
        hostCapsule.alpha = alpha
        hostLabel.alpha = alpha
        let collapsed = progress >= 0.5
        guard collapsed != isCollapsed else { return }
        isCollapsed = collapsed
        // Collapsed, VoiceOver reads the band as the address and a double tap brings the bar back.
        isAccessibilityElement = collapsed
        accessibilityHint = collapsed ? "Shows the toolbar." : nil
    }

    /// Only the glass's current area takes touches: below it (a collapsing band) the page does.
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        point.y < glass.frame.maxY && super.point(inside: point, with: event)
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
