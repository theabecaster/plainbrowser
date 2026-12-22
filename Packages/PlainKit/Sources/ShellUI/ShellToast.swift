#if canImport(UIKit)
import BrowserCore
import DesignSystem
import PerfSignposts
import UIKit

/// A short message over the chrome, with at most one button: "Reopen Tab" after a close, a
/// finished or failed download, a link opened in the background (docs/ui-reference.md: controls
/// show only while they apply). It goes away by itself after `FixedChoices.toastDuration`.
final class ShellToast: UIView {
    private let glass = Glass.makeView(shape: .capsule, interactive: true)
    private let label = UILabel()
    private let button = ToastButton(type: .system)
    private var action: (() -> Void)?
    private var duration = FixedChoices.toastDuration
    /// A message about a named thing ("notes.zip" in "notes.zip downloaded"): one line where it
    /// fits, else the name on a line of its own (cut in its middle if it must be) and the words
    /// before and after it on theirs, never a break inside them (`show(name:in:)`). The sentence
    /// is one localized string, so a language puts the name where its grammar wants it. Nil for a
    /// plain message.
    private var parts: (name: String, sentence: String)?
    /// A plain message's shorter form, shown where the message would take more than two lines at
    /// the toast's width (the narrowest phones): a toast is never cut (`show(_:orShorter:)`).
    private var shorter: (full: String, short: String)?
    private var hideTask: Task<Void, Never>?
    private(set) var isShowing = false
    /// What it says now (nil once hidden).
    var message: String? { isShowing ? label.text : nil }
    /// Runs as a toast starts to show (the Dark Pages suggestion gives way to it).
    var willShow: (() -> Void)?
    /// Runs when the toast's layout visibility changes: before layout on show and once hidden (so
    /// the host ties the low toast to the keyboard guide only while it shows).
    var placementChanged: (() -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        addSubview(glass)
        label.font = UIFont.preferredFont(forTextStyle: .subheadline)
        label.adjustsFontForContentSizeCategory = true
        label.textColor = Palette.textPrimary
        // Two lines where one doesn't fit the pill's width ("Passkeys aren't available in Plain
        // yet. Use your password." on the narrowest iPhone), never cut in the middle of a word.
        label.numberOfLines = 2
        label.lineBreakMode = .byTruncatingTail
        // A word that can't fit the line beside the button at the largest text sizes on the
        // narrowest phones ("blocked" beside Open on an iPhone SE) is drawn a little smaller, as
        // the pill's site name is, rather than cut.
        label.adjustsFontSizeToFitWidth = true
        label.minimumScaleFactor = 0.8
        glass.contentView.addSubview(label)

        var configuration = UIButton.Configuration.plain()
        configuration.baseForegroundColor = Palette.accentOnGlass
        configuration.contentInsets = .init(top: 0, leading: Spacing.s, bottom: 0, trailing: Spacing.s)
        configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { [weak self] attributes in
            var attributes = attributes
            attributes.font = UIFont.preferredFont(forTextStyle: .subheadline, compatibleWith: self?.traitCollection)
                .withWeight(.semibold)
            return attributes
        }
        button.configuration = configuration
        button.accessibilityIdentifier = "toastButton"
        // A long press on the button shows its menu, when it has one: the toast waits while it is
        // open, and goes a toast's time after.
        button.menuWillShow = { [weak self] in
            self?.hideTask?.cancel()
            self?.hideTask = nil
        }
        button.menuDidEnd = { [weak self] in
            guard let self, isShowing else { return }
            scheduleHide()
        }
        button.addAction(UIAction { [weak self] _ in
            let action = self?.action
            self?.hide(animated: true)
            action?()
        }, for: .primaryActionTriggered)
        glass.contentView.addSubview(button)
        accessibilityIdentifier = "toast"
        // A toast is chrome over the page, as wide as the pill at most: at the accessibility sizes
        // its button took that width on the smallest phones and cut the message ("P…" for
        // "Pop-up blocked" on an iPhone SE). Its words stop growing where the pill's do, at the
        // largest size that is not an accessibility one; VoiceOver reads it whole.
        maximumContentSizeCategory = .extraExtraExtraLarge
        alpha = 0
        isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// The width Auto Layout last gave it (the pill's, when the message is longer): the height
    /// follows it, one line or two.
    private var laidOutWidth = CGFloat.greatestFiniteMagnitude

    /// Its size under Auto Layout: the message and the button on one line, capped by the pill's
    /// width; taller when the cap wraps the message.
    override var intrinsicContentSize: CGSize {
        let width = sizeThatFits(CGSize(width: CGFloat.greatestFiniteMagnitude, height: Metrics.tapTarget)).width
        return CGSize(width: width, height: height(forWidth: min(width, laidOutWidth)))
    }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        // A two-part message's natural width is its one-line form, whatever its lines are now.
        let natural = parts.map { textWidth($0.sentence) }
            ?? shorter.map { textWidth($0.full) }
            ?? label.sizeThatFits(CGSize(width: CGFloat.greatestFiniteMagnitude, height: Metrics.tapTarget)).width
        let width = Spacing.l + ceil(natural) + chromeWidth(size)
        let fitted = min(width, size.width)
        return CGSize(width: fitted, height: height(forWidth: fitted))
    }

    /// The room beside the message: the trailing inset, or the button and its insets.
    private func chromeWidth(_ size: CGSize) -> CGFloat {
        button.isHidden ? Spacing.l : Spacing.xs + ceil(button.sizeThatFits(size).width) + Spacing.xs
    }

    /// One line's height is the tap target's; two lines get the same padding as a row.
    private func height(forWidth width: CGFloat) -> CGFloat {
        let room = max(0, width - Spacing.l - chromeWidth(CGSize(width: width, height: Metrics.tapTarget)))
        if let parts {
            // The outcome itself may wrap where even it is wider than the room (a narrow pill at
            // an accessibility size): the toast grows for it rather than cut it.
            let text = Self.lines(name: parts.name, sentence: parts.sentence, room: room, width: textWidth).joined(separator: "\n")
            let height = (text as NSString).boundingRect(
                with: CGSize(width: max(1, room), height: .greatestFiniteMagnitude), options: .usesLineFragmentOrigin,
                attributes: [.font: label.font as Any], context: nil
            ).height
            return max(Metrics.tapTarget, ceil(height) + Spacing.s * 2)
        }
        if shorter != nil {
            let height = textHeight(shorterText(room: room), room: room)
            return max(Metrics.tapTarget, ceil(height) + Spacing.s * 2)
        }
        let text = label.sizeThatFits(CGSize(width: room, height: .greatestFiniteMagnitude)).height
        return max(Metrics.tapTarget, ceil(text) + Spacing.s * 2)
    }

    /// The message, or its shorter form where the message would take more than two lines in `room`.
    private func shorterText(room: CGFloat) -> String {
        guard let shorter else { return label.text ?? "" }
        let lineHeight = label.font.lineHeight
        return textHeight(shorter.full, room: room) > lineHeight * 2 + 1 ? shorter.short : shorter.full
    }

    private func textHeight(_ text: String, room: CGFloat) -> CGFloat {
        (text as NSString).boundingRect(
            with: CGSize(width: max(1, room), height: .greatestFiniteMagnitude), options: .usesLineFragmentOrigin,
            attributes: [.font: label.font as Any], context: nil
        ).height
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if bounds.width > 0, abs(bounds.width - laidOutWidth) > 0.5 {
            laidOutWidth = bounds.width
            // A capped width can wrap the message: ask again for the height.
            if abs(height(forWidth: bounds.width) - bounds.height) > 0.5 { invalidateIntrinsicContentSize() }
        }
        glass.frame = bounds
        let buttonWidth = button.isHidden ? 0 : ceil(button.sizeThatFits(bounds.size).width)
        button.frame = CGRect(x: bounds.width - Spacing.xs - buttonWidth, y: 0, width: buttonWidth, height: bounds.height)
        let labelRight = button.isHidden ? bounds.width - Spacing.l : button.frame.minX - Spacing.xs
        label.frame = CGRect(x: Spacing.l, y: 0, width: max(0, labelRight - Spacing.l), height: bounds.height)
        if let parts {
            let text = Self.lines(name: parts.name, sentence: parts.sentence, room: label.frame.width, width: textWidth)
                .joined(separator: "\n")
            if label.text != text { label.text = text }
        } else if shorter != nil {
            let text = shorterText(room: label.frame.width)
            if label.text != text { label.text = text }
        }
    }

    /// The width `text` takes on one line in the message's font.
    private func textWidth(_ text: String) -> CGFloat {
        ceil((text as NSString).size(withAttributes: [.font: label.font as Any]).width)
    }

    /// A two-part message's lines in `room`: the whole sentence ("notes.zip downloaded") where it
    /// fits on one; else the words before the name, the name, cut in its middle to fit
    /// ("a-very-lo…file.zip"), and the words after it, each on its own line (English: the name,
    /// then the outcome).
    static func lines(name: String, sentence: String, room: CGFloat, width: (String) -> CGFloat) -> [String] {
        guard room > 0, width(sentence) > room, let range = sentence.range(of: name) else { return [sentence] }
        let before = sentence[..<range.lowerBound].trimmingCharacters(in: .whitespaces)
        let after = sentence[range.upperBound...].trimmingCharacters(in: .whitespaces)
        func around(_ shown: String) -> [String] { [before, shown, after].filter { !$0.isEmpty } }
        guard width(name) > room else { return around(name) }
        let characters = Array(name)
        // The most characters kept, half from each end, found by halving.
        func cut(_ kept: Int) -> String {
            let head = (kept + 1) / 2
            return String(characters.prefix(head)) + "…" + String(characters.suffix(kept - head))
        }
        var low = 0, high = characters.count - 1
        while low < high {
            let middle = (low + high + 1) / 2
            if width(cut(middle)) <= room { low = middle } else { high = middle - 1 }
        }
        return around(cut(low))
    }

    /// The glass tint: Paper, or the private tint while a private tab is on screen.
    func setPrivate(_ isPrivate: Bool) {
        let effect = UIGlassEffect(style: .regular)
        effect.tintColor = isPrivate ? Palette.privateGlassTint : Palette.glassTint
        effect.isInteractive = true
        glass.effect = effect
        overrideUserInterfaceStyle = isPrivate ? .dark : .unspecified
        glass.overrideUserInterfaceStyle = overrideUserInterfaceStyle
    }

    /// Shows `message` with an optional button, replacing a toast already up. `haptic` is the
    /// haptic of the event the toast reports (a download done, a translation that failed): it
    /// plays here, as the toast comes on screen, so an outcome that waited behind a sheet plays
    /// when it is seen (docs/ui-reference.md, "Haptics", rule 10). A toast plays nothing by itself.
    /// - Parameter duration: how long it stays; a toast's, unless the message asks for a
    ///   decision (the offer to save a card).
    /// - Parameter menu: more choices behind a long press on the button (the pop-up notice's
    ///   Allow Pop-ups); picking one closes the toast. VoiceOver gets them as actions.
    func show(
        _ message: String, button title: String? = nil, menu: UIMenu? = nil, haptic: Haptic? = nil,
        duration: Duration = FixedChoices.toastDuration, action: (() -> Void)? = nil
    ) {
        parts = nil
        shorter = nil
        present(message, button: title, menu: menu, haptic: haptic, duration: duration, action: action)
    }

    /// Shows `message`, or `short` where the message would take more than two lines at the
    /// toast's width ("Went to developer.apple.com instead." on an iPhone SE becomes "Went to
    /// developer.apple.com"). Either wraps as far as it needs: never cut. VoiceOver reads the
    /// whole message.
    func show(_ message: String, orShorter short: String, haptic: Haptic? = nil) {
        parts = nil
        shorter = (message, short)
        present(message, button: nil, haptic: haptic, action: nil)
    }

    /// Shows a message about `name` ("notes.zip"), a whole sentence that holds it ("notes.zip
    /// downloaded"): on one line where it fits, else the name on a line of its own and the words
    /// around it on theirs.
    func show(name: String, in sentence: String, button title: String? = nil, haptic: Haptic? = nil, action: (() -> Void)? = nil) {
        parts = (name, sentence)
        shorter = nil
        present(sentence, button: title, haptic: haptic, action: action)
    }

    private func present(
        _ message: String, button title: String?, menu: UIMenu? = nil, haptic: Haptic?,
        duration: Duration = FixedChoices.toastDuration, action: (() -> Void)?
    ) {
        Signposts.signposter.emitEvent(Signposts.toast)
        haptic?.play(in: self)
        willShow?()
        let wasShowing = isShowing
        isShowing = true
        placementChanged?()
        label.text = message
        // VoiceOver reads a two-part message as one sentence, not as its two lines.
        label.accessibilityLabel = parts == nil && shorter == nil ? nil : message
        // A two-part message keeps its whole outcome (its height follows it), and a message with a
        // shorter form all of the form it shows; a plain one, two lines.
        label.numberOfLines = parts == nil && shorter == nil ? 2 : 0
        button.configuration?.title = title
        button.isHidden = title == nil
        setMenu(menu)
        self.action = action
        self.duration = duration
        invalidateIntrinsicContentSize()
        setNeedsLayout()
        superview?.layoutIfNeeded()
        // A message that wraps at the width just given takes its height in a second pass.
        superview?.layoutIfNeeded()
        scheduleHide()
        UIAccessibility.post(notification: .announcement, argument: message)
        guard !wasShowing else { return }
        isHidden = false
        if !Motion.prefersCrossfade { transform = CGAffineTransform(translationX: 0, y: 12) }
        Motion.animate(Motion.reflow) {
            self.alpha = 1
            self.transform = .identity
        }
    }

    /// Gone after `duration`, from now.
    private func scheduleHide() {
        hideTask?.cancel()
        hideTask = Task { [weak self, duration] in
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled else { return }
            self?.hide(animated: true)
        }
    }

    /// The button's menu: each item also closes the toast; VoiceOver lists them as actions.
    private func setMenu(_ menu: UIMenu?) {
        guard let menu else {
            button.menu = nil
            button.accessibilityCustomActions = nil
            return
        }
        let items = menu.children.compactMap { $0 as? UIAction }
        button.menu = UIMenu(title: menu.title, options: menu.options, children: items.map { item in
            let copy = UIAction(title: item.title, subtitle: item.subtitle, image: item.image, attributes: item.attributes) { [weak self] _ in
                self?.hide(animated: true)
                item.performWithSender(nil, target: nil)
            }
            copy.accessibilityIdentifier = item.accessibilityIdentifier
            return copy
        })
        button.showsMenuAsPrimaryAction = false
        button.accessibilityCustomActions = items.map { item in
            UIAccessibilityCustomAction(name: item.title) { [weak self] _ in
                self?.hide(animated: true)
                item.performWithSender(nil, target: nil)
                return true
            }
        }
    }

    func hide(animated: Bool) {
        hideTask?.cancel()
        hideTask = nil
        action = nil
        // Its menu's choices go with it (VoiceOver's actions too).
        setMenu(nil)
        guard isShowing else { return }
        isShowing = false
        let finish = { [weak self] in
            guard let self, !isShowing else { return }
            isHidden = true
            placementChanged?()
        }
        guard animated else {
            alpha = 0
            finish()
            return
        }
        Motion.animate(Motion.quick, changes: {
            self.alpha = 0
            if !Motion.prefersCrossfade { self.transform = CGAffineTransform(translationX: 0, y: 8) }
        }, completion: Motion.ensured(Motion.quickSpring, finish))
    }
}

/// The toast's button: says when its long-press menu opens and closes, so the toast waits for it.
private final class ToastButton: UIButton {
    var menuWillShow: (() -> Void)?
    var menuDidEnd: (() -> Void)?

    override func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction, willDisplayMenuFor configuration: UIContextMenuConfiguration,
        animator: (any UIContextMenuInteractionAnimating)?
    ) {
        super.contextMenuInteraction(interaction, willDisplayMenuFor: configuration, animator: animator)
        menuWillShow?()
    }

    override func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction, willEndFor configuration: UIContextMenuConfiguration,
        animator: (any UIContextMenuInteractionAnimating)?
    ) {
        super.contextMenuInteraction(interaction, willEndFor: configuration, animator: animator)
        menuDidEnd?()
    }
}

extension UIFont {
    fileprivate func withWeight(_ weight: UIFont.Weight) -> UIFont {
        let descriptor = fontDescriptor.addingAttributes([.traits: [UIFontDescriptor.TraitKey.weight: weight]])
        return UIFont(descriptor: descriptor, size: pointSize)
    }
}
#endif
