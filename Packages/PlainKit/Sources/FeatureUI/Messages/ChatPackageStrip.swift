#if os(iOS)
import BrowserCore
import DesignSystem
import PerfSignposts
import UIKit

// The package strip (docs/research/tracking-codes.md §7.2, owner decision 2): a slim strip under
// a bubble whose text holds a tracking code, one per code (at most two): the carrier, the code,
// and a package glyph that fills in the accent once saved. A tap on its words tracks the package;
// a tap on the glyph saves it with a name (or, saved, opens it).

nonisolated extension ChatRowLayout {
    /// Between the bubble (or its reactions) and the first strip, and between strips.
    static let packageStripGap: CGFloat = 4
    /// Inside a strip: the words' inset from its leading edge, and the glyph's slot at its trailing end.
    static let packageStripInset: CGFloat = 12
    static func packageStripHeight(_ fonts: ChatFonts) -> CGFloat {
        ceil(max(fonts.packageCarrier.lineHeight, fonts.packageCode.lineHeight)) + 14
    }

    static func packageGlyphSide(_ fonts: ChatFonts) -> CGFloat { packageStripHeight(fonts) }
}

nonisolated extension ChatMeasurer {
    /// The codes in a message's shown text (links keep theirs), with Apple's word where it is
    /// known; a weak code still waiting for it sets `pending`, so the row is measured again.
    static func packageCodes(in text: String, links: [NSRange], pending: inout Bool) -> [PackageCode] {
        guard PackageCodes.mightContain(text) else { return [] }
        let interval = Signposts.signposter.beginInterval(Signposts.packageRecognize)
        defer { Signposts.signposter.endInterval(Signposts.packageRecognize, interval) }
        let apple = PackageAgreements.shared.cached(text)
        if apple == nil, PackageCodes.needsAgreement(text, excluding: links) {
            pending = true
            PackageAgreements.shared.noteWaiting(text)
        }
        return PackageCodes.recognize(text, apple: apple ?? [], excluding: links)
    }

    /// Lays out the strips under `bubble` from `y`; returns the new bottom.
    static func packageStrips(
        into layout: inout ChatRowLayout, below bubble: CGRect, y start: CGFloat, maxWidth: CGFloat, fonts: ChatFonts,
        place: (CGSize, CGFloat) -> CGRect
    ) -> CGFloat {
        var y = start + ChatRowLayout.packageStripGap
        var bottom = start
        let height = ChatRowLayout.packageStripHeight(fonts)
        let shown = layout.packageCodes.prefix(FixedChoices.packageStripsPerMessage)
        for code in shown {
            let carrier = ceil((code.carrier.name as NSString).size(withAttributes: [.font: fonts.packageCarrier]).width)
            let written = ceil((code.key as NSString).size(withAttributes: [.font: fonts.packageCode]).width)
            let natural = ChatRowLayout.packageStripInset + carrier + 6 + written + 4 + ChatRowLayout.packageGlyphSide(fonts)
            // As wide as the bubble when it fits (one column), never wider than a bubble may be.
            let width = min(maxWidth, max(natural, bubble.width))
            let frame = place(CGSize(width: width, height: height), y)
            layout.packageStrips.append((code, frame))
            bottom = frame.maxY
            y = bottom + ChatRowLayout.packageStripGap
        }
        let extra = layout.packageCodes.count - shown.count
        if extra > 0 {
            let text = PackagesWording.more(extra)
            let size = (text as NSString).size(withAttributes: fonts.footerStrongAttrs)
            var frame = place(CGSize(width: ceil(size.width) + 2, height: ceil(fonts.footerStrong.lineHeight)), y)
            frame.origin.x += layout.row.isOwnBubble ? -ChatRowLayout.packageStripInset : ChatRowLayout.packageStripInset
            layout.packageMore = frame
            layout.packageMoreText = text
            bottom = frame.maxY
        }
        return bottom
    }
}

nonisolated extension ChatTimeline.Row {
    var isOwnBubble: Bool {
        if case .bubble(_, let bubble) = self { return bubble.message.isOwn }
        return false
    }
}

/// One strip: the carrier and the code on the leading side, the package glyph at the trailing end.
final class ChatPackageStripView: UIView {
    private(set) var code: PackageCode?
    private let carrierLabel = UILabel()
    private let codeLabel = UILabel()
    let glyph = UIImageView()
    /// VoiceOver: the strip's words (Track) and its glyph (Save), two elements.
    private(set) lazy var trackElement = UIAccessibilityElement(accessibilityContainer: self)
    private(set) lazy var saveElement = UIAccessibilityElement(accessibilityContainer: self)
    private(set) var isSaved = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        layer.cornerCurve = .continuous
        layer.borderWidth = 0.5
        carrierLabel.textColor = Palette.ink
        codeLabel.textColor = Palette.inkSecondary
        codeLabel.lineBreakMode = .byTruncatingMiddle
        glyph.contentMode = .center
        for view in [carrierLabel, codeLabel, glyph] { addSubview(view) }
        isAccessibilityElement = false
        accessibilityIdentifier = "chat.package.strip"
        glyph.accessibilityIdentifier = "chat.package.save"
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: Self, _: UITraitCollection) in
            self.layer.borderColor = Palette.paperHairline.resolvedColor(with: self.traitCollection).cgColor
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func configure(_ code: PackageCode, saved: Bool, savedName: String?, fonts: ChatFonts) {
        self.code = code
        backgroundColor = Palette.paperCard
        layer.borderColor = Palette.paperHairline.resolvedColor(with: traitCollection).cgColor
        layer.cornerRadius = bounds.height / 2
        carrierLabel.font = fonts.packageCarrier
        carrierLabel.text = code.carrier.name
        codeLabel.font = fonts.packageCode
        codeLabel.text = code.key
        glyph.preferredSymbolConfiguration = UIImage.SymbolConfiguration(font: fonts.packageCarrier, scale: .large)
        setSaved(saved, name: savedName, animated: false)
        trackElement.accessibilityLabel = "\(PackagesWording.trackPackage), \(code.carrier.name), \(code.key)"
        trackElement.accessibilityTraits = .button
        trackElement.accessibilityIdentifier = "chat.package.strip"
        accessibilityElements = [trackElement, saveElement]
        setNeedsLayout()
    }

    /// The glyph's state: `shippingbox` in ink, `shippingbox.fill` in the accent once saved, the
    /// change a symbol replace (a crossfade under Reduce Motion).
    func setSaved(_ saved: Bool, name: String?, animated: Bool) {
        let changed = saved != isSaved
        isSaved = saved
        glyph.tintColor = saved ? Palette.accentOnPaper : Palette.ink
        let image = UIImage(systemName: saved ? "shippingbox.fill" : "shippingbox")
        if animated, changed, let image {
            if UIAccessibility.isReduceMotionEnabled {
                UIView.transition(with: glyph, duration: Motion.crossfadeDuration, options: .transitionCrossDissolve) { self.glyph.image = image }
            } else {
                glyph.setSymbolImage(image, contentTransition: .replace.downUp)
            }
        } else {
            glyph.image = image
        }
        glyph.accessibilityValue = saved ? PackagesWording.saved : nil
        saveElement.accessibilityLabel = saved ? PackagesWording.savedLabel(name: name ?? "") : code.map { PackagesWording.saveLabel(carrier: $0.carrier) }
        saveElement.accessibilityTraits = .button
        saveElement.accessibilityIdentifier = "chat.package.save"
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let rtl = effectiveUserInterfaceLayoutDirection == .rightToLeft
        let side = bounds.height
        let inset = ChatRowLayout.packageStripInset
        let glyphFrame = CGRect(x: rtl ? 0 : bounds.width - side, y: 0, width: side, height: side)
        glyph.frame = glyphFrame
        carrierLabel.sizeToFit()
        let carrierWidth = min(carrierLabel.bounds.width, bounds.width - side - inset)
        let codeWidth = max(0, bounds.width - side - inset - carrierWidth - 6)
        if rtl {
            carrierLabel.frame = CGRect(x: bounds.width - inset - carrierWidth, y: 0, width: carrierWidth, height: side)
            codeLabel.frame = CGRect(x: carrierLabel.frame.minX - 6 - codeWidth, y: 0, width: codeWidth, height: side)
            codeLabel.textAlignment = .right
        } else {
            carrierLabel.frame = CGRect(x: inset, y: 0, width: carrierWidth, height: side)
            codeLabel.frame = CGRect(x: carrierLabel.frame.maxX + 6, y: 0, width: codeWidth, height: side)
            codeLabel.textAlignment = .left
        }
        layer.cornerRadius = bounds.height / 2
        trackElement.accessibilityFrameInContainerSpace = CGRect(
            x: rtl ? side : 0, y: 0, width: bounds.width - side, height: bounds.height
        )
        saveElement.accessibilityFrameInContainerSpace = glyphFrame
    }

    /// The glyph's target: 44 pt square around it whatever its drawn size.
    var saveTarget: CGRect {
        let extra = max(0, (44 - glyph.frame.height) / 2)
        return glyph.frame.insetBy(dx: -max(0, (44 - glyph.frame.width) / 2), dy: -extra)
    }
}
#endif
