#if os(iOS)
import BrowserCore
import DesignSystem
import UIKit

/// The people a group's composer offers after `@` (docs/research/group-mentions-design.md §3.2):
/// one paper card above the field, a row each (avatar, name, @username), up to
/// `FixedChoices.messagesMentionRows` before it scrolls. A tap or Return picks.
///
/// A table: only the rows on screen exist, reused as it scrolls, so `@` with hundreds of friends
/// (or an arrow that wraps to the last of them) does a screenful of work on the main thread, not
/// a row for each person.
final class ComposerMentionList: UIView, UITableViewDataSource {
    var onPick: (ChatPerson) -> Void = { _ in }
    /// The tallest the card may be (a share of the conversation's height, set by the composer).
    var maxHeight: CGFloat = .greatestFiniteMagnitude {
        didSet { if maxHeight != oldValue { fit() } }
    }
    /// The card's height changed: its rows, the text size or `maxHeight`. A host that sizes the
    /// card's container itself (Site Comments' strip) follows, or the container clips the rows.
    var onHeight: (() -> Void)?

    private let table = UITableView(frame: .zero, style: .plain)
    /// Measures the first rows for the card's height (`fittedHeight`), never shown.
    private lazy var sizingRow = MentionRow(ChatPerson(id: UUID(), name: "", handle: ""), traits: traitCollection)
    private var height: NSLayoutConstraint!
    private(set) var people: [ChatPerson] = []
    /// The row a hardware keyboard's arrows have reached (Return picks it): the first until an
    /// arrow moves it. Drawn only once an arrow was used, so a touch screen shows no highlight.
    private(set) var highlighted = 0
    private(set) var arrowsUsed = false
    var scrollOffset: CGPoint { table.contentOffset }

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
        table.dataSource = self
        table.register(MentionCell.self, forCellReuseIdentifier: MentionCell.reuse)
        table.backgroundColor = .clear
        table.separatorStyle = .none
        table.allowsSelection = false
        table.alwaysBounceVertical = false
        table.showsVerticalScrollIndicator = true
        table.rowHeight = UITableView.automaticDimension
        table.estimatedRowHeight = Metrics.tapTarget + Spacing.s * 2
        table.contentInsetAdjustmentBehavior = .never
        table.sectionHeaderTopPadding = 0
        table.translatesAutoresizingMaskIntoConstraints = false
        addSubview(table)
        height = heightAnchor.constraint(equalToConstant: 0)
        height.priority = .required - 1
        NSLayoutConstraint.activate([
            table.topAnchor.constraint(equalTo: topAnchor),
            table.bottomAnchor.constraint(equalTo: bottomAnchor),
            table.leadingAnchor.constraint(equalTo: leadingAnchor),
            table.trailingAnchor.constraint(equalTo: trailingAnchor),
            height,
        ])
        accessibilityIdentifier = "chat.mention.list"
        // A text size reaches the card before its rows' labels (the 2026-12-11 tier 1 measured
        // their old fonts both ways): the card gives its rows their fonts for the new size, then
        // measures them, in the same pass.
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (view: ComposerMentionList, _) in
            view.sizingRow.setTextSize(view.traitCollection)
            for case let cell as MentionCell in view.table.visibleCells { cell.row.setTextSize(view.traitCollection) }
            view.table.reloadData()
            view.fit()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// Shows `people`, the first highlighted. The rows on screen are reused, so typing more
    /// letters never builds more than a screenful. False when nothing changed.
    @discardableResult
    func show(_ people: [ChatPerson], reset: Bool = false) -> Bool {
        if people == self.people {
            // Reopening from hidden resets highlight and scroll even when the candidate rows did
            // not change (independent round 45, item 4).
            if isHidden || reset {
                highlighted = 0
                arrowsUsed = false
                markHighlight()
                table.contentOffset = .zero
            }
            return false
        }
        self.people = people
        highlighted = 0
        arrowsUsed = false
        table.reloadData()
        fit()
        table.contentOffset = .zero
        return true
    }

    /// The arrows of a hardware keyboard: the highlight moves and stays in view.
    func move(by step: Int) {
        guard !people.isEmpty else { return }
        // The first arrow shows where Return stands before it moves anything.
        if arrowsUsed { highlighted = (highlighted + step + people.count) % people.count }
        arrowsUsed = true
        markHighlight()
        table.layoutIfNeeded()
        table.scrollToRow(at: IndexPath(row: highlighted, section: 0), at: .none, animated: false)
        markHighlight()
    }

    var highlightedPerson: ChatPerson? { people[safe: highlighted] }

    private func markHighlight() {
        for case let cell as MentionCell in table.visibleCells {
            cell.row.isKeyHighlighted = arrowsUsed && table.indexPath(for: cell)?.row == highlighted
        }
    }

    // MARK: Rows

    func numberOfSections(in tableView: UITableView) -> Int { 1 }

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { people.count }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: MentionCell.reuse, for: indexPath)
        guard let cell = cell as? MentionCell, let person = people[safe: indexPath.row] else { return cell }
        cell.row.setTextSize(traitCollection)
        cell.row.update(person)
        cell.row.onTap = { [weak self] in self?.onPick(person) }
        cell.row.isKeyHighlighted = arrowsUsed && indexPath.row == highlighted
        return cell
    }

    #if DEBUG
    /// The rows that exist: those on screen (and UIKit's few kept for reuse are not counted).
    var builtRowCountForTest: Int { table.visibleCells.count }
    /// The row views on screen, top to bottom.
    var visibleRowsForTest: [UIView] {
        table.indexPathsForVisibleRows?.sorted().compactMap { (table.cellForRow(at: $0) as? MentionCell)?.row } ?? []
    }
    /// Whether the highlighted person's row is on screen.
    var highlightedRowIsVisibleForTest: Bool {
        table.indexPathsForVisibleRows?.contains(IndexPath(row: highlighted, section: 0)) == true
    }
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
        let rowHeights = people.prefix(FixedChoices.messagesMentionRows).map { person -> CGFloat in
            sizingRow.update(person)
            return sizingRow.systemLayoutSizeFitting(
                CGSize(width: width, height: 0),
                withHorizontalFittingPriority: width > 0 ? .required : .fittingSizeLevel,
                verticalFittingPriority: .fittingSizeLevel
            ).height
        }
        let shown = rowHeights.reduce(0, +)
        // At least one row whole, so the card never shows half a person.
        let limit = max(rowHeights.first ?? 0, maxHeight)
        return min(shown, limit).rounded(.up)
    }

    override func updateConstraints() {
        fit()
        super.updateConstraints()
    }
}

/// A table cell holding one `MentionRow`: the row is the control (tap, VoiceOver); the cell only
/// places it.
private final class MentionCell: UITableViewCell {
    static let reuse = "mention"
    let row = MentionRow(ChatPerson(id: UUID(), name: "", handle: ""), traits: UITraitCollection.current)

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        backgroundColor = .clear
        selectionStyle = .none
        isAccessibilityElement = false
        row.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(row)
        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: contentView.topAnchor),
            row.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
            row.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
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
