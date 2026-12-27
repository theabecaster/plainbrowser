#if canImport(UIKit)
import BrowserCore
import DesignSystem
import UIKit

/// What covers a window's private tabs (docs/state-rules.md, "Private lock"): the private Coal,
/// drawn dark in both appearances, with the private mark in Coal's ink in a soft glowing disc and
/// the private start screen's glow low at the bottom.
/// - `cover`: the disc alone, put up as the app stops being active, so the system's snapshot (the
///   app switcher) shows nothing of the private tabs.
/// - `locked`: Safari's locked screen, "Buttons low": the disc, "Private Browsing is Locked" and
///   how many tabs wait behind it in the upper middle; a wide Unlock with Face ID (Touch ID,
///   Optic ID, or Unlock with the passcode) and Leave Private low, in thumb reach.
/// The disc sits in the same place in both, so the cover turns into the locked screen without a
/// jump. One centered column, capped in a wide window. It sits on top of the window, over
/// sheets and the switcher, and takes every touch.
final class PrivateShield: UIView {
    enum Look: Equatable { case cover, locked }

    var onUnlock: (() -> Void)?
    var onLeave: (() -> Void)?
    private(set) var look: Look = .cover

    private let disc = UIView()
    private let mark = UIImageView()
    private let title = UILabel()
    private let count = UILabel()
    private let unlockButton = UIButton(type: .system)
    private let leaveButton = UIButton(type: .system)
    private let words = UIStackView()
    private let controls = UIStackView()
    private let glow = CAGradientLayer()
    private var discSize: NSLayoutConstraint?

    override init(frame: CGRect) {
        super.init(frame: frame)
        setPrivateLook(true)
        Paper.apply(to: self, private: true)
        accessibilityIdentifier = "privateShield"
        accessibilityViewIsModal = true

        // The private start screen's glow, low at the bottom, under the buttons.
        glow.colors = [Palette.privateGlow.withAlphaComponent(0).cgColor, Palette.privateGlow.cgColor]
        glow.startPoint = CGPoint(x: 0.5, y: 0.5)
        glow.endPoint = CGPoint(x: 0.5, y: 1)
        layer.addSublayer(glow)

        // The mark in a soft disc of its own light: Coal's ink, faint, with a glow around it.
        disc.backgroundColor = Palette.privateAccent.withAlphaComponent(0.12)
        disc.layer.borderColor = Palette.privateAccent.withAlphaComponent(0.1).cgColor
        disc.layer.borderWidth = 0.5
        disc.layer.shadowColor = Palette.privateAccent.cgColor
        disc.layer.shadowOpacity = 0.32
        disc.layer.shadowRadius = 28
        disc.layer.shadowOffset = .zero
        disc.isAccessibilityElement = false
        // Its own colour, not a tint: UIKit's Increase Contrast copy of the tint can come out blue.
        mark.image = UIImage(glyph: .privateMark)?.withTintColor(Palette.privateAccent, renderingMode: .alwaysOriginal)
        mark.contentMode = .center
        mark.translatesAutoresizingMaskIntoConstraints = false
        disc.addSubview(mark)

        title.text = PrivateLockRules.lockedTitle
        title.textColor = Palette.privateGlyph
        title.textAlignment = .center
        title.accessibilityTraits = .header

        count.textColor = Palette.privateInactiveTitle
        count.textAlignment = .center
        count.numberOfLines = 0

        words.axis = .vertical
        words.alignment = .center
        words.spacing = Spacing.xs
        words.addArrangedSubview(title)
        words.addArrangedSubview(count)

        var unlock = UIButton.Configuration.filled()
        unlock.cornerStyle = .capsule
        unlock.baseBackgroundColor = Palette.privateSelection
        unlock.baseForegroundColor = Palette.privateSelectionInk
        unlock.imagePadding = 8
        unlock.contentInsets = NSDirectionalEdgeInsets(top: 15, leading: 22, bottom: 15, trailing: 22)
        unlock.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { [weak self] attributes in
            var attributes = attributes
            attributes.font = UIFont.preferredFont(forTextStyle: .body, compatibleWith: self?.textTraits).withWeight(.semibold)
            return attributes
        }
        unlockButton.configuration = unlock
        unlockButton.accessibilityIdentifier = "privateLock.unlock"
        unlockButton.addAction(UIAction { [weak self] _ in self?.onUnlock?() }, for: .primaryActionTriggered)

        var leave = UIButton.Configuration.plain()
        leave.title = String(localized: "Leave Private")
        leave.baseForegroundColor = Palette.privateGlyph.withAlphaComponent(0.65)
        leave.contentInsets = NSDirectionalEdgeInsets(top: 12, leading: 16, bottom: 12, trailing: 16)
        leave.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { [weak self] attributes in
            var attributes = attributes
            attributes.font = UIFont.preferredFont(forTextStyle: .body, compatibleWith: self?.textTraits)
            return attributes
        }
        leaveButton.configuration = leave
        leaveButton.accessibilityIdentifier = "privateLock.leave"
        leaveButton.addAction(UIAction { [weak self] _ in self?.onLeave?() }, for: .primaryActionTriggered)

        controls.axis = .vertical
        controls.alignment = .fill
        controls.spacing = Spacing.xs
        controls.addArrangedSubview(unlockButton)
        controls.addArrangedSubview(leaveButton)
        // At the largest text sizes the buttons keep their whole words; the title gives way first.
        for button in [unlockButton, leaveButton] {
            button.setContentCompressionResistancePriority(.defaultHigh + 1, for: .vertical)
        }

        for view in [disc, words, controls] as [UIView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        layOut()
        set(.cover, biometry: .none, tabCount: 0)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// One column down the middle (`FixedChoices.privateLockColumnWidth` at most): the disc's
    /// centre at a fixed share of the height (`privateLockMarkHeight`), the words under it, the
    /// buttons at the bottom. In a short window (a phone on its side) the disc and the words give
    /// way upward before they would touch the buttons.
    private func layOut() {
        let safe = safeAreaLayoutGuide
        let column = UILayoutGuide()
        addLayoutGuide(column)
        let above = UILayoutGuide()
        addLayoutGuide(above)
        let width = column.widthAnchor.constraint(equalToConstant: FixedChoices.privateLockColumnWidth)
        width.priority = .defaultHigh
        let markHeight = above.heightAnchor.constraint(equalTo: safe.heightAnchor, multiplier: FixedChoices.privateLockMarkHeight)
        markHeight.priority = .defaultHigh
        let markPlace = disc.centerYAnchor.constraint(equalTo: above.bottomAnchor)
        // Below the words' and the buttons' own hold on their height, or they are cut instead of
        // the disc moving up.
        markPlace.priority = .defaultHigh - 1
        let discSize = disc.widthAnchor.constraint(equalToConstant: 88)
        self.discSize = discSize
        // Centred on the window, not its safe area: the Duo's outer screen has a side inset
        // (the status bar's column) that would push the column off the middle. The safe area
        // still bounds it.
        let middle = column.centerXAnchor.constraint(equalTo: centerXAnchor)
        middle.priority = .defaultHigh
        NSLayoutConstraint.activate([
            middle,
            column.leadingAnchor.constraint(greaterThanOrEqualTo: safe.leadingAnchor, constant: Spacing.xl),
            column.trailingAnchor.constraint(lessThanOrEqualTo: safe.trailingAnchor, constant: -Spacing.xl),
            width,
            column.topAnchor.constraint(equalTo: safe.topAnchor),
            column.bottomAnchor.constraint(equalTo: safe.bottomAnchor, constant: -Spacing.l),

            above.topAnchor.constraint(equalTo: safe.topAnchor),
            markHeight,
            markPlace,
            disc.topAnchor.constraint(greaterThanOrEqualTo: column.topAnchor, constant: Spacing.m),
            disc.centerXAnchor.constraint(equalTo: column.centerXAnchor),
            discSize,
            disc.heightAnchor.constraint(equalTo: disc.widthAnchor),
            mark.centerXAnchor.constraint(equalTo: disc.centerXAnchor),
            mark.centerYAnchor.constraint(equalTo: disc.centerYAnchor),

            words.topAnchor.constraint(equalTo: disc.bottomAnchor, constant: Spacing.xl),
            words.leadingAnchor.constraint(equalTo: column.leadingAnchor),
            words.trailingAnchor.constraint(equalTo: column.trailingAnchor),
            words.bottomAnchor.constraint(lessThanOrEqualTo: controls.topAnchor, constant: -Spacing.xl),

            controls.leadingAnchor.constraint(equalTo: column.leadingAnchor),
            controls.trailingAnchor.constraint(equalTo: column.trailingAnchor),
            controls.bottomAnchor.constraint(equalTo: column.bottomAnchor),
        ])
        sizeDisc()
        sizeWords()
        registerForTraitChanges([UITraitVerticalSizeClass.self, UITraitPreferredContentSizeCategory.self]) { (self: Self, _: UITraitCollection) in
            self.sizeDisc()
            self.sizeWords()
        }
    }

    /// The text size of the words and the buttons: the user's, up to the largest that leaves room
    /// for both buttons where the height is short (a phone on its side).
    private var textTraits: UITraitCollection {
        UITraitCollection(preferredContentSizeCategory: textIsCapped ? .extraExtraExtraLarge : traitCollection.preferredContentSizeCategory)
    }

    private var textIsCapped: Bool {
        traitCollection.verticalSizeClass == .compact && traitCollection.preferredContentSizeCategory > .extraExtraExtraLarge
    }

    private func sizeWords() {
        title.font = UIFont.preferredFont(forTextStyle: .title2, compatibleWith: textTraits).withWeight(.semibold)
        // Where the size is capped there is no room for a second line.
        title.numberOfLines = textIsCapped ? 1 : 0
        title.adjustsFontSizeToFitWidth = textIsCapped
        title.minimumScaleFactor = textIsCapped ? 0.6 : 0
        count.font = UIFont.preferredFont(forTextStyle: .subheadline, compatibleWith: textTraits)
        // The button sizes its symbol by the app's text size, not by its title's.
        unlockButton.configuration?.preferredSymbolConfigurationForImage = textIsCapped
            ? UIImage.SymbolConfiguration(font: UIFont.preferredFont(forTextStyle: .body, compatibleWith: textTraits)) : nil
        unlockButton.setNeedsUpdateConfiguration()
        leaveButton.setNeedsUpdateConfiguration()
    }

    /// A smaller disc where the height is short (a phone on its side).
    private func sizeDisc() {
        let side: CGFloat = traitCollection.verticalSizeClass == .compact ? 64 : 88
        discSize?.constant = side
        disc.layer.cornerRadius = side / 2
        mark.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: side * 0.42, weight: .medium)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        glow.frame = bounds
        disc.layer.shadowPath = UIBezierPath(ovalIn: disc.bounds).cgPath
        CATransaction.commit()
    }

    /// The cover (the disc alone) or the locked screen, with the button named for `biometry` and
    /// the count of the window's private tabs.
    func set(_ look: Look, biometry: PrivateLockBiometry, tabCount: Int) {
        self.look = look
        // The cover keeps the words' and the buttons' room, so the disc stays put as the locked
        // screen takes its place.
        words.alpha = look == .cover ? 0 : 1
        controls.alpha = look == .cover ? 0 : 1
        controls.isUserInteractionEnabled = look == .locked
        count.text = PrivateLockRules.hiddenTabs(tabCount)
        count.isHidden = tabCount == 0
        unlockButton.configuration?.title = PrivateLockRules.unlockTitle(biometry)
        unlockButton.configuration?.image = UIImage(systemName: PrivateLockRules.unlockSymbol(biometry))
        // The cover is one element ("Private tabs hidden"); the locked screen reads its title,
        // its count and its buttons.
        isAccessibilityElement = look == .cover
        accessibilityLabel = look == .cover ? String(localized: "Private tabs hidden") : nil
    }

    /// The disc, the words and the buttons fade in on the Coal, which is already opaque
    /// (`Motion.privateUncover`): the locked screen arriving while the user moves to private.
    func fadeContentsIn() {
        let parts: [UIView] = [disc, words, controls]
        let targets = parts.map(\.alpha)
        parts.forEach { $0.alpha = 0 }
        Motion.animate(Motion.privateUncover) {
            for (part, alpha) in zip(parts, targets) { part.alpha = alpha }
        }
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
