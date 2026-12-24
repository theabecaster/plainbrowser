#if os(iOS)
import BrowserCore
import DesignSystem
import PerfSignposts
import UIKit

/// The notifications' second chance (docs/research/notification-permission.md): one quiet line
/// over the composer, once per device, after a message the person sent has left while iOS has
/// never asked. A bell, who it is about ("Know when Ana replies."), Turn On (iOS's question) and ×.
/// In place, never a sheet or an alert; × is an answer and it does not come back.
final class ComposerNotificationsLine: UIView {
    var onTurnOn: () -> Void = {}
    var onClose: () -> Void = {}
    private let symbol = UIImageView(image: UIImage(systemName: "bell.badge"))
    private let label = UILabel()
    private let turnOn = UIButton(type: .system)
    private let close = UIButton(type: .system)

    override init(frame: CGRect) {
        super.init(frame: frame)
        symbol.tintColor = Palette.accentOnPaper
        symbol.contentMode = .center
        symbol.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .footnote, scale: .medium)
        symbol.setContentHuggingPriority(.required, for: .horizontal)
        symbol.isAccessibilityElement = false
        label.font = .preferredFont(forTextStyle: .footnote)
        label.adjustsFontForContentSizeCategory = true
        label.textColor = Palette.inkSecondary
        label.numberOfLines = 0
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        label.setContentHuggingPriority(.defaultLow, for: .horizontal)

        var on = UIButton.Configuration.plain()
        on.title = String(localized: "Turn On")
        on.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
            var attributes = attributes
            attributes.font = MessagesDesign.font(.footnote, weight: .semibold)
            return attributes
        }
        on.baseForegroundColor = Palette.accentOnPaper
        on.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: Spacing.s, bottom: 0, trailing: Spacing.s)
        turnOn.configuration = on
        turnOn.setContentHuggingPriority(.required, for: .horizontal)
        turnOn.setContentCompressionResistancePriority(.required, for: .horizontal)
        turnOn.accessibilityLabel = String(localized: "Turn On Notifications")
        turnOn.accessibilityIdentifier = "chat.notifications.turnOn"
        turnOn.addAction(UIAction { [weak self] _ in self?.onTurnOn() }, for: .primaryActionTriggered)

        var shut = UIButton.Configuration.plain()
        shut.image = UIImage(systemName: "xmark.circle.fill")
        shut.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(textStyle: .body)
        shut.baseForegroundColor = Palette.inkSecondary
        shut.contentInsets = .zero
        close.configuration = shut
        close.accessibilityLabel = String(localized: "Not Now")
        close.accessibilityIdentifier = "chat.notifications.close"
        close.addAction(UIAction { [weak self] _ in self?.onClose() }, for: .primaryActionTriggered)

        // Plain constraints, not a stack view: a wrapping label in a horizontal stack wrapped
        // after two words with room to spare.
        for view in [symbol, label, turnOn, close] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            symbol.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Spacing.s),
            symbol.centerYAnchor.constraint(equalTo: centerYAnchor),
            label.leadingAnchor.constraint(equalTo: symbol.trailingAnchor, constant: Spacing.s),
            label.topAnchor.constraint(greaterThanOrEqualTo: topAnchor, constant: Spacing.xs),
            label.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor, constant: -Spacing.xs),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            turnOn.leadingAnchor.constraint(greaterThanOrEqualTo: label.trailingAnchor, constant: Spacing.s),
            turnOn.centerYAnchor.constraint(equalTo: centerYAnchor),
            turnOn.heightAnchor.constraint(greaterThanOrEqualToConstant: 36),
            turnOn.topAnchor.constraint(greaterThanOrEqualTo: topAnchor),
            turnOn.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor),
            close.leadingAnchor.constraint(equalTo: turnOn.trailingAnchor),
            close.trailingAnchor.constraint(equalTo: trailingAnchor),
            close.centerYAnchor.constraint(equalTo: centerYAnchor),
            close.widthAnchor.constraint(equalToConstant: Metrics.tapTarget),
            close.heightAnchor.constraint(greaterThanOrEqualToConstant: 36),
            close.topAnchor.constraint(greaterThanOrEqualTo: topAnchor),
            close.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor),
        ])
        // As short as its tallest part allows.
        let fit = heightAnchor.constraint(equalToConstant: 0)
        fit.priority = .fittingSizeLevel
        fit.isActive = true
        accessibilityIdentifier = "chat.notifications"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// - Parameter name: the other person in a one-to-one conversation; nil for a group.
    func show(name: String?) {
        label.text = Self.line(name: name)
    }

    /// "Know when Ana replies." in a one-to-one conversation; a group's says it of the group.
    static func line(name: String?) -> String {
        if let name, !name.isEmpty { return String(localized: "Know when \(name) replies.") }
        return String(localized: "Know when the group replies.")
    }
}
#endif
