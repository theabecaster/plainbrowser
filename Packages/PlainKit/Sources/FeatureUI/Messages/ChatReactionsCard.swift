#if os(iOS)
import DesignSystem
import MessagesCore
import UIKit

/// Who reacted with what (a tap on a message's reactions): a card that grows out of the
/// reactions' pill, in the quick reactions' own card (`ChatTapbackView`), so it reads as part of
/// reacting, never as the seen faces. A row a person: their picture, their name, their emoji. The
/// user's own row comes first, its emoji marked as on the quick reactions; a tap on it takes the
/// reaction back. On a countdown the rows stand under "In", "Late" and "Can't". Many people
/// scroll inside the card. A tap anywhere else closes it.
final class ChatReactionsCard: UIView {
    var onRemove: (String) -> Void = { _ in }
    var onDismiss: () -> Void = {}
    let card = UIView()
    private let scroll = UIScrollView()
    private let stack = UIStackView()
    private let catcher = UIControl()
    private(set) var reactors: ChatReactors
    /// The message's reactions the people were last asked for, and how many asks went: only
    /// the newest answer shows (`ConversationViewController.showReactions`).
    var watched: [ChatReaction]?
    var asks = 0
    /// Closed (or given up before it showed): it never shows again.
    private(set) var closed = false
    /// The container's size when it showed: a change (rotation, a Duo pane, an iPad window)
    /// closes the card rather than leave it beside a message that moved.
    private var shownSize: CGSize?
    /// Where the card was placed from, in the container: the pill, and the message it sits on.
    private var anchor: CGRect = .zero
    private var message: CGRect = .zero
    /// Where the card may stand in the container (the history, clear of the header and the
    /// composer); nil: the container's safe area.
    private var area: CGRect?
    private var own = false

    static let width: CGFloat = 300
    static let corner: CGFloat = 22
    static let avatar: CGFloat = 30
    static let emojiMax: CGFloat = 32

    init(_ reactors: ChatReactors) {
        self.reactors = reactors
        super.init(frame: .zero)
        catcher.addAction(UIAction { [weak self] _ in self?.dismiss(animated: true) }, for: .touchDown)
        catcher.isAccessibilityElement = false
        addSubview(catcher)
        card.backgroundColor = Palette.paperCard
        card.layer.cornerRadius = Self.corner
        card.layer.cornerCurve = .continuous
        card.layer.borderWidth = 0.5
        card.layer.shadowColor = UIColor.black.cgColor
        card.layer.shadowOpacity = 0.14
        card.layer.shadowRadius = 14
        card.layer.shadowOffset = CGSize(width: 0, height: 4)
        addSubview(card)
        scroll.showsHorizontalScrollIndicator = false
        scroll.alwaysBounceVertical = false
        scroll.layer.cornerRadius = Self.corner
        scroll.layer.cornerCurve = .continuous
        card.addSubview(scroll)
        stack.axis = .vertical
        stack.spacing = 0
        scroll.addSubview(stack)
        fill()
        colorEdges()
        registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitAccessibilityContrast.self]) { (view: ChatReactionsCard, _) in
            view.colorEdges()
        }
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (view: ChatReactionsCard, _) in
            view.fill()
            view.place(animated: false)
        }
        accessibilityViewIsModal = true
        accessibilityIdentifier = "chat.reactions"
        card.accessibilityIdentifier = "chat.reactions.card"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func accessibilityPerformEscape() -> Bool {
        dismiss(animated: true)
        return true
    }

    private func colorEdges() {
        card.layer.borderColor = Palette.paperHairline.resolvedColor(with: traitCollection).cgColor
    }

    // MARK: Content

    private func fill() {
        for view in stack.arrangedSubviews { view.removeFromSuperview() }
        let traits = traitCollection
        for (index, group) in reactors.groups.enumerated() {
            if let title = group.title {
                let header = UILabel()
                header.text = title
                header.font = ChatMetrics.font(.footnote, weight: .semibold, traits: traits)
                header.textColor = Palette.inkSecondary
                header.accessibilityTraits = .header
                let box = UIView()
                header.translatesAutoresizingMaskIntoConstraints = false
                box.addSubview(header)
                NSLayoutConstraint.activate([
                    header.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: ChatMetrics.l),
                    header.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -ChatMetrics.l),
                    header.topAnchor.constraint(equalTo: box.topAnchor, constant: index == 0 ? ChatMetrics.m : ChatMetrics.l),
                    header.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -ChatMetrics.xs),
                ])
                stack.addArrangedSubview(box)
            } else if index > 0 {
                let rule = UIView()
                rule.backgroundColor = Palette.paperHairline
                let box = UIView()
                rule.translatesAutoresizingMaskIntoConstraints = false
                box.addSubview(rule)
                NSLayoutConstraint.activate([
                    rule.heightAnchor.constraint(equalToConstant: 1 / max(1, traits.displayScale)),
                    rule.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: ChatMetrics.l + Self.avatar + ChatMetrics.m),
                    rule.trailingAnchor.constraint(equalTo: box.trailingAnchor),
                    rule.topAnchor.constraint(equalTo: box.topAnchor, constant: ChatMetrics.xs),
                    rule.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -ChatMetrics.xs),
                ])
                stack.addArrangedSubview(box)
            }
            for row in group.rows { stack.addArrangedSubview(rowView(row, title: group.title, traits: traits)) }
        }
        stack.layoutMargins = UIEdgeInsets(top: reactors.groups.first?.title == nil ? ChatMetrics.xs : 0, left: 0, bottom: ChatMetrics.xs, right: 0)
        stack.isLayoutMarginsRelativeArrangement = true
    }

    private func rowView(_ row: ChatReactors.Row, title: String?, traits: UITraitCollection) -> UIView {
        let view = UIControl()
        let avatar = ChatAvatarView()
        avatar.show(row.person)
        avatar.layer.cornerRadius = Self.avatar / 2
        let name = UILabel()
        name.text = row.isMine ? String(localized: "You") : row.person.name
        name.font = ChatMetrics.font(.body, traits: traits)
        name.textColor = Palette.ink
        name.lineBreakMode = .byTruncatingTail
        name.numberOfLines = traits.preferredContentSizeCategory.isAccessibilityCategory ? 2 : 1
        let emoji = UILabel()
        emoji.text = row.emoji
        // The emoji grows with the text, up to a size that still fits its row beside a long name.
        emoji.font = UIFontMetrics(forTextStyle: .title3).scaledFont(
            for: .systemFont(ofSize: 20), maximumPointSize: Self.emojiMax, compatibleWith: traits
        )
        emoji.textAlignment = .center
        emoji.setContentCompressionResistancePriority(.required, for: .horizontal)
        emoji.setContentHuggingPriority(.required, for: .horizontal)
        let mark = UIView()
        mark.isUserInteractionEnabled = false
        mark.layer.cornerCurve = .continuous
        if row.isMine { mark.backgroundColor = Palette.accentOnPaper.withAlphaComponent(0.2) }
        for v in [avatar, name, mark, emoji] {
            v.translatesAutoresizingMaskIntoConstraints = false
            v.isUserInteractionEnabled = false
            view.addSubview(v)
        }
        // The user's own emoji's capsule: room around the emoji at every text size.
        let side = max(36, ceil(emoji.font.lineHeight) + 12)
        mark.layer.cornerRadius = side / 2
        NSLayoutConstraint.activate([
            view.heightAnchor.constraint(greaterThanOrEqualToConstant: Metrics.tapTarget + ChatMetrics.xs),
            avatar.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: ChatMetrics.l),
            avatar.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            avatar.widthAnchor.constraint(equalToConstant: Self.avatar),
            avatar.heightAnchor.constraint(equalToConstant: Self.avatar),
            name.leadingAnchor.constraint(equalTo: avatar.trailingAnchor, constant: ChatMetrics.m),
            name.topAnchor.constraint(greaterThanOrEqualTo: view.topAnchor, constant: ChatMetrics.s),
            name.bottomAnchor.constraint(lessThanOrEqualTo: view.bottomAnchor, constant: -ChatMetrics.s),
            name.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            emoji.leadingAnchor.constraint(greaterThanOrEqualTo: name.trailingAnchor, constant: ChatMetrics.s),
            emoji.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -ChatMetrics.l),
            emoji.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            mark.centerXAnchor.constraint(equalTo: emoji.centerXAnchor),
            mark.centerYAnchor.constraint(equalTo: emoji.centerYAnchor),
            mark.widthAnchor.constraint(equalToConstant: side),
            mark.heightAnchor.constraint(equalToConstant: side),
        ])
        view.isAccessibilityElement = true
        view.accessibilityLabel = ChatReactors.spoken(row, title: title)
        view.accessibilityIdentifier = row.isMine ? "chat.reactions.mine" : "chat.reactions.row"
        if row.isMine {
            // The user's own: a tap takes it back, as a second pick on the quick reactions does.
            view.accessibilityTraits = .button
            view.accessibilityHint = nil
            view.accessibilityCustomActions = [UIAccessibilityCustomAction(name: MessagesWording.removeReaction(row.emoji)) { [weak self] _ in
                self?.remove(row.emoji)
                return true
            }]
            view.accessibilityLabel = "\(ChatReactors.spoken(row, title: title)), \(MessagesWording.removeReaction(row.emoji))"
            view.addAction(UIAction { [weak self] _ in self?.remove(row.emoji) }, for: .touchUpInside)
        } else {
            view.isUserInteractionEnabled = false
            view.accessibilityTraits = .staticText
        }
        return view
    }

    private func remove(_ emoji: String) {
        onRemove(emoji)
        dismiss(animated: true)
    }

    // MARK: Showing

    /// Placed from `pill` (the message's reactions) and `message` (its bubble or photo), both in
    /// `container`'s coordinates: above the message where there is room, else below the pill, on
    /// the message's side, as the quick reactions stand.
    func show(from pill: CGRect, message: CGRect, in container: UIView, own: Bool, area: CGRect? = nil) {
        self.area = area
        anchor = pill
        self.message = message.union(pill)
        self.own = own
        frame = container.bounds
        autoresizingMask = [.flexibleWidth, .flexibleHeight]
        catcher.frame = bounds
        catcher.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        container.addSubview(self)
        place(animated: false)
        shownSize = bounds.size
        // Grows out of the pill, as the quick reactions grow from the message (ui-motion §3).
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
        UIAccessibility.post(notification: .screenChanged, argument: stack.arrangedSubviews.first { $0.isAccessibilityElement } ?? stack)
    }

    /// The card's size for a width: its whole list, up to `maxHeight` (then it scrolls).
    func fittingSize(width: CGFloat, maxHeight: CGFloat) -> CGSize {
        let content = stack.systemLayoutSizeFitting(
            CGSize(width: width, height: UIView.layoutFittingCompressedSize.height),
            withHorizontalFittingPriority: .required, verticalFittingPriority: .fittingSizeLevel
        )
        return CGSize(width: width, height: min(ceil(content.height), maxHeight))
    }

    private func place(animated: Bool) {
        guard let container = superview else { return }
        var safe = container.bounds.inset(by: container.safeAreaInsets)
        if let area, area.intersects(safe) { safe = safe.intersection(area) }
        let margin = safe.width < Self.width + 2 * ChatMetrics.m ? ChatMetrics.xs : ChatMetrics.m
        let width = min(Self.width, safe.width - 2 * margin)
        let maxHeight = max(Metrics.tapTarget * 2, min(safe.height * 0.6, 460))
        let size = fittingSize(width: width, maxHeight: maxHeight)
        var x = own ? message.maxX - size.width : message.minX
        x = min(max(safe.minX + margin, x), safe.maxX - margin - size.width)
        let above = message.minY - ChatMetrics.s - size.height
        let below = anchor.maxY + ChatMetrics.s
        let y: CGFloat
        if above >= safe.minY + margin {
            y = above
        } else if below + size.height <= safe.maxY - margin {
            y = below
        } else {
            y = max(safe.minY + margin, safe.maxY - margin - size.height)
        }
        let frame = CGRect(x: x, y: y, width: size.width, height: size.height)
        let apply = {
            self.card.transform = .identity
            self.card.layer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
            self.card.frame = frame
            self.scroll.frame = self.card.bounds
            self.stack.frame = CGRect(
                origin: .zero,
                size: CGSize(width: size.width, height: self.stack.systemLayoutSizeFitting(
                    CGSize(width: size.width, height: 0), withHorizontalFittingPriority: .required, verticalFittingPriority: .fittingSizeLevel
                ).height)
            )
            self.scroll.contentSize = self.stack.frame.size
            self.card.layer.shadowPath = UIBezierPath(roundedRect: self.card.bounds, cornerRadius: Self.corner).cgPath
        }
        if animated, !Motion.prefersCrossfade {
            UIView.animate(springDuration: Motion.contentSpring.duration, bounce: 0, animations: apply)
        } else {
            apply()
        }
        // The card grows from the pill's side: its corner nearest the pill.
        guard !animated else { return }
        let pillAbove = anchor.midY < frame.midY
        let origin = CGPoint(
            x: min(max(0, (own ? anchor.maxX : anchor.minX) - frame.minX), frame.width) / max(1, frame.width),
            y: pillAbove ? 0 : 1
        )
        card.layer.anchorPoint = origin
        card.frame = frame
    }

    /// The message's reactions changed while the card is open: the rows follow (a fade under
    /// Reduce Motion); nobody left closes it.
    func update(_ reactors: ChatReactors) {
        guard !reactors.isEmpty else { return dismiss(animated: superview != nil) }
        guard reactors != self.reactors else { return }
        let focused = (UIAccessibility.focusedElement(using: .notificationVoiceOver) as? UIView)?.accessibilityIdentifier
        self.reactors = reactors
        guard superview != nil else { return fill() }
        UIView.transition(with: stack, duration: Motion.crossfadeDuration, options: [.transitionCrossDissolve, .allowUserInteraction]) {
            self.fill()
        }
        place(animated: true)
        // VoiceOver stays in the card: on the user's own row when it was there, else the first.
        if focused != nil {
            let target = stack.arrangedSubviews.first { $0.accessibilityIdentifier == focused && $0.isAccessibilityElement }
                ?? stack.arrangedSubviews.first { $0.isAccessibilityElement }
            UIAccessibility.post(notification: .layoutChanged, argument: target)
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard let shownSize, superview != nil, bounds.size != shownSize else { return }
        dismiss(animated: false)
    }

    func dismiss(animated: Bool) {
        guard !closed else { return }
        closed = true
        isUserInteractionEnabled = false
        onDismiss()
        guard superview != nil else { return }
        guard animated else { return removeFromSuperview() }
        UIView.animate(withDuration: Motion.popoverLeaveFade, animations: {
            self.card.alpha = 0
            if !Motion.prefersCrossfade { self.card.transform = CGAffineTransform(scaleX: Motion.popoverEndScale, y: Motion.popoverEndScale) }
        }, completion: { _ in self.removeFromSuperview() })
    }
}
#endif
