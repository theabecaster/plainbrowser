#if os(iOS)
import BrowserCore
import DesignSystem
import UIKit

/// The quick reactions a double tap on a message opens (Messages' tapback): one row of emoji on
/// a card just above the message (below it when there is no room), the user's own marked. A pick
/// reacts (again: takes it back) and closes; a tap anywhere else closes. No haptic: the reaction
/// shows on the message.
final class ChatTapbackView: UIView {
    var onPick: (String) -> Void = { _ in }
    var onDismiss: () -> Void = {}
    let card = UIView()
    private let row = UIStackView()
    private let catcher = UIControl()
    /// Each reaction's width: a full tap target, narrowed only where the row would not fit
    /// (the Duo's side pane: the heart was cut at the pane's edge, design review 2026-12-07).
    private var widths: [NSLayoutConstraint] = []

    init(emojis: [String], selected: String?) {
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
            button.translatesAutoresizingMaskIntoConstraints = false
            let width = button.widthAnchor.constraint(equalToConstant: Metrics.tapTarget)
            widths.append(width)
            NSLayoutConstraint.activate([width, button.heightAnchor.constraint(equalToConstant: Metrics.tapTarget)])
            row.addArrangedSubview(button)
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

    override func accessibilityPerformEscape() -> Bool {
        dismiss(animated: true)
        return true
    }

    /// Placed over `focus` (the message's bubble or photo) inside `container`.
    func show(over focus: UIView, in container: UIView, own: Bool) {
        frame = container.bounds
        autoresizingMask = [.flexibleWidth, .flexibleHeight]
        catcher.frame = bounds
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
        }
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

    func dismiss(animated: Bool) {
        guard superview != nil else { return }
        onDismiss()
        guard animated else { return removeFromSuperview() }
        UIView.animate(withDuration: Motion.popoverLeaveFade, animations: {
            self.card.alpha = 0
            if !Motion.prefersCrossfade { self.card.transform = CGAffineTransform(scaleX: Motion.popoverEndScale, y: Motion.popoverEndScale) }
        }, completion: { _ in self.removeFromSuperview() })
    }
}
#endif
