#if os(iOS)
import DesignSystem
import MessagesCore
import os
import PerfSignposts
import UIKit

/// Who reacted with what (a tap on a message's reactions): a card that grows out of the
/// reactions' pill, in the quick reactions' own card (`ChatTapbackView`), so it reads as part of
/// reacting, never as the seen faces. A row a person: their picture, their name, their emoji. The
/// user's own row comes first, its emoji marked as on the quick reactions; a tap on it takes the
/// reaction back. On a countdown the rows stand under "In", "Late" and "Can't". Many people
/// scroll inside the card. A tap anywhere else closes it.
///
/// With two kinds of emoji or more, a strip pinned at the card's top filters the list, as Apple's
/// Messages does: All and its count, then each emoji and its count, in the list's order
/// (reaction-details). A pick slides the strip's selection to it (`Motion.selection`), the rows
/// crossfade and the card follows their height (`Motion.content`). The rows are kept across picks
/// and updates, so a person's picture is never drawn again (it would flash).
final class ChatReactionsCard: UIView {
    var onRemove: (String) -> Void = { _ in }
    var onDismiss: () -> Void = {}
    /// Someone else's row's menu (Report…, Block): a tap on the row opens it. Nil: their rows
    /// are words only.
    var menuItems: ((ChatReactors.Row) -> [UIMenuElement])?
    let card = UIView()
    /// The card's content, clipped to its corners (the card itself keeps its shadow).
    private let content = UIView()
    private let tabs = UIScrollView()
    private let tabStack = UIStackView()
    /// The strip's selection, under the picked tab.
    private let selection = UIView()
    private let tabRule = UIView()
    private let scroll = UIScrollView()
    private let stack = UIStackView()
    private let catcher = UIControl()
    private(set) var reactors: ChatReactors
    /// The filter shown: nil is All.
    private(set) var filter: String?
    private var tabViews: [ChatReactionsTab] = []
    /// Where the selection goes: the newest place, read when a Reduce Motion fade lands, so a fade
    /// that a later change overtook never puts it back.
    private var selectionTarget: CGRect = .zero
    /// Every row of the card, shown or filtered out, by `Row.id`: reused, never made again.
    private var rowViews: [String: ChatReactorRowView] = [:]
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
    /// Where the card stood when it showed, kept for every later placement.
    private enum Side { case above, below, between }
    private var side: Side?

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
        content.clipsToBounds = true
        content.layer.cornerRadius = Self.corner
        content.layer.cornerCurve = .continuous
        card.addSubview(content)
        tabs.showsHorizontalScrollIndicator = false
        tabs.showsVerticalScrollIndicator = false
        tabs.alwaysBounceVertical = false
        tabs.accessibilityIdentifier = "chat.reactions.filters"
        selection.isUserInteractionEnabled = false
        selection.backgroundColor = Self.selectionColor
        selection.layer.cornerCurve = .continuous
        tabs.addSubview(selection)
        tabStack.axis = .horizontal
        tabStack.spacing = 0
        tabs.addSubview(tabStack)
        content.addSubview(tabs)
        tabRule.backgroundColor = Palette.paperHairline
        content.addSubview(tabRule)
        scroll.showsHorizontalScrollIndicator = false
        scroll.alwaysBounceVertical = false
        scroll.accessibilityIdentifier = "chat.reactions.list"
        content.addSubview(scroll)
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

    /// The picked tab's ground: ink, faint, so it never reads as the accent's "yours".
    private static let selectionColor = UIColor { traits in
        Palette.ink.resolvedColor(with: traits).withAlphaComponent(traits.userInterfaceStyle == .dark ? 0.16 : 0.08)
    }

    // MARK: Content

    /// The strip's height at the current text size; 0 without a strip.
    private var tabsHeight: CGFloat {
        guard reactors.filters else { return 0 }
        return max(Metrics.tapTarget + ChatMetrics.xs, ceil(ChatReactionsTab.font(traitCollection).lineHeight) + 2 * ChatMetrics.m)
    }

    private func fill() {
        if let filter, !reactors.filters || !reactors.groups.contains(where: { $0.emoji == filter }) { self.filter = nil }
        fillTabs()
        fillRows()
    }

    private func fillTabs() {
        for view in tabStack.arrangedSubviews { view.removeFromSuperview() }
        tabViews = []
        tabs.isHidden = !reactors.filters
        tabRule.isHidden = tabs.isHidden
        guard reactors.filters else { return }
        let traits = traitCollection
        let total = reactors.count
        let entries: [(String?, ChatReactors.Group?)] = [(nil, nil)] + reactors.groups.map { ($0.emoji, $0) }
        for (emoji, group) in entries {
            let tab = ChatReactionsTab(emoji: emoji)
            tab.configure(
                face: group?.emoji ?? MessagesWording.reactionsAll, count: group?.count ?? total,
                spoken: ChatReactors.spokenTab(group, total: total), traits: traits
            )
            tab.addAction(UIAction { [weak self] _ in self?.select(emoji) }, for: .touchUpInside)
            tabViews.append(tab)
            tabStack.addArrangedSubview(tab)
        }
        tabStack.layoutMargins = UIEdgeInsets(top: 0, left: ChatMetrics.s, bottom: 0, right: ChatMetrics.s)
        tabStack.isLayoutMarginsRelativeArrangement = true
        // Only the tabs' looks here: the selection moves once `place` has sized the new strip.
        for tab in tabViews { tab.setPicked(tab.emoji == filter, animated: false) }
    }

    private func fillRows() {
        for view in stack.arrangedSubviews { view.removeFromSuperview() }
        let traits = traitCollection
        for (index, group) in reactors.shown(filter).enumerated() {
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
            for row in group.rows {
                let view = rowViews[row.id] ?? {
                    let made = ChatReactorRowView()
                    made.onRemove = { [weak self] emoji in self?.remove(emoji) }
                    if menuItems != nil {
                        made.menuItems = { [weak self] row in self?.menuItems?(row) ?? [] }
                    }
                    rowViews[row.id] = made
                    return made
                }()
                view.configure(row, title: group.title, traits: traits)
                stack.addArrangedSubview(view)
            }
        }
        // Only rows of people still in the card are kept (a filter keeps the others').
        let ids = Set(reactors.rows.map(\.id))
        rowViews = rowViews.filter { ids.contains($0.key) }
        let first = reactors.shown(filter).first
        stack.layoutMargins = UIEdgeInsets(top: first?.title == nil ? ChatMetrics.xs : 0, left: 0, bottom: ChatMetrics.xs, right: 0)
        stack.isLayoutMarginsRelativeArrangement = true
    }

    /// The tabs' looks for the filter, and the selection under the picked one.
    private func styleTabs(animated: Bool) {
        for tab in tabViews { tab.setPicked(tab.emoji == filter, animated: animated) }
        guard let picked = tabViews.first(where: { $0.emoji == filter }), tabs.bounds.height > 0 else { return }
        tabStack.layoutIfNeeded()
        let height = min(tabs.bounds.height - 2 * ChatMetrics.xs, ceil(ChatReactionsTab.font(traitCollection).lineHeight) + 2 * ChatMetrics.s)
        let target = CGRect(
            x: tabStack.frame.minX + picked.frame.minX, y: (tabs.bounds.height - height) / 2,
            width: picked.frame.width, height: height
        )
        selectionTarget = target
        let move = {
            self.selection.frame = self.selectionTarget
            self.selection.layer.cornerRadius = self.selectionTarget.height / 2
        }
        if animated, !Motion.prefersCrossfade, selection.frame.width > 0 {
            UIView.animate(springDuration: Motion.selectionSpring.duration, bounce: Motion.selectionSpring.bounce, options: [.allowUserInteraction, .beginFromCurrentState], animations: move)
        } else if animated {
            // Reduce Motion: the selection fades to its place, nothing slides. The place is read
            // when the fade lands (`selectionTarget`): a change meanwhile wins.
            UIView.animate(withDuration: Motion.selectionLabelOut, animations: { self.selection.alpha = 0 }, completion: { _ in
                move()
                UIView.animate(withDuration: Motion.selectionLabelIn) { self.selection.alpha = 1 }
            })
        } else {
            selection.layer.removeAllAnimations()
            selection.alpha = 1
            move()
        }
        tabs.scrollRectToVisible(target.insetBy(dx: -ChatMetrics.l, dy: 0), animated: animated)
    }

    /// A tab picked: its rows show (All: every one), the card follows their height.
    func select(_ emoji: String?) {
        guard !closed, emoji != filter, reactors.filters else { return }
        guard emoji == nil || reactors.groups.contains(where: { $0.emoji == emoji }) else { return }
        filter = emoji
        let shown = reactors.shown(emoji).reduce(0) { $0 + $1.rows.count }
        Signposts.signposter.emitEvent(Signposts.messagesReactionsFilter, "\(shown)")
        styleTabs(animated: superview != nil)
        guard superview != nil else { return fillRows() }
        UIView.transition(with: stack, duration: Motion.crossfadeDuration, options: [.transitionCrossDissolve, .allowUserInteraction]) {
            self.fillRows()
        }
        scroll.setContentOffset(.zero, animated: false)
        place(animated: true)
        if UIAccessibility.isVoiceOverRunning {
            UIAccessibility.post(notification: .layoutChanged, argument: tabViews.first { $0.emoji == emoji })
        }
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

    /// The card's size for a width: its strip and its list, up to `maxHeight` (then the list
    /// scrolls under the strip).
    func fittingSize(width: CGFloat, maxHeight: CGFloat) -> CGSize {
        let list = stack.systemLayoutSizeFitting(
            CGSize(width: width, height: UIView.layoutFittingCompressedSize.height),
            withHorizontalFittingPriority: .required, verticalFittingPriority: .fittingSizeLevel
        )
        return CGSize(width: width, height: min(ceil(list.height) + tabsHeight, maxHeight))
    }

    private func place(animated: Bool) {
        guard let container = superview else { return }
        var safe = container.bounds.inset(by: container.safeAreaInsets)
        if let area, area.intersects(safe) { safe = safe.intersection(area) }
        let margin = safe.width < Self.width + 2 * ChatMetrics.m ? ChatMetrics.xs : ChatMetrics.m
        let width = min(Self.width, safe.width - 2 * margin)
        // At least two rows under the strip, but never past the room there is (a keyboard, a short
        // pane, a large text size): then the list scrolls.
        let maxHeight = min(max(Metrics.tapTarget * 2 + tabsHeight, min(safe.height * 0.6, 460)), max(Metrics.tapTarget, safe.height - 2 * margin))
        let size = fittingSize(width: width, maxHeight: maxHeight)
        var x = own ? message.maxX - size.width : message.minX
        x = min(max(safe.minX + margin, x), safe.maxX - margin - size.width)
        let above = message.minY - ChatMetrics.s - size.height
        let below = anchor.maxY + ChatMetrics.s
        // Once shown, the card keeps the side it opened on (a pick that shortens it never makes
        // it jump over the message); a side with no room any more gives way.
        let fitsAbove = above >= safe.minY + margin, fitsBelow = below + size.height <= safe.maxY - margin
        let y: CGFloat
        if fitsAbove, side != .below {
            y = above
            side = .above
        } else if fitsBelow {
            y = below
            side = .below
        } else if fitsAbove {
            y = above
            side = .above
        } else {
            y = max(safe.minY + margin, safe.maxY - margin - size.height)
            side = side ?? .between
        }
        let frame = CGRect(x: x, y: y, width: size.width, height: size.height)
        let strip = tabsHeight
        let hairline = 1 / max(1, traitCollection.displayScale)
        // The strip's own layout, outside any animation: its tabs never slide in from nowhere.
        if strip > 0 {
            let tabsSize = tabStack.systemLayoutSizeFitting(
                CGSize(width: 0, height: strip), withHorizontalFittingPriority: .fittingSizeLevel, verticalFittingPriority: .required
            )
            UIView.performWithoutAnimation {
                tabs.frame = CGRect(x: 0, y: 0, width: tabs.frame.width > 0 ? tabs.frame.width : size.width, height: strip)
                tabStack.frame = CGRect(x: 0, y: 0, width: ceil(tabsSize.width), height: strip)
                tabs.contentSize = tabStack.frame.size
                tabStack.layoutIfNeeded()
            }
        }
        let apply = {
            self.card.transform = .identity
            self.card.layer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
            self.card.frame = frame
            self.content.frame = self.card.bounds
            self.tabs.frame = CGRect(x: 0, y: 0, width: size.width, height: strip)
            self.tabRule.frame = CGRect(x: 0, y: strip - hairline, width: size.width, height: hairline)
            self.scroll.frame = CGRect(x: 0, y: strip, width: size.width, height: size.height - strip)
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
            UIView.animate(springDuration: Motion.contentSpring.duration, bounce: 0, options: [.allowUserInteraction, .beginFromCurrentState], animations: apply)
        } else {
            apply()
        }
        if strip > 0, !animated { styleTabs(animated: false) }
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
    /// Reduce Motion); nobody left closes it. The filter stays while its emoji does.
    func update(_ reactors: ChatReactors) {
        guard !reactors.isEmpty else { return dismiss(animated: superview != nil) }
        guard reactors != self.reactors else { return }
        let focusedView = UIAccessibility.focusedElement(using: .notificationVoiceOver) as? UIView
        let focused = focusedView?.accessibilityIdentifier
        // A tab in focus: the same emoji's tab after the strip is made again (All for All).
        let focusedTab = (focusedView as? ChatReactionsTab).map { Optional($0.emoji) }
        self.reactors = reactors
        guard superview != nil else { return fill() }
        UIView.transition(with: content, duration: Motion.crossfadeDuration, options: [.transitionCrossDissolve, .allowUserInteraction]) {
            self.fill()
        }
        place(animated: true)
        styleTabs(animated: false)
        // VoiceOver stays in the card: on the tab it was on, or the user's own row when it was
        // there, else the first.
        if let focusedTab, let tab = tabViews.first(where: { $0.emoji == focusedTab }) ?? tabViews.first {
            UIAccessibility.post(notification: .layoutChanged, argument: tab)
        } else if focused != nil {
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

/// One tab of the reactions' card's filter: "All 12", "👍 5". The count is quieter than the face.
final class ChatReactionsTab: UIControl {
    /// nil: All.
    let emoji: String?
    private let label = UILabel()
    private var face = ""
    private var count = 0
    private var picked = false

    static func font(_ traits: UITraitCollection) -> UIFont {
        ChatMetrics.font(.subheadline, weight: .semibold, traits: traits)
    }

    init(emoji: String?) {
        self.emoji = emoji
        super.init(frame: .zero)
        label.isUserInteractionEnabled = false
        label.textAlignment = .center
        label.setContentCompressionResistancePriority(.required, for: .horizontal)
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: ChatMetrics.m),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -ChatMetrics.m),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            widthAnchor.constraint(greaterThanOrEqualToConstant: Metrics.tapTarget),
        ])
        isAccessibilityElement = true
        accessibilityTraits = .button
        accessibilityIdentifier = emoji == nil ? "chat.reactions.filter.all" : "chat.reactions.filter"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func configure(face: String, count: Int, spoken: String, traits: UITraitCollection) {
        self.face = face
        self.count = count
        accessibilityLabel = spoken
        label.font = Self.font(traits)
        draw()
    }

    func setPicked(_ picked: Bool, animated: Bool) {
        guard picked != self.picked || label.attributedText == nil else { return }
        self.picked = picked
        accessibilityTraits = picked ? [.button, .selected] : .button
        guard animated else { return draw() }
        // The words change in place as the selection arrives (ui-motion §3, "Selection").
        UIView.transition(with: label, duration: Motion.selectionLabelIn, options: [.transitionCrossDissolve, .allowUserInteraction]) {
            self.draw()
        }
    }

    private func draw() {
        let font = label.font ?? Self.font(traitCollection)
        let text = NSMutableAttributedString(string: face, attributes: [
            .font: font, .foregroundColor: picked ? Palette.ink : Palette.inkSecondary,
        ])
        text.append(NSAttributedString(string: " \(count.formatted())", attributes: [
            .font: font, .foregroundColor: Palette.inkSecondary,
        ]))
        label.attributedText = text
    }
}

/// One person's row in the reactions' card: picture, name, emoji (the user's own marked, a tap
/// takes it back). Made once per person and emoji, and configured again on every change, so the
/// shared avatar view keeps the picture it shows (`ChatAvatarView.show` draws only what changed).
final class ChatReactorRowView: UIControl {
    var onRemove: (String) -> Void = { _ in }
    /// Someone else's row: its menu, opened by a tap (Report…, Block). Nil: none.
    var menuItems: ((ChatReactors.Row) -> [UIMenuElement])?
    private let avatar = ChatAvatarView()
    private let name = UILabel()
    private let emoji = UILabel()
    private let mark = UIView()
    private var markWidth: NSLayoutConstraint!
    private var markHeight: NSLayoutConstraint!
    private var row: ChatReactors.Row?

    override init(frame: CGRect) {
        super.init(frame: frame)
        avatar.layer.cornerRadius = ChatReactionsCard.avatar / 2
        name.textColor = Palette.ink
        name.lineBreakMode = .byTruncatingTail
        emoji.textAlignment = .center
        emoji.setContentCompressionResistancePriority(.required, for: .horizontal)
        emoji.setContentHuggingPriority(.required, for: .horizontal)
        mark.isUserInteractionEnabled = false
        mark.layer.cornerCurve = .continuous
        mark.backgroundColor = Palette.accentOnPaper.withAlphaComponent(0.2)
        for v in [avatar, name, mark, emoji] {
            v.translatesAutoresizingMaskIntoConstraints = false
            v.isUserInteractionEnabled = false
            addSubview(v)
        }
        markWidth = mark.widthAnchor.constraint(equalToConstant: 36)
        markHeight = mark.heightAnchor.constraint(equalToConstant: 36)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(greaterThanOrEqualToConstant: Metrics.tapTarget + ChatMetrics.xs),
            avatar.leadingAnchor.constraint(equalTo: leadingAnchor, constant: ChatMetrics.l),
            avatar.centerYAnchor.constraint(equalTo: centerYAnchor),
            avatar.widthAnchor.constraint(equalToConstant: ChatReactionsCard.avatar),
            avatar.heightAnchor.constraint(equalToConstant: ChatReactionsCard.avatar),
            name.leadingAnchor.constraint(equalTo: avatar.trailingAnchor, constant: ChatMetrics.m),
            name.topAnchor.constraint(greaterThanOrEqualTo: topAnchor, constant: ChatMetrics.s),
            name.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor, constant: -ChatMetrics.s),
            name.centerYAnchor.constraint(equalTo: centerYAnchor),
            emoji.leadingAnchor.constraint(greaterThanOrEqualTo: name.trailingAnchor, constant: ChatMetrics.s),
            emoji.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -ChatMetrics.l),
            emoji.centerYAnchor.constraint(equalTo: centerYAnchor),
            mark.centerXAnchor.constraint(equalTo: emoji.centerXAnchor),
            mark.centerYAnchor.constraint(equalTo: emoji.centerYAnchor),
            markWidth, markHeight,
        ])
        isAccessibilityElement = true
        addAction(UIAction { [weak self] _ in
            guard let row = self?.row, row.isMine else { return }
            self?.onRemove(row.emoji)
        }, for: .touchUpInside)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func configure(_ row: ChatReactors.Row, title: String?, traits: UITraitCollection) {
        self.row = row
        avatar.show(row.person)
        name.text = row.isMine ? String(localized: "You") : row.person.name
        name.font = ChatMetrics.font(.body, traits: traits)
        name.numberOfLines = traits.preferredContentSizeCategory.isAccessibilityCategory ? 2 : 1
        emoji.text = row.emoji
        // The emoji grows with the text, up to a size that still fits its row beside a long name.
        emoji.font = UIFontMetrics(forTextStyle: .title3).scaledFont(
            for: .systemFont(ofSize: 20), maximumPointSize: ChatReactionsCard.emojiMax, compatibleWith: traits
        )
        // The user's own emoji's capsule: room around the emoji at every text size.
        let side = max(36, ceil(emoji.font.lineHeight) + 12)
        markWidth.constant = side
        markHeight.constant = side
        mark.layer.cornerRadius = side / 2
        mark.isHidden = !row.isMine
        accessibilityIdentifier = row.isMine ? "chat.reactions.mine" : "chat.reactions.row"
        if row.isMine {
            // The user's own: a tap takes it back, as a second pick on the quick reactions does.
            isUserInteractionEnabled = true
            accessibilityTraits = .button
            accessibilityLabel = "\(ChatReactors.spoken(row, title: title)), \(MessagesWording.removeReaction(row.emoji))"
            accessibilityCustomActions = [UIAccessibilityCustomAction(name: MessagesWording.removeReaction(row.emoji)) { [weak self] _ in
                self?.onRemove(row.emoji)
                return true
            }]
        } else {
            // Someone else's, named: a tap opens Report… and Block. The counts-only row stands
            // for people the store cannot name, so it has nobody to report.
            let offersMenu = menuItems != nil && row.person.id != ChatReactors.unnamed
            isUserInteractionEnabled = offersMenu
            accessibilityTraits = offersMenu ? .button : .staticText
            accessibilityLabel = ChatReactors.spoken(row, title: title)
            accessibilityCustomActions = nil
        }
        isContextMenuInteractionEnabled = !row.isMine && isUserInteractionEnabled
        showsMenuAsPrimaryAction = isContextMenuInteractionEnabled
    }

    override func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction, configurationForMenuAtLocation location: CGPoint
    ) -> UIContextMenuConfiguration? {
        guard let row, !row.isMine, row.person.id != ChatReactors.unnamed, let items = menuItems?(row), !items.isEmpty else { return nil }
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { _ in UIMenu(children: items) }
    }
}
#endif
