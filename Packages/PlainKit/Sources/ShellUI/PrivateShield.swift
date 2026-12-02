#if canImport(UIKit)
import BrowserCore
import DesignSystem
import UIKit

/// What covers a window's private tabs (docs/state-rules.md, "Private lock"): the private Night,
/// drawn dark in both appearances, with the private mark in Horizon, the look of the private
/// start screen.
/// - `cover`: the mark alone, put up as the app stops being active, so the system's snapshot (the
///   app switcher) shows nothing of the private tabs.
/// - `locked`: Safari's locked screen: "Private Browsing is Locked", Unlock with Face ID (Touch ID,
///   Optic ID, or Unlock with the passcode) and Leave Private.
/// It sits on top of the window, over sheets and the switcher, and takes every touch.
final class PrivateShield: UIView {
    enum Look: Equatable { case cover, locked }

    var onUnlock: (() -> Void)?
    var onLeave: (() -> Void)?
    private(set) var look: Look = .cover

    private let mark = UIImageView()
    private let title = UILabel()
    private let unlockButton = UIButton(type: .system)
    private let leaveButton = UIButton(type: .system)
    private let controls = UIStackView()
    private let glow = CAGradientLayer()

    override init(frame: CGRect) {
        super.init(frame: frame)
        overrideUserInterfaceStyle = .dark
        backgroundColor = Palette.privateBackground
        accessibilityIdentifier = "privateShield"
        accessibilityViewIsModal = true

        // The private start screen's dawn, low at the bottom.
        glow.colors = [Palette.privateGlow.withAlphaComponent(0).cgColor, Palette.privateGlow.cgColor]
        glow.startPoint = CGPoint(x: 0.5, y: 0.55)
        glow.endPoint = CGPoint(x: 0.5, y: 1)
        layer.addSublayer(glow)

        mark.image = UIImage(systemName: "hand.raised.fill")
        mark.tintColor = Palette.privateAccent
        mark.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .largeTitle, scale: .large)
        mark.contentMode = .center
        mark.isAccessibilityElement = false

        title.text = PrivateLockRules.lockedTitle
        title.font = UIFont.preferredFont(forTextStyle: .title3).withWeight(.semibold)
        title.adjustsFontForContentSizeCategory = true
        title.textColor = Palette.privateGlyph
        title.textAlignment = .center
        title.numberOfLines = 0
        title.accessibilityTraits = .header

        var unlock = UIButton.Configuration.filled()
        unlock.cornerStyle = .capsule
        unlock.baseBackgroundColor = Palette.privateSelection
        unlock.baseForegroundColor = Palette.privateSelectionInk
        unlock.imagePadding = 8
        unlock.contentInsets = NSDirectionalEdgeInsets(top: 12, leading: 22, bottom: 12, trailing: 22)
        unlock.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
            var attributes = attributes
            attributes.font = UIFont.preferredFont(forTextStyle: .body).withWeight(.semibold)
            return attributes
        }
        unlockButton.configuration = unlock
        unlockButton.accessibilityIdentifier = "privateLock.unlock"
        unlockButton.addAction(UIAction { [weak self] _ in self?.onUnlock?() }, for: .primaryActionTriggered)

        var leave = UIButton.Configuration.plain()
        leave.title = "Leave Private"
        leave.baseForegroundColor = Palette.privateInactiveTitle
        leave.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
            var attributes = attributes
            attributes.font = UIFont.preferredFont(forTextStyle: .subheadline)
            return attributes
        }
        leaveButton.configuration = leave
        leaveButton.accessibilityIdentifier = "privateLock.leave"
        leaveButton.addAction(UIAction { [weak self] _ in self?.onLeave?() }, for: .primaryActionTriggered)

        controls.axis = .vertical
        controls.alignment = .center
        controls.spacing = Spacing.s
        controls.addArrangedSubview(title)
        controls.setCustomSpacing(Spacing.l, after: title)
        controls.addArrangedSubview(unlockButton)
        controls.addArrangedSubview(leaveButton)

        let stack = UIStackView(arrangedSubviews: [mark, controls])
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = Spacing.l
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: safeAreaLayoutGuide.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: safeAreaLayoutGuide.centerYAnchor),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: safeAreaLayoutGuide.leadingAnchor, constant: Spacing.l),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: safeAreaLayoutGuide.trailingAnchor, constant: -Spacing.l),
        ])
        set(.cover, biometry: .none)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        glow.frame = bounds
        CATransaction.commit()
    }

    /// The cover (the mark alone) or the locked screen, with the button named for `biometry`.
    func set(_ look: Look, biometry: PrivateLockBiometry) {
        self.look = look
        // The cover keeps the controls' room, so the mark stays put as the locked screen takes
        // its place.
        controls.alpha = look == .cover ? 0 : 1
        controls.isUserInteractionEnabled = look == .locked
        unlockButton.configuration?.title = PrivateLockRules.unlockTitle(biometry)
        unlockButton.configuration?.image = UIImage(systemName: PrivateLockRules.unlockSymbol(biometry))
        // The cover is one element ("Private tabs hidden"); the locked screen reads its title
        // and buttons.
        isAccessibilityElement = look == .cover
        accessibilityLabel = look == .cover ? "Private tabs hidden" : nil
    }

    /// An unlock is asking: the button waits for it.
    func setUnlocking(_ unlocking: Bool) {
        unlockButton.isEnabled = !unlocking
    }
}

private extension UIFont {
    func withWeight(_ weight: UIFont.Weight) -> UIFont {
        let traits = [UIFontDescriptor.TraitKey.weight: weight]
        let descriptor = fontDescriptor.addingAttributes([.traits: traits])
        return UIFont(descriptor: descriptor, size: 0)
    }
}
#endif
