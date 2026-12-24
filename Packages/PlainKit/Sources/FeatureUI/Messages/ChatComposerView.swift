#if os(iOS)
import BrowserCore
import DesignSystem
import PerfSignposts
import UIKit
import UniformTypeIdentifiers
import os

/// The composer: a field that grows with its text up to `FixedChoices.messagesComposerMaxLines`,
/// Send, and above the field what the next message carries: the message it answers, the message
/// being edited, or the card of a link in the text (its text first, its picture after).
final class ChatComposerView: UIView, UITextViewDelegate {
    /// Send was tapped with something to send: the text (trimmed) with its picked names, and the
    /// link's card when one is ready.
    var onSend: (ComposerMessage, PostCard?) -> Void = { _, _ in }
    /// A message with a countdown of so many seconds (chat-timer-plan §4.1): the hold on Send, or
    /// Send with the + menu's countdown in the tray. Nil where countdowns are not offered.
    var onSendCountdown: ((ComposerMessage, PostCard?, Int) -> Void)?
    /// Whether a countdown may be put on the next message now, and if not, why: set by the
    /// conversation. `.unavailable` (a request, a read-only chat): neither way in shows. Someone
    /// else's running: both stay, dimmed, saying whose and the time left (owner, 2026-12-15).
    var countdownStart: CountdownStart = .unavailable {
        didSet { if oldValue != countdownStart { refreshCountdownWays() } }
    }
    /// The countdown picked under + (a chip above the field), until Send or its ×.
    private(set) var pendingCountdown: Int?
    private let countdownChip = ComposerCountdownChip()
    /// Send was tapped with photos, videos or files in the tray: the text goes as their caption.
    var onSendAttachments: (ComposerMessage, [ChatAttachmentDraft]) -> Void = { _, _ in }
    /// The + menu picked where to add from.
    var onAttach: (ComposerAttachSource) -> Void = { _ in }
    /// Photos or videos were pasted into the field ("paste") or dropped on the composer ("drop"):
    /// they join the tray as picked ones do. Nil where the composer takes words only.
    var onMedia: (([NSItemProvider], String) -> Void)?
    /// An item left the tray (its ×): its copy can go.
    var onRemoveAttachment: (ChatAttachmentDraft) -> Void = { _ in }
    /// The text changed by hand (for the draft).
    var onTextChange: (String) -> Void = { _ in }
    /// The reply or the edit above the field was dismissed.
    var onCancelContext: () -> Void = {}
    /// Builds the card for a link in the text.
    var cardProvider: ((URL, @escaping @MainActor (PostCard) -> Void) async -> PostCard?)?

    /// Send's circle diameter; the field's geometry is derived from it and `sendInset`.
    static let sendDiameter: CGFloat = 30
    /// Equal inset between Send and the field's top, bottom and trailing edges.
    static let sendInset: CGFloat = 5
    /// Field corner radius, concentric with Send (inner radius = outer radius − inset).
    static let fieldRadius: CGFloat = sendDiameter / 2 + sendInset
    /// One-line field height, concentric with Send so top, bottom and trailing insets match.
    static let fieldMinHeight: CGFloat = sendDiameter + 2 * sendInset
    /// The smallest top and bottom text inset; with `fieldMinHeight` it keeps one default-size line visually centred.
    static let textVerticalInset: CGFloat = 9.5

    /// Return on the on-screen keyboard makes a new line, as in Messages; Return on a hardware
    /// keyboard sends, and Shift-Return makes the new line (`ComposerTextView`).
    let textView = ComposerTextView()
    let placeholder = UILabel()
    /// `setWaiting`'s line, kept for when the field is writable.
    private var waitingLine: String?
    let field = UIView()
    let sendButton = ChatSendButton(type: .system)
    /// + beside the field: Photos, Camera, Files (`ComposerAttachSource`).
    let attachButton = ChatSendButton(type: .system)
    private let inputRow = UIStackView()
    let attachSlot = UIView()
    private let tray = ComposerAttachmentTray()
    /// The tray's picture of a picked item, for its bubble's first frame.
    func trayPicture(of draft: UUID) -> UIImage? { tray.picture(of: draft) }
    /// A picked photo or video was tapped: it opens as a sent one does.
    var onOpenPicked: (UUID) -> Void = { _ in }
    func trayTile(of draft: UUID) -> ChatMediaTile? { tray.tile(of: draft) }
    func hideInTray(_ draft: UUID?) { tray.hide(draft) }
    /// The room from the header's foot to the composer's: it decides how large the tray is.
    func setRoom(_ room: CGFloat) {
        let line = UIFont.preferredFont(forTextStyle: .body, compatibleWith: traitCollection).lineHeight
        tray.setTileHeight(ComposerTraySize.height(room: room, line: line))
    }
    /// What the next message carries besides its text, in the order picked.
    private(set) var attachments: [ChatAttachmentDraft] = [] {
        didSet {
            guard oldValue.isEmpty != attachments.isEmpty else { return }
            refreshCountdownWays()
            // A countdown never rides on photos or files (chat-timer-plan §4.1).
            if !attachments.isEmpty, pendingCountdown != nil { setPendingCountdown(nil) }
        }
    }
    /// Characters left, once few are (`messagesComposerCountdownFrom`); below zero Send is off.
    private let countdown = UILabel()
    private let stack = UIStackView()
    private let contextRow = ComposerContextRow()
    private let cardRow = ComposerCardRow()
    /// The notifications' second chance, over everything else (`showNotificationsLine`).
    private let notificationsLine = ComposerNotificationsLine()
    private let hairline = UIView()
    private var textHeight: NSLayoutConstraint!
    private var placeholderTop: NSLayoutConstraint!

    private(set) var isEditingMessage = false {
        didSet { if oldValue != isEditingMessage { refreshCountdownWays() } }
    }

    // MARK: Group mentions (docs/research/group-mentions-design.md §3.2, §3.3)

    /// The suggestions above the field.
    let mentionList = ComposerMentionList()
    /// The names in the field, the suggestions and their keys (`MentionFieldController`, shared
    /// with Site Comments' field).
    private(set) lazy var mentionField: MentionFieldController = makeMentionField()
    /// The people `@` offers, in the order to offer them (current members but the user and
    /// anyone blocked); empty in a DM, where `@` stays a character.
    var mentionPeople: [ChatPerson] {
        get { mentionField.people }
        set { mentionField.people = newValue }
    }
    /// Whether `mentionPeople` is the conversation's answer (its members are loaded), not the
    /// empty list of a group whose members have not come yet.
    var mentionPeopleKnown: Bool {
        get { mentionField.peopleKnown }
        set { mentionField.peopleKnown = newValue }
    }
    /// The conversation's height between its header and the keyboard: the suggestions take a
    /// share of it at most.
    var mentionRoom: () -> CGFloat {
        get { mentionField.room }
        set { mentionField.room = newValue }
    }
    /// Bumped by every change of the text or its names: a send waiting for a card compares it.
    var revision: Int {
        get { mentionField.revision }
        set { mentionField.revision = newValue }
    }
    private var card: PostCard?
    private var cardURL: URL?
    /// Links whose card the user dismissed: not offered again for this message.
    private var dismissed: Set<URL> = []
    private var cardTask: Task<Void, Never>?
    /// The card of `cardURL` is still being read.
    private var cardBuilding = false
    /// Send was tapped while the card was being read: the wait for it, at most
    /// `FixedChoices.messagesCardSendWait`.
    private(set) var sendWait: Task<Void, Never>?
    private var settleTask: Task<Void, Never>?

    override init(frame: CGRect) {
        super.init(frame: frame)
        Paper.apply(to: self)
        hairline.backgroundColor = Palette.paperHairline
        hairline.alpha = 0

        field.backgroundColor = Palette.paperCard
        field.layer.cornerRadius = Self.fieldRadius
        field.layer.cornerCurve = .circular
        field.layer.borderWidth = 0.5
        field.layer.borderColor = Palette.paperHairline.cgColor
        registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitAccessibilityContrast.self]) { (view: ChatComposerView, _) in
            view.field.layer.borderColor = Palette.paperHairline.resolvedColor(with: view.traitCollection).cgColor
        }
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (view: ChatComposerView, _) in
            view.reconcileMentions(restyle: true)
            view.setNeedsLayout()
        }

        textView.backgroundColor = .clear
        textView.font = .preferredFont(forTextStyle: .body)
        textView.adjustsFontForContentSizeCategory = true
        textView.textColor = Palette.ink
        textView.tintColor = Palette.accentOnPaper
        textView.textContainerInset = UIEdgeInsets(top: Self.textVerticalInset, left: 10, bottom: Self.textVerticalInset, right: 4)
        textView.isScrollEnabled = false
        textView.delegate = self
        textView.onHardwareReturn = { [weak self] in
            guard let self else { return }
            // With the suggestions up, Return picks the highlighted person (design §3.2).
            if !self.mentionList.isHidden, let person = self.mentionList.highlightedPerson { return self.pickMention(person, how: "key") }
            self.send()
        }
        textView.onMentionKey = { [weak self] key in self?.mentionKey(key) ?? false }
        textView.hasMentionList = { [weak self] in self.map { !$0.mentionList.isHidden } ?? false }
        textView.takesMedia = { [weak self] in self?.takesMedia ?? false }
        textView.editRevision = { [weak self] in self?.revision ?? 0 }
        textView.plainTypingAttributes = { [weak self] in self?.mentionBaseAttributes ?? [:] }
        textView.onMedia = { [weak self] providers in
            // A photo pasted while the suggestions show: the person moved on from that `@`.
            self?.dismissMentionSuggestions()
            self?.onMedia?(providers, "paste")
        }
        addInteraction(UIDropInteraction(delegate: self))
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
        configuration.image = UIImage(glyph: .send)
        configuration.preferredSymbolConfigurationForImage = GlyphSize.plate(diameter: Double(Self.sendDiameter)).configuration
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

        var plus = UIButton.Configuration.plain()
        plus.image = UIImage(systemName: "plus")
        plus.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(textStyle: .body, scale: .medium)
        plus.baseForegroundColor = Palette.inkSecondary
        plus.background.backgroundColor = Palette.paperCard
        plus.background.strokeColor = Palette.paperHairline
        plus.background.strokeWidth = 0.5
        plus.cornerStyle = .capsule
        plus.contentInsets = .zero
        attachButton.configuration = plus
        attachButton.accessibilityLabel = MessagesWording.attach
        attachButton.accessibilityIdentifier = "chat.composer.attach"
        attachButton.showsMenuAsPrimaryAction = true
        attachButton.menu = attachMenu()
        inputRow.axis = .horizontal
        inputRow.alignment = .bottom
        inputRow.spacing = Spacing.s
        // Centered on the field's first line, wherever the field grows to.
        inputRow.isLayoutMarginsRelativeArrangement = false
        attachButton.translatesAutoresizingMaskIntoConstraints = false
        // In a slot of the field's one-line height, so the + sits on the first line's center.
        attachSlot.addSubview(attachButton)
        inputRow.addArrangedSubview(attachSlot)
        inputRow.addArrangedSubview(field)
        tray.isHidden = true
        tray.onRemove = { [weak self] draft in self?.removeAttachment(draft.id) }
        tray.onOpen = { [weak self] draft in self?.onOpenPicked(draft) }

        stack.axis = .vertical
        stack.spacing = Spacing.s
        contextRow.isHidden = true
        cardRow.isHidden = true
        contextRow.onClose = { [weak self] in self?.onCancelContext() }
        cardRow.onClose = { [weak self] in self?.dropCard() }
        countdownChip.isHidden = true
        countdownChip.onClose = { [weak self] in self?.setPendingCountdown(nil) }
        mentionList.isHidden = true
        mentionList.alpha = 0
        mentionList.onPick = { [weak self] person in self?.pickMention(person, how: "tap") }
        for view in [contextRow, cardRow, countdownChip, tray, mentionList, inputRow] { stack.addArrangedSubview(view) }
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
        textHeight = textView.heightAnchor.constraint(equalToConstant: Self.fieldMinHeight)
        placeholderTop = placeholder.topAnchor.constraint(equalTo: textView.topAnchor, constant: Self.textVerticalInset)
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
            placeholderTop,
            placeholder.trailingAnchor.constraint(lessThanOrEqualTo: field.trailingAnchor, constant: -Spacing.m),
            sendButton.trailingAnchor.constraint(equalTo: field.trailingAnchor, constant: -Self.sendInset),
            sendButton.bottomAnchor.constraint(equalTo: field.bottomAnchor, constant: -Self.sendInset),
            sendButton.widthAnchor.constraint(equalToConstant: Self.sendDiameter),
            sendButton.heightAnchor.constraint(equalToConstant: Self.sendDiameter),
            attachButton.widthAnchor.constraint(equalToConstant: 34),
            attachButton.heightAnchor.constraint(equalToConstant: 34),
            attachSlot.widthAnchor.constraint(equalToConstant: 34),
            attachSlot.heightAnchor.constraint(equalToConstant: Self.fieldMinHeight),
            attachButton.centerXAnchor.constraint(equalTo: attachSlot.centerXAnchor),
            attachButton.centerYAnchor.constraint(equalTo: attachSlot.centerYAnchor),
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
            mentionField.forgetTokens()
            textView.text = isReadOnly ? "" : newValue
            textView.typingAttributes = mentionBaseAttributes
            textChanged(byHand: false)
        }
    }

    private var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    /// Characters left of what one message holds (the protocol counts Unicode scalars).
    /// Room left: a countdown's line for old builds takes its share (§14 T25).
    private var remaining: Int {
        let line = pendingCountdown.map { "\n⏱ \(CountdownWording.duration($0))".unicodeScalars.count } ?? 0
        return MessagesTextLimit.scalars - line - trimmed.unicodeScalars.count
    }
    /// Nothing can be sent here (review N11): a draft or a card that arrives later never turns Send on.
    private(set) var isReadOnly = false
    private var canSend: Bool {
        !isReadOnly
            && (!trimmed.isEmpty || (card != nil && !isEditingMessage) || (!attachments.isEmpty && !isEditingMessage) || (pendingCountdown != nil && !isEditingMessage))
            && remaining >= 0
    }

    func textViewDidChange(_ textView: UITextView) {
        mentionField.changeCount += 1
        textChanged(byHand: true)
    }

    func textChanged(byHand: Bool) {
        revision += 1
        endWaitingSend()
        reconcileMentions()
        fitText()
        refresh(animated: byHand)
        if byHand { onTextChange(text) }
        watchForLink()
        refreshMentionSuggestions()
    }

    func textView(_ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String) -> Bool {
        shouldChangeMentions(in: range, replacementText: text)
    }

    func textViewDidChangeSelection(_ textView: UITextView) {
        mentionSelectionChanged()
    }

    /// The field takes the height of its text, up to the line limit; past it, it scrolls.
    func fitText() {
        let font = textView.font ?? .preferredFont(forTextStyle: .body, compatibleWith: traitCollection)
        let width = textView.bounds.width > 0 ? textView.bounds.width : bounds.width - 80
        let rawHeight = textView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
        let currentTop = textView.textContainerInset.top
        let currentBottom = textView.textContainerInset.bottom
        let top = max(Self.textVerticalInset, floor((Self.fieldMinHeight - ceil(font.lineHeight)) / 2 - 0.5) + 0.5)
        let content = ceil(rawHeight - currentTop - currentBottom)
        let minBottom = content < 1.5 * font.lineHeight ? 0 : Self.textVerticalInset
        let bottom = max(minBottom, Self.fieldMinHeight - top - content)
        if currentTop != top || currentBottom != bottom {
            var insets = textView.textContainerInset
            insets.top = top
            insets.bottom = bottom
            textView.textContainerInset = insets
        }
        if placeholderTop.constant != top {
            placeholderTop.constant = top
        }
        let fitted = top + content + bottom
        let limit = ceil(font.lineHeight * CGFloat(FixedChoices.messagesComposerMaxLines)) + top + Self.textVerticalInset
        let height = min(max(fitted, Self.fieldMinHeight), limit)
        textView.isScrollEnabled = (top + content + Self.textVerticalInset) > limit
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

    func refresh(animated: Bool) {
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
            countdown.text = over ? String(localized: "\(-left)\nover") : String(localized: "\(left)\nleft")
            countdown.textColor = over ? MessagesDesign.failed : Palette.inkSecondary
            countdown.accessibilityLabel = over
                ? String(localized: "\(-left) characters over the limit") : String(localized: "\(left) characters left")
        }
        countdown.isAccessibilityElement = counts
        let changes = {
            self.sendButton.alpha = shows ? (over ? 0.35 : 1) : 0
            self.sendButton.transform = shows ? (self.showsTaken ? CGAffineTransform(scaleX: 0.8, y: 0.8) : .identity) : CGAffineTransform(scaleX: 0.6, y: 0.6)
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
        if !attachSlot.isHidden, attachButton.alpha > 0.5 {
            let center = attachButton.convert(CGPoint(x: attachButton.bounds.midX, y: attachButton.bounds.midY), to: self)
            let half = max(Metrics.tapTarget, attachButton.bounds.width) / 2
            if CGRect(x: center.x - half, y: center.y - half, width: half * 2, height: half * 2).contains(point) { return attachButton }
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
        placeholder.text = line ?? basePlaceholder
        textView.accessibilityLabel = placeholder.text
        // The reason is read: secondary text's contrast, as a read-only reason's.
        placeholder.textColor = line == nil ? Palette.placeholderInk : Palette.inkSecondary
        if line != nil { showWaitingLine() }
    }

    /// Plain Team's chat (design §2.1): "Ask about Plain…", and no + button: nothing but words
    /// goes there, and only through Send to Abe.
    private(set) var isHelpChat = false
    private var basePlaceholder: String { isHelpChat ? TeamWording.composerPlaceholder : MessagesWording.messagePlaceholder }

    func setHelpChat() {
        isHelpChat = true
        attachSlot.isHidden = true
        if !isReadOnly, waitingLine == nil {
            placeholder.text = basePlaceholder
            textView.accessibilityLabel = basePlaceholder
        }
    }

    func setReadOnly(_ readOnly: Bool, reason: ChatReadOnlyReason? = nil) {
        let line = readOnly ? MessagesWording.readOnly(reason) : waitingLine ?? basePlaceholder
        guard textView.isEditable == readOnly || placeholder.text != line else { return }
        isReadOnly = readOnly
        attachSlot.isHidden = readOnly || isEditingMessage || isHelpChat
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

    /// The text as typed (marked text confirmed first) and its names: one snapshot, taken at the
    /// tap (design §3.3, "Send is one snapshot").
    func messageSnapshot() -> ComposerMessage {
        if textView.markedTextRange != nil {
            textView.unmarkText()
            reconcileMentions()
        }
        return ComposerMessage(raw: text, mentions: mentions)
    }

    func send() {
        guard canSend, !isReadOnly, sendWait == nil, !sendsWhenRead else { return }
        // An item still on its way in: the tap counts, and the message goes as the last one is here.
        if !isEditingMessage, attachments.contains(where: \.isReading) {
            sendsWhenRead = true
            return
        }
        let message = messageSnapshot()
        hideMentionSuggestions()
        if !attachments.isEmpty, !isEditingMessage {
            // Photos go with the text as their caption; a link's card does not go with them.
            return onSendAttachments(message, attachments)
        }
        if isEditingMessage { return onSend(message, nil) }
        // A countdown picked under + (or held) goes with this message; its card waits like any
        // card's (code review 25).
        let countdownSeconds = onSendCountdown == nil ? nil : pendingCountdown
        if countdownSeconds != nil { setPendingCountdown(nil) }
        let go: (ComposerMessage, PostCard?) -> Void = { [weak self] message, card in
            guard let self else { return }
            if let countdownSeconds, let onSendCountdown = self.onSendCountdown {
                onSendCountdown(message, card, countdownSeconds)
            } else {
                self.onSend(message, card)
            }
        }
        // A link whose card is still being read: Send waits for it, but only
        // `FixedChoices.messagesCardSendWait`. The message then goes with what is ready (the
        // whole card, its text without the picture, or the link as text) and is never changed
        // after (docs/research/post-previews.md).
        if cardProvider != nil, let url = ChatMeasurer.links(in: text).first?.url, url.scheme?.lowercased() == "https",
           !dismissed.contains(url) {
            if cardURL != url {
                settleTask?.cancel()
                buildCard(for: url)
            }
            if cardBuilding, let building = cardTask {
                let revision = self.revision
                sendWait = Task { [weak self] in
                    // Whichever comes first, the card or the wait's end. Not a task group: a
                    // group would wait for the build itself before returning.
                    await withCheckedContinuation { (first: CheckedContinuation<Void, Never>) in
                        let gate = SendGate(first)
                        Task { @MainActor in
                            await building.value
                            gate.open()
                        }
                        Task { @MainActor in
                            try? await Task.sleep(for: FixedChoices.messagesCardSendWait)
                            gate.open()
                        }
                    }
                    guard !Task.isCancelled, let self else { return }
                    self.sendWait = nil
                    // The draft changed while Send waited (more typing, a name picked or broken, an
                    // edit begun): that tap is over, and nothing goes until Send is tapped again.
                    guard self.revision == revision, !self.isEditingMessage, !self.isReadOnly else { return }
                    go(message, self.cardURL == url ? self.card : nil)
                }
                return
            }
        }
        go(message, card)
    }

    /// Send was tapped while an item was still being read. Whatever changes the message meanwhile
    /// (typing, another item, an edit) ends that tap, as with a link's card.
    private(set) var sendsWhenRead = false {
        didSet {
            guard sendsWhenRead != oldValue else { return }
            takenLook?.cancel()
            takenLook = nil
            guard sendsWhenRead else {
                // Over, by the send or by a change: Send is itself again in the same step.
                if showsTaken { showsTaken = false }
                return refresh(animated: true)
            }
            // Only for a wait long enough to notice: a photo on the phone is here before.
            takenLook = Task { [weak self] in
                try? await Task.sleep(for: FixedChoices.messagesReadingLookDelay)
                guard !Task.isCancelled, let self, self.sendsWhenRead else { return }
                self.showsTaken = true
                self.refresh(animated: true)
                UIAccessibility.post(notification: .announcement, argument: MessagesWording.waitingToSend)
            }
        }
    }
    /// Tests wait for it.
    private(set) var takenLook: Task<Void, Never>?
    /// Send held in, as under the finger, while its message waits for an item.
    private(set) var showsTaken = false {
        didSet { sendButton.accessibilityValue = showsTaken ? MessagesWording.waitingToSend : nil }
    }

    /// The message changed, or its chat is left: nothing goes later by itself. The items and the
    /// text stay. Who heard that it waits hears that it did not go.
    func endWaitingSend() {
        let told = showsTaken
        sendsWhenRead = false
        if told { UIAccessibility.post(notification: .announcement, argument: MessagesWording.notSent) }
    }

    /// What goes with the words changed: a Send that waits, for an item or for a link's card, is over.
    private func endSendsThatWait() {
        endWaitingSend()
        sendWait?.cancel()
        sendWait = nil
    }

    /// After a send: an empty field, nothing above it.
    func reset() {
        sendsWhenRead = false
        for draft in attachments where draft.isReading { onRemoveAttachment(draft) }
        textView.dropPendingWords()
        sendWait?.cancel()
        sendWait = nil
        cardBuilding = false
        cardTask?.cancel()
        settleTask?.cancel()
        card = nil
        cardURL = nil
        dismissed = []
        cardRow.isHidden = true
        attachments = []
        tray.show([])
        tray.isHidden = true
        pendingCountdown = nil
        countdownChip.isHidden = true
        text = ""
        hideMentionSuggestions()
    }

    // MARK: Countdowns (chat-timer-plan §4.1)

    /// Hold Send: the presets; a pick sends at once with that countdown. + › Countdown: the same
    /// presets; a pick sits above the field as a chip and Send shows even with nothing typed.
    /// Gestures are never the only way: + offers it too (docs/ui-reference.md). While someone
    /// else's countdown runs here both stay, dimmed, with one line of state: whose, and its time
    /// left at the moment the menu opens (owner, 2026-12-15: "simply greyed out").
    private func refreshCountdownWays() {
        let offered = countdownStart != .unavailable && onSendCountdown != nil && !isEditingMessage && !isReadOnly && attachments.isEmpty
        sendButton.menu = offered ? UIMenu(title: CountdownWording.countdown, image: UIImage(systemName: "timer"), children: [
            // Read as the menu opens, so the time left is the live one.
            UIDeferredMenuElement.uncached { [weak self] done in done(self?.holdSendElements(at: Date()) ?? []) },
        ]) : nil
        sendButton.showsMenuAsPrimaryAction = false
        attachButton.menu = attachMenu()
        if countdownStart != .allowed, pendingCountdown != nil { setPendingCountdown(nil) }
    }

    /// The reason Countdown is dimmed at `now`; nil when it may start.
    func countdownBlockedLine(at now: Date) -> String? {
        guard case .othersRunning(let until, let name) = countdownStart else { return nil }
        return CountdownWording.othersRunning(name: name, remaining: until.timeIntervalSince(now))
    }

    /// Hold Send's menu at `now`: the presets; dimmed under the reason's line while blocked.
    func holdSendElements(at now: Date) -> [UIMenuElement] {
        let pick: (Int) -> Void = { [weak self] seconds in
            // A menu left open while someone else's started sends nothing as a countdown.
            guard let self, self.countdownStart == .allowed, self.canSend || !self.trimmed.isEmpty else { return }
            Signposts.signposter.emitEvent(Signposts.messagesCountdownAttach, "hold \(seconds / 60)")
            self.pendingCountdown = seconds
            self.send()
        }
        guard let line = countdownBlockedLine(at: now) else { return presets(pick) }
        let dimmed = presets(pick)
        for action in dimmed { action.attributes = .disabled }
        return [UIMenu(title: line, options: .displayInline, children: dimmed)]
    }

    /// + › Countdown at `now`: the presets; one dimmed row with the reason as its second line
    /// while blocked.
    func plusCountdownElement(at now: Date) -> UIMenuElement {
        let image = UIImage(systemName: "timer")
        guard let line = countdownBlockedLine(at: now) else {
            return UIMenu(title: CountdownWording.countdown, image: image, children: presets { [weak self] seconds in
                guard let self, self.countdownStart == .allowed else { return }
                Signposts.signposter.emitEvent(Signposts.messagesCountdownAttach, "plus \(seconds / 60)")
                self.setPendingCountdown(seconds)
            })
        }
        let row = UIAction(title: CountdownWording.countdown, image: image, attributes: .disabled) { _ in }
        row.subtitle = line
        row.accessibilityIdentifier = "chat.attach.countdown"
        return row
    }

    private func presets(_ pick: @escaping (Int) -> Void) -> [UIAction] {
        FixedChoices.messagesCountdownPresets.map { seconds in
            let action = UIAction(title: CountdownWording.duration(seconds)) { _ in pick(seconds) }
            action.accessibilityIdentifier = "chat.countdown.preset.\(seconds)"
            return action
        }
    }

    func setPendingCountdown(_ seconds: Int?) {
        pendingCountdown = seconds
        if let seconds { countdownChip.show(CountdownWording.duration(seconds)) }
        // Appears and goes as a row above the field does (`Motion.reveal`; a crossfade under
        // Reduce Motion).
        Motion.animate(Motion.reveal, crossfading: self) {
            self.countdownChip.isHidden = seconds == nil
            self.countdownChip.alpha = seconds == nil ? 0 : 1
            self.layoutIfNeeded()
        }
        refresh(animated: true)
    }

    // MARK: Photos, videos and files

    /// The + menu: where to add from. Camera only where there is one (not on a simulator).
    private func attachMenu() -> UIMenu {
        var actions: [UIAction] = [
            UIAction(title: MessagesWording.photos, image: UIImage(glyph: .photo)) { [weak self] _ in self?.onAttach(.photos) },
        ]
        if UIImagePickerController.isSourceTypeAvailable(.camera) {
            actions.append(UIAction(title: MessagesWording.camera, image: UIImage(glyph: .camera)) { [weak self] _ in self?.onAttach(.camera) })
        }
        actions.append(UIAction(title: MessagesWording.files, image: UIImage(glyph: .files)) { [weak self] _ in self?.onAttach(.files) })
        for action in actions { action.accessibilityIdentifier = "chat.attach.\(action.title.lowercased())" }
        var children: [UIMenuElement] = actions
        if countdownStart != .unavailable, onSendCountdown != nil, attachments.isEmpty {
            // Read as the menu opens, so a dimmed row's time left is the live one.
            children.append(UIDeferredMenuElement.uncached { [weak self] done in
                done(self.map { [$0.plusCountdownElement(at: Date())] } ?? [])
            })
        }
        return UIMenu(children: children)
    }

    /// Whether a paste or a drop may add photos and videos: where + shows (the composer can send
    /// and no edit is under way).
    var takesMedia: Bool { onMedia != nil && !isReadOnly && !isEditingMessage && !isHelpChat }

    /// Photos and videos still free in the next message (10 at most, protocol §9).
    var mediaSlotsLeft: Int { max(0, FixedChoices.messagesMaxMediaItems - attachments.filter { $0.kind != .file }.count) }

    /// Picked items join the tray, in order.
    func addAttachments(_ drafts: [ChatAttachmentDraft]) {
        guard !drafts.isEmpty, !isReadOnly else { return }
        var media = attachments.filter { $0.kind != .file }.count
        for draft in drafts {
            if draft.kind != .file {
                guard media < FixedChoices.messagesMaxMediaItems else { continue }
                media += 1
            }
            attachments.append(draft)
        }
        endSendsThatWait()
        tray.show(attachments)
        setTray(shown: true)
        // The picked items take the place of a link's card: one or the other goes.
        if cardURL != nil { clearCard() }
        refresh(animated: true)
    }

    func removeAttachment(_ id: UUID) {
        guard let draft = attachments.first(where: { $0.id == id }) else { return }
        attachments.removeAll { $0.id == id }
        endWaitingSend()
        onRemoveAttachment(draft)
        tray.show(attachments)
        if attachments.isEmpty { setTray(shown: false) }
        refresh(animated: true)
    }

    /// An item is here: it fills its place, and a Send that waited for it goes.
    func fillAttachment(_ draft: ChatAttachmentDraft, picture: UIImage?) {
        guard let index = attachments.firstIndex(where: { $0.id == draft.id }) else { return }
        attachments[index] = draft
        let goes = sendsWhenRead && !attachments.contains(where: \.isReading)
        // A message that goes now takes the tray with it: its last tile does not start to grow.
        tray.fill(draft, picture: picture, grows: !goes)
        guard goes else { return }
        sendsWhenRead = false
        send()
    }

    /// How far an item on its way in has come.
    func setReadProgress(_ value: Double, of id: UUID) { tray.setProgress(value, of: id) }

    static let trayComes = "trayComes"

    private func setTray(shown: Bool) {
        guard tray.isHidden == shown else { return }
        let changes = {
            self.tray.isHidden = !shown
            _ = self.superview?.layoutIfNeeded()
        }
        guard shown else { return Motion.animate(Motion.reveal, crossfading: self, changes: changes) }
        // It has its full size from the first frame and the chat moves up from under it: it comes up
        // with that move, never as grey places over the last picture. An animation with its own
        // start: a view's `alpha` set to 0 in this same turn is not on screen yet, and one that
        // begins from what is on screen ran from 1 to 1 (seen on film, 2026-12-23).
        if window != nil, !Motion.prefersCrossfade {
            let comes = CABasicAnimation(keyPath: "opacity")
            comes.fromValue = 0
            comes.toValue = 1
            comes.duration = Motion.revealSpring.duration
            comes.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            tray.layer.add(comes, forKey: Self.trayComes)
        }
        // The keyboard may come up in the same moment (a paste, a drop, a quick picker). UIKit steps
        // a SwiftUI animation itself, and the composer then sat under the keyboard until both ended.
        Motion.animate(spring: Motion.revealSpring, crossfading: self, changes: changes)
    }

    // MARK: Reply and edit

    func showReply(to author: String, text: String) {
        isEditingMessage = false
        endSendsThatWait()
        contextRow.show(symbol: "arrowshape.turn.up.left.fill", title: author, detail: text)
        setContext(shown: true)
    }

    func showEditing(_ original: String) {
        isEditingMessage = true
        endWaitingSend()
        contextRow.show(symbol: "pencil", title: MessagesWording.editing, detail: original)
        sendButton.configuration?.image = UIImage(systemName: "checkmark")
        textView.dropPendingWords()
        // An edit changes words only: nothing to add.
        attachSlot.isHidden = true
        tray.isHidden = true
        setContext(shown: true)
        cardRow.isHidden = true
    }

    func clearContext() {
        isEditingMessage = false
        endSendsThatWait()
        sendButton.configuration?.image = UIImage(glyph: .send)
        attachSlot.isHidden = isReadOnly || isHelpChat
        tray.isHidden = attachments.isEmpty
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
        guard !isEditingMessage, cardProvider != nil, attachments.isEmpty else { return }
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
        cardBuilding = true
        // The row shows at once, with the link's site and a spinner where the picture goes: the
        // wait is seen, and the row's place is taken before the card lands.
        if url.scheme?.lowercased() == "https" { showCard(PostCard(url: url, platform: SocialLink(url)?.platform), loading: true) }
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
            self.cardBuilding = false
            guard let built else { return self.clearCard() }
            self.card = built
            self.showCard(built)
        }
    }

    private func showCard(_ card: PostCard, loading: Bool = false) {
        cardRow.show(card, loading: loading)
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
        cardBuilding = false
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

// A photo or a video dragged from another app (iPad) lands in the tray, as a pasted one does.
// Words dragged onto the field stay the text view's own.
extension ChatComposerView: UIDropInteractionDelegate {
    func dropInteraction(_ interaction: UIDropInteraction, canHandle session: any UIDropSession) -> Bool {
        takesMedia && session.items.contains { ChatAttachmentPicking.isMedia($0.itemProvider) }
    }

    func dropInteraction(_ interaction: UIDropInteraction, sessionDidUpdate session: any UIDropSession) -> UIDropProposal {
        UIDropProposal(operation: takesMedia ? .copy : .cancel)
    }

    func dropInteraction(_ interaction: UIDropInteraction, performDrop session: any UIDropSession) {
        guard takesMedia else { return }
        dismissMentionSuggestions()
        onMedia?(session.items.map(\.itemProvider).filter(ChatAttachmentPicking.isMedia), "drop")
    }
}

/// Opens once: the first of the card and the wait's end lets Send go.
@MainActor
private final class SendGate {
    private var waiting: CheckedContinuation<Void, Never>?
    init(_ waiting: CheckedContinuation<Void, Never>) { self.waiting = waiting }
    func open() {
        waiting?.resume()
        waiting = nil
    }
}

/// Where the + menu adds from.
public enum ComposerAttachSource: String, Sendable { case photos, camera, files }

/// How large a picked photo or video stands in the tray (`FixedChoices.messagesTrayHeight`).
nonisolated enum ComposerTraySize {
    static let tall = CGFloat(FixedChoices.messagesTrayHeight)
    private static let short = CGFloat(FixedChoices.messagesTrayShortHeight)

    /// `room`: from the header's foot to the composer's, whatever takes the rest (the keyboard, a
    /// phone on its side, a small window). `line`: the text's line height. The composer's own rows
    /// are inside `room`, so a longer draft never changes a tile.
    @MainActor static func height(room: CGFloat, line: CGFloat) -> CGFloat {
        let left = room - CGFloat(FixedChoices.messagesTrayLeaves) - line * CGFloat(FixedChoices.messagesTrayLeavesLines)
        // Where even the smallest does not fit over the field, the field goes first.
        let fits = room - rows - max(ChatComposerView.fieldMinHeight, line.rounded(.up) + 2 * ChatComposerView.textVerticalInset)
        return max(min(max(left.rounded(), short), tall, fits.rounded(.down)), least)
    }

    /// Whether a tile this high has its low face.
    static func isLow(_ height: CGFloat) -> Bool { height < CGFloat(FixedChoices.messagesTrayLowFace) }

    /// No lower than this.
    private static let least = CGFloat(FixedChoices.messagesTrayLeast)
    /// What the composer has besides a tile and the field: its two edges, the space between the
    /// two rows, and the tray's own room around a tile.
    @MainActor private static let rows = 3 * Spacing.s + ComposerAttachmentTray.above + ComposerAttachmentTray.below

    /// The picture's own shape within the widths for this height; one whose shape is not known yet
    /// (still read) stands as the narrowest.
    static func width(aspect: Double?, height: CGFloat) -> CGFloat {
        let from = FixedChoices.messagesTrayShortWidths, to = FixedChoices.messagesTrayWidths
        let share = max(0, Double((height - short) / (tall - short))), low = FixedChoices.messagesTrayLowWidths
        let narrowest = isLow(height) ? low.lowerBound : from.lowerBound + (to.lowerBound - from.lowerBound) * share
        let widest = isLow(height) ? low.upperBound : from.upperBound + (to.upperBound - from.upperBound) * share
        guard let aspect, aspect.isFinite, aspect > 0 else { return CGFloat(narrowest).rounded() }
        return CGFloat(min(max(Double(height) * aspect, narrowest), widest)).rounded()
    }
}

/// The picked items above the field, before Send: photos and videos in their own shape (a video
/// with its play sign and length), files as chips with their icon, name and size, each with ×.
/// A tap on a photo or a video opens it (owner, 2026-12-23). Scrolls sideways.
final class ComposerAttachmentTray: UIView {
    var onRemove: (ChatAttachmentDraft) -> Void = { _ in }
    var onOpen: (UUID) -> Void = { _ in }
    private let scroll = UIScrollView()
    private let row = ComposerTrayRow()
    private var shown: [UUID] = []
    private var tileHeight = ComposerTraySize.tall
    /// Room over the row, where a tile's × reaches past its corner.
    fileprivate static let above: CGFloat = 8
    fileprivate static let below: CGFloat = 4
    private lazy var rowHeight = row.heightAnchor.constraint(equalToConstant: CGFloat(FixedChoices.messagesTrayFile))
    private lazy var rowTop = row.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: 4)
    private lazy var trayHeight = scroll.heightAnchor.constraint(equalToConstant: CGFloat(FixedChoices.messagesTrayFile) + 8)

    override init(frame: CGRect) {
        super.init(frame: frame)
        scroll.showsHorizontalScrollIndicator = false
        scroll.alwaysBounceHorizontal = true
        // Clipped to the composer's column: an item scrolled past its edge never runs off screen.
        scroll.clipsToBounds = true
        row.axis = .horizontal
        row.spacing = Spacing.s
        row.alignment = .center
        for view in [scroll, row] { view.translatesAutoresizingMaskIntoConstraints = false }
        addSubview(scroll)
        scroll.addSubview(row)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: topAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            trayHeight,
            rowTop,
            row.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -4),
            row.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor, constant: 2),
            row.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor, constant: -2),
            rowHeight,
        ])
        accessibilityIdentifier = "chat.composer.tray"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(_ drafts: [ChatAttachmentDraft]) {
        guard drafts.map(\.id) != shown else { return }
        let added = drafts.count > shown.count
        shown = drafts.map(\.id)
        // The items that stay keep their view, so their picture never blinks and their bar goes on.
        let kept = items
        for item in kept where !shown.contains(item.draft.id) { item.removeFromSuperview() }
        for (index, draft) in drafts.enumerated() {
            row.insertArrangedSubview(kept.first { $0.draft.id == draft.id } ?? item(draft), at: index)
        }
        // An emptied tray keeps its height: it closes from the size it had.
        if !drafts.isEmpty { fitHeight() }
        if added {
            layoutIfNeeded()
            scrollToEnd(animated: !Motion.prefersCrossfade && window != nil)
        }
    }

    private func fitHeight() {
        let media = items.contains { $0.draft.kind != .file }
        let height = media ? tileHeight : CGFloat(FixedChoices.messagesTrayFile)
        let above = media ? Self.above : 4
        guard rowHeight.constant != height || rowTop.constant != above else { return }
        rowHeight.constant = height
        rowTop.constant = above
        trayHeight.constant = height + above + Self.below
    }

    /// The newest in view.
    private func scrollToEnd(animated: Bool) {
        scroll.setContentOffset(CGPoint(x: end, y: 0), animated: animated)
    }

    /// Where the newest is: the row's trailing end.
    private var end: CGFloat {
        effectiveUserInterfaceLayoutDirection == .rightToLeft ? 0 : max(0, scroll.contentSize.width - scroll.bounds.width)
    }

    private var isAtEnd: Bool { abs(scroll.contentOffset.x - end) <= 1 }
}

extension ComposerAttachmentTray {
    private var items: [ComposerTrayItem] { row.arrangedSubviews.compactMap { $0 as? ComposerTrayItem } }

    private func item(_ draft: ChatAttachmentDraft, picture: UIImage? = nil) -> ComposerTrayItem {
        let item = ComposerTrayItem(draft, picture: picture, tileHeight: tileHeight)
        item.onRemove = { [weak self] in self?.onRemove(draft) }
        item.onOpen = { [weak self] in self?.onOpen(draft.id) }
        return item
    }

    /// The picture the tray shows of a picked item, nil while it is still read.
    func picture(of draft: UUID) -> UIImage? { items.first { $0.draft.id == draft }?.picture }

    /// An item that was read takes its place's place, and grows into its picture's shape.
    func fill(_ draft: ChatAttachmentDraft, picture: UIImage?, grows: Bool = true) {
        guard let index = items.firstIndex(where: { $0.draft.id == draft.id }) else { return }
        let old = items[index], new = item(draft, picture: picture)
        let atEnd = isAtEnd
        old.removeFromSuperview()
        row.insertArrangedSubview(new, at: index)
        fitHeight()
        guard grows else { return }
        new.appear()
        guard window != nil, new.begin(width: old.bounds.width) else { return }
        layoutIfNeeded()
        Motion.animate(spring: Motion.revealSpring, crossfading: self) {
            new.fitSize()
            self.layoutIfNeeded()
            if atEnd { self.scrollToEnd(animated: false) }
        }
    }

    func setProgress(_ value: Double, of draft: UUID) { items.first { $0.draft.id == draft }?.setProgress(value) }

    /// The tiles' height where the chat has less room; inside the keyboard's own move, they change
    /// with it.
    func setTileHeight(_ height: CGFloat) {
        guard tileHeight != height else { return }
        tileHeight = height
        for item in items { item.tileHeight = height }
        if !items.isEmpty { fitHeight() }
    }

    /// The tile of a picked photo or video, for the viewer to come from and go back to. One the
    /// row has scrolled away (the viewer paged to it) comes back in view first.
    func tile(of draft: UUID) -> ChatMediaTile? {
        guard let item = items.first(where: { $0.draft.id == draft }), let tile = item.tile, window != nil else { return nil }
        layoutIfNeeded()
        let frame = item.convert(item.bounds, to: scroll)
        if !scroll.bounds.intersects(frame) { scroll.scrollRectToVisible(frame.insetBy(dx: -Spacing.s, dy: 0), animated: false) }
        return tile
    }

    /// The viewer has this one's picture: its tile and its × are away meanwhile (nil: all here).
    func hide(_ draft: UUID?) {
        for item in items { item.alpha = item.draft.id == draft ? 0 : 1 }
    }
}

/// The tray's row. The last item's × reaches past the row's own end (`ComposerTrayItem`), where a
/// stack takes no touches by itself.
private final class ComposerTrayRow: UIStackView {
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        super.point(inside: point, with: event) || arrangedSubviews.contains { $0.point(inside: convert(point, to: $0), with: event) }
    }
}

/// One picked item in the tray.
private final class ComposerTrayItem: UIView {
    var onRemove: () -> Void = {}
    var onOpen: () -> Void = {}
    let draft: ChatAttachmentDraft
    /// Its picture as shown, once decoded.
    private(set) var picture: UIImage?
    /// A photo's or a video's picture, drawn as a sent one's is. Nil for a file.
    private(set) var tile: ChatMediaTile?
    var tileHeight: CGFloat { didSet { if tileHeight != oldValue { fitSize() } } }
    private var width: NSLayoutConstraint?
    private var height: NSLayoutConstraint?
    private var remove: UIButton?
    /// Where the × stands: on the corner, or on a low tile's trailing end, as high as the tile.
    private var removeOnCorner: [NSLayoutConstraint] = []
    private var removeAtEnd: [NSLayoutConstraint] = []
    private var barTrailing: NSLayoutConstraint?

    /// Starts as wide as the place it takes; false when that is its own width.
    func begin(width start: CGFloat) -> Bool {
        guard tile != nil, let width, start > 0, width.constant != start else { return false }
        width.constant = start
        return true
    }

    func fitSize() {
        guard tile != nil else { return }
        width?.constant = ComposerTraySize.width(aspect: draft.aspect, height: tileHeight)
        height?.constant = tileHeight
        fitFace()
    }

    private func fitFace() {
        guard let tile else { return }
        let low = ComposerTraySize.isLow(tileHeight)
        tile.isLow = low
        NSLayoutConstraint.deactivate(low ? removeOnCorner : removeAtEnd)
        NSLayoutConstraint.activate(low ? removeAtEnd : removeOnCorner)
        // A low tile's × reaches its foot: the bar ends before it.
        barTrailing?.constant = low ? -Metrics.tapTarget : -Spacing.s
    }

    /// The ×'s target reaches past the tile's corner, so it stays off the play sign's middle.
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        super.point(inside: point, with: event) || (tile != nil && remove?.frame.contains(point) == true)
    }

    @objc private func tapped() { onOpen() }
    private weak var bar: ProgressBar?

    /// The picture comes up on the place that waited for it.
    func appear() {
        guard window != nil, let image = tile?.imageView else { return }
        image.alpha = 0
        UIView.animate(withDuration: Motion.crossfadeDuration, delay: 0, options: [.allowUserInteraction]) { image.alpha = 1 }
    }

    func setProgress(_ value: Double) { bar?.setProgress(value) }
    /// The bar is there once the wait can be noticed, never as a blink.
    private func showBarIfStillWaiting() {
        Task { [weak self] in
            try? await Task.sleep(for: FixedChoices.messagesReadingLookDelay)
            guard let self, self.superview != nil else { return }
            self.bar?.isHidden = false
        }
    }

    /// The sending bar, along the foot of an item still on its way in.
    private func addBar() {
        let bar = ProgressBar(track: Palette.paperHairline)
        let height = CGFloat(FixedChoices.messagesSendingBarHeight)
        bar.layer.cornerRadius = height / 2
        bar.translatesAutoresizingMaskIntoConstraints = false
        addSubview(bar)
        let end = bar.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Spacing.s)
        barTrailing = end
        NSLayoutConstraint.activate([
            bar.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Spacing.s),
            end,
            bar.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -Spacing.s),
            bar.heightAnchor.constraint(equalToConstant: height),
        ])
        bar.begin()
        bar.isHidden = true
        self.bar = bar
        showBarIfStillWaiting()
    }

    init(_ draft: ChatAttachmentDraft, picture: UIImage? = nil, tileHeight: CGFloat) {
        self.draft = draft
        self.picture = picture
        self.tileHeight = tileHeight
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let height = heightAnchor.constraint(equalToConstant: CGFloat(FixedChoices.messagesTrayFile))
        height.isActive = true
        self.height = height
        if draft.kind == .file {
            layer.cornerRadius = 12
            layer.cornerCurve = .continuous
            clipsToBounds = true
            backgroundColor = Palette.paperCard
            layer.borderWidth = 0.5
            layer.borderColor = Palette.paperHairline.cgColor
            let icon = UIImageView(image: UIImage(systemName: ChatMediaView.symbol(for: ChatFile(
                name: draft.name, mimeType: draft.typeIdentifier.flatMap { UTType($0)?.preferredMIMEType } ?? "", byteSize: draft.byteSize
            ))))
            icon.tintColor = Palette.accentOnPaper
            icon.contentMode = .center
            icon.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .title3)
            let name = UILabel()
            name.font = MessagesDesign.font(.footnote, weight: .semibold)
            name.textColor = Palette.ink
            name.text = draft.name
            name.lineBreakMode = .byTruncatingMiddle
            let size = UILabel()
            size.font = .preferredFont(forTextStyle: .caption1)
            size.textColor = Palette.inkSecondary
            // Not known before it is read; its line is there, so nothing moves.
            size.text = draft.isReading ? " " : MessagesWording.size(draft.byteSize)
            let text = UIStackView(arrangedSubviews: [name, size])
            text.axis = .vertical
            text.spacing = 1
            let stack = UIStackView(arrangedSubviews: [icon, text])
            stack.spacing = Spacing.s
            stack.alignment = .center
            stack.translatesAutoresizingMaskIntoConstraints = false
            addSubview(stack)
            NSLayoutConstraint.activate([
                widthAnchor.constraint(equalToConstant: 184),
                stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Spacing.s),
                stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -28),
                stack.centerYAnchor.constraint(equalTo: centerYAnchor),
                icon.widthAnchor.constraint(equalToConstant: 28),
            ])
        } else {
            let tile = ChatMediaTile()
            tile.showPicked(draft, picture: picture, radius: 12)
            tile.translatesAutoresizingMaskIntoConstraints = false
            addSubview(tile)
            let width = widthAnchor.constraint(equalToConstant: 0)
            NSLayoutConstraint.activate([
                width,
                tile.topAnchor.constraint(equalTo: topAnchor), tile.bottomAnchor.constraint(equalTo: bottomAnchor),
                tile.leadingAnchor.constraint(equalTo: leadingAnchor), tile.trailingAnchor.constraint(equalTo: trailingAnchor),
            ])
            self.width = width
            self.tile = tile
            fitSize()
            if !draft.isReading {
                tile.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapped)))
                // What it is, and that it plays or opens.
                tile.isAccessibilityElement = true
                tile.accessibilityTraits = draft.kind == .video ? [.button, .startsMediaSession] : [.button, .image]
                tile.accessibilityLabel = draft.kind == .video ? MessagesWording.playVideo : MessagesWording.photo
                tile.accessibilityValue = draft.durationSeconds.map(MessagesWording.duration)
                tile.accessibilityIdentifier = "chat.composer.tray.open"
            }
            if picture == nil, let data = draft.thumb {
                Task { [weak self, weak tile] in
                    let decoded = await Task.detached { ChatPictures.decodeSmall(data, maxPixels: FixedChoices.messagesTrayPixels) }.value
                    tile?.imageView.image = decoded
                    self?.picture = decoded
                }
            }
        }
        if draft.isReading { addBar() }
        let remove = draft.kind == .file ? fileRemove() : mediaRemove()
        remove.accessibilityLabel = draft.kind == .file ? MessagesWording.removeNamed(draft.name) : draft.kind == .video ? MessagesWording.removeVideo : MessagesWording.removePhoto
        remove.accessibilityIdentifier = "chat.composer.tray.remove"
        remove.addAction(UIAction { [weak self] _ in self?.onRemove() }, for: .primaryActionTriggered)
        self.remove = remove
        isAccessibilityElement = false
        accessibilityIdentifier = "chat.composer.tray.item"
    }

    /// A file's ×: small in its row's top trailing corner, a 44 pt target around it.
    private func fileRemove() -> UIButton {
        var close = UIButton.Configuration.plain()
        close.image = UIImage(glyph: .dismiss)
        close.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(pointSize: 18, weight: .regular)
            .applying(UIImage.SymbolConfiguration(hierarchicalColor: Palette.inkSecondary))
        close.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 0, bottom: 0, trailing: 4)
        let button = UIButton(configuration: close)
        button.contentHorizontalAlignment = .trailing
        button.contentVerticalAlignment = .top
        button.translatesAutoresizingMaskIntoConstraints = false
        addSubview(button)
        NSLayoutConstraint.activate([
            button.topAnchor.constraint(equalTo: topAnchor),
            button.trailingAnchor.constraint(equalTo: trailingAnchor),
            button.widthAnchor.constraint(equalToConstant: Metrics.tapTarget),
            button.heightAnchor.constraint(equalToConstant: Metrics.tapTarget),
        ])
        return button
    }

    /// A photo's or a video's ×: the disc a sending picture's × has, in the top trailing corner,
    /// in the middle of its 44 pt target.
    private func mediaRemove() -> UIButton {
        let side = CGFloat(FixedChoices.messagesSendingCancel), inset: CGFloat = 3
        let disc = UIImageView(image: UIImage(glyph: .close))
        disc.backgroundColor = UIColor.black.withAlphaComponent(FixedChoices.messagesSendingCancelShade)
        disc.tintColor = .white
        disc.contentMode = .center
        disc.preferredSymbolConfiguration = GlyphSize.plate(diameter: Double(side)).configuration
        disc.layer.cornerRadius = side / 2
        disc.clipsToBounds = true
        let button = UIButton(type: .custom)
        for view in [button, disc] { view.translatesAutoresizingMaskIntoConstraints = false }
        addSubview(button)
        button.addSubview(disc)
        NSLayoutConstraint.activate([
            button.widthAnchor.constraint(equalToConstant: Metrics.tapTarget),
            disc.widthAnchor.constraint(equalToConstant: side),
            disc.heightAnchor.constraint(equalToConstant: side),
            disc.centerXAnchor.constraint(equalTo: button.centerXAnchor),
            disc.centerYAnchor.constraint(equalTo: button.centerYAnchor),
        ])
        removeOnCorner = [
            button.heightAnchor.constraint(equalToConstant: Metrics.tapTarget),
            button.centerXAnchor.constraint(equalTo: trailingAnchor, constant: -(inset + side / 2)),
            button.centerYAnchor.constraint(equalTo: topAnchor, constant: inset + side / 2),
        ]
        removeAtEnd = [
            button.trailingAnchor.constraint(equalTo: trailingAnchor),
            button.topAnchor.constraint(equalTo: topAnchor),
            button.bottomAnchor.constraint(equalTo: bottomAnchor),
        ]
        fitFace()
        return button
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
}

/// The composer's text view: Return on a hardware keyboard sends (the Mac's and iPad Messages'
/// rule), Shift-Return or Option-Return makes a new line, and the on-screen keyboard's Return makes
/// a new line. Key commands, which only hardware keyboards send, ahead of the text system; text
/// still being composed (marked text, as in Japanese input) keeps Return to confirm it.
///
/// Paste takes photos and videos too (the edit menu's Paste, Command-V): they go to `onMedia`,
/// for the tray, and words pasted beside them go into the field. A plain text view offers no
/// Paste at all while the pasteboard holds only a picture. The pasteboard's content is read on
/// the person's Paste only; whether Paste shows is judged by its kinds (`holdsMedia`).
final class ComposerTextView: UITextView {
    var onHardwareReturn: () -> Void = {}
    /// The suggestions' keys (↑ ↓ Tab Escape), only while they show.
    var onMentionKey: (ComposerMentionKey) -> Bool = { _ in false }
    var hasMentionList: () -> Bool = { false }
    /// Whether photos and videos may be pasted now (not in an edit, not where words only go).
    var takesMedia: () -> Bool = { false }
    /// The pasted photos' and videos' providers, in the pasteboard's order.
    var onMedia: ([NSItemProvider]) -> Void = { _ in }
    /// The composer's count of changes to the text and its names (a pick leaves the words alone).
    var editRevision: () -> Int = { 0 }
    /// The field's plain look, for words put in by code beside a name.
    var plainTypingAttributes: () -> [NSAttributedString.Key: Any] = { [:] }
    /// The pasteboard Paste reads (tests give their own).
    var pasteboard: UIPasteboard = .pasted
    /// Which message the pasted words are for (`dropPendingWords`).
    private var pasteGeneration = 0

    override var keyCommands: [UIKeyCommand]? {
        let send = UIKeyCommand(input: "\r", modifierFlags: [], action: #selector(returnSends))
        let shift = UIKeyCommand(input: "\r", modifierFlags: .shift, action: #selector(returnMakesNewLine))
        let option = UIKeyCommand(input: "\r", modifierFlags: .alternate, action: #selector(returnMakesNewLine))
        var commands = [send, shift, option]
        if hasMentionList() {
            commands += [
                UIKeyCommand(input: UIKeyCommand.inputUpArrow, modifierFlags: [], action: #selector(mentionUp)),
                UIKeyCommand(input: UIKeyCommand.inputDownArrow, modifierFlags: [], action: #selector(mentionDown)),
                UIKeyCommand(input: "\t", modifierFlags: [], action: #selector(mentionPick)),
                UIKeyCommand(input: UIKeyCommand.inputEscape, modifierFlags: [], action: #selector(mentionClose)),
            ]
        }
        for command in commands { command.wantsPriorityOverSystemBehavior = true }
        return (super.keyCommands ?? []) + commands
    }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(returnSends) || action == #selector(returnMakesNewLine) {
            // Composing: the text system's own Return confirms the text.
            return markedTextRange == nil && isEditable
        }
        if [#selector(mentionUp), #selector(mentionDown), #selector(mentionPick), #selector(mentionClose)].contains(action) {
            return markedTextRange == nil && hasMentionList()
        }
        if action == #selector(paste(_:)), isEditable, takesMedia(), pasteboard.holdsMedia { return true }
        return super.canPerformAction(action, withSender: sender)
    }

    @objc private func mentionUp() { _ = onMentionKey(.up) }
    @objc private func mentionDown() { _ = onMentionKey(.down) }
    @objc private func mentionPick() { _ = onMentionKey(.pick) }
    @objc private func mentionClose() { _ = onMentionKey(.close) }

    /// Site Comments' field (comment-mentions design §1.6): what Copy and Cut take for a
    /// selection (widened over every name it touches) and the words they put on the pasteboard,
    /// each name as `@handle`. Nil: the text system's own Copy and Cut.
    var plainCopy: ((NSRange) -> (range: NSRange, text: String))?
    /// With `plainCopy`: Cut's removal of the range it took.
    var plainCut: ((NSRange) -> Void)?

    override func copy(_ sender: Any?) {
        guard let plainCopy, selectedRange.length > 0 else { return super.copy(sender) }
        pasteboard.string = plainCopy(selectedRange).text
    }

    override func cut(_ sender: Any?) {
        guard let plainCopy, let plainCut, isEditable, selectedRange.length > 0 else { return super.cut(sender) }
        let taken = plainCopy(selectedRange)
        pasteboard.string = taken.text
        plainCut(taken.range)
    }

    override func paste(_ sender: Any?) {
        // Site Comments' field: words only, always in the plain look (never part of a name).
        if plainCopy != nil {
            guard isEditable, let words = pasteboard.string, !words.isEmpty else { return }
            let plain = plainTypingAttributes()
            if !plain.isEmpty { typingAttributes = plain }
            return insertText(words)
        }
        guard isEditable, takesMedia(), pasteboard.holdsMedia else { return super.paste(sender) }
        // The providers say what kinds they hold; their data is read off the main thread.
        let providers = pasteboard.itemProviders
        guard providers.contains(where: ChatAttachmentPicking.isMedia) else { return super.paste(sender) }
        take(providers)
    }

    /// What was pasted, some of it photos or videos: those go to the tray, the words to the field.
    func take(_ providers: [NSItemProvider]) {
        let media = providers.filter(ChatAttachmentPicking.isMedia)
        guard !media.isEmpty else { return }
        onMedia(media)
        // An item that is a picture goes as the picture alone (a copied web image also carries
        // its address); items that are only words go into the field, where the caret is.
        let words = ItemProviders(list: providers.filter { !ChatAttachmentPicking.isMedia($0) })
        guard !words.list.isEmpty else { return }
        // The words are for the text as it was at the paste, where the caret was: a message that
        // went, an edit begun, the text or its names changed meanwhile (a pick can leave the
        // words as they were), and they are not added.
        let before = text ?? ""
        let range = selectedTextRange
        let generation = pasteGeneration
        let revision = editRevision()
        Task { [weak self] in
            // Read off the main thread, as the photos are.
            let pasted = await Task.detached(priority: .userInitiated) { await ChatAttachmentPicking.words(from: words.list) }.value
            guard let self, !pasted.isEmpty, generation == self.pasteGeneration, self.isEditable, self.takesMedia(),
                  self.text == before, self.editRevision() == revision, self.markedTextRange == nil
            else { return }
            if let range { self.selectedTextRange = range }
            // Pasted words are plain words, in the plain look, never part of a name beside the
            // caret (setting the selection takes the look of the character before it).
            let plain = self.plainTypingAttributes()
            if plain.isEmpty { self.typingAttributes[.plainMention] = nil } else { self.typingAttributes = plain }
            self.insertText(pasted)
        }
    }

    /// The message the paste was for is gone (sent, or an edit began): the words of every paste
    /// still being read are not added.
    func dropPendingWords() {
        pasteGeneration += 1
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
        configuration.image = UIImage(glyph: .dismiss)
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
    /// Shown in the picture's place while the card is read.
    private let spinner = UIActivityIndicatorView(style: .medium)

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
        configuration.image = UIImage(glyph: .dismiss)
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
        spinner.color = Palette.inkSecondary
        spinner.translatesAutoresizingMaskIntoConstraints = false
        picture.addSubview(spinner)
        NSLayoutConstraint.activate([
            spinner.centerXAnchor.constraint(equalTo: picture.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: picture.centerYAnchor),
        ])
        accessibilityIdentifier = "chat.composer.card"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(_ card: PostCard, loading: Bool = false) {
        mark.image = UIImage(systemName: card.markSymbol)
        author.text = ChatCardLayout.authorText(card)
        caption.text = ChatCardLayout.captionText(card) ?? ChatCardLayout.addressText(card.url)
        caption.isHidden = traitCollection.preferredContentSizeCategory.isAccessibilityCategory
        picture.isHidden = card.imageAspect == nil && card.imageData == nil && !loading
        if loading { spinner.startAnimating() } else { spinner.stopAnimating() }
        accessibilityValue = loading ? String(localized: "Loading preview") : nil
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
/// The countdown picked under + (chat-timer-plan §4.1): `timer`, "20 min", ×.
final class ComposerCountdownChip: UIView {
    var onClose: () -> Void = {}
    private let label = UILabel()
    private let glyph = UIImageView(image: UIImage(systemName: "timer"))
    private let close = UIButton(type: .system)

    override init(frame: CGRect) {
        super.init(frame: frame)
        let chip = UIView()
        chip.backgroundColor = Palette.paperCard
        chip.layer.cornerRadius = 15
        chip.layer.cornerCurve = .continuous
        chip.layer.borderWidth = 0.5
        chip.layer.borderColor = Palette.paperHairline.cgColor
        glyph.tintColor = Palette.ink
        glyph.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .subheadline)
        label.font = .preferredFont(forTextStyle: .subheadline)
        label.adjustsFontForContentSizeCategory = true
        label.textColor = Palette.ink
        var config = UIButton.Configuration.plain()
        config.image = UIImage(glyph: .dismiss)
        config.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(textStyle: .subheadline)
        config.baseForegroundColor = Palette.inkSecondary
        config.contentInsets = .zero
        close.configuration = config
        close.accessibilityLabel = CountdownWording.removeCountdown
        close.accessibilityIdentifier = "chat.countdown.chip.remove"
        close.addAction(UIAction { [weak self] _ in self?.onClose() }, for: .primaryActionTriggered)
        let row = UIStackView(arrangedSubviews: [glyph, label, close])
        row.spacing = Spacing.xs
        row.alignment = .center
        row.translatesAutoresizingMaskIntoConstraints = false
        chip.translatesAutoresizingMaskIntoConstraints = false
        chip.addSubview(row)
        addSubview(chip)
        NSLayoutConstraint.activate([
            chip.topAnchor.constraint(equalTo: topAnchor),
            chip.bottomAnchor.constraint(equalTo: bottomAnchor),
            chip.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 34 + Spacing.s),
            chip.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor),
            row.topAnchor.constraint(equalTo: chip.topAnchor, constant: 5),
            row.bottomAnchor.constraint(equalTo: chip.bottomAnchor, constant: -5),
            row.leadingAnchor.constraint(equalTo: chip.leadingAnchor, constant: 10),
            row.trailingAnchor.constraint(equalTo: chip.trailingAnchor, constant: -8),
            close.widthAnchor.constraint(greaterThanOrEqualToConstant: 22),
        ])
        isAccessibilityElement = false
        label.accessibilityIdentifier = "chat.countdown.chip"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(_ duration: String) {
        label.text = duration
        label.accessibilityLabel = CountdownWording.countdown + ", " + duration
    }
}
#endif
