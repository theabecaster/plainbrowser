#if canImport(UIKit) && DEBUG
import BrowserCore
import DesignSystem
import PerfSignposts
import TabGalleryUI
import UIKit

/// A message in the mock conversation of the card-to-tab zoom proof.
nonisolated struct ProofMessage: Hashable, Sendable {
    let id: UUID
    let fromMe: Bool
    let text: String?
    let card: PostCard?
}

/// Where a post's tab returns to: the typed opener of a tab opened from a card
/// (docs/research/messages.md §4, "A child tab"). Kept by the proof in a side table keyed by tab
/// id (`ProofZoomState`) until Messages has its own storage.
nonisolated struct ProofOpener: Codable, Hashable, Sendable {
    let conversationID: UUID
    let messageID: UUID
}

/// The zoom proof's saved state: survives relaunch, so Back on a restored post tab still finds
/// its card.
nonisolated struct ProofZoomState: Codable, Sendable {
    var openers: [UUID: ProofOpener] = [:]
    var deleted: Set<UUID> = []
}

/// How one card-to-tab or tab-to-card zoom ended, for the unattended verdict on the zoom cases
/// (`zoom-<case>-<stamp>.json`).
nonisolated struct ProofZoomEvent: Codable, Sendable {
    /// `open` (card to tab) or `back` (tab to card).
    var kind: String
    /// Where it came to rest: `page` or `card`.
    var end: String
    /// Back only: the page faded instead of zooming (its card was gone).
    var fades: Bool
    /// Back only: the opener's message still exists in the conversation.
    var cardKnown: Bool
    /// Where it ended, the card is on screen (in the conversation's visible part).
    var cardOnScreen: Bool
    /// Back only: how far the card's picture moved between the zoom's start (where the page was
    /// sent) and its end, in points. Over a point, the page landed beside its card.
    var cardShift: Double? = nil
    var ms: Double
    var caseName: String
    var date: Date
}

/// The mock conversation of the card-to-tab zoom proof (docs/research/messages-proofs.md):
/// text bubbles and post cards on paper. Tapping a card opens its post in a new tab that grows
/// out of the card with the switcher's own zoom (`TabGalleryTransition`, through
/// `CardZoomSource`); Back zooms the tab back into the card. Debug only.
final class ProofConversationViewController: UIViewController, UICollectionViewDelegate {
    static let conversationID = UUID(uuidString: "6D657373-6167-4573-8000-000000000001")!

    /// A card was tapped.
    var onOpen: ((ProofMessage) -> Void)?
    /// Close: back to the browser.
    var onClose: (() -> Void)?
    /// A message was deleted.
    var onDelete: ((UUID) -> Void)?

    private(set) var messages: [ProofMessage]
    private var images: [UUID: UIImage] = [:]
    /// A Delete picked in a message's menu, done when the menu has closed.
    private var pendingDelete: UUID?
    /// The card the moving page stands in for (`setThumbnailHidden`).
    private var hiddenID: UUID?
    private lazy var collectionView = UICollectionView(frame: .zero, collectionViewLayout: Self.layout())
    private var dataSource: UICollectionViewDiffableDataSource<Int, UUID>!
    private let header = UIView()
    private let headerGround = UIView()
    private let titleLabel = UILabel()
    private let closeButton = UIButton(type: .system)

    init(deleted: Set<UUID>) {
        messages = Self.mockMessages().filter { !deleted.contains($0.id) }
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        Paper.apply(to: view)
        view.accessibilityIdentifier = "proofConversation"
        collectionView.backgroundColor = .clear
        collectionView.delegate = self
        collectionView.alwaysBounceVertical = true
        collectionView.accessibilityIdentifier = "proofMessages"
        collectionView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(collectionView)
        let registration = UICollectionView.CellRegistration<ProofMessageCell, UUID> { [weak self] cell, _, id in
            guard let self, let message = messages.first(where: { $0.id == id }) else { return }
            cell.configure(message, image: images[id], hidesImage: hiddenID == id)
        }
        dataSource = UICollectionViewDiffableDataSource(collectionView: collectionView) { collectionView, indexPath, id in
            collectionView.dequeueConfiguredReusableCell(using: registration, for: indexPath, item: id)
        }

        // The header: the person's name, and Close on glass (the conversation's only control).
        titleLabel.text = "Ana"
        titleLabel.font = UIFontMetrics(forTextStyle: .headline).scaledFont(for: .systemFont(ofSize: 17, weight: .semibold))
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.textColor = Palette.ink
        let glass = Glass.makeView(shape: .capsule, interactive: true)
        closeButton.setImage(UIImage(systemName: "xmark"), for: .normal)
        closeButton.tintColor = Palette.ink
        closeButton.accessibilityLabel = "Close"
        closeButton.accessibilityIdentifier = "proofConversationClose"
        closeButton.addAction(UIAction { [weak self] _ in self?.onClose?() }, for: .primaryActionTriggered)
        closeButton.translatesAutoresizingMaskIntoConstraints = false
        glass.contentView.addSubview(closeButton)
        glass.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        header.translatesAutoresizingMaskIntoConstraints = false
        header.addSubview(glass)
        header.addSubview(titleLabel)
        view.addSubview(header)
        // The header sits on paper of its own, so messages scrolled under it never show through
        // the name; the system's soft edge blends the list into it.
        Paper.apply(to: headerGround)
        headerGround.translatesAutoresizingMaskIntoConstraints = false
        view.insertSubview(headerGround, belowSubview: header)
        let edge = UIScrollEdgeElementContainerInteraction()
        edge.scrollView = collectionView
        edge.edge = .top
        headerGround.addInteraction(edge)
        collectionView.topEdgeEffect.style = .soft
        NSLayoutConstraint.activate([
            headerGround.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            headerGround.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            headerGround.topAnchor.constraint(equalTo: view.topAnchor),
            headerGround.bottomAnchor.constraint(equalTo: header.bottomAnchor, constant: Spacing.xs),
        ])
        NSLayoutConstraint.activate([
            collectionView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            collectionView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            collectionView.topAnchor.constraint(equalTo: view.topAnchor),
            collectionView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            header.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: Spacing.l),
            header.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -Spacing.l),
            header.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: Spacing.xs),
            header.heightAnchor.constraint(equalToConstant: Metrics.tapTarget),
            glass.leadingAnchor.constraint(equalTo: header.leadingAnchor),
            glass.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            glass.widthAnchor.constraint(equalToConstant: Metrics.tapTarget),
            glass.heightAnchor.constraint(equalToConstant: Metrics.tapTarget),
            closeButton.leadingAnchor.constraint(equalTo: glass.contentView.leadingAnchor),
            closeButton.trailingAnchor.constraint(equalTo: glass.contentView.trailingAnchor),
            closeButton.topAnchor.constraint(equalTo: glass.contentView.topAnchor),
            closeButton.bottomAnchor.constraint(equalTo: glass.contentView.bottomAnchor),
            titleLabel.centerXAnchor.constraint(equalTo: header.centerXAnchor),
            titleLabel.centerYAnchor.constraint(equalTo: header.centerYAnchor),
        ])
        applySnapshot(animated: false)
        renderImages()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        // The list scrolls under the header.
        let top = headerGround.frame.maxY + Spacing.xs - view.safeAreaInsets.top
        if collectionView.contentInset.top != top { collectionView.contentInset.top = top }
    }

    // MARK: Data

    private func applySnapshot(animated: Bool) {
        var snapshot = NSDiffableDataSourceSnapshot<Int, UUID>()
        snapshot.appendSections([0])
        snapshot.appendItems(messages.map(\.id))
        dataSource.apply(snapshot, animatingDifferences: animated)
    }

    func message(_ id: UUID) -> ProofMessage? {
        messages.first { $0.id == id }
    }

    /// Deletes a message, as a sender's unsend or the user's Delete would.
    func delete(_ id: UUID) {
        guard messages.contains(where: { $0.id == id }) else { return }
        Signposts.signposter.emitEvent(Signposts.proofDeleteMessage)
        messages.removeAll { $0.id == id }
        applySnapshot(animated: !Motion.prefersCrossfade)
        onDelete?(id)
    }

    /// Scrolls to the newest message (the conversation opens at its end).
    func scrollToEnd() {
        guard let last = messages.indices.last else { return }
        view.layoutIfNeeded()
        collectionView.scrollToItem(at: IndexPath(item: last, section: 0), at: .bottom, animated: false)
    }

    /// The cards' pictures, drawn off the main thread (stand-ins for the images a real card
    /// carries), then put in place.
    private func renderImages() {
        let cards = messages.compactMap { message in message.card.map { (message.id, $0) } }
        let palettes = ProofArt.palettes()
        Task { [weak self] in
            let drawn = await Task.detached(priority: .userInitiated) {
                cards.map { id, card in (id, ProofArt.image(for: card, seed: id, palettes: palettes)) }
            }.value
            guard let self else { return }
            for (id, image) in drawn { images[id] = image }
            var snapshot = dataSource.snapshot()
            snapshot.reconfigureItems(drawn.map(\.0).filter { snapshot.indexOfItem($0) != nil })
            await dataSource.apply(snapshot, animatingDifferences: false)
        }
    }

    func image(for id: UUID) -> UIImage? { images[id] }

    // MARK: UICollectionViewDelegate

    func collectionView(_ collectionView: UICollectionView, shouldSelectItemAt indexPath: IndexPath) -> Bool {
        guard let id = dataSource.itemIdentifier(for: indexPath), let message = message(id), message.card != nil else { return false }
        onOpen?(message)
        return false
    }

    func collectionView(
        _ collectionView: UICollectionView, contextMenuConfigurationForItemsAt indexPaths: [IndexPath], point: CGPoint
    ) -> UIContextMenuConfiguration? {
        guard let indexPath = indexPaths.first, let id = dataSource.itemIdentifier(for: indexPath), let message = message(id)
        else { return nil }
        return UIContextMenuConfiguration(identifier: id as NSUUID, previewProvider: nil) { [weak self] _ in
            var actions: [UIMenuElement] = []
            if message.card != nil {
                actions.append(UIAction(title: "Open", image: UIImage(systemName: "arrow.up.forward.square")) { _ in
                    self?.onOpen?(message)
                })
            }
            let delete = UIAction(title: "Delete", image: UIImage(systemName: "trash"), attributes: .destructive) { _ in
                // Once the menu's preview has gone back into the cell: one card leaves, not two.
                self?.pendingDelete = id
            }
            delete.accessibilityIdentifier = "proofDeleteMessage"
            actions.append(delete)
            return UIMenu(children: actions)
        }
    }

    func collectionView(
        _ collectionView: UICollectionView, willEndContextMenuInteraction configuration: UIContextMenuConfiguration,
        animator: (any UIContextMenuInteractionAnimating)?
    ) {
        guard let id = pendingDelete else { return }
        pendingDelete = nil
        if let animator {
            animator.addCompletion { [weak self] in self?.delete(id) }
        } else {
            delete(id)
        }
    }

    // MARK: Layout

    private static func layout() -> UICollectionViewLayout {
        let size = NSCollectionLayoutSize(widthDimension: .fractionalWidth(1), heightDimension: .estimated(120))
        let item = NSCollectionLayoutItem(layoutSize: size)
        let group = NSCollectionLayoutGroup.vertical(layoutSize: size, subitems: [item])
        let section = NSCollectionLayoutSection(group: group)
        section.interGroupSpacing = Spacing.s
        section.contentInsets = NSDirectionalEdgeInsets(top: Spacing.s, leading: Spacing.l, bottom: Spacing.xl, trailing: Spacing.l)
        return UICollectionViewCompositionalLayout(section: section)
    }

    /// The card's view for `id` when its cell is on screen. Looked up by the message, never kept:
    /// a recycled cell is always the right one.
    fileprivate func cardView(for id: UUID) -> PostCardView? {
        guard let indexPath = dataSource.indexPath(for: id),
              let cell = collectionView.cellForItem(at: indexPath) as? ProofMessageCell else { return nil }
        return cell.cardView
    }
}

// MARK: - The zoom's source

extension ProofConversationViewController: CardZoomSource {
    var transitionView: UIView { view }

    /// Back reopens the conversation at the message: where the user left it when the card is
    /// still mostly on screen there (the page lands exactly where it was tapped), else scrolled
    /// to it.
    func prepareForTransition(to id: UUID, revealFully: Bool) {
        loadViewIfNeeded()
        view.layoutIfNeeded()
        guard revealFully, let indexPath = dataSource.indexPath(for: id) else { return }
        let visible = collectionView.bounds.inset(by: collectionView.adjustedContentInset)
        let frame = collectionView.layoutAttributesForItem(at: indexPath)?.frame ?? .null
        // At least half of the card clear of the header: else it comes into view first, so the
        // page never lands under the header.
        let shown = visible.intersection(frame)
        if shown.isNull || shown.height < frame.height / 2 {
            collectionView.scrollToItem(at: indexPath, at: .centeredVertically, animated: false)
            collectionView.layoutIfNeeded()
        }
    }

    /// The card's picture (the whole card when it has none), only when it is on screen.
    func thumbnailFrame(for id: UUID, in target: UIView) -> CGRect? {
        guard let card = cardView(for: id) else { return nil }
        let picture: UIView = card.imageView.isHidden ? card : card.imageView
        let frame = picture.convert(picture.bounds, to: target)
        let visible = collectionView.convert(collectionView.bounds, to: target)
        return frame.intersects(visible) ? frame : nil
    }

    func setThumbnailHidden(for id: UUID?) {
        let previous = hiddenID
        hiddenID = id
        for changed in [previous, id].compactMap({ $0 }) {
            cardView(for: changed)?.imageView.alpha = changed == id ? 0 : 1
        }
    }

    /// The card's picture has no edge of its own.
    func thumbnailBorder(for id: UUID) -> (width: CGFloat, color: CGColor?) { (0, nil) }
    func setTransitionEdgeHidden(for id: UUID?) {}

    /// The list zooms as one surface with the card, as the switcher's cards do; the header's
    /// controls fade. Its paper ground stays, so the zoomed list never runs under the status bar.
    var transitionContent: [UIView] { [collectionView, header] }

    func setTransitionLock(_ locked: Bool) {
        collectionView.isScrollEnabled = !locked
    }

    /// The conversation has no title rows over its cards, no backdrop and no card shadow.
    func setHeaderFade(_ fade: CGFloat) {}
    func setBackdropFade(_ fade: CGFloat) {}
    func setTransitionShadowFade(_ fade: CGFloat, for id: UUID) {}
    func endTransitionShadowFade(for id: UUID) {}
    func stopTransitionFades() {}

    /// Its header and composer are on screen already, or cost nothing to draw.
    func setControlsHeld(_ held: Bool) {}

    /// Cards never overlap here.
    var transitionStacksCards: Bool { false }
    var transitionHost: UIView { collectionView }
    var transitionCardWidth: CGFloat { ProofMessageCell.cardWidth(in: view.bounds.width) }
    func holdLaterCards(above id: UUID, in clip: UIView) -> [UIView] { [] }
    func returnHeldCards() {}
}

// MARK: - Cells

final class ProofMessageCell: UICollectionViewCell {
    let cardView = PostCardView()
    private let bubble = UIView()
    private let label = UILabel()
    private var leading: NSLayoutConstraint!
    private var trailing: NSLayoutConstraint!
    private var cardLeading: NSLayoutConstraint!
    private var cardTrailing: NSLayoutConstraint!
    private var cardWidth: NSLayoutConstraint!

    static func cardWidth(in width: CGFloat) -> CGFloat {
        min(320, (width - 2 * Spacing.l) * 0.78)
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        bubble.layer.cornerRadius = PostCardView.radius
        bubble.layer.cornerCurve = .continuous
        label.numberOfLines = 0
        label.font = .preferredFont(forTextStyle: .body)
        label.adjustsFontForContentSizeCategory = true
        label.translatesAutoresizingMaskIntoConstraints = false
        bubble.addSubview(label)
        bubble.translatesAutoresizingMaskIntoConstraints = false
        cardView.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(bubble)
        contentView.addSubview(cardView)
        leading = bubble.leadingAnchor.constraint(equalTo: contentView.leadingAnchor)
        trailing = bubble.trailingAnchor.constraint(equalTo: contentView.trailingAnchor)
        cardLeading = cardView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor)
        cardTrailing = cardView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor)
        cardWidth = cardView.widthAnchor.constraint(equalToConstant: 280)
        let bubbleBottom = bubble.bottomAnchor.constraint(equalTo: contentView.bottomAnchor)
        bubbleBottom.priority = .init(999)
        let cardBottom = cardView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor)
        cardBottom.priority = .init(999)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: bubble.leadingAnchor, constant: Spacing.m),
            label.trailingAnchor.constraint(equalTo: bubble.trailingAnchor, constant: -Spacing.m),
            label.topAnchor.constraint(equalTo: bubble.topAnchor, constant: Spacing.s),
            label.bottomAnchor.constraint(equalTo: bubble.bottomAnchor, constant: -Spacing.s),
            bubble.topAnchor.constraint(equalTo: contentView.topAnchor),
            bubble.widthAnchor.constraint(lessThanOrEqualTo: contentView.widthAnchor, multiplier: 0.78),
            cardView.topAnchor.constraint(equalTo: contentView.topAnchor),
            cardWidth,
        ])
        bubbleBottom.isActive = true
        cardBottom.isActive = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func configure(_ message: ProofMessage, image: UIImage?, hidesImage: Bool) {
        let isCard = message.card != nil
        bubble.isHidden = isCard
        cardView.isHidden = !isCard
        leading.isActive = false
        trailing.isActive = false
        cardLeading.isActive = false
        cardTrailing.isActive = false
        if let card = message.card {
            cardView.configure(card, image: image)
            cardView.imageView.alpha = hidesImage ? 0 : 1
            cardWidth.constant = Self.cardWidth(in: bounds.width > 0 ? bounds.width : 390)
            (message.fromMe ? cardTrailing : cardLeading).isActive = true
        } else {
            label.text = message.text
            bubble.backgroundColor = message.fromMe ? Palette.accent : Palette.paperCard
            label.textColor = message.fromMe ? .white : Palette.ink
            (message.fromMe ? trailing : leading).isActive = true
        }
        accessibilityIdentifier = isCard ? "proofCard" : "proofText"
    }

    override func preferredLayoutAttributesFitting(
        _ layoutAttributes: UICollectionViewLayoutAttributes
    ) -> UICollectionViewLayoutAttributes {
        if !cardView.isHidden { cardWidth.constant = Self.cardWidth(in: layoutAttributes.size.width) }
        return super.preferredLayoutAttributesFitting(layoutAttributes)
    }
}

// MARK: - Mock data

extension ProofConversationViewController {
    static func messageID(_ index: Int) -> UUID {
        UUID(uuidString: String(format: "6D657373-6167-4573-9000-%012d", index))!
    }

    /// Forty messages, a dozen of them cards of every shape: posts, reels, a Short, a TikTok, an
    /// X post and a card nothing could be read for.
    static func mockMessages() -> [ProofMessage] {
        let cards: [PostCard] = [
            PostCard(url: URL(string: "https://www.instagram.com/p/CUyGAcRJBLx/")!, platform: .instagram,
                     authorName: "NASA", caption: "It takes two to tango: a pair of galaxies caught mid-dance by Hubble.",
                     imageAspect: 1, isVideo: false),
            PostCard(url: URL(string: "https://www.youtube.com/watch?v=aqz-KE-bpKQ")!, platform: .youtube,
                     authorName: "Blender", title: "Big Buck Bunny 60fps 4K", imageAspect: 16.0 / 9.0, isVideo: true, durationSeconds: 635),
            PostCard(url: URL(string: "https://www.instagram.com/reel/DDmBy_zRria/")!, platform: .instagram,
                     authorName: "sunshinenateastro", caption: "Jupiter and the Moon, one night apart.", imageAspect: 0.5625, isVideo: true),
            PostCard(url: URL(string: "https://www.tiktok.com/@nba/video/7255379108241198378")!, platform: .tiktok,
                     handle: "nba", imageAspect: 0.5625, isVideo: true),
            PostCard(url: URL(string: "https://x.com/NASA/status/1383221042504638464")!, platform: .x,
                     authorName: "NASA", caption: "The Mars Helicopter's blades spin up for a test on Mars."),
            PostCard(url: URL(string: "https://www.instagram.com/p/CU5Ok8WhUNm/")!, platform: .instagram),
            PostCard(url: URL(string: "https://www.youtube.com/shorts/YlvcFJOE-OE")!, platform: .youtube,
                     authorName: "MrBeast", title: "Giving iPhones Instead Of Candy on Halloween", imageAspect: 0.5625, isVideo: true, durationSeconds: 42),
            PostCard(url: URL(string: "https://www.instagram.com/p/B4A3Fsup8q0/")!, platform: .instagram,
                     authorName: "NASA", caption: "That's here. That's home.", imageAspect: 0.8, isVideo: false),
        ]
        let texts = [
            "Did you see this?", "Ha, yes", "This one is better", "Watch till the end", "Where was this?",
            "Sending you the one I mentioned", "Ok that's amazing", "Same place as last year", "Look at the light",
            "I can't stop watching it", "Found it", "One more", "Saving this", "Wow", "Tonight?", "Yes!",
        ]
        var messages: [ProofMessage] = []
        var cardIndex = 0
        var textIndex = 0
        for index in 0..<40 {
            let fromMe = index % 3 == 1
            let id = messageID(index)
            if index % 3 == 0, cardIndex < cards.count * 2 {
                messages.append(ProofMessage(id: id, fromMe: fromMe, text: nil, card: cards[cardIndex % cards.count]))
                cardIndex += 1
            } else {
                messages.append(ProofMessage(id: id, fromMe: fromMe, text: texts[textIndex % texts.count], card: nil))
                textIndex += 1
            }
        }
        return messages
    }
}

/// Stand-in pictures for the mock cards: a soft gradient in Plain's colors, drawn off the main
/// thread. Real cards carry the post's image.
nonisolated enum ProofArt {
    /// Plain's mark colors, read on the main actor.
    @MainActor
    static func palettes() -> [[CGColor]] {
        [
            Palette.Mark.sky,
            [Palette.Mark.planet[0], Palette.Mark.planet[1], Palette.Mark.atmosphere],
            [Palette.Mark.fold[0], Palette.Mark.fold[2], Palette.Mark.fold[3]],
            [Palette.mint, Palette.accent, Palette.Mark.planet[1]],
        ].map { $0.map(\.cgColor) }
    }

    static func image(for card: PostCard, seed: UUID, palettes: [[CGColor]]) -> UIImage? {
        guard !card.isFallback, let aspect = card.imageAspect else { return nil }
        let width: CGFloat = 600
        let size = CGSize(width: width, height: (width / aspect).rounded())
        guard !palettes.isEmpty else { return nil }
        let colors = palettes[Int(seed.uuid.15) % palettes.count]
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format).image { context in
            let cg = context.cgContext
            let space = CGColorSpaceCreateDeviceRGB()
            guard let gradient = CGGradient(colorsSpace: space, colors: colors as CFArray, locations: [0, 0.6, 1])
            else { return }
            cg.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: size.width, y: size.height), options: [])
            // A soft light, so pictures differ at a glance.
            let light = UIColor.white.withAlphaComponent(0.18).cgColor
            cg.setFillColor(light)
            let radius = size.width * 0.35
            cg.fillEllipse(in: CGRect(x: size.width * 0.55 - radius, y: size.height * 0.3 - radius, width: radius * 2, height: radius * 2))
        }
    }
}
#endif
