#if os(iOS)
import BrowserCore
import DesignSystem
import UIKit

// A friend's key change in the conversation (docs/research/messages-key-change.md): while it
// waits, a quiet card in the middle of the column says what happened, why it usually happens,
// and what Accept does, with Accept and Check Code; once accepted, on any of the account's
// devices, it settles into one notice line. Calm on purpose: a new phone is the usual reason.

/// A key change row measured off the main thread, in the row's coordinates.
nonisolated struct ChatKeyChangeLayout: @unchecked Sendable {
    /// The column's width it was measured for (`ChatRowLayout.width`).
    let width: CGFloat
    var height: CGFloat = 0
    var isPending: Bool
    var isDevicesOnly: Bool
    var name: String
    /// The pending card and its parts, in the row's coordinates.
    var card: CGRect = .zero
    var symbol: CGRect = .zero
    var title: CGRect = .zero
    var reason: CGRect = .zero
    var accept: CGRect = .zero
    /// Check Code; nil for a device change, which no code can settle.
    var check: CGRect?
    /// The settled line, or the quiet notice's first line.
    var line: CGRect = .zero
    /// Taken by itself (an unverified friend): the quiet notice, two lines and Check Code.
    var isQuiet: Bool
    /// The quiet notice's second line and its Check Code (nil for a device change: no code
    /// settles it). Check Code's frame is the 44 pt touch target; its words sit in the middle.
    var quietReason: CGRect = .zero
    var quietCheck: CGRect?

    static let padding: CGFloat = ChatMetrics.l
    static let buttonGap: CGFloat = ChatMetrics.s

    var titleText: String { MessagesWording.keyChanged(name, devicesOnly: isDevicesOnly) }
    var reasonText: String { MessagesWording.keyChangeReason(devicesOnly: isDevicesOnly) }
    var settledText: String { MessagesWording.keyAccepted(name, devicesOnly: isDevicesOnly) }
    var quietText: String { MessagesWording.keyChangedQuiet(name, devicesOnly: isDevicesOnly) }
    var quietReasonText: String { quietReasonOverride ?? MessagesWording.keyChangeQuietReason(devicesOnly: isDevicesOnly) }
    /// The quiet notice's own second line (`ChatKeyChange.reason`); no Check Code with it.
    var quietReasonOverride: String?
    /// What the row says, as one line anywhere it is read whole (VoiceOver, the settled state).
    var spokenText: String { isQuiet ? "\(quietText) \(quietReasonText)" : settledText }

    static let quietSymbol = "person.badge.key"

    /// The symbol's side: the title's line, a step larger.
    static func symbolSide(_ fonts: ChatFonts) -> CGFloat { ceil(fonts.cardAuthor.lineHeight * 1.25) }

    /// A button's size: its title, a capsule's insets, and never under the 44 pt touch target.
    static func buttonSize(_ title: String, fonts: ChatFonts, horizontalInset: CGFloat) -> CGSize {
        let text = (title as NSString).size(withAttributes: [.font: fonts.cardAuthor])
        return CGSize(width: ceil(text.width) + horizontalInset * 2, height: max(44, ceil(fonts.cardAuthor.lineHeight) + 18))
    }

    /// The settled line as drawn: a check, then the sentence. The quiet notice's first line has
    /// a key in place of the check: nothing was accepted, it only happened.
    static func settledString(_ text: String, fonts: ChatFonts, color: UIColor, symbol: String = "checkmark.circle") -> NSAttributedString {
        let out = NSMutableAttributedString()
        let configuration = UIImage.SymbolConfiguration(font: fonts.footer, scale: .small)
        if let image = UIImage(systemName: symbol, withConfiguration: configuration)?
            .withTintColor(color, renderingMode: .alwaysOriginal)
        {
            out.append(NSAttributedString(attachment: NSTextAttachment(image: image)))
            out.append(NSAttributedString(string: "\u{00A0}"))
        }
        out.append(NSAttributedString(string: text))
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        out.addAttributes([.font: fonts.footer, .foregroundColor: color, .paragraphStyle: paragraph], range: NSRange(location: 0, length: out.length))
        return out
    }

    init(message: ChatMessage, width: CGFloat, isFirst: Bool, fonts: ChatFonts) {
        let change = message.keyChange ?? ChatKeyChange(isPending: false)
        self.width = width
        isPending = change.isPending
        isDevicesOnly = change.isDevicesOnly
        isQuiet = !change.isPending && change.isQuiet
        quietReasonOverride = change.reason
        name = message.sender.name
        let margin = ChatMetrics.margin
        if isQuiet {
            // Centered as the other notices, a little narrower on a wide screen: what happened,
            // the usual reason, and Check Code as a plain link under them.
            let textWidth = min(width - margin * 4, CGFloat(FixedChoices.messagesKeyChangeMaxWidth))
            let x = ((width - textWidth) / 2).rounded()
            let top: CGFloat = isFirst ? ChatMetrics.m : ChatMetrics.s
            let first = ChatMeasurer.size(of: Self.settledString(quietText, fonts: fonts, color: .gray, symbol: Self.quietSymbol), width: textWidth)
            line = CGRect(x: x, y: top, width: textWidth, height: first.height)
            let reasonHeight = ChatMeasurer.height(of: quietReasonText, font: fonts.footer, width: textWidth)
            quietReason = CGRect(x: x, y: line.maxY + 1, width: textWidth, height: reasonHeight)
            var bottom = quietReason.maxY
            if !isDevicesOnly, quietReasonOverride == nil {
                let words = (MessagesWording.checkCode as NSString).size(withAttributes: [.font: fonts.footerStrong])
                let side = CGSize(width: min(ceil(words.width) + 24, textWidth), height: max(44, ceil(fonts.footerStrong.lineHeight) + 8))
                // The words sit a short step under the reason; the touch target grows around them.
                let wordsTop = quietReason.maxY + ChatMetrics.xs
                let check = CGRect(
                    x: ((width - side.width) / 2).rounded(), y: (wordsTop - (side.height - ceil(fonts.footerStrong.lineHeight)) / 2).rounded(),
                    width: side.width, height: side.height
                )
                quietCheck = check
                bottom = check.maxY
            }
            height = bottom + ChatMetrics.xs
            return
        }
        guard isPending else {
            // One centered line, as the other notices.
            let textWidth = width - margin * 4
            let size = ChatMeasurer.size(of: Self.settledString(settledText, fonts: fonts, color: .gray), width: textWidth)
            let top: CGFloat = isFirst ? ChatMetrics.m : ChatMetrics.s
            line = CGRect(x: margin * 2, y: top, width: textWidth, height: size.height)
            height = top + size.height + ChatMetrics.s
            return
        }
        let cardWidth = min(width - margin * 2, CGFloat(FixedChoices.messagesKeyChangeMaxWidth))
        let inner = cardWidth - Self.padding * 2
        let x = ((width - cardWidth) / 2).rounded()
        var y = Self.padding
        let side = Self.symbolSide(fonts)
        symbol = CGRect(x: ((cardWidth - side) / 2).rounded(), y: y, width: side, height: side)
        y += side + ChatMetrics.xs
        let titleHeight = ChatMeasurer.height(of: titleText, font: fonts.quoteAuthor, width: inner)
        title = CGRect(x: Self.padding, y: y, width: inner, height: titleHeight)
        y += titleHeight + 2
        let reasonHeight = ChatMeasurer.height(of: reasonText, font: fonts.quote, width: inner)
        reason = CGRect(x: Self.padding, y: y, width: inner, height: reasonHeight)
        y += reasonHeight + ChatMetrics.m
        // Accept and Check Code side by side when they fit, else one above the other.
        var acceptSize = Self.buttonSize(MessagesWording.acceptKey, fonts: fonts, horizontalInset: 20)
        let checkSize = isDevicesOnly ? nil : Self.buttonSize(MessagesWording.checkCode, fonts: fonts, horizontalInset: 12)
        acceptSize.width = min(acceptSize.width, inner)
        if let checkSize {
            let together = acceptSize.width + Self.buttonGap + checkSize.width
            if together <= inner {
                let start = ((cardWidth - together) / 2).rounded()
                accept = CGRect(origin: CGPoint(x: start, y: y), size: acceptSize)
                check = CGRect(x: accept.maxX + Self.buttonGap, y: y, width: checkSize.width, height: checkSize.height)
                y += max(acceptSize.height, checkSize.height)
            } else {
                accept = CGRect(x: ((cardWidth - acceptSize.width) / 2).rounded(), y: y, width: acceptSize.width, height: acceptSize.height)
                y += acceptSize.height + ChatMetrics.xs
                let checkWidth = min(checkSize.width, inner)
                check = CGRect(x: ((cardWidth - checkWidth) / 2).rounded(), y: y, width: checkWidth, height: checkSize.height)
                y += checkSize.height
            }
        } else {
            accept = CGRect(x: ((cardWidth - acceptSize.width) / 2).rounded(), y: y, width: acceptSize.width, height: acceptSize.height)
            y += acceptSize.height
        }
        y += Self.padding - 4
        let top: CGFloat = isFirst ? ChatMetrics.m : ChatMetrics.l
        card = CGRect(x: x, y: top, width: cardWidth, height: y)
        height = top + y + ChatMetrics.l
    }
}

/// A key change row: the pending card (Accept, Check Code) or the settled line. Frames come
/// measured; showing it assigns them.
final class ChatKeyChangeCell: UICollectionViewCell {
    static let reuseID = "chat.keyChange"

    /// Accept and Check Code, for the person this row is about.
    var onAccept: ((ChatPerson, ChatKeyChange) -> Void)?
    var onCheckCode: ((ChatPerson) -> Void)?

    private let card = UIView()
    private let symbol = UIImageView()
    private let titleLabel = UILabel()
    private let reasonLabel = UILabel()
    /// The card's words, read as one: what happened, why, and what Accept does.
    private let words = UIView()
    private let acceptButton = UIButton(type: .system)
    private let checkButton = UIButton(type: .system)
    private let lineLabel = UILabel()
    /// The quiet notice's second line and its Check Code.
    private let quietReasonLabel = UILabel()
    private let quietCheckButton = UIButton(type: .system)

    private(set) var layout: ChatKeyChangeLayout?
    private var message: ChatMessage?
    private var fonts: ChatFonts?

    override init(frame: CGRect) {
        super.init(frame: frame)
        card.backgroundColor = Palette.paperCard
        card.layer.cornerCurve = .continuous
        card.layer.cornerRadius = 18
        card.layer.borderWidth = 0.5
        card.layer.borderColor = Palette.paperHairline.cgColor
        symbol.contentMode = .center
        symbol.tintColor = Palette.accentOnPaper
        symbol.isAccessibilityElement = false
        for label in [titleLabel, reasonLabel, lineLabel, quietReasonLabel] {
            label.numberOfLines = 0
            label.textAlignment = .center
        }
        titleLabel.textColor = Palette.ink
        reasonLabel.textColor = Palette.inkSecondary
        words.isAccessibilityElement = true
        words.accessibilityTraits = .staticText
        words.accessibilityIdentifier = "chat.keyChange.text"

        // The Passport's main button, a size down: the accent a step deeper, a white label.
        var accept = UIButton.Configuration.filled()
        accept.baseBackgroundColor = Palette.accentFill
        accept.baseForegroundColor = .white
        accept.cornerStyle = .capsule
        accept.contentInsets = .zero
        acceptButton.configuration = accept
        acceptButton.accessibilityIdentifier = "chat.keyChange.accept"
        acceptButton.addAction(UIAction { [weak self] _ in self?.accept() }, for: .primaryActionTriggered)
        var check = UIButton.Configuration.plain()
        check.baseForegroundColor = Palette.accentOnPaper
        check.contentInsets = .zero
        checkButton.configuration = check
        checkButton.accessibilityIdentifier = "chat.keyChange.check"
        checkButton.accessibilityHint = MessagesWording.checkCodeHint
        checkButton.addAction(UIAction { [weak self] _ in self?.checkCode() }, for: .primaryActionTriggered)

        lineLabel.accessibilityIdentifier = "chat.keyChange.settled"
        quietReasonLabel.isAccessibilityElement = false
        var quietCheck = UIButton.Configuration.plain()
        quietCheck.baseForegroundColor = Palette.accentOnPaper
        quietCheck.contentInsets = .zero
        quietCheckButton.configuration = quietCheck
        quietCheckButton.accessibilityIdentifier = "chat.keyChange.quietCheck"
        quietCheckButton.accessibilityHint = MessagesWording.checkCodeHint
        quietCheckButton.addAction(UIAction { [weak self] _ in self?.checkCode() }, for: .primaryActionTriggered)
        contentView.addSubview(card)
        contentView.addSubview(lineLabel)
        contentView.addSubview(quietReasonLabel)
        contentView.addSubview(quietCheckButton)
        for view in [symbol, titleLabel, reasonLabel, words, acceptButton, checkButton] { card.addSubview(view) }
        registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitAccessibilityContrast.self]) { (cell: ChatKeyChangeCell, _) in
            cell.card.layer.borderColor = Palette.paperHairline.resolvedColor(with: cell.traitCollection).cgColor
            if let layout = cell.layout, let fonts = cell.fonts, !layout.isPending {
                if layout.isQuiet { cell.showQuiet(layout, fonts: fonts) } else { cell.showSettled(layout, fonts: fonts) }
            }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func prepareForReuse() {
        super.prepareForReuse()
        layout = nil
        message = nil
        alpha = 1
        transform = .identity
    }

    func configure(_ row: ChatRowLayout, fonts: ChatFonts) {
        guard case .keyChange(_, let message) = row.row, let layout = row.keyChange else { return }
        // Accepted while on screen (here or on another device): the card gives way to its line.
        let settles = self.message?.id == message.id && self.layout?.isPending == true && !layout.isPending && window != nil
        self.layout = layout
        self.message = message
        self.fonts = fonts
        let apply = { [self] in
            if layout.isPending {
                showPending(layout, fonts: fonts)
            } else if layout.isQuiet {
                showQuiet(layout, fonts: fonts)
            } else {
                showSettled(layout, fonts: fonts)
            }
        }
        if settles {
            // The line in place under the card, then the card fades and shrinks a little away.
            // (A held change taken by itself after all, at a start, settles into the quiet notice.)
            apply()
            card.isHidden = false
            let lines = [lineLabel, quietReasonLabel, quietCheckButton]
            for view in lines { view.alpha = 0 }
            Motion.animate(Motion.content, crossfading: contentView, changes: {
                self.card.alpha = 0
                self.card.transform = CGAffineTransform(scaleX: 0.96, y: 0.96)
                for view in lines { view.alpha = 1 }
            }, completion: Motion.ensured(Motion.contentSpring) {
                guard self.layout?.isPending == false else { return }
                self.card.isHidden = true
                self.card.alpha = 1
                self.card.transform = .identity
            })
        } else {
            apply()
        }
    }

    private func showPending(_ layout: ChatKeyChangeLayout, fonts: ChatFonts) {
        lineLabel.isHidden = true
        hideQuiet()
        card.isHidden = false
        card.alpha = 1
        card.transform = .identity
        card.frame = layout.card
        let rtl = effectiveUserInterfaceLayoutDirection == .rightToLeft
        func placed(_ rect: CGRect) -> CGRect {
            rtl ? CGRect(x: layout.card.width - rect.maxX, y: rect.minY, width: rect.width, height: rect.height) : rect
        }
        symbol.frame = layout.symbol
        symbol.preferredSymbolConfiguration = UIImage.SymbolConfiguration(font: fonts.cardAuthor, scale: .large)
        symbol.image = UIImage(systemName: "person.badge.key.fill")
        titleLabel.frame = layout.title
        titleLabel.font = fonts.quoteAuthor
        titleLabel.text = layout.titleText
        reasonLabel.frame = layout.reason
        reasonLabel.font = fonts.quote
        reasonLabel.text = layout.reasonText
        words.frame = layout.title.union(layout.reason)
        words.accessibilityLabel = "\(layout.titleText) \(layout.reasonText)"
        words.accessibilityCustomActions = actions(layout)

        acceptButton.frame = placed(layout.accept)
        acceptButton.configuration?.attributedTitle = AttributedString(MessagesWording.acceptKey, attributes: .init([.font: fonts.cardAuthor]))
        acceptButton.accessibilityLabel = MessagesWording.acceptKey
        checkButton.isHidden = layout.check == nil
        if let check = layout.check {
            checkButton.frame = placed(check)
            checkButton.configuration?.attributedTitle = AttributedString(MessagesWording.checkCode, attributes: .init([.font: fonts.cardAuthor]))
            checkButton.accessibilityLabel = MessagesWording.checkCode
        }
        isAccessibilityElement = false
        accessibilityElements = layout.check == nil ? [words, acceptButton] : [words, acceptButton, checkButton]
        accessibilityIdentifier = "chat.keyChange"
    }

    private func hideQuiet() {
        quietReasonLabel.isHidden = true
        quietCheckButton.isHidden = true
    }

    /// The quiet notice: nothing waits, so no card and no Accept; one centered line with a key,
    /// the usual reason under it, and Check Code for whoever wants to be sure.
    private func showQuiet(_ layout: ChatKeyChangeLayout, fonts: ChatFonts) {
        card.isHidden = true
        let secondary = Palette.inkSecondary.resolvedColor(with: traitCollection)
        lineLabel.isHidden = false
        lineLabel.alpha = 1
        lineLabel.frame = layout.line
        lineLabel.attributedText = ChatKeyChangeLayout.settledString(
            layout.quietText, fonts: fonts, color: secondary, symbol: ChatKeyChangeLayout.quietSymbol
        )
        lineLabel.accessibilityIdentifier = "chat.keyChange.quiet"
        quietReasonLabel.isHidden = false
        quietReasonLabel.frame = layout.quietReason
        quietReasonLabel.font = fonts.footer
        quietReasonLabel.textColor = secondary
        quietReasonLabel.text = layout.quietReasonText
        quietCheckButton.isHidden = layout.quietCheck == nil
        if let check = layout.quietCheck {
            quietCheckButton.frame = check
            quietCheckButton.configuration?.attributedTitle = AttributedString(MessagesWording.checkCode, attributes: .init([.font: fonts.footerStrong]))
            quietCheckButton.accessibilityLabel = MessagesWording.checkCode
        }
        // Read as one: what happened and why; Check Code is its action, and its own element too.
        lineLabel.isAccessibilityElement = true
        lineLabel.accessibilityLabel = layout.spokenText
        lineLabel.accessibilityTraits = .staticText
        lineLabel.accessibilityCustomActions = layout.quietCheck == nil ? nil : [
            UIAccessibilityCustomAction(name: MessagesWording.checkCode) { [weak self] _ in
                self?.checkCode()
                return true
            },
        ]
        isAccessibilityElement = false
        accessibilityElements = layout.quietCheck == nil ? [lineLabel] : [lineLabel, quietCheckButton]
        accessibilityIdentifier = "chat.keyChange"
    }

    private func showSettled(_ layout: ChatKeyChangeLayout, fonts: ChatFonts) {
        hideQuiet()
        lineLabel.accessibilityIdentifier = "chat.keyChange.settled"
        lineLabel.accessibilityLabel = nil
        lineLabel.accessibilityCustomActions = nil
        card.isHidden = true
        lineLabel.isHidden = false
        lineLabel.alpha = 1
        lineLabel.frame = layout.line
        lineLabel.attributedText = ChatKeyChangeLayout.settledString(
            layout.settledText, fonts: fonts, color: Palette.inkSecondary.resolvedColor(with: traitCollection)
        )
        accessibilityElements = nil
        isAccessibilityElement = true
        accessibilityLabel = layout.settledText
        accessibilityTraits = .staticText
        accessibilityCustomActions = nil
        accessibilityIdentifier = "chat.keyChange"
    }

    /// The same two choices, for VoiceOver's actions rotor on the words.
    private func actions(_ layout: ChatKeyChangeLayout) -> [UIAccessibilityCustomAction] {
        var out = [UIAccessibilityCustomAction(name: MessagesWording.acceptKey) { [weak self] _ in
            self?.accept()
            return true
        }]
        if layout.check != nil {
            out.append(UIAccessibilityCustomAction(name: MessagesWording.checkCode) { [weak self] _ in
                self?.checkCode()
                return true
            })
        }
        return out
    }

    private func accept() {
        guard let message, let change = message.keyChange, change.isPending else { return }
        // No haptic here: Accept's `success` waits for the engine to settle the row
        // (`KeyChangeAccepts`, docs/ui-motion.md §6.5).
        onAccept?(message.sender, change)
    }

    private func checkCode() {
        guard let message, let layout, layout.isPending || layout.isQuiet else { return }
        onCheckCode?(message.sender)
    }
}
#endif
