#if os(iOS)
import BrowserCore
import DesignSystem
import MessagesCore
import PerfSignposts
import UIKit
import os

/// The quick reactions a double tap on a message opens, just above it. No haptic: the reaction
/// shows on the message. With `anyEmoji`, the row ends in a button that opens the system's emoji
/// keyboard, and the emoji typed is the reaction.
final class ChatTapbackView: UIView, UITextFieldDelegate {
    static let anyEmojiSymbol = "face.smiling"
    var onPick: (String) -> Void = { _ in }
    var onDismiss: () -> Void = {}
    /// The emoji keyboard's top in this view's space, as it comes.
    var onKeyboard: (CGFloat) -> Void = { _ in }
    let card = UIView()
    private let row = UIStackView()
    private let catcher = UIControl()
    /// Each reaction's width: a full tap target, narrowed only where the row would not fit.
    private var widths: [NSLayoutConstraint] = []
    private var moreButton: AnyEmojiButton?
    /// Never seen: it only holds the emoji keyboard.
    private let field = EmojiField()
    /// The history may scroll under the card while the keyboard comes: the card follows its message.
    private weak var focus: UIView?
    private var own = false
    private var pickerInterval: OSSignpostIntervalState?
    private(set) var isPicking = false
    /// Typed again on the keyboard it stays: only the row's own button takes a reaction back.
    private let selected: String?
    /// The row's emoji that can give way where even 36 pt reactions do not fit, last first: never the
    /// user's own.
    private var yielding: [UIButton] = []

    init(emojis: [String], selected: String?, anyEmoji: Bool = false) {
        self.selected = selected
        super.init(frame: .zero)
        catcher.addAction(UIAction { [weak self] _ in self?.dismiss(animated: true) }, for: .touchDown)
        catcher.isAccessibilityElement = false
        addSubview(catcher)
        card.backgroundColor = Palette.paperCard
        card.layer.cornerRadius = 26
        card.layer.cornerCurve = .continuous
        card.layer.borderWidth = 0.5
        card.layer.borderColor = Palette.paperHairline.cgColor
        card.layer.shadowColor = UIColor.black.cgColor
        card.layer.shadowOpacity = 0.14
        card.layer.shadowRadius = 14
        card.layer.shadowOffset = CGSize(width: 0, height: 4)
        addSubview(card)
        row.axis = .horizontal
        row.spacing = 2
        row.alignment = .center
        row.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(row)
        for emoji in emojis {
            let button = UIButton(type: .system)
            var configuration = UIButton.Configuration.plain()
            configuration.attributedTitle = AttributedString(emoji, attributes: AttributeContainer([.font: UIFont.systemFont(ofSize: 26)]))
            configuration.contentInsets = .zero
            if emoji == selected {
                configuration.background.backgroundColor = Palette.accentOnPaper.withAlphaComponent(0.2)
                configuration.cornerStyle = .capsule
            }
            button.configuration = configuration
            button.accessibilityLabel = emoji == selected ? MessagesWording.removeReaction(emoji) : MessagesWording.react(emoji)
            button.accessibilityIdentifier = "chat.tapback.\(emoji)"
            button.addAction(UIAction { [weak self] _ in
                self?.onPick(emoji)
                self?.dismiss(animated: true)
            }, for: .primaryActionTriggered)
            add(button)
            if emoji != selected { yielding.append(button) }
        }
        if anyEmoji {
            let button = AnyEmojiButton()
            button.accessibilityLabel = MessagesWording.moreEmoji
            button.accessibilityIdentifier = "chat.tapback.more"
            button.addAction(UIAction { [weak self] _ in self?.pickAny() }, for: .primaryActionTriggered)
            add(button)
            moreButton = button
            field.delegate = self
            field.accessibilityIdentifier = "chat.tapback.field"
            field.frame = CGRect(x: 0, y: 0, width: 1, height: 1)
            field.alpha = 0.011
            field.isAccessibilityElement = false
            card.addSubview(field)
        }
        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: card.topAnchor, constant: 4),
            row.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -4),
            row.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 6),
            row.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -6),
        ])
        accessibilityViewIsModal = true
        accessibilityIdentifier = "chat.tapback"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func add(_ button: UIButton) {
        button.translatesAutoresizingMaskIntoConstraints = false
        let width = button.widthAnchor.constraint(equalToConstant: Metrics.tapTarget)
        widths.append(width)
        NSLayoutConstraint.activate([width, button.heightAnchor.constraint(equalToConstant: Metrics.tapTarget)])
        row.addArrangedSubview(button)
    }

    override func accessibilityPerformEscape() -> Bool {
        dismiss(animated: true)
        return true
    }

    /// Placed over `focus` (the message's bubble or photo) inside `container`.
    func show(over focus: UIView, in container: UIView, own: Bool) {
        frame = container.bounds
        autoresizingMask = [.flexibleWidth, .flexibleHeight]
        catcher.frame = bounds
        catcher.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        container.addSubview(self)
        let safe = container.safeAreaLayoutGuide.layoutFrame
        var size = card.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize)
        // In a narrow pane the margins and gaps close and every reaction keeps its 44 pt target. Only a
        // container under ~284 pt narrows the reactions, never below 36 pt.
        var margin = Spacing.m
        if size.width > safe.width - 2 * margin {
            margin = Spacing.xs
            row.spacing = 0
            size = card.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize)
            let over = size.width - (safe.width - 2 * margin)
            if over > 0, !widths.isEmpty {
                let side = max(36, (Metrics.tapTarget - over / CGFloat(widths.count)).rounded(.down))
                for width in widths { width.constant = side }
                size = card.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize)
            }
            // Narrower still (seven at 36 pt need about 264 pt): the lowest-ranked give way; the emoji button
            // reaches every emoji.
            while size.width > safe.width - 2 * margin, yielding.count > 1, let last = yielding.popLast() {
                if let i = row.arrangedSubviews.firstIndex(of: last), i < widths.count { widths.remove(at: i) }
                last.removeFromSuperview()
                size = card.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize)
            }
        }
        self.focus = focus
        self.own = own
        let anchor = focus.convert(focus.bounds, to: container)
        var x = own ? anchor.maxX - size.width : anchor.minX
        x = min(max(safe.minX + margin, x), safe.maxX - margin - size.width)
        var y = anchor.minY - size.height - Spacing.s
        let below = y < safe.minY + 56
        if below { y = anchor.maxY + Spacing.s }
        card.frame = CGRect(x: x, y: y, width: size.width, height: size.height)
        card.layer.shadowPath = UIBezierPath(roundedRect: card.bounds, cornerRadius: 26).cgPath
        // Grows from the message's edge, as a popover from its button.
        let origin = CGPoint(x: own ? card.bounds.maxX : 0, y: below ? 0 : card.bounds.maxY)
        card.layer.anchorPoint = CGPoint(x: origin.x / card.bounds.width, y: origin.y / card.bounds.height)
        card.frame = CGRect(x: x, y: y, width: size.width, height: size.height)
        if Motion.prefersCrossfade {
            card.alpha = 0
            UIView.animate(withDuration: Motion.crossfadeDuration) { self.card.alpha = 1 }
        } else {
            card.alpha = 0
            card.transform = CGAffineTransform(scaleX: Motion.popoverStartScale, y: Motion.popoverStartScale)
            UIView.animate(springDuration: Motion.popoverOpen.duration, bounce: Motion.popoverOpen.bounce) {
                self.card.transform = .identity
                self.card.alpha = 1
            }
        }
        UIAccessibility.post(notification: .screenChanged, argument: row.arrangedSubviews.first)
    }

    // MARK: Any emoji

    func pickAny() {
        guard let moreButton, !isPicking, superview != nil else { return }
        isPicking = true
        pickerInterval = Signposts.signposter.beginInterval(Signposts.messagesReactPicker)
        moreButton.setOn(true)
        NotificationCenter.default.addObserver(
            self, selector: #selector(keyboardMoves(_:)), name: UIResponder.keyboardWillChangeFrameNotification, object: nil
        )
        focusField(tries: 4)
    }

    /// Just after a menu closes, its window can still hold the focus: a few short tries, then the row
    /// stays as it is.
    private func focusField(tries: Int) {
        guard isPicking, window != nil else { return }
        if field.becomeFirstResponder() { return }
        guard tries > 1 else { return stopPicking() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in self?.focusField(tries: tries - 1) }
    }

    /// Above the message, below it where there is no room, and never under the keyboard.
    @objc private func keyboardMoves(_ note: Notification) {
        guard isPicking, let window, let end = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect else { return }
        let keyboard = convert(window.convert(end, from: window.screen.coordinateSpace), from: window)
        let shown = keyboard.height > 0 && keyboard.minY < bounds.maxY
        if shown {
            endPickerInterval()
            onKeyboard(keyboard.minY)
        }
        let duration = (note.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? Double) ?? 0.25
        // A turn later: the history has taken its new offset for the keyboard by then.
        DispatchQueue.main.async { [weak self] in
            self?.follow(keyboardTop: shown ? keyboard.minY : nil, duration: duration)
        }
    }

    private func follow(keyboardTop: CGFloat?, duration: Double) {
        guard isPicking, superview != nil else { return }
        superview?.layoutIfNeeded()
        var target = card.frame
        let safe = safeAreaLayoutGuide.layoutFrame
        if let focus, focus.window != nil {
            let anchor = focus.convert(focus.bounds, to: self)
            target.origin.y = anchor.minY - target.height - Spacing.s
            if target.minY < safe.minY + 56 { target.origin.y = anchor.maxY + Spacing.s }
        }
        if let keyboardTop, target.maxY > keyboardTop - Spacing.s {
            target.origin.y = keyboardTop - Spacing.s - target.height
        }
        target.origin.y = max(safe.minY + Spacing.s, target.origin.y)
        guard target != card.frame else { return }
        if Motion.prefersCrossfade || duration == 0 {
            card.frame = target
        } else {
            UIView.animate(withDuration: duration, delay: 0, options: [.beginFromCurrentState]) { self.card.frame = target }
        }
    }

    /// No keyboard came (a refusal, a hardware keyboard's own panel): the button can be tried again.
    private func stopPicking() {
        NotificationCenter.default.removeObserver(self, name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
        endPickerInterval()
        isPicking = false
        moreButton?.setOn(false)
    }

    /// An emoji past the protocol's 32 bytes (a kiss with two skin tones), or a letter: the emoji
    /// button shakes; nothing is sent.
    private func refuse() {
        guard let moreButton, !Motion.prefersCrossfade else { return }
        let shake = CAKeyframeAnimation(keyPath: "transform.translation.x")
        shake.values = [0, -5, 5, -3, 3, 0]
        shake.duration = 0.3
        moreButton.layer.add(shake, forKey: "refuse")
    }

    private func endPickerInterval() {
        guard let pickerInterval else { return }
        self.pickerInterval = nil
        Signposts.signposter.endInterval(Signposts.messagesReactPicker, pickerInterval)
    }

    func textField(_ textField: UITextField, shouldChangeCharactersIn range: NSRange, replacementString string: String) -> Bool {
        guard !string.isEmpty else { return false }
        guard let emoji = ReactionEmoji.single(string) else {
            refuse()
            return false
        }
        Signposts.signposter.emitEvent(Signposts.messagesReactAny)
        if emoji != selected { onPick(emoji) }
        dismiss(animated: true)
        return false
    }

    func dismiss(animated: Bool) {
        guard superview != nil else { return }
        NotificationCenter.default.removeObserver(self, name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
        endPickerInterval()
        if field.isFirstResponder { field.resignFirstResponder() }
        isPicking = false
        onDismiss()
        guard animated else { return removeFromSuperview() }
        UIView.animate(withDuration: Motion.popoverLeaveFade, animations: {
            self.card.alpha = 0
            if !Motion.prefersCrossfade { self.card.transform = CGAffineTransform(scaleX: Motion.popoverEndScale, y: Motion.popoverEndScale) }
        }, completion: { _ in self.removeFromSuperview() })
    }
}

final class AnyEmojiButton: UIButton {
    let art = OnCircle()

    init() {
        super.init(frame: .zero)
        art.symbolConfiguration = UIImage.SymbolConfiguration(pointSize: 22, weight: .regular, scale: .large)
        art.onScale = 0.8
        art.setImages(
            off: UIImage(systemName: ChatTapbackView.anyEmojiSymbol), on: UIImage(systemName: ChatTapbackView.anyEmojiSymbol + ".inverse")
        )
        art.offColor = .secondaryLabel
        art.onColor = Palette.accentOnPaper
        addSubview(art)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        art.frame = bounds
        art.discSide = min(OnCircle.side, bounds.width)
    }

    func setOn(_ on: Bool) {
        isSelected = on
        art.setOn(on, animated: true)
    }

    override func beginTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        art.pressed(touch)
        return super.beginTracking(touch, with: event)
    }

    override func endTracking(_ touch: UITouch?, with event: UIEvent?) {
        art.pressEnded()
        super.endTracking(touch, with: event)
    }

    override func cancelTracking(with event: UIEvent?) {
        art.pressCancelled()
        super.cancelTracking(with: event)
    }

    override func accessibilityActivate() -> Bool {
        if UIAccessibility.isVoiceOverRunning { art.pressed(at: nil, isFelt: true) }
        return super.accessibilityActivate()
    }
}

/// Asks for the emoji keyboard through `textInputMode`, as UIKit has no emoji keyboard type. When
/// the person turned it off, the keyboard they use comes.
final class EmojiField: UITextField {
    override var textInputMode: UITextInputMode? {
        UITextInputMode.activeInputModes.first { $0.primaryLanguage == "emoji" } ?? super.textInputMode
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        autocorrectionType = .no
        autocapitalizationType = .none
        spellCheckingType = .no
        smartInsertDeleteType = .no
        inlinePredictionType = .no
        tintColor = .clear
        textColor = .clear
        // No bar of suggestions above the keys.
        inputAssistantItem.leadingBarButtonGroups = []
        inputAssistantItem.trailingBarButtonGroups = []
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    // No caret: it is never seen, and its blink keeps the app from being idle while the keyboard is up.
    override func caretRect(for position: UITextPosition) -> CGRect { .zero }

    override func becomeFirstResponder() -> Bool {
        let became = super.becomeFirstResponder()
        if became { Self.hideSelection(in: self) }
        return became
    }

    private static func hideSelection(in view: UIView) {
        for case let interaction as UITextSelectionDisplayInteraction in view.interactions { interaction.isActivated = false }
        for subview in view.subviews { hideSelection(in: subview) }
    }
}
#endif
