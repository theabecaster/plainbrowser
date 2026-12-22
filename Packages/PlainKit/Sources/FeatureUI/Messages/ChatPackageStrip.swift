#if os(iOS)
import BrowserCore
import DesignSystem
import PerfSignposts
import UIKit

// The package strip (docs/research/tracking-codes.md §7.2; packages-polish, owner 2026-12-19):
// the carrier, the code and a package glyph that fills in the accent once saved. A message that
// is only a code is the strip alone, in place of its bubble; a code inside other words is the
// same strip as a chip where the code is written. A tap on its words tracks the package; a tap
// on the glyph saves it with a name (or, saved, opens it).

nonisolated extension ChatRowLayout {
    /// Inside a strip: the words' inset from its leading edge, and the glyph's slot at its trailing end.
    static let packageStripInset: CGFloat = 12
    /// A message that is only a code: the strip's height, as the strip under a bubble was.
    static func packageStripHeight(_ fonts: ChatFonts) -> CGFloat {
        ceil(max(fonts.packageCarrier.lineHeight, fonts.packageCode.lineHeight)) + 14
    }

    /// A chip in a line of text: never taller than the words' own line, so the line it sits on
    /// does not grow and the label lays the lines out where the chips' frames say.
    static func packageChipHeight(_ fonts: ChatFonts) -> CGFloat {
        min(ceil(max(fonts.packageCarrier.lineHeight, fonts.packageCode.lineHeight)) + 6, floor(fonts.body.lineHeight) - packageChipLineGap)
    }

    /// Room a chip leaves in its line, so chips on lines one above the other never touch.
    static let packageChipLineGap: CGFloat = 3

    /// A strip's width for `code` at `height`: the carrier, the code whole and the glyph's slot,
    /// never wider than `maxWidth` (the code then cuts in its middle).
    static func packageStripWidth(_ code: PackageCode, height: CGFloat, fonts: ChatFonts, maxWidth: CGFloat) -> CGFloat {
        let carrier = ceil((code.carrier.name as NSString).size(withAttributes: [.font: fonts.packageCarrier]).width)
        let written = ceil((code.key as NSString).size(withAttributes: [.font: fonts.packageCode]).width)
        return min(maxWidth, packageStripInset + carrier + 6 + written + 4 + height)
    }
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

    /// One clear picture for every chip's placeholder: the attachment only holds the chip's room
    /// in the line; the chip itself is a view over it (`ChatPackageStripView`), so its glyph can fill.
    private static let chipPlaceholder = UIImage()

    /// Glue between a chip and the punctuation that touches it (U+2060 WORD JOINER: no width, no
    /// break on either side). A chip's attachment character may break before and after it, so a
    /// "," after a chip wrapped onto a line of its own (fix-chip-punctuation-wrap, 2026-12-20).
    static let chipGlue: unichar = 0x2060

    /// Punctuation that never starts a line, glued to the chip before it.
    private static let glueAfterChip = CharacterSet(charactersIn: ",.;:!?)]}…»”’%、。，．：；！？）」』")
    /// Punctuation that never ends a line, glued to the chip after it.
    private static let glueBeforeChip = CharacterSet(charactersIn: "([{«“‘¿¡（「『")

    /// Puts a chip's room in place of each of the first `packageChipsPerMessage` codes in
    /// `string` (an attachment as wide as the chip), and moves every range after a replaced code
    /// to where its text now is: the links', the mentions' and the codes'. Punctuation that touches
    /// a chip is glued to it (`chipGlue`), so it wraps with the chip, as it does with a word; the
    /// glue has no width and the body's font, so the line keeps its height. Returns each chip's
    /// code with its attachment's index.
    static func packageChips(
        in string: NSMutableAttributedString, codes: inout [PackageCode], links: inout [(range: NSRange, url: URL)],
        mentions: inout [(range: NSRange, mention: ChatMention)], baseAttrs: [NSAttributedString.Key: Any], fonts: ChatFonts, maxWidth: CGFloat
    ) -> [(code: PackageCode, index: Int)] {
        let chipped = Array(codes.prefix(FixedChoices.packageChipsPerMessage))
        guard !chipped.isEmpty else { return [] }
        let height = ChatRowLayout.packageChipHeight(fonts)
        let body = baseAttrs[.font] as? UIFont ?? fonts.body
        // Inside the line's own ascender and descender, centered: the line keeps its height.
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
        // Per chipped code: the length of what replaces it, and where its attachment sits in that.
        let replaced: [(length: Int, lead: Int)] = chipped.map { code in
            let lead = touches(code.range.location - 1, glueBeforeChip) ? 1 : 0
            let trail = touches(NSMaxRange(code.range), glueAfterChip) ? 1 : 0
            return (1 + lead + trail, lead)
        }
        // Last to first, so each range still names its text when it is replaced.
        for (offset, code) in chipped.enumerated().reversed() {
            let attachment = NSTextAttachment()
            attachment.image = chipPlaceholder
            // A chip as wide as the line leaves room for the punctuation glued to it, or the
            // line would break between them after all.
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
        // Where each range now starts: every replaced code before it changed the length by what
        // replaced it (the chip's one character, and its glue).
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

    /// Where each chip's attachment is drawn in the text laid out `width` wide, in the text's
    /// own coordinates: TextKit as the label lays it out (no line padding), off the main thread.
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
            // Centered in its line, which the chip never makes taller (`packageChipHeight`): the
            // placeholder is clear, so the chip view only has to sit in the room it keeps.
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

/// One strip: the carrier and the code on the leading side, the package glyph at the trailing end.
/// The whole message when it is only a code; a chip where a code is written among other words.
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

    /// `isWholeMessage`: the message is only this code, so the bubble under the strip draws the
    /// capsule (and the hold lifts it); a chip in a line of words draws its own.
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
        // The code is what matters: at the largest text sizes in a narrow strip the carrier gives
        // way (truncated) so at least half the room is the code's.
        // 4 pt between the code and the glyph's slot (`packageStripWidth` leaves it), so a code
        // cut in its middle never runs into the glyph.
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

    /// The glyph's target: 44 pt square around it whatever its drawn size.
    var saveTarget: CGRect {
        let extra = max(0, (44 - glyph.frame.height) / 2)
        return glyph.frame.insetBy(dx: -max(0, (44 - glyph.frame.width) / 2), dy: -extra)
    }
}
#endif
