#if os(iOS)
import BrowserCore
import DesignSystem
import UIKit

/// The people a group's composer offers after `@` (docs/research/group-mentions-design.md §3.2):
/// one paper card above the field, a row each (avatar, name, @username), up to
/// `FixedChoices.messagesMentionRows` before it scrolls. A tap or Return picks.
final class ComposerMentionList: UIView, UIScrollViewDelegate {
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
    /// The rows built, for the first people in order (`FixedChoices.messagesMentionRowsBuilt` at a
    /// time): the rest are built as the list scrolls near its end or the arrows reach them.
    private var built: [MentionRow] = []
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
        scroll.delegate = self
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
            for row in view.built { row.setTextSize(view.traitCollection) }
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
        // Diffed by id, in one pass each way: a row that stays is kept (typing more letters
        // never rebuilds it), the others go.
        let wanted = Set(people.prefix(FixedChoices.messagesMentionRowsBuilt).map(\.id))
        var byID = [UUID: MentionRow]()
        for row in built {
            if wanted.contains(row.person.id) { byID[row.person.id] = row } else { row.removeFromSuperview() }
        }
        built = []
        build(upTo: FixedChoices.messagesMentionRowsBuilt, reusing: byID)
        highlighted = 0
        arrowsUsed = false
        markHighlight()
        fit()
        scroll.contentOffset = .zero
        return true
    }

    /// Builds the rows for `people` up to `count` (at most all of them), in order after those
    /// already built; `reusing` holds rows kept from the people shown before.
    private func build(upTo count: Int, reusing byID: [UUID: MentionRow] = [:]) {
        let end = min(count, people.count)
        guard built.count < end else { return }
        for index in built.count ..< end {
            let person = people[index]
            let row = byID[person.id] ?? MentionRow(person, traits: traitCollection)
            row.update(person)
            row.onTap = { [weak self] in self?.onPick(person) }
            if rows.arrangedSubviews[safe: index] !== row {
                row.removeFromSuperview()
                rows.insertArrangedSubview(row, at: index)
            }
            built.append(row)
        }
        markHighlight()
    }

    /// Near the end of the rows built, the next ones are built before they come into view.
    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        // Only a scroll away from the top: setting the offset back to zero builds nothing.
        guard built.count < people.count, scrollView.contentOffset.y > 0 else { return }
        let left = scrollView.contentSize.height - scrollView.contentOffset.y - scrollView.bounds.height
        if left < scrollView.bounds.height { build(upTo: built.count + FixedChoices.messagesMentionRowsBuilt) }
    }

    /// The arrows of a hardware keyboard: the highlight moves and stays in view.
    func move(by step: Int) {
        guard !people.isEmpty else { return }
        // The first arrow shows where Return stands before it moves anything.
        if arrowsUsed { highlighted = (highlighted + step + people.count) % people.count }
        arrowsUsed = true
        if highlighted >= built.count {
            build(upTo: highlighted + FixedChoices.messagesMentionRowsBuilt)
            rows.layoutIfNeeded()
        }
        markHighlight()
        if let row = rows.arrangedSubviews[safe: highlighted] {
            scroll.scrollRectToVisible(row.frame, animated: false)
        }
    }

    var highlightedPerson: ChatPerson? { people[safe: highlighted] }

    private func markHighlight() {
        for (index, row) in built.enumerated() { row.isKeyHighlighted = arrowsUsed && index == highlighted }
    }

    #if DEBUG
    var builtRowCountForTest: Int { built.count }
    #endif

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
