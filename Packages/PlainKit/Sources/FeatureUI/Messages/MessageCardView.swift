#if os(iOS)
import BrowserCore
import DesignSystem
import ImageIO
import PerfSignposts
import UIKit

/// The decoded pictures of a conversation's cards. A picture is decoded off the main thread at
/// the size a card shows it, kept while there is room (`FixedChoices.messagesPictureCacheBytes`)
/// and decoded again when scrolled back to. The main thread only ever hands a ready bitmap to an
/// image view.
final class ChatPictures {
    private let cache = NSCache<NSUUID, UIImage>()
    private var waiting: [UUID: [(UIImage?) -> Void]] = [:]

    init() {
        cache.totalCostLimit = FixedChoices.messagesPictureCacheBytes
    }

    /// Where a message's picture comes from: the bytes in its card, or the file the service kept.
    nonisolated enum Source: Sendable {
        case data(Data)
        case file(URL)

        init?(_ message: ChatMessage) {
            if let data = message.card?.imageData {
                self = .data(data)
            } else if let file = message.cardImageFile {
                self = .file(file)
            } else {
                return nil
            }
        }
    }

    func cached(_ id: UUID) -> UIImage? { cache.object(forKey: id as NSUUID) }

    /// A memory warning: every picture goes but those of `visible`, which their cards hold anyway
    /// (and a card's zoom takes its picture from here). The rest decode again when scrolled back to.
    func empty(keeping visible: [UUID]) {
        let kept = visible.compactMap { id in cached(id).map { (id, $0) } }
        cache.removeAllObjects()
        for (id, image) in kept { store(image, for: id) }
    }

    private func store(_ image: UIImage, for id: UUID) {
        let cost = Int(image.size.width * image.scale * image.size.height * image.scale * 4)
        cache.setObject(image, forKey: id as NSUUID, cost: cost)
    }

    private let thumbs = NSCache<NSUUID, UIImage>()

    /// The blurred stand-in, decoded off the main thread too (a few KB, once per message).
    func loadThumb(_ message: ChatMessage, then done: @escaping (UIImage?) -> Void) {
        let id = message.id
        if let image = thumbs.object(forKey: id as NSUUID) { return done(image) }
        guard let data = message.cardThumb else { return done(nil) }
        Task { [weak self] in
            let image = await Task.detached(priority: .userInitiated) { Self.decodeSmall(data) }.value
            if let image { self?.thumbs.setObject(image, forKey: id as NSUUID) }
            done(image)
        }
    }

    /// Decodes `message`'s picture (once, however many cells ask) and hands it over on the main
    /// thread. Nil when there is none or it is no image.
    func load(_ message: ChatMessage, then done: @escaping (UIImage?) -> Void) {
        let id = message.id
        if let image = cached(id) { return done(image) }
        guard let source = Source(message) else { return done(nil) }
        if waiting[id] != nil {
            waiting[id]?.append(done)
            return
        }
        waiting[id] = [done]
        Task { [weak self] in
            let image = await Task.detached(priority: .userInitiated) { Self.decode(source) }.value
            guard let self else { return }
            if let image { store(image, for: id) }
            let callbacks = waiting.removeValue(forKey: id) ?? []
            for callback in callbacks { callback(image) }
        }
    }

    /// A small picture decoded at once from a few KB (the blurred stand-in, an avatar).
    nonisolated static func decodeSmall(_ data: Data, maxPixels: Int = 96) -> UIImage? {
        decode(.data(data), maxPixels: maxPixels)
    }

    /// Through ImageIO, as a thumbnail no larger than a card at 3x, fully decoded here so the
    /// first draw costs nothing.
    nonisolated static func decode(_ source: Source, maxPixels: Int = 900) -> UIImage? {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        let imageSource: CGImageSource? = switch source {
        case .data(let data): CGImageSourceCreateWithData(data as CFData, options)
        case .file(let url): CGImageSourceCreateWithURL(url as CFURL, options)
        }
        guard let imageSource else { return nil }
        let thumbnail = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels,
            kCGImageSourceShouldCacheImmediately: true,
        ] as CFDictionary
        guard let image = CGImageSourceCreateThumbnailAtIndex(imageSource, 0, thumbnail) else { return nil }
        return UIImage(cgImage: image, scale: 3, orientation: .up)
    }
}

/// A shared post's card, drawn natively from the message's data (docs/research/messages.md §4,
/// "The card"): the platform's mark and the author, the picture at its own shape with a play
/// glyph and the length for a video, three lines of caption; or, when nothing could be read, the
/// mark, what it is and its address. The card shows as soon as its text is known and never moves:
/// the picture fades into the place the card kept for it.
final class MessageCardView: UIView {
    /// The picture's place: where a post's tab zooms from and back to.
    let pictureView = UIImageView()
    private let mark = UIImageView()
    private let authorLabel = UILabel()
    private let platformLabel = UILabel()
    private let captionLabel = UILabel()
    private let addressLabel = UILabel()
    private let playBadge = UIView()
    private let playGlyph = UIImageView(image: UIImage(glyph: .play))
    /// The play disc's diameter: a tap target, its glyph a plate's share of it.
    private static let playSide: CGFloat = 44
    private let durationLabel = UILabel()
    private var layout = ChatCardLayout()
    private var hasPicturePlace = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = Palette.paperCard
        layer.cornerRadius = MessagesDesign.bubbleRadius
        layer.cornerCurve = .continuous
        layer.borderWidth = 0.5
        layer.borderColor = Palette.paperHairline.cgColor
        registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitAccessibilityContrast.self]) { (view: MessageCardView, _) in
            view.layer.borderColor = Palette.paperHairline.resolvedColor(with: view.traitCollection).cgColor
        }
        mark.tintColor = Palette.inkSecondary
        mark.contentMode = .scaleAspectFit
        authorLabel.textColor = Palette.ink
        platformLabel.textColor = Palette.inkSecondary
        platformLabel.textAlignment = .right
        captionLabel.textColor = Palette.ink
        captionLabel.numberOfLines = ChatCardLayout.captionLines
        addressLabel.textColor = Palette.inkSecondary
        addressLabel.lineBreakMode = .byTruncatingMiddle
        pictureView.contentMode = .scaleAspectFill
        pictureView.clipsToBounds = true
        pictureView.layer.cornerRadius = Radius.large
        pictureView.layer.cornerCurve = .continuous
        pictureView.backgroundColor = Palette.iconLetterFill
        // The play glyph on a dark disc: it reads on any picture, and on the empty place before
        // the picture lands.
        playBadge.backgroundColor = UIColor(white: 0, alpha: 0.42)
        playGlyph.tintColor = .white
        playGlyph.contentMode = .center
        playGlyph.preferredSymbolConfiguration = GlyphSize.plate(diameter: Self.playSide).configuration
        playBadge.addSubview(playGlyph)
        durationLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
        durationLabel.textColor = .white
        durationLabel.backgroundColor = UIColor(white: 0, alpha: 0.5)
        durationLabel.textAlignment = .center
        durationLabel.layer.cornerRadius = 5
        durationLabel.layer.cornerCurve = .continuous
        durationLabel.clipsToBounds = true
        pictureView.addSubview(playBadge)
        pictureView.addSubview(durationLabel)
        for view in [mark, authorLabel, platformLabel, pictureView, captionLabel, addressLabel] { addSubview(view) }
        isAccessibilityElement = true
        accessibilityTraits = .button
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    static func symbol(for platform: SocialLink.Platform?) -> String {
        platform?.symbolName ?? "link"
    }

    static func duration(_ seconds: Int) -> String {
        seconds >= 3600
            ? String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
            : String(format: "%d:%02d", seconds / 60, seconds % 60)
    }

    func configure(_ card: PostCard, layout: ChatCardLayout, fonts: ChatFonts) {
        self.layout = layout
        mark.image = UIImage(systemName: card.markSymbol)
        mark.preferredSymbolConfiguration = UIImage.SymbolConfiguration(font: fonts.cardMeta, scale: .medium)
        authorLabel.font = fonts.cardAuthor
        authorLabel.text = ChatCardLayout.authorText(card)
        platformLabel.font = fonts.cardMeta
        platformLabel.text = ChatCardLayout.siteText(card)
        platformLabel.isHidden = layout.platform.width == 0
        captionLabel.font = fonts.cardCaption
        captionLabel.text = ChatCardLayout.captionText(card)
        captionLabel.isHidden = layout.caption == nil
        addressLabel.font = fonts.cardMeta
        addressLabel.text = ChatCardLayout.addressText(card.url)
        addressLabel.isHidden = layout.address == nil
        hasPicturePlace = layout.image != nil
        pictureView.isHidden = !hasPicturePlace
        // A profile's small picture is a face, not a video to play.
        playBadge.isHidden = !card.isVideo || card.isProfile
        durationLabel.text = card.durationSeconds.map(Self.duration)
        durationLabel.isHidden = durationLabel.text == nil
        accessibilityLabel = [card.site?.name, authorLabel.text, captionLabel.text, card.durationSeconds.map(Self.duration)]
            .compactMap { $0 }.joined(separator: ", ")
        setNeedsLayout()
    }

    /// Shows the picture. `fades`: it has just been decoded for a card already on screen, so it
    /// fades into its place (`Motion.crossfadeDuration`; a fade under Reduce Motion too: nothing
    /// moves).
    func setPicture(_ image: UIImage?, fades: Bool) {
        guard pictureView.image !== image else { return }
        if fades, image != nil, window != nil {
            UIView.transition(
                with: pictureView, duration: Motion.crossfadeDuration, options: [.transitionCrossDissolve, .allowUserInteraction]
            ) { self.pictureView.image = image }
        } else {
            pictureView.image = image
        }
    }

    /// Whether the card shows a picture place (for the zoom: a card with none fades).
    var showsPicture: Bool { hasPicturePlace }

    override func layoutSubviews() {
        super.layoutSubviews()
        let rtl = effectiveUserInterfaceLayoutDirection == .rightToLeft
        func placed(_ rect: CGRect) -> CGRect {
            rtl ? CGRect(x: bounds.width - rect.maxX, y: rect.minY, width: rect.width, height: rect.height) : rect
        }
        mark.frame = placed(layout.mark)
        authorLabel.frame = placed(layout.author)
        platformLabel.frame = placed(layout.platform)
        platformLabel.textAlignment = rtl ? .left : .right
        if let image = layout.image {
            pictureView.frame = placed(image)
            let side = Self.playSide
            playBadge.frame = CGRect(x: (image.width - side) / 2, y: (image.height - side) / 2, width: side, height: side)
            playBadge.layer.cornerRadius = side / 2
            playGlyph.frame = playBadge.bounds.offsetBy(dx: 1, dy: 0)
            let size = durationLabel.intrinsicContentSize
            let label = CGSize(width: size.width + 10, height: size.height + 4)
            durationLabel.frame = CGRect(
                x: rtl ? Spacing.s : image.width - label.width - Spacing.s, y: image.height - label.height - Spacing.s,
                width: label.width, height: label.height
            )
        }
        if let caption = layout.caption { captionLabel.frame = placed(caption) }
        if let address = layout.address { addressLabel.frame = placed(address) }
    }
}
#endif
