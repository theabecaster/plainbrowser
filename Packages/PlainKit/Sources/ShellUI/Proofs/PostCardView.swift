#if canImport(UIKit) && DEBUG
import BrowserCore
import DesignSystem
import UIKit

/// A shared post's card, drawn natively from the message's data (docs/research/messages.md §4,
/// "The card"): the platform mark, the author, the image at its real aspect ratio with a play
/// glyph for video, three lines of caption; or, when nothing could be read, the mark, the address
/// and "<Platform> post". No like counts. Messages phase 0 proofs only (Debug).
final class PostCardView: UIView {
    /// The image's frame is where a post's tab zooms from and back to.
    let imageView = UIImageView()
    private let mark = UIImageView()
    private let platformLabel = UILabel()
    private let authorLabel = UILabel()
    private let captionLabel = UILabel()
    private let addressLabel = UILabel()
    private let playGlyph = UIImageView()
    private let durationLabel = UILabel()
    private let stack = UIStackView()
    private var aspect: NSLayoutConstraint?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = Palette.paperCard
        layer.cornerRadius = Self.radius
        layer.cornerCurve = .continuous
        layer.borderWidth = 0.5
        layer.borderColor = Palette.paperHairline.cgColor
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (view: PostCardView, _) in
            view.layer.borderColor = Palette.paperHairline.resolvedColor(with: view.traitCollection).cgColor
        }

        mark.tintColor = Palette.ink
        mark.contentMode = .scaleAspectFit
        mark.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .footnote, scale: .medium)
        mark.setContentHuggingPriority(.required, for: .horizontal)
        platformLabel.font = .preferredFont(forTextStyle: .footnote)
        platformLabel.textColor = Palette.inkSecondary
        platformLabel.adjustsFontForContentSizeCategory = true
        authorLabel.font = UIFontMetrics(forTextStyle: .subheadline).scaledFont(for: .systemFont(ofSize: 15, weight: .semibold))
        authorLabel.textColor = Palette.ink
        authorLabel.adjustsFontForContentSizeCategory = true
        authorLabel.numberOfLines = 1
        let header = UIStackView(arrangedSubviews: [mark, authorLabel, UIView(), platformLabel])
        header.spacing = Spacing.xs + Spacing.xxs
        header.alignment = .center

        imageView.contentMode = .scaleAspectFill
        imageView.clipsToBounds = true
        imageView.layer.cornerRadius = Radius.large
        imageView.layer.cornerCurve = .continuous
        imageView.backgroundColor = Palette.iconLetterFill
        playGlyph.image = UIImage(systemName: "play.fill")
        playGlyph.tintColor = .white
        playGlyph.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 22, weight: .semibold)
        playGlyph.layer.shadowColor = UIColor.black.cgColor
        playGlyph.layer.shadowOpacity = 0.35
        playGlyph.layer.shadowRadius = 6
        playGlyph.layer.shadowOffset = .zero
        playGlyph.translatesAutoresizingMaskIntoConstraints = false
        imageView.addSubview(playGlyph)
        durationLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
        durationLabel.textColor = .white
        durationLabel.layer.shadowColor = UIColor.black.cgColor
        durationLabel.layer.shadowOpacity = 0.4
        durationLabel.layer.shadowRadius = 3
        durationLabel.layer.shadowOffset = .zero
        durationLabel.translatesAutoresizingMaskIntoConstraints = false
        imageView.addSubview(durationLabel)

        captionLabel.font = .preferredFont(forTextStyle: .subheadline)
        captionLabel.textColor = Palette.ink
        captionLabel.numberOfLines = 3
        captionLabel.adjustsFontForContentSizeCategory = true
        addressLabel.font = .preferredFont(forTextStyle: .footnote)
        addressLabel.textColor = Palette.inkSecondary
        addressLabel.numberOfLines = 1
        addressLabel.lineBreakMode = .byTruncatingMiddle
        addressLabel.adjustsFontForContentSizeCategory = true

        stack.axis = .vertical
        stack.spacing = Spacing.s
        stack.addArrangedSubview(header)
        stack.addArrangedSubview(imageView)
        stack.addArrangedSubview(captionLabel)
        stack.addArrangedSubview(addressLabel)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Spacing.m),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Spacing.m),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: Spacing.m),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -Spacing.m),
            playGlyph.centerXAnchor.constraint(equalTo: imageView.centerXAnchor),
            playGlyph.centerYAnchor.constraint(equalTo: imageView.centerYAnchor),
            durationLabel.trailingAnchor.constraint(equalTo: imageView.trailingAnchor, constant: -Spacing.s),
            durationLabel.bottomAnchor.constraint(equalTo: imageView.bottomAnchor, constant: -Spacing.s),
        ])
        isAccessibilityElement = true
        accessibilityTraits = .button
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// The bubble's corner: a little rounder than the image inside it.
    static let radius: CGFloat = 18

    /// `fadesPicture`: the picture has just landed on a card already showing its text; it fades
    /// into the place the card kept for it (`Motion.crossfadeDuration`, a fade under Reduce
    /// Motion too: nothing moves).
    func configure(_ card: PostCard, image: UIImage?, fadesPicture: Bool = false) {
        let platform = card.platform
        mark.image = UIImage(systemName: Self.symbol(for: platform))
        platformLabel.text = platform?.displayName
        authorLabel.text = card.authorName ?? card.handle.map { "@\($0)" } ?? card.fallbackTitle
        captionLabel.text = card.caption ?? card.title
        captionLabel.isHidden = captionLabel.text == nil
        addressLabel.text = Self.shortAddress(card.url)
        // The address shows only on the fallback card, where nothing else says what it is.
        addressLabel.isHidden = !card.isFallback
        if fadesPicture, image != nil, imageView.image == nil, window != nil {
            UIView.transition(with: imageView, duration: Motion.crossfadeDuration, options: [.transitionCrossDissolve, .allowUserInteraction]) {
                self.imageView.image = image
            }
        } else {
            imageView.image = image
        }
        // The picture's place comes from the card's data (its aspect ratio), not from the picture:
        // a card is the same height before and after its picture arrives, so the list never
        // moves under a zoom that started before the pictures were ready (Back right after a
        // relaunch landed beside its card on the Duo's inner screen).
        let hasPicture = image != nil || (card.imageAspect != nil && !card.isFallback)
        imageView.isHidden = !hasPicture
        aspect?.isActive = false
        if hasPicture {
            let ratio = min(max(card.imageAspect ?? 1, 0.56), 1.91)
            aspect = imageView.heightAnchor.constraint(equalTo: imageView.widthAnchor, multiplier: 1 / ratio)
            aspect?.priority = .init(999)
            aspect?.isActive = true
        }
        playGlyph.isHidden = !card.isVideo
        durationLabel.text = card.durationSeconds.map(Self.duration)
        durationLabel.isHidden = durationLabel.text == nil
        accessibilityLabel = [platform?.displayName, authorLabel.text, captionLabel.text].compactMap { $0 }.joined(separator: ", ")
    }

    static func symbol(for platform: SocialLink.Platform?) -> String {
        switch platform {
        case .instagram: "camera"
        case .tiktok: "music.note"
        case .youtube: "play.rectangle"
        case .x: "text.bubble"
        case .some(let other): other.symbolName
        case nil: "link"
        }
    }

    static func shortAddress(_ url: URL) -> String {
        let host = (url.host() ?? "").replacingOccurrences(of: "www.", with: "")
        return host + url.path()
    }

    static func duration(_ seconds: Int) -> String {
        String(format: "%d:%02d", seconds / 60, seconds % 60)
    }
}

#endif
