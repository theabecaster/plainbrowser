#if os(iOS)
import BrowserCore
import DesignSystem
import PerfSignposts
import UIKit

// The package strip: the carrier, the code and a glyph that fills once saved. A message that is
// only a code is the strip alone; a code inside other words is a chip where it is written. A tap
// on its words tracks the package; a tap on the glyph saves it, or opens it once saved.

nonisolated extension ChatRowLayout {
    /// The words' inset from the leading edge, and the glyph's slot at the trailing end.
    static let packageStripInset: CGFloat = 12
    static func packageStripHeight(_ fonts: ChatFonts) -> CGFloat {
        ceil(max(fonts.packageCarrier.lineHeight, fonts.packageCode.lineHeight)) + 14
    }

    /// Never taller than the words' own line, so the label lays the lines out where the chips' frames
    /// say.
    static func packageChipHeight(_ fonts: ChatFonts) -> CGFloat {
        min(ceil(max(fonts.packageCarrier.lineHeight, fonts.packageCode.lineHeight)) + 6, floor(fonts.body.lineHeight) - packageChipLineGap)
    }

    /// Room a chip leaves in its line, so chips on lines one above the other never touch.
    static let packageChipLineGap: CGFloat = 3

    /// Never wider than `maxWidth` (the code then cuts in its middle).
    static func packageStripWidth(_ code: PackageCode, height: CGFloat, fonts: ChatFonts, maxWidth: CGFloat) -> CGFloat {
        let carrier = ceil((code.carrier.name as NSString).size(withAttributes: [.font: fonts.packageCarrier]).width)
        let written = ceil((code.key as NSString).size(withAttributes: [.font: fonts.packageCode]).width)
        return min(maxWidth, packageStripInset + carrier + 6 + written + 4 + height)
    }
}

nonisolated extension ChatMeasurer {
    /// Links keep their codes. A weak code still waiting for Apple's word sets `pending`, so the row is
    /// measured again.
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

    /// The attachment only holds the chip's room; the chip is a view over it (`ChatPackageStripView`),
    /// so its glyph can fill.
    private static let chipPlaceholder = UIImage()

    /// U+2060 WORD JOINER: a line may break before and after an attachment, and a "," after a chip
    /// would start a line of its own.
    static let chipGlue: unichar = 0x2060

    /// Punctuation that never starts a line, glued to the chip before it.
    private static let glueAfterChip = CharacterSet(charactersIn: ",.;:!?)]}…»”’%、。，．：；！？）」』")
    /// Punctuation that never ends a line, glued to the chip after it.
    private static let glueBeforeChip = CharacterSet(charactersIn: "([{«“‘¿¡（「『")

    /// Puts a chip's room (an attachment) in place of each of the first `packageChipsPerMessage` codes
    /// in `string`, and moves every range after it to where its text now is. Punctuation that touches a
    /// chip is glued to it in the body's font, so the line keeps its height. Returns each chip's code
    /// with its attachment's index.
    static func packageChips(
        in string: NSMutableAttributedString, codes: inout [PackageCode], links: inout [(range: NSRange, url: URL)],
        mentions: inout [(range: NSRange, mention: ChatMention)], baseAttrs: [NSAttributedString.Key: Any], fonts: ChatFonts, maxWidth: CGFloat
    ) -> [(code: PackageCode, index: Int)] {
        let chipped = Array(codes.prefix(FixedChoices.packageChipsPerMessage))
        guard !chipped.isEmpty else { return [] }
        let height = ChatRowLayout.packageChipHeight(fonts)
        let body = baseAttrs[.font] as? UIFont ?? fonts.body
        // Centered between the line's own ascender and descender, so it keeps its height.
        let lift = (body.descender + (body.lineHeight - height) / 2).rounded(.down)
        var attrs = baseAttrs
        attrs.removeValue(forKey: .underlineStyle)
        let source = string.string as NSString
        func touches(_ index: Int, _ set: CharacterSet) -> Bool {
            guard index >= 0, index < source.length, let scalar = Unicode.Scalar(source.character(at: index)) else { return false }
            return set.contains(scalar)
        }
        func punctuationWidth(_ index: Int) -> CGFloat {
            ceil((source.substring(with: NSRange(location: index, length: 1)) as NSString).size(withAttributes: attrs).width)
        }
        // The length of what replaces each code, and where its attachment sits in that.
        let replaced: [(length: Int, lead: Int)] = chipped.map { code in
            let lead = touches(code.range.location - 1, glueBeforeChip) ? 1 : 0
            let trail = touches(NSMaxRange(code.range), glueAfterChip) ? 1 : 0
            return (1 + lead + trail, lead)
        }
        // Last to first, so each range still names its text when it is replaced.
        for (offset, code) in chipped.enumerated().reversed() {
            let attachment = NSTextAttachment()
            attachment.image = chipPlaceholder
            // A chip as wide as the line leaves room for the punctuation glued to it, or the line would break
            // between them after all.
            var glued = 0 as CGFloat
            if replaced[offset].lead > 0 { glued += punctuationWidth(code.range.location - 1) }
            if replaced[offset].length > 1 + replaced[offset].lead { glued += punctuationWidth(NSMaxRange(code.range)) }
            let width = ChatRowLayout.packageStripWidth(code, height: height, fonts: fonts, maxWidth: max(height, maxWidth - glued))
            attachment.bounds = CGRect(x: 0, y: lift, width: width, height: height)
            let chip = NSMutableAttributedString(attachment: attachment)
            chip.addAttributes(attrs, range: NSRange(location: 0, length: chip.length))
            let glue = NSAttributedString(string: String(utf16CodeUnits: [chipGlue], count: 1), attributes: attrs)
            if replaced[offset].lead > 0 { chip.insert(glue, at: 0) }
            if chip.length < replaced[offset].length { chip.append(glue) }
            string.replaceCharacters(in: code.range, with: chip)
        }
        func moved(_ range: NSRange) -> NSRange {
            var shift = 0
            for (offset, code) in chipped.enumerated() where NSMaxRange(code.range) <= range.location {
                shift += code.range.length - replaced[offset].length
            }
            return NSRange(location: range.location - shift, length: range.length)
        }
        var chips: [(code: PackageCode, index: Int)] = []
        for (index, code) in codes.enumerated() {
            if index < chipped.count {
                codes[index].range = NSRange(location: moved(code.range).location + replaced[index].lead, length: 1)
                chips.append((codes[index], codes[index].range.location))
            } else {
                codes[index].range = moved(code.range)
            }
        }
        links = links.map { (moved($0.range), $0.url) }
        mentions = mentions.map { item in
            var mention = item.mention
            mention.range = moved(item.range)
            return (mention.range, mention)
        }
        return chips
    }

    /// Laid out by TextKit as the label does it (no line padding), in the text's own coordinates.
    static func packageChipFrames(_ string: NSAttributedString, chips: [(code: PackageCode, index: Int)], width: CGFloat) -> [CGRect] {
        let storage = NSTextStorage(attributedString: string)
        let manager = NSLayoutManager()
        let container = NSTextContainer(size: CGSize(width: width, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        manager.addTextContainer(container)
        storage.addLayoutManager(manager)
        manager.ensureLayout(for: container)
        return chips.map { chip in
            guard chip.index < string.length, let attachment = string.attribute(.attachment, at: chip.index, effectiveRange: nil) as? NSTextAttachment
            else { return .zero }
            let glyph = manager.glyphIndexForCharacter(at: chip.index)
            let line = manager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
            let bounds = attachment.bounds
            let y = (line.minY + (line.height - bounds.height) / 2).rounded()
            return CGRect(x: line.minX + manager.location(forGlyphAt: glyph).x, y: y, width: bounds.width, height: bounds.height)
        }
    }
}

nonisolated extension ChatTimeline.Row {
    var isOwnBubble: Bool {
        if case .bubble(_, let bubble) = self { return bubble.message.isOwn }
        return false
    }
}

final class ChatPackageStripView: UIView {
    private(set) var code: PackageCode?
    private let carrierLabel = UILabel()
    private let codeLabel = UILabel()
    let glyph = UIImageView()
    /// VoiceOver: Track and Save, two elements.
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

    /// `isWholeMessage`: the bubble under the strip draws the capsule, so a hold lifts it; a chip draws
    /// its own.
    func configure(_ code: PackageCode, saved: Bool, savedName: String?, fonts: ChatFonts, isWholeMessage: Bool) {
        self.code = code
        backgroundColor = isWholeMessage ? .clear : Palette.paperCard
        layer.borderWidth = isWholeMessage ? 0 : 0.5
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
        // At the largest text sizes the carrier gives way so at least half the room is the code's. 4 pt
        // before the glyph's slot (`packageStripWidth` leaves it), so a cut code never runs into it.
        let room = max(0, bounds.width - side - inset - 6 - 4)
        let carrierWidth = min(carrierLabel.bounds.width, max(room / 2, room - codeLabel.intrinsicContentSize.width))
        let codeWidth = max(0, room - carrierWidth)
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

    var saveTarget: CGRect {
        let extra = max(0, (44 - glyph.frame.height) / 2)
        return glyph.frame.insetBy(dx: -max(0, (44 - glyph.frame.width) / 2), dy: -extra)
    }
}
#endif
