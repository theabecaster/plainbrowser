#if os(iOS)
import BrowserCore
import DesignSystem
import MessagesCore
import PerfSignposts
import UIKit
import os

/// The quick reactions a double tap on a message opens (Messages' tapback): one row of emoji on
/// a card just above the message (below it when there is no room), the user's own marked. A pick
/// reacts (again: takes it back) and closes; a tap anywhere else closes. No haptic: the reaction
/// shows on the message. The emoji button alone has one, its circle's (`OnCircle`).
///
/// With `anyEmoji`, the row ends in the emoji button (any-emoji-reactions, as Messages' grey face
/// at the end of its Tapback row): it opens the system's emoji keyboard, the card stays over the
/// message (lifted above the keyboard where the keyboard would cover it), and the emoji typed is
/// the reaction. The message menu's own emoji button opens the card straight in that state.
final class ChatTapbackView: UIView, UITextFieldDelegate {
    /// The emoji button's face (Messages' grey face at the end of its Tapback row). One screen
    /// uses it, the conversation (its menu and this card), so it stays a literal (ui-motion §2.1).
    static let anyEmojiSymbol = "face.smiling"
    var onPick: (String) -> Void = { _ in }
    var onDismiss: () -> Void = {}
    /// The emoji keyboard's top in this view's space, as it comes: the conversation brings the
    /// message into view above it (the history scrolls for the keyboard and may take it away).
    var onKeyboard: (CGFloat) -> Void = { _ in }
    let card = UIView()
    private let row = UIStackView()
    private let catcher = UIControl()
    /// Each reaction's width: a full tap target, narrowed only where the row would not fit
    /// (the Duo's side pane: the heart was cut at the pane's edge, design review 2026-12-07).
    private var widths: [NSLayoutConstraint] = []
    /// The emoji button, when the row has one.
    private var moreButton: AnyEmojiButton?
    /// The field the emoji keyboard types into: never seen, it only holds the keyboard.
    private let field = EmojiField()
    /// The message the card stands over, and its side: the history may scroll under the card
    /// while the keyboard comes, and the card follows its message.
    private weak var focus: UIView?
    private var own = false
    private var pickerInterval: OSSignpostIntervalState?
    private(set) var isPicking = false
    /// The user's own reaction on the message: typed again on the keyboard, it stays (only the
    /// row's own button takes a reaction back).
    private let selected: String?
    /// The row's emoji that can give way where even 36 pt reactions do not fit, last first:
    /// never the user's own, never the emoji button.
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
            // Off the card's face: it holds the keyboard and shows nothing.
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
        // A narrow pane (the Duo's side pane cut the heart at its edge): the margins tighten to
        // 4 pt and the row's gaps close, every reaction keeping its 44 pt target. Only a container
        // narrower than that (under ~284 pt, none Plain shows today) narrows the reactions, never
        // below 36 pt, each still taking its whole slot of the row (Codex review).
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
            // Narrower still (seven at 36 pt need about 264 pt): the row's lowest-ranked emoji
            // give way, last first; the emoji button reaches every emoji (Codex review 1).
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
        // Grows from the message's edge, as a popover from its button (ui-motion §3).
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

    /// The emoji keyboard comes up; the button shows picked while it is up. Typing an emoji
    /// reacts with it and closes; a tap outside closes.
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

    /// The field takes the keyboard. Just after a menu closes, the menu's window can still hold
    /// the focus: a few short tries, then the row stays as it is (as the composer's own return
    /// after a menu, `restoreKeyboardAfterMenu`).
    private func focusField(tries: Int) {
        guard isPicking, window != nil else { return }
        if field.becomeFirstResponder() { return }
        guard tries > 1 else { return stopPicking() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in self?.focusField(tries: tries - 1) }
    }

    /// The card stays with its message (the history scrolls for the keyboard): above it, below
    /// it where there is no room above, and never under the keyboard, riding just above it where
    /// the message itself is covered.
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
        // Never off the screen's top, whatever happened to the message.
        target.origin.y = max(safe.minY + Spacing.s, target.origin.y)
        guard target != card.frame else { return }
        if Motion.prefersCrossfade || duration == 0 {
            card.frame = target
        } else {
            UIView.animate(withDuration: duration, delay: 0, options: [.beginFromCurrentState]) { self.card.frame = target }
        }
    }

    /// No keyboard came (a refusal, a hardware keyboard's own panel): the row is as it was, and
    /// the button can be tried again (Codex review 1).
    private func stopPicking() {
        NotificationCenter.default.removeObserver(self, name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
        endPickerInterval()
        isPicking = false
        moreButton?.setOn(false)
    }

    /// An emoji that cannot be a reaction (past the protocol's 32 bytes: a kiss with two skin
    /// tones) or a letter: the emoji button shakes; nothing is sent.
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
        // Only one emoji reacts; anything else (a letter from another keyboard) is not taken.
        guard !string.isEmpty else { return false }
        guard let emoji = ReactionEmoji.single(string) else {
            refuse()
            return false
        }
        Signposts.signposter.emitEvent(Signposts.messagesReactAny)
        // The user's own emoji typed again stays on the message.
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

/// The face at the row's end: the circle turns it on while the emoji keyboard is up.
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
        // A narrow pane's row gives it 36 pt.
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

/// The field the emoji keyboard types into: it asks the system for the emoji keyboard
/// (`textInputMode`, the public way to name a keyboard; UIKit has no emoji keyboard type). When the
/// person turned the emoji keyboard off, the keyboard they use comes, and its globe key reaches
/// emoji as anywhere.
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
        // No bar of suggestions above the keys: the keyboard is the picker, nothing more.
        inputAssistantItem.leadingBarButtonGroups = []
        inputAssistantItem.trailingBarButtonGroups = []
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    // No caret: it is never seen, and its endless blink kept the app from ever being still while
    // the keyboard was up (the idle probe, 2026-12-19: `_uitcvba` on the field's cursor view).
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
