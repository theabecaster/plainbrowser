import DesignSystem
import Messages
import MessagesCore
import SwiftUI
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

/// One round picture: a photo, or an initial (or the group glyph) on a wash.
final class FaceView: UIView {
    private let imageView = UIImageView()
    private let label = UILabel()
    private let glyph = UIImageView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        clipsToBounds = true
        imageView.contentMode = .scaleAspectFill
        label.textAlignment = .center
        label.textColor = Palette.ink
        label.adjustsFontSizeToFitWidth = true
        glyph.contentMode = .center
        glyph.tintColor = Palette.ink
        for view in [label, glyph, imageView] { addSubview(view) }
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    /// A photo when there is one; else the initial, or the group glyph with no initial.
    func show(image: UIImage?, initial: String?, wash: UIColor) {
        backgroundColor = wash
        imageView.image = image
        imageView.isHidden = image == nil
        label.text = initial
        label.isHidden = image != nil || initial == nil
        glyph.image = image == nil && initial == nil ? UIImage(glyph: .group) : nil
        glyph.isHidden = glyph.image == nil
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        layer.cornerRadius = bounds.width / 2
        for view in [label, glyph, imageView] { view.frame = bounds }
        label.font = ShareGrid.initialFont(side: bounds.width)
        glyph.preferredSymbolConfiguration = GlyphSize.plate(diameter: bounds.width).configuration
    }
}

/// A conversation's picture in the grid, as Send in Plain draws it: the photo, or the person's
/// initial on their wash; a group with no photo of its own as two of its people overlapping.
/// Picked: the accent ring around it and a check on its edge.
final class ShareAvatarView: UIView {
    private let back = FaceView()
    private let front = FaceView()
    /// The paper between the front face and the back one.
    private let cut = UIView()
    private let ring = UIView()
    private let check = UIImageView(image: UIImage(glyph: .checked))
    private let checkGround = UIView()
    private var pair = false

    static var outset: CGFloat { ShareGrid.ringGap + ShareGrid.ringWidth }
    static var side: CGFloat { ShareGrid.avatarSide + 2 * outset }

    override init(frame: CGRect) {
        super.init(frame: frame)
        ring.layer.borderWidth = ShareGrid.ringWidth
        ring.isUserInteractionEnabled = false
        cut.backgroundColor = Palette.background
        checkGround.backgroundColor = Palette.background
        check.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: ShareGrid.checkSide, weight: .semibold)
            .applying(UIImage.SymbolConfiguration(paletteColors: [.white, Palette.accentOnPaper]))
        for view in [back, cut, front, ring, checkGround, check] { addSubview(view) }
        registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitAccessibilityContrast.self]) { (view: ShareAvatarView, _) in
            view.ring.layer.borderColor = Palette.accentOnPaper.resolvedColor(with: view.traitCollection).cgColor
        }
        ring.layer.borderColor = Palette.accentOnPaper.resolvedColor(with: traitCollection).cgColor
        setPicked(false, animated: false)
        isAccessibilityElement = false
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: CGSize { CGSize(width: Self.side, height: Self.side) }

    /// The avatar files this target's picture reads, so the sheet loads them.
    static func files(of target: ShareTarget) -> [String] {
        ([target.avatar] + target.faces.map(\.avatar)).compactMap { $0 }
    }

    func show(_ target: ShareTarget, images: (String?) -> UIImage?) {
        if let photo = images(target.avatar) {
            pair = false
            back.show(image: photo, initial: nil, wash: Palette.iconLetterFill)
        } else if target.isGroup, target.faces.count >= 2 {
            pair = true
            back.show(image: images(target.faces[1].avatar), initial: target.faces[1].initial, wash: Self.wash(target.faces[1].account))
            front.show(image: images(target.faces[0].avatar), initial: target.faces[0].initial, wash: Self.wash(target.faces[0].account))
        } else if !target.isGroup, let face = target.faces.first {
            pair = false
            back.show(image: images(face.avatar), initial: face.initial, wash: Self.wash(face.account))
        } else {
            pair = false
            back.show(image: nil, initial: target.isGroup ? nil : target.title.first.map { String($0).uppercased() }, wash: Self.wash(target.id))
        }
        front.isHidden = !pair
        cut.isHidden = !pair
        setNeedsLayout()
    }

    private static func wash(_ id: ID16) -> UIColor {
        UUID(uuidString: id.uuidString).map(ShareGrid.wash(for:)) ?? Palette.iconLetterFill
    }

    /// A selection mark (docs/ui-motion.md): the ring and the check fade in on `Motion.quick`,
    /// nothing slides or scales, and no bounce on a tap; the crossfade under Reduce Motion.
    func setPicked(_ picked: Bool, animated: Bool) {
        let change = {
            self.ring.alpha = picked ? 1 : 0
            self.check.alpha = picked ? 1 : 0
            self.checkGround.alpha = picked ? 1 : 0
        }
        guard animated else { return change() }
        UIView.animate(Motion.orCrossfade(Motion.quick), changes: change)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let outset = Self.outset
        let side = ShareGrid.avatarSide
        let picture = CGRect(x: outset, y: outset, width: side, height: side)
        // The ring's frame is set with no transform, so a picked ring keeps its size.
        let transform = ring.transform
        ring.transform = .identity
        ring.frame = picture.insetBy(dx: -outset, dy: -outset)
        ring.layer.cornerRadius = ring.frame.width / 2
        ring.transform = transform
        if pair {
            let face = side * ShareGrid.groupFaceScale
            back.frame = CGRect(x: picture.minX, y: picture.minY, width: face, height: face)
            front.frame = CGRect(x: picture.maxX - face, y: picture.maxY - face, width: face, height: face)
            cut.frame = front.frame.insetBy(dx: -ShareGrid.groupFaceRing, dy: -ShareGrid.groupFaceRing)
            cut.layer.cornerRadius = cut.frame.width / 2
        } else {
            back.frame = picture
        }
        let checkTransform = check.transform
        check.transform = .identity
        check.sizeToFit()
        let c = check.bounds.size
        // Its trailing and bottom edges just inside the ring's outer edge, as in Send in Plain.
        check.center = CGPoint(x: picture.maxX + outset - 2 - c.width / 2, y: picture.maxY + outset - 2 - c.height / 2)
        check.transform = checkTransform
        checkGround.frame = CGRect(x: check.center.x - c.width / 2 - 2, y: check.center.y - c.height / 2 - 2, width: c.width + 4, height: c.height + 4)
        checkGround.layer.cornerRadius = checkGround.frame.width / 2
    }
}

/// The grid's first item: the sheet's one stack of the notice, the link and the search field,
/// moved into whichever cell the grid hands out for it.
final class TopCell: UICollectionViewCell {
    func hold(_ content: UIView) {
        guard content.superview !== contentView else { return }
        content.removeFromSuperview()
        content.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(content)
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: contentView.topAnchor),
            content.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
            content.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
        ])
    }
}

/// One conversation in the grid: its picture and its name under it. VoiceOver reads the name,
/// the username or size, and "Selected" when picked.
final class TargetCell: UICollectionViewCell {
    let avatar = ShareAvatarView()
    let name = UILabel()
    private(set) var target: ShareTarget?

    override init(frame: CGRect) {
        super.init(frame: frame)
        name.font = .preferredFont(forTextStyle: .subheadline)
        name.adjustsFontForContentSizeCategory = true
        name.textColor = Palette.textPrimary
        name.textAlignment = .center
        name.lineBreakMode = .byTruncatingTail
        let stack = UIStackView(arrangedSubviews: [avatar, name])
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = Spacing.xs
        stack.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: contentView.topAnchor),
            stack.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            name.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])
        isAccessibilityElement = true
        updateLines()
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (cell: TargetCell, _) in cell.updateLines() }
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    private func updateLines() {
        name.numberOfLines = ShareGrid.nameLines(accessible: traitCollection.preferredContentSizeCategory.isAccessibilityCategory)
    }

    func show(_ target: ShareTarget, picked: Bool, images: (String?) -> UIImage?) {
        self.target = target
        name.text = target.title
        avatar.show(target, images: images)
        accessibilityLabel = target.title
        accessibilityValue = target.detail
        setPicked(picked, animated: false)
    }

    func setPicked(_ picked: Bool, animated: Bool) {
        avatar.setPicked(picked, animated: animated)
        self.picked = picked
        traits()
    }

    /// While a send is in flight or waits for a choice the picks are fixed: VoiceOver says the
    /// face is dimmed, and still says who it is and whether it was picked.
    func setLocked(_ locked: Bool) {
        self.locked = locked
        traits()
    }

    private var picked = false
    private var locked = false

    private func traits() {
        var traits: UIAccessibilityTraits = .button
        if picked { traits.insert(.selected) }
        if locked { traits.insert(.notEnabled) }
        accessibilityTraits = traits
    }

    /// A press gives `Motion.pressScale` on `quick` and comes back on it (docs/ui-motion.md).
    override var isHighlighted: Bool {
        didSet {
            guard isHighlighted != oldValue else { return }
            let pressed = isHighlighted && !UIAccessibility.isReduceMotionEnabled
            UIView.animate(Motion.quick) {
                self.contentView.transform = pressed ? CGAffineTransform(scaleX: Motion.pressScale, y: Motion.pressScale) : .identity
            }
        }
    }
}

/// What the last Send could not do, above the link: a symbol in the failure's color and the
/// sentence, while the picker stays for the picks that can be tried again.
final class NoticeView: UIView {
    private let symbol = UIImageView(image: UIImage(glyph: .notSent))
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
        // The label alone gives the height: a baseline-aligned stack came out one line short
        // when the sentence took more than one line (the last line was cut).
        symbol.translatesAutoresizingMaskIntoConstraints = false
        label.translatesAutoresizingMaskIntoConstraints = false
        label.setContentCompressionResistancePriority(.required, for: .vertical)
        addSubview(symbol)
        addSubview(label)
        NSLayoutConstraint.activate([
            symbol.leadingAnchor.constraint(equalTo: leadingAnchor),
            symbol.firstBaselineAnchor.constraint(equalTo: label.firstBaselineAnchor),
            label.leadingAnchor.constraint(equalTo: symbol.trailingAnchor, constant: Spacing.s),
            label.topAnchor.constraint(equalTo: topAnchor),
            label.bottomAnchor.constraint(equalTo: bottomAnchor),
            label.trailingAnchor.constraint(equalTo: trailingAnchor),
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
    /// The line it shows, for a test.
    var text: String? { isHidden ? nil : label.text }
    /// Its button's title, when it has one, for a test.
    var actionTitle: String? { isHidden || button.isHidden ? nil : button.configuration?.title }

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
