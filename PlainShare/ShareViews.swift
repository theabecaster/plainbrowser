import DesignSystem
import Messages
import UIKit

/// The link being shared: its title (or the text) and its site, on a paper card.
final class LinkPreviewView: UIView {
    private let symbol = UIImageView()
    private let title = UILabel()
    private let detail = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = Palette.paperCard
        layer.cornerRadius = Radius.large
        layer.cornerCurve = .continuous
        symbol.tintColor = Palette.inkSecondary
        symbol.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .title3)
        symbol.setContentHuggingPriority(.required, for: .horizontal)
        symbol.setContentCompressionResistancePriority(.required, for: .horizontal)
        title.font = .preferredFont(forTextStyle: .subheadline).bold
        title.textColor = Palette.textPrimary
        title.numberOfLines = 2
        detail.font = .preferredFont(forTextStyle: .footnote)
        detail.textColor = Palette.textSecondary
        for l in [title, detail] {
            l.adjustsFontForContentSizeCategory = true
            l.setContentCompressionResistancePriority(.required, for: .vertical)
        }
        let text = UIStackView(arrangedSubviews: [title, detail])
        text.axis = .vertical
        text.spacing = Spacing.xxs
        let row = UIStackView(arrangedSubviews: [symbol, text])
        row.alignment = .center
        row.spacing = Spacing.m
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: topAnchor, constant: Spacing.m),
            row.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -Spacing.m),
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Spacing.m),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Spacing.m),
        ])
        isAccessibilityElement = true
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func show(_ content: HandoffRecord.Content) {
        isHidden = content.isEmpty
        if let url = content.url {
            let host = url.host().map { $0.hasPrefix("www.") ? String($0.dropFirst(4)) : $0 } ?? url.absoluteString
            symbol.image = UIImage(systemName: "link")
            title.text = content.title ?? host
            detail.text = content.title == nil ? url.path().count > 1 ? url.path() : nil : host
        } else {
            symbol.image = UIImage(systemName: "text.quote")
            title.text = content.text
            detail.text = nil
        }
        detail.isHidden = detail.text == nil
        accessibilityLabel = [title.text, detail.text].compactMap { $0 }.joined(separator: ", ")
    }
}

/// One conversation in the picker: avatar, name, handle or size, and its check when picked.
final class TargetCell: UITableViewCell {
    private let avatar = UIImageView()
    private let monogram = UILabel()
    private let name = UILabel()
    private let detail = UILabel()
    private let check = UIImageView()
    private(set) var avatarName: String?

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        backgroundColor = .clear
        let size = ShareChoices.avatarSize
        avatar.backgroundColor = Palette.iconLetterFill
        avatar.layer.cornerRadius = size / 2
        avatar.clipsToBounds = true
        avatar.contentMode = .scaleAspectFill
        avatar.tintColor = Palette.inkSecondary
        monogram.font = .systemFont(ofSize: 17, weight: .semibold)
        monogram.textColor = Palette.inkSecondary
        monogram.textAlignment = .center
        monogram.translatesAutoresizingMaskIntoConstraints = false
        avatar.addSubview(monogram)
        name.font = .preferredFont(forTextStyle: .body)
        name.textColor = Palette.textPrimary
        // A name is what the pick is made by: it wraps before it is cut.
        name.numberOfLines = 2
        detail.font = .preferredFont(forTextStyle: .footnote)
        detail.textColor = Palette.textSecondary
        for l in [name, detail] { l.adjustsFontForContentSizeCategory = true }
        check.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .title3)
        check.setContentHuggingPriority(.required, for: .horizontal)
        check.setContentCompressionResistancePriority(.required, for: .horizontal)
        let text = UIStackView(arrangedSubviews: [name, detail])
        text.axis = .vertical
        text.spacing = Spacing.xxs
        let row = UIStackView(arrangedSubviews: [avatar, text, check])
        row.alignment = .center
        row.spacing = Spacing.m
        row.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(row)
        let guide = contentView.layoutMarginsGuide
        NSLayoutConstraint.activate([
            avatar.widthAnchor.constraint(equalToConstant: size),
            avatar.heightAnchor.constraint(equalToConstant: size),
            monogram.centerXAnchor.constraint(equalTo: avatar.centerXAnchor),
            monogram.centerYAnchor.constraint(equalTo: avatar.centerYAnchor),
            row.topAnchor.constraint(equalTo: contentView.topAnchor, constant: Spacing.s),
            row.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -Spacing.s),
            row.leadingAnchor.constraint(equalTo: guide.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: guide.trailingAnchor),
            contentView.heightAnchor.constraint(greaterThanOrEqualToConstant: Metrics.rowHeight),
        ])
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func show(_ target: ShareTarget, picked: Bool, avatar image: UIImage?) {
        avatarName = target.avatar
        name.text = target.title
        detail.text = target.detail
        if let image {
            setAvatar(image)
        } else {
            avatar.image = target.isGroup ? UIImage(systemName: "person.2.fill")?.applyingSymbolConfiguration(.init(scale: .small)) : nil
            avatar.contentMode = .center
            monogram.text = target.isGroup ? nil : target.title.first.map { String($0).uppercased() }
        }
        setPicked(picked, animated: false)
        accessibilityLabel = target.title + ", " + target.detail
    }

    func setAvatar(_ image: UIImage) {
        avatar.image = image
        avatar.contentMode = .scaleAspectFill
        monogram.text = nil
    }

    /// Picked shows as a filled check; the change is the symbol's own replace, so it reads as one
    /// control changing state.
    func setPicked(_ picked: Bool, animated: Bool) {
        let image = UIImage(systemName: picked ? "checkmark.circle.fill" : "circle")
        check.tintColor = picked ? Palette.accent : Palette.inkDisabled
        if animated, !UIAccessibility.isReduceMotionEnabled {
            check.setSymbolImage(image ?? UIImage(), contentTransition: .replace)
        } else {
            check.image = image
        }
        accessibilityTraits = picked ? [.button, .selected] : .button
    }
}

/// What the last Send could not do, above the link: a symbol in the failure's color and the
/// sentence, while the picker stays for the picks that can be tried again.
final class NoticeView: UIView {
    private let symbol = UIImageView(image: UIImage(systemName: "exclamationmark.circle.fill"))
    let label = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        symbol.tintColor = Palette.messageFailed
        symbol.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .subheadline)
        symbol.setContentHuggingPriority(.required, for: .horizontal)
        symbol.setContentCompressionResistancePriority(.required, for: .horizontal)
        label.font = .preferredFont(forTextStyle: .subheadline)
        label.adjustsFontForContentSizeCategory = true
        label.textColor = Palette.textPrimary
        label.numberOfLines = 0
        let row = UIStackView(arrangedSubviews: [symbol, label])
        row.alignment = .firstBaseline
        row.spacing = Spacing.s
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: topAnchor),
            row.bottomAnchor.constraint(equalTo: bottomAnchor),
            row.leadingAnchor.constraint(equalTo: leadingAnchor),
            row.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
        isAccessibilityElement = true
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func show(_ text: String?) {
        isHidden = text == nil
        label.text = text
        accessibilityLabel = text
    }
}

/// The states with no picker: signed out, nothing to send to, and the outcome.
final class StatusView: UIView {
    struct Model {
        var symbol: String
        var text: String
        var action: (title: String, run: () -> Void)?
    }

    private let symbol = UIImageView()
    private let label = UILabel()
    private let button = UIButton(configuration: .borderedProminent())
    private var run: (() -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        symbol.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 40, weight: .regular)
        symbol.contentMode = .center
        label.font = .preferredFont(forTextStyle: .body)
        label.adjustsFontForContentSizeCategory = true
        label.textColor = Palette.textPrimary
        label.textAlignment = .center
        label.numberOfLines = 0
        button.configuration?.cornerStyle = .capsule
        button.configuration?.buttonSize = .large
        button.addAction(UIAction { [weak self] _ in self?.run?() }, for: .primaryActionTriggered)
        let stack = UIStackView(arrangedSubviews: [symbol, label, button])
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = Spacing.l
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            stack.topAnchor.constraint(greaterThanOrEqualTo: topAnchor, constant: Spacing.l),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Spacing.l),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Spacing.l),
        ])
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func show(_ model: Model?, tinted: Bool = false) {
        isHidden = model == nil
        guard let model else { return }
        symbol.tintColor = tinted ? Palette.accent : Palette.inkSecondary
        let image = UIImage(systemName: model.symbol) ?? UIImage()
        if tinted, !UIAccessibility.isReduceMotionEnabled {
            symbol.image = image
            symbol.addSymbolEffect(.bounce, options: .nonRepeating)
        } else {
            symbol.image = image
        }
        label.text = model.text
        button.isHidden = model.action == nil
        button.configuration?.title = model.action?.title
        run = model.action?.run
    }
}

private extension UIFont {
    var bold: UIFont {
        fontDescriptor.withSymbolicTraits(.traitBold).map { UIFont(descriptor: $0, size: 0) } ?? self
    }
}
