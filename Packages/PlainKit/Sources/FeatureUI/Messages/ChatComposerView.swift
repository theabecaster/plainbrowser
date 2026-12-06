#if os(iOS)
import BrowserCore
import DesignSystem
import PerfSignposts
import UIKit

/// The composer: a field that grows with its text up to `FixedChoices.messagesComposerMaxLines`,
/// Send, and above the field what the next message carries: the message it answers, the message
/// being edited, or the card of a link in the text (its text first, its picture after).
final class ChatComposerView: UIView, UITextViewDelegate {
    /// Send was tapped with something to send: the text, and the link's card when one is ready.
    var onSend: (String, PostCard?) -> Void = { _, _ in }
    /// The text changed by hand (for the draft).
    var onTextChange: (String) -> Void = { _ in }
    /// The reply or the edit above the field was dismissed.
    var onCancelContext: () -> Void = {}
    /// Builds the card for a link in the text.
    var cardProvider: ((URL, @escaping @MainActor (PostCard) -> Void) async -> PostCard?)?

    /// Return on the on-screen keyboard makes a new line, as in Messages; Return on a hardware
    /// keyboard sends, and Shift-Return makes the new line (`ComposerTextView`).
    let textView = ComposerTextView()
    private let placeholder = UILabel()
    /// `setWaiting`'s line, kept for when the field is writable.
    private var waitingLine: String?
    private let field = UIView()
    private let sendButton = ChatSendButton(type: .system)
    /// Characters left, once few are (`messagesComposerCountdownFrom`); below zero Send is off.
    private let countdown = UILabel()
    private let stack = UIStackView()
    private let contextRow = ComposerContextRow()
    private let cardRow = ComposerCardRow()
    /// The notifications' second chance, over everything else (`showNotificationsLine`).
    private let notificationsLine = ComposerNotificationsLine()
    private let hairline = UIView()
    private var textHeight: NSLayoutConstraint!

    private(set) var isEditingMessage = false
    private var card: PostCard?
    private var cardURL: URL?
    /// Links whose card the user dismissed: not offered again for this message.
    private var dismissed: Set<URL> = []
    private var cardTask: Task<Void, Never>?
    private var settleTask: Task<Void, Never>?

    override init(frame: CGRect) {
        super.init(frame: frame)
        Paper.apply(to: self)
        hairline.backgroundColor = Palette.paperHairline
        hairline.alpha = 0

        field.backgroundColor = Palette.paperCard
        field.layer.cornerRadius = 20
        field.layer.cornerCurve = .continuous
        field.layer.borderWidth = 0.5
        field.layer.borderColor = Palette.paperHairline.cgColor
        registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitAccessibilityContrast.self]) { (view: ChatComposerView, _) in
            view.field.layer.borderColor = Palette.paperHairline.resolvedColor(with: view.traitCollection).cgColor
        }
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (view: ChatComposerView, _) in view.fitText() }

        textView.backgroundColor = .clear
        textView.font = .preferredFont(forTextStyle: .body)
        textView.adjustsFontForContentSizeCategory = true
        textView.textColor = Palette.ink
        textView.tintColor = Palette.accentOnPaper
        textView.textContainerInset = UIEdgeInsets(top: 9, left: 10, bottom: 9, right: 4)
        textView.isScrollEnabled = false
        textView.delegate = self
        textView.onHardwareReturn = { [weak self] in self?.send() }
        textView.accessibilityIdentifier = "chat.composer.field"
        textView.accessibilityLabel = MessagesWording.messagePlaceholder
        placeholder.text = MessagesWording.messagePlaceholder
        placeholder.font = .preferredFont(forTextStyle: .body)
        placeholder.adjustsFontForContentSizeCategory = true
        placeholder.textColor = Palette.placeholderInk
        placeholder.isAccessibilityElement = false
        // A read-only reason is longer than "Message": in a narrow column it shrinks a little,
        // then ends with an ellipsis, never runs past the field.
        placeholder.adjustsFontSizeToFitWidth = true
        placeholder.minimumScaleFactor = 0.75

        var configuration = UIButton.Configuration.filled()
        configuration.image = UIImage(systemName: "arrow.up")
        configuration.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(pointSize: 15, weight: .bold)
        configuration.baseBackgroundColor = Palette.ink
        configuration.baseForegroundColor = MessagesDesign.ownText
        configuration.cornerStyle = .capsule
        configuration.contentInsets = .zero
        sendButton.configuration = configuration
        sendButton.accessibilityLabel = MessagesWording.send
        sendButton.accessibilityIdentifier = "chat.composer.send"
        sendButton.addAction(UIAction { [weak self] _ in self?.send() }, for: .primaryActionTriggered)

        countdown.font = UIFontMetrics(forTextStyle: .caption2).scaledFont(for: .monospacedDigitSystemFont(ofSize: 11, weight: .semibold))
        countdown.adjustsFontForContentSizeCategory = true
        countdown.textColor = Palette.inkSecondary
        countdown.textAlignment = .center
        countdown.numberOfLines = 2
        countdown.alpha = 0
        countdown.accessibilityIdentifier = "chat.composer.countdown"

        stack.axis = .vertical
        stack.spacing = Spacing.s
        contextRow.isHidden = true
        cardRow.isHidden = true
        contextRow.onClose = { [weak self] in self?.onCancelContext() }
        cardRow.onClose = { [weak self] in self?.dropCard() }
        for view in [contextRow, cardRow, field] { stack.addArrangedSubview(view) }
        notificationsLine.isHidden = true
        stack.insertArrangedSubview(notificationsLine, at: 0)
        for view in [textView, placeholder, sendButton, countdown] {
            view.translatesAutoresizingMaskIntoConstraints = false
            field.addSubview(view)
        }
        for view in [hairline, stack] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        textHeight = textView.heightAnchor.constraint(equalToConstant: 38)
        NSLayoutConstraint.activate([
            hairline.topAnchor.constraint(equalTo: topAnchor),
            hairline.leadingAnchor.constraint(equalTo: leadingAnchor),
            hairline.trailingAnchor.constraint(equalTo: trailingAnchor),
            hairline.heightAnchor.constraint(equalToConstant: 0.5),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: Spacing.s),
            stack.leadingAnchor.constraint(equalTo: safeAreaLayoutGuide.leadingAnchor, constant: Spacing.m),
            stack.trailingAnchor.constraint(equalTo: safeAreaLayoutGuide.trailingAnchor, constant: -Spacing.m),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -Spacing.s),
            textView.topAnchor.constraint(equalTo: field.topAnchor),
            textView.bottomAnchor.constraint(equalTo: field.bottomAnchor),
            textView.leadingAnchor.constraint(equalTo: field.leadingAnchor, constant: Spacing.xs),
            textView.trailingAnchor.constraint(equalTo: sendButton.leadingAnchor, constant: -Spacing.xs),
            textHeight,
            placeholder.leadingAnchor.constraint(equalTo: textView.leadingAnchor, constant: 15),
            placeholder.topAnchor.constraint(equalTo: textView.topAnchor, constant: 9),
            placeholder.trailingAnchor.constraint(lessThanOrEqualTo: field.trailingAnchor, constant: -Spacing.m),
            sendButton.trailingAnchor.constraint(equalTo: field.trailingAnchor, constant: -5),
            sendButton.bottomAnchor.constraint(equalTo: field.bottomAnchor, constant: -5),
            sendButton.widthAnchor.constraint(equalToConstant: 30),
            sendButton.heightAnchor.constraint(equalToConstant: 30),
            // Over Send, in the room the field has once its text runs to several lines.
            countdown.centerXAnchor.constraint(equalTo: sendButton.centerXAnchor),
            countdown.bottomAnchor.constraint(equalTo: sendButton.topAnchor, constant: -Spacing.xs),
            countdown.widthAnchor.constraint(greaterThanOrEqualToConstant: 30),
        ])
        refresh(animated: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    // MARK: Text

    var text: String {
        get { textView.text ?? "" }
        set {
            // A read-only field takes no text: a saved draft can't hide the reason (review N11).
            textView.text = isReadOnly ? "" : newValue
            textChanged(byHand: false)
        }
    }

    private var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    /// Characters left of what one message holds (the protocol counts Unicode scalars).
    private var remaining: Int { MessagesTextLimit.scalars - trimmed.unicodeScalars.count }
    /// Nothing can be sent here (review N11): a draft or a card that arrives later never turns Send on.
    private(set) var isReadOnly = false
    private var canSend: Bool { !isReadOnly && (!trimmed.isEmpty || (card != nil && !isEditingMessage)) && remaining >= 0 }

    func textViewDidChange(_ textView: UITextView) {
        textChanged(byHand: true)
    }

    private func textChanged(byHand: Bool) {
        fitText()
        refresh(animated: byHand)
        if byHand { onTextChange(text) }
        watchForLink()
    }

    /// The field takes the height of its text, up to the line limit; past it, it scrolls.
    private func fitText() {
        let font = textView.font ?? .preferredFont(forTextStyle: .body)
        let limit = ceil(font.lineHeight * CGFloat(FixedChoices.messagesComposerMaxLines)) + 18
        let width = textView.bounds.width > 0 ? textView.bounds.width : bounds.width - 80
        let fitted = ceil(textView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height)
        let height = min(max(fitted, ceil(font.lineHeight) + 18), limit)
        textView.isScrollEnabled = fitted > limit
        guard textHeight.constant != height else { return }
        textHeight.constant = height
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        fitText()
        if waitingLine != nil, textView.isEditable { showWaitingLine() }
    }

    /// The waiting line as it fits the field: whole when it does (at the placeholder's smallest
    /// scale), else the short form, so it never ends in an ellipsis. VoiceOver reads it whole.
    private func showWaitingLine() {
        guard let line = waitingLine else { return }
        let room = field.bounds.width - 15 - Spacing.m
        let width = (line as NSString).size(withAttributes: [.font: placeholder.font as Any]).width * placeholder.minimumScaleFactor
        let shown = room <= 0 || width <= room ? line : MessagesWording.acceptToSend
        if placeholder.text != shown { placeholder.text = shown }
        textView.accessibilityLabel = line
    }

    private func refresh(animated: Bool) {
        placeholder.isHidden = !text.isEmpty
        let left = remaining
        // Past the limit Send stays in place, dimmed: the count above it says why.
        let over = left < 0
        let shows = canSend || over
        sendButton.isEnabled = canSend
        let counts = left <= FixedChoices.messagesComposerCountdownFrom
        if counts {
            // The number and what it means, stacked in Send's own column (words beside it would
            // cover the text).
            countdown.text = over ? String(localized: "\((-left).formatted())\nover") : String(localized: "\(left.formatted())\nleft")
            countdown.textColor = over ? MessagesDesign.failed : Palette.inkSecondary
            countdown.accessibilityLabel = over
                ? String(localized: "\(-left) characters over the limit") : String(localized: "\(left) characters left")
        }
        countdown.isAccessibilityElement = counts
        let changes = {
            self.sendButton.alpha = shows ? (over ? 0.35 : 1) : 0
            self.sendButton.transform = shows ? .identity : CGAffineTransform(scaleX: 0.6, y: 0.6)
            self.countdown.alpha = counts ? 1 : 0
        }
        if animated, window != nil { Motion.animate(Motion.quick, changes: changes) } else { changes() }
    }

    /// Send's target is at least `Metrics.tapTarget` square around its 30 pt circle. The field
    /// would clip it (a touch outside a view never reaches its subviews), so the composer takes
    /// the touch for it: the extra room is the field's rim and the composer's own margin, never
    /// the text.
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        if sendButton.isEnabled, sendButton.alpha > 0.5, !sendButton.isHidden {
            let center = sendButton.convert(CGPoint(x: sendButton.bounds.midX, y: sendButton.bounds.midY), to: self)
            let half = max(Metrics.tapTarget, sendButton.bounds.width) / 2
            let target = CGRect(x: center.x - half, y: center.y - half, width: half * 2, height: half * 2)
            if target.contains(point) { return sendButton }
        }
        return super.hitTest(point, with: event)
    }

    /// Nothing can be sent here: the field says why and takes no text.
    /// What sending waits for, said in the empty field ("Waiting for you to accept Ana's new
    /// key"): typing and sending still work, and what is sent goes after Accept.
    func setWaiting(_ line: String?) {
        guard waitingLine != line else { return }
        waitingLine = line
        guard textView.isEditable else { return }
        placeholder.text = line ?? MessagesWording.messagePlaceholder
        textView.accessibilityLabel = placeholder.text
        // The reason is read: secondary text's contrast, as a read-only reason's.
        placeholder.textColor = line == nil ? Palette.placeholderInk : Palette.inkSecondary
        if line != nil { showWaitingLine() }
    }

    func setReadOnly(_ readOnly: Bool, reason: ChatReadOnlyReason? = nil) {
        let line = readOnly ? MessagesWording.readOnly(reason) : waitingLine ?? MessagesWording.messagePlaceholder
        guard textView.isEditable == readOnly || placeholder.text != line else { return }
        isReadOnly = readOnly
        textView.isEditable = !readOnly
        textView.isSelectable = !readOnly
        if readOnly { textView.resignFirstResponder() }
        placeholder.text = line
        textView.accessibilityLabel = placeholder.text
        // A draft and a link's card go with the field: the reason shows, and Send stays off.
        if readOnly { reset() }
        // The reason is read, not typed over: it keeps the secondary text's contrast, and the
        // field says "nothing to type here" by its empty, unfocusable state.
        placeholder.textColor = readOnly || waitingLine != nil ? Palette.inkSecondary : Palette.placeholderInk
        if !readOnly { showWaitingLine() }
    }

    /// A hairline above the composer while messages are under it.
    func setSeparated(_ separated: Bool) {
        hairline.alpha = separated ? 1 : 0
    }

    private func send() {
        guard canSend, !isReadOnly else { return }
        onSend(trimmed, isEditingMessage ? nil : card)
    }

    /// After a send: an empty field, nothing above it.
    func reset() {
        cardTask?.cancel()
        settleTask?.cancel()
        card = nil
        cardURL = nil
        dismissed = []
        cardRow.isHidden = true
        text = ""
    }

    // MARK: Reply and edit

    func showReply(to author: String, text: String) {
        isEditingMessage = false
        contextRow.show(symbol: "arrowshape.turn.up.left.fill", title: author, detail: text)
        setContext(shown: true)
    }

    func showEditing(_ original: String) {
        isEditingMessage = true
        contextRow.show(symbol: "pencil", title: MessagesWording.editing, detail: original)
        sendButton.configuration?.image = UIImage(systemName: "checkmark")
        setContext(shown: true)
        cardRow.isHidden = true
    }

    func clearContext() {
        isEditingMessage = false
        sendButton.configuration?.image = UIImage(systemName: "arrow.up")
        setContext(shown: false)
    }

    private func setContext(shown: Bool) {
        guard contextRow.isHidden == shown else { return refresh(animated: false) }
        Motion.animate(Motion.reflow, crossfading: self) {
            self.contextRow.isHidden = !shown
            self.superview?.layoutIfNeeded()
        }
        refresh(animated: false)
    }

    // MARK: Notifications

    /// The notifications' second chance: one line over the field until Turn On or × (each
    /// hides it). `name` is the other person's in a one-to-one conversation, nil in a group.
    func showNotificationsLine(name: String?, onTurnOn: @escaping () -> Void, onClose: @escaping () -> Void) {
        notificationsLine.show(name: name)
        notificationsLine.onTurnOn = { [weak self] in
            self?.hideNotificationsLine()
            onTurnOn()
        }
        notificationsLine.onClose = { [weak self] in
            self?.hideNotificationsLine()
            onClose()
        }
        setNotificationsLine(shown: true)
    }

    func hideNotificationsLine() {
        setNotificationsLine(shown: false)
    }

    private func setNotificationsLine(shown: Bool) {
        guard notificationsLine.isHidden == shown else { return }
        Motion.animate(Motion.reflow, crossfading: self) {
            self.notificationsLine.isHidden = !shown
            self.superview?.layoutIfNeeded()
        }
        if shown { UIAccessibility.post(notification: .layoutChanged, argument: notificationsLine) }
    }

    // MARK: The link's card

    /// The first link in the text gets a card once it has sat unchanged for a moment.
    private func watchForLink() {
        settleTask?.cancel()
        guard !isEditingMessage, cardProvider != nil else { return }
        let url = ChatMeasurer.links(in: text).first?.url
        guard url != cardURL else { return }
        // The link changed or went: the old card goes now, so a quick Send never carries it.
        if cardURL != nil { clearCard() }
        guard let url, !dismissed.contains(url) else { return }
        settleTask = Task { [weak self] in
            try? await Task.sleep(for: FixedChoices.messagesLinkSettle)
            guard !Task.isCancelled, let self else { return }
            self.buildCard(for: url)
        }
    }

    private func buildCard(for url: URL) {
        guard let cardProvider else { return }
        cardTask?.cancel()
        cardURL = url
        card = nil
        let interval = Signposts.signposter.beginInterval(Signposts.messagesComposerCard)
        var ended = false
        let end = {
            guard !ended else { return }
            ended = true
            Signposts.signposter.endInterval(Signposts.messagesComposerCard, interval)
        }
        cardTask = Task { [weak self] in
            let built = await cardProvider(url) { [weak self] card in
                end()
                guard let self, self.cardURL == url else { return }
                self.card = card
                self.showCard(card)
            }
            end()
            guard !Task.isCancelled, let self, self.cardURL == url else { return }
            guard let built else { return self.clearCard() }
            self.card = built
            self.showCard(built)
        }
    }

    private func showCard(_ card: PostCard) {
        cardRow.show(card)
        if cardRow.isHidden {
            Motion.animate(Motion.reflow, crossfading: self) {
                self.cardRow.isHidden = false
                self.superview?.layoutIfNeeded()
            }
        }
        refresh(animated: true)
    }

    private func clearCard() {
        cardTask?.cancel()
        card = nil
        cardURL = nil
        guard !cardRow.isHidden else { return }
        Motion.animate(Motion.reflow, crossfading: self) {
            self.cardRow.isHidden = true
            self.superview?.layoutIfNeeded()
        }
        refresh(animated: true)
    }

    /// The × on the card: the link goes as plain text.
    private func dropCard() {
        if let cardURL { dismissed.insert(cardURL) }
        clearCard()
    }
}

/// The composer's text view: Return on a hardware keyboard sends (the Mac's and iPad Messages'
/// rule), Shift-Return or Option-Return makes a new line, and the on-screen keyboard's Return makes
/// a new line. Key commands, which only hardware keyboards send, ahead of the text system; text
/// still being composed (marked text, as in Japanese input) keeps Return to confirm it.
final class ComposerTextView: UITextView {
    var onHardwareReturn: () -> Void = {}

    override var keyCommands: [UIKeyCommand]? {
        let send = UIKeyCommand(input: "\r", modifierFlags: [], action: #selector(returnSends))
        let shift = UIKeyCommand(input: "\r", modifierFlags: .shift, action: #selector(returnMakesNewLine))
        let option = UIKeyCommand(input: "\r", modifierFlags: .alternate, action: #selector(returnMakesNewLine))
        for command in [send, shift, option] { command.wantsPriorityOverSystemBehavior = true }
        return (super.keyCommands ?? []) + [send, shift, option]
    }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(returnSends) || action == #selector(returnMakesNewLine) {
            // Composing: the text system's own Return confirms the text.
            return markedTextRange == nil && isEditable
        }
        return super.canPerformAction(action, withSender: sender)
    }

    @objc private func returnSends() { onHardwareReturn() }

    @objc private func returnMakesNewLine() { insertText("\n") }
}

/// What the next message answers or edits: a symbol, who or what, one line of it, and ×.
private final class ComposerContextRow: UIView {
    var onClose: () -> Void = {}
    private let symbol = UIImageView()
    private let title = UILabel()
    private let detail = UILabel()
    private let close = UIButton(type: .system)

    override init(frame: CGRect) {
        super.init(frame: frame)
        symbol.tintColor = Palette.accentOnPaper
        symbol.contentMode = .center
        symbol.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .footnote, scale: .medium)
        symbol.setContentHuggingPriority(.required, for: .horizontal)
        title.font = MessagesDesign.font(.footnote, weight: .semibold)
        title.adjustsFontForContentSizeCategory = true
        title.textColor = Palette.accentOnPaper
        detail.font = .preferredFont(forTextStyle: .footnote)
        detail.adjustsFontForContentSizeCategory = true
        detail.textColor = Palette.inkSecondary
        let text = UIStackView(arrangedSubviews: [title, detail])
        text.axis = .vertical
        text.spacing = 1
        var configuration = UIButton.Configuration.plain()
        configuration.image = UIImage(systemName: "xmark.circle.fill")
        configuration.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(textStyle: .body)
        configuration.baseForegroundColor = Palette.inkSecondary
        configuration.contentInsets = .zero
        close.configuration = configuration
        close.accessibilityLabel = MessagesWording.cancel
        close.accessibilityIdentifier = "chat.composer.context.close"
        close.addAction(UIAction { [weak self] _ in self?.onClose() }, for: .primaryActionTriggered)
        let row = UIStackView(arrangedSubviews: [symbol, text, close])
        row.spacing = Spacing.s
        row.alignment = .center
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: topAnchor),
            row.bottomAnchor.constraint(equalTo: bottomAnchor),
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Spacing.s),
            row.trailingAnchor.constraint(equalTo: trailingAnchor),
            close.widthAnchor.constraint(equalToConstant: Metrics.tapTarget),
            close.heightAnchor.constraint(greaterThanOrEqualToConstant: 36),
        ])
        accessibilityIdentifier = "chat.composer.context"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(symbol name: String, title: String, detail: String) {
        symbol.image = UIImage(systemName: name)
        self.title.text = title
        self.detail.text = detail
    }
}

/// The card the message will carry, small: the picture's place, the author, a line of caption,
/// and × to send the link as plain text. One line at accessibility sizes.
final class ComposerCardRow: UIView {
    var onClose: () -> Void = {}
    private let picture = UIImageView()
    private let mark = UIImageView()
    private let author = UILabel()
    private let caption = UILabel()
    private let close = UIButton(type: .system)
    private var shownData: Data?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = Palette.paperCard
        layer.cornerRadius = 14
        layer.cornerCurve = .continuous
        layer.borderWidth = 0.5
        layer.borderColor = Palette.paperHairline.cgColor
        registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitAccessibilityContrast.self]) { (view: ComposerCardRow, _) in
            view.layer.borderColor = Palette.paperHairline.resolvedColor(with: view.traitCollection).cgColor
        }
        picture.contentMode = .scaleAspectFill
        picture.clipsToBounds = true
        picture.layer.cornerRadius = Radius.medium
        picture.layer.cornerCurve = .continuous
        picture.backgroundColor = Palette.iconLetterFill
        mark.tintColor = Palette.inkSecondary
        mark.contentMode = .center
        mark.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .footnote, scale: .medium)
        mark.setContentHuggingPriority(.required, for: .horizontal)
        author.font = MessagesDesign.font(.footnote, weight: .semibold)
        author.adjustsFontForContentSizeCategory = true
        author.textColor = Palette.ink
        caption.font = .preferredFont(forTextStyle: .footnote)
        caption.adjustsFontForContentSizeCategory = true
        caption.textColor = Palette.inkSecondary
        let head = UIStackView(arrangedSubviews: [mark, author])
        head.spacing = Spacing.xs
        head.alignment = .center
        let text = UIStackView(arrangedSubviews: [head, caption])
        text.axis = .vertical
        text.spacing = 2
        text.alignment = .leading
        var configuration = UIButton.Configuration.plain()
        configuration.image = UIImage(systemName: "xmark.circle.fill")
        configuration.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(textStyle: .body)
        configuration.baseForegroundColor = Palette.inkSecondary
        configuration.contentInsets = .zero
        close.configuration = configuration
        close.accessibilityLabel = String(localized: "Remove Preview")
        close.accessibilityIdentifier = "chat.composer.card.close"
        close.addAction(UIAction { [weak self] _ in self?.onClose() }, for: .primaryActionTriggered)
        let row = UIStackView(arrangedSubviews: [picture, text, close])
        row.spacing = Spacing.s
        row.alignment = .center
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: topAnchor, constant: Spacing.s),
            row.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -Spacing.s),
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Spacing.s),
            row.trailingAnchor.constraint(equalTo: trailingAnchor),
            picture.widthAnchor.constraint(equalToConstant: 40),
            picture.heightAnchor.constraint(equalToConstant: 40),
            close.widthAnchor.constraint(equalToConstant: Metrics.tapTarget),
            close.heightAnchor.constraint(greaterThanOrEqualToConstant: 36),
        ])
        accessibilityIdentifier = "chat.composer.card"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(_ card: PostCard) {
        mark.image = UIImage(systemName: MessageCardView.symbol(for: card.platform))
        author.text = ChatCardLayout.authorText(card)
        caption.text = ChatCardLayout.captionText(card) ?? ChatCardLayout.addressText(card.url)
        caption.isHidden = traitCollection.preferredContentSizeCategory.isAccessibilityCategory
        picture.isHidden = card.imageAspect == nil && card.imageData == nil
        guard card.imageData != shownData else { return }
        shownData = card.imageData
        guard let data = card.imageData else {
            picture.image = nil
            return
        }
        Task { [weak self] in
            let image = await Task.detached { ChatPictures.decodeSmall(data, maxPixels: 160) }.value
            guard let self, self.shownData == data, let image else { return }
            UIView.transition(with: self.picture, duration: Motion.crossfadeDuration, options: .transitionCrossDissolve) {
                self.picture.image = image
            }
        }
    }
}

/// Send: a 30 pt circle drawn, with a `Metrics.tapTarget` square to press (the composer's
/// `hitTest` routes touches around it here). A touch the composer hands it counts as inside, so
/// the press tracks and the action fires.
final class ChatSendButton: UIButton {
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        let grow = max(0, (Metrics.tapTarget - min(bounds.width, bounds.height)) / 2)
        return bounds.insetBy(dx: -grow, dy: -grow).contains(point)
    }
}
#endif
