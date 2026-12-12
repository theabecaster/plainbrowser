#if os(iOS)
import BrowserCore
import DesignSystem
import UIKit

/// The people a group's composer offers after `@` (docs/research/group-mentions-design.md §3.2):
/// one paper card above the field, a row each (avatar, name, @username), up to
/// `FixedChoices.messagesMentionRows` before it scrolls. A tap or Return picks.
final class ComposerMentionList: UIView {
    var onPick: (ChatPerson) -> Void = { _ in }
    /// The tallest the card may be (a share of the conversation's height, set by the composer).
    var maxHeight: CGFloat = .greatestFiniteMagnitude {
        didSet { if maxHeight != oldValue { fit() } }
    }
    /// The card's height changed: its rows, the text size or `maxHeight`. A host that sizes the
    /// card's container itself (Site Comments' strip) follows, or the container clips the rows.
    var onHeight: (() -> Void)?

    private let scroll = UIScrollView()
    private let rows = UIStackView()
    private var height: NSLayoutConstraint!
    private(set) var people: [ChatPerson] = []
    /// The row a hardware keyboard's arrows have reached (Return picks it): the first until an
    /// arrow moves it. Drawn only once an arrow was used, so a touch screen shows no highlight.
    private(set) var highlighted = 0
    private(set) var arrowsUsed = false
    var scrollOffset: CGPoint { scroll.contentOffset }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = Palette.paperCard
        layer.cornerRadius = 16
        layer.cornerCurve = .continuous
        layer.borderWidth = 0.5
        layer.borderColor = Palette.paperHairline.cgColor
        clipsToBounds = true
        registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitAccessibilityContrast.self]) { (view: ComposerMentionList, _) in
            view.layer.borderColor = Palette.paperHairline.resolvedColor(with: view.traitCollection).cgColor
        }
        scroll.alwaysBounceVertical = false
        scroll.showsVerticalScrollIndicator = true
        rows.axis = .vertical
        for view in [scroll, rows] { view.translatesAutoresizingMaskIntoConstraints = false }
        addSubview(scroll)
        scroll.addSubview(rows)
        height = heightAnchor.constraint(equalToConstant: 0)
        height.priority = .required - 1
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: topAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            rows.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
            rows.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
            rows.leadingAnchor.constraint(equalTo: scroll.frameLayoutGuide.leadingAnchor),
            rows.trailingAnchor.constraint(equalTo: scroll.frameLayoutGuide.trailingAnchor),
            height,
        ])
        accessibilityIdentifier = "chat.mention.list"
        // A text size reaches the card before its rows' labels (the 2026-12-11 tier 1 measured
        // their old fonts both ways): the card gives its rows their fonts for the new size, then
        // measures them, in the same pass.
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (view: ComposerMentionList, _) in
            for row in view.rows.arrangedSubviews { (row as? MentionRow)?.setTextSize(view.traitCollection) }
            view.fit()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// Shows `people`, the first highlighted. Rows already there for the same people are kept,
    /// so typing more letters never rebuilds what stays. False when nothing changed.
    @discardableResult
    func show(_ people: [ChatPerson], reset: Bool = false) -> Bool {
        if people == self.people {
            // Reopening from hidden resets highlight and scroll even when the candidate rows did
            // not change (independent round 45, item 4).
            if isHidden || reset {
                highlighted = 0
                arrowsUsed = false
                markHighlight()
                scroll.contentOffset = .zero
            }
            return false
        }
        self.people = people
        let existing = rows.arrangedSubviews.compactMap { $0 as? MentionRow }
        var byID = [UUID: MentionRow]()
        for row in existing { byID[row.person.id] = row }
        for row in existing where !people.contains(where: { $0.id == row.person.id }) { row.removeFromSuperview() }
        for (index, person) in people.enumerated() {
            let row = byID[person.id] ?? MentionRow(person, traits: traitCollection)
            row.update(person)
            row.onTap = { [weak self] in self?.onPick(person) }
            if rows.arrangedSubviews.firstIndex(of: row) != index {
                row.removeFromSuperview()
                rows.insertArrangedSubview(row, at: index)
            }
        }
        highlighted = 0
        arrowsUsed = false
        markHighlight()
        fit()
        scroll.contentOffset = .zero
        return true
    }

    /// The arrows of a hardware keyboard: the highlight moves and stays in view.
    func move(by step: Int) {
        guard !people.isEmpty else { return }
        // The first arrow shows where Return stands before it moves anything.
        if arrowsUsed { highlighted = (highlighted + step + people.count) % people.count }
        arrowsUsed = true
        markHighlight()
        if let row = rows.arrangedSubviews[safe: highlighted] {
            scroll.scrollRectToVisible(row.frame, animated: false)
        }
    }

    var highlightedPerson: ChatPerson? { people[safe: highlighted] }

    private func markHighlight() {
        for (index, view) in rows.arrangedSubviews.enumerated() { (view as? MentionRow)?.isKeyHighlighted = arrowsUsed && index == highlighted }
    }

    /// The card's height: its rows up to the limit, never past `maxHeight` (then it scrolls).
    private func fit() {
        let fitted = fittedHeight(width: bounds.width)
        guard fitted != height.constant else { return }
        height.constant = fitted
        onHeight?()
    }

    /// The card's height for its rows at `width`: up to the limit, never past `maxHeight`.
    func fittedHeight(width: CGFloat) -> CGFloat {
        // Only the rows that show are measured: a 31-person group costs four.
        let rowHeights = rows.arrangedSubviews.prefix(FixedChoices.messagesMentionRows).map {
            $0.systemLayoutSizeFitting(CGSize(width: width, height: 0)).height
        }
        let shown = rowHeights.prefix(FixedChoices.messagesMentionRows).reduce(0, +)
        // At least one row whole, so the card never shows half a person.
        let limit = max(rowHeights.first ?? 0, maxHeight)
        return min(shown, limit).rounded(.up)
    }

    override func updateConstraints() {
        fit()
        super.updateConstraints()
    }
}

/// One person in the suggestions.
private final class MentionRow: UIControl {
    var onTap: () -> Void = {}
    private(set) var person: ChatPerson
    private let avatar = ChatAvatarView()
    private let name = UILabel()
    private let handle = UILabel()

    var isKeyHighlighted = false {
        didSet { if isKeyHighlighted != oldValue { setHighlightLook() } }
    }

    /// - Parameter traits: the card's, for the text size (`setTextSize`).
    init(_ person: ChatPerson, traits: UITraitCollection) {
        self.person = person
        super.init(frame: .zero)
        let side = CGFloat(FixedChoices.messagesMentionAvatar)
        avatar.layer.cornerRadius = side / 2
        name.textColor = Palette.ink
        handle.textColor = Palette.inkSecondary
        setTextSize(traits)
        for label in [name, handle] { label.numberOfLines = 1 }
        let text = UIStackView(arrangedSubviews: [name, handle])
        text.axis = .vertical
        text.spacing = 0
        let line = UIStackView(arrangedSubviews: [avatar, text])
        line.spacing = Spacing.m
        line.alignment = .center
        line.isUserInteractionEnabled = false
        line.translatesAutoresizingMaskIntoConstraints = false
        addSubview(line)
        NSLayoutConstraint.activate([
            avatar.widthAnchor.constraint(equalToConstant: side),
            avatar.heightAnchor.constraint(equalToConstant: side),
            line.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Spacing.m),
            line.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -Spacing.m),
            line.topAnchor.constraint(equalTo: topAnchor, constant: Spacing.s),
            line.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -Spacing.s),
            heightAnchor.constraint(greaterThanOrEqualToConstant: Metrics.tapTarget),
        ])
        // A plain control sends no primary action of its own: the tap is touch-up inside.
        addAction(UIAction { [weak self] _ in self?.onTap() }, for: .touchUpInside)
        isAccessibilityElement = true
        accessibilityTraits = .button
        accessibilityIdentifier = "chat.mention.row"
        update(person)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// The fonts for the card's text size. The card sets them when the size changes, before it
    /// measures, so a measure never reads the old size (the labels do not adjust on their own).
    func setTextSize(_ traits: UITraitCollection) {
        name.font = .preferredFont(forTextStyle: .body, compatibleWith: traits)
        handle.font = .preferredFont(forTextStyle: .footnote, compatibleWith: traits)
    }

    func update(_ person: ChatPerson) {
        self.person = person
        avatar.show(person)
        name.text = person.name
        handle.text = person.handleLine
        handle.isHidden = person.handleLine == nil
        accessibilityLabel = [person.name, person.handleLine].compactMap { $0 }.joined(separator: ", ")
    }

    override var isHighlighted: Bool {
        didSet { setHighlightLook() }
    }

    private func setHighlightLook() {
        // The press and the keyboard's place look the same: the row's own wash, no motion.
        backgroundColor = isHighlighted || isKeyHighlighted ? Palette.pressed : .clear
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}
#endif
