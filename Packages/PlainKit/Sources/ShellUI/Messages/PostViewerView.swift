#if canImport(UIKit)
import BrowserCore
import DesignSystem
import UIKit

/// The post viewer (docs/research/post-viewing.md; owner, 2026-12-07): a card's post over the
/// chat. Plain's header (Close, where the page is, "Open as Tab", a small menu) over the page's
/// place, which the pool fills with the viewer's web view or its post frame. The view owns no
/// web view: `pageContainer` is only where the pool puts one.
final class PostViewerView: UIView, UIGestureRecognizerDelegate {
    /// Where the pool puts the page (`WebViewPool.attach(_:to:)`).
    let pageContainer = UIView()
    /// A swipe down on the header closes the viewer under the finger.
    let dismissPan = UIPanGestureRecognizer()

    var onClose: (() -> Void)?
    var onBack: (() -> Void)?
    var onOpenAsTab: (() -> Void)?
    var onShare: ((UIView) -> Void)?
    var onCopyLink: (() -> Void)?

    private let header = UIView()
    private let hairline = UIView()
    private let closeButton = UIButton(configuration: .plain())
    private let backButton = UIButton(configuration: .plain())
    private let tabButton = UIButton(configuration: .plain())
    private let moreButton = UIButton(configuration: .plain())
    private let titleLabel = UILabel()
    private let hostLabel = UILabel()
    private let progressBar = ProgressBar.pageLoad()
    private var isLoading = false
    private let coverSpinner = UIActivityIndicatorView(style: .medium)
    /// "Open as Tab" with its words, and as its symbol alone where the header is narrow.
    private var tabConfiguration = UIButton.Configuration.plain()
    /// The card's picture (or the post frame's stand-in) until the page has something to show.
    private var cover: UIView?

    static var headerHeight: CGFloat { CGFloat(FixedChoices.postViewerHeaderHeight) }

    /// Where the page starts, in the viewer's own coordinates.
    var contentTop: CGFloat { headerTop + Self.headerHeight }

    /// Beside the pane the viewer lies under the top bar, as a page does: its header's controls
    /// start below the whole bar (this far from its top edge), and its paper fills the space
    /// above them, under the bar's glass, however far the bar has collapsed. Nil: the safe area.
    var topReserve: CGFloat? {
        didSet { if oldValue != topReserve { setNeedsLayout() } }
    }

    private var headerTop: CGFloat { max(topReserve ?? 0, safeAreaInsets.top) }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = Palette.background
        accessibilityIdentifier = "postViewer"
        // The chat under the viewer is not read while it shows.
        accessibilityViewIsModal = true
        clipsToBounds = true

        closeButton.configuration?.image = UIImage(glyph: .close, size: .header)
        closeButton.tintColor = Palette.accentTextOnGlass
        closeButton.accessibilityLabel = String(localized: "Close")
        closeButton.accessibilityHint = String(localized: "Returns to the conversation.")
        closeButton.accessibilityIdentifier = "postViewer.close"
        closeButton.addAction(UIAction { [weak self] _ in self?.onClose?() }, for: .primaryActionTriggered)

        backButton.configuration?.image = UIImage(glyph: .back, size: .header)
        backButton.tintColor = Palette.accentTextOnGlass
        backButton.accessibilityLabel = String(localized: "Back")
        backButton.accessibilityIdentifier = "postViewer.back"
        backButton.isHidden = true
        backButton.addAction(UIAction { [weak self] _ in self?.onBack?() }, for: .primaryActionTriggered)

        var tab = UIButton.Configuration.plain()
        tab.image = UIImage(glyph: .open, size: .row)
        tab.title = String(localized: "Open as Tab")
        tab.imagePadding = Spacing.xs
        tab.contentInsets = NSDirectionalEdgeInsets(top: Spacing.s, leading: Spacing.s, bottom: Spacing.s, trailing: Spacing.s)
        tab.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
            var attributes = attributes
            attributes.font = .preferredFont(forTextStyle: .subheadline)
            return attributes
        }
        tabConfiguration = tab
        tabButton.configuration = tab
        tabButton.tintColor = Palette.accentTextOnGlass
        tabButton.accessibilityIdentifier = "postViewer.openAsTab"
        tabButton.accessibilityLabel = String(localized: "Open as Tab")
        tabButton.accessibilityHint = String(localized: "Moves this page to a browser tab and leaves Messages.")
        tabButton.maximumContentSizeCategory = .accessibilityMedium
        tabButton.addAction(UIAction { [weak self] _ in self?.onOpenAsTab?() }, for: .primaryActionTriggered)

        moreButton.configuration?.image = UIImage(glyph: .more, size: .header)
        moreButton.tintColor = Palette.accentTextOnGlass
        moreButton.accessibilityLabel = String(localized: "More")
        moreButton.accessibilityIdentifier = "postViewer.more"
        moreButton.showsMenuAsPrimaryAction = true
        moreButton.menu = UIMenu(children: [
            UIAction(title: String(localized: "Share…"), image: UIImage(glyph: .share)) { [weak self] _ in
                guard let self else { return }
                self.onShare?(self.moreButton)
            },
            UIAction(title: String(localized: "Copy Link"), image: UIImage(glyph: .copyLink)) { [weak self] _ in
                self?.onCopyLink?()
            },
        ])

        titleLabel.font = .preferredFont(forTextStyle: .subheadline).withWeight(.semibold)
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.maximumContentSizeCategory = .accessibilityMedium
        titleLabel.textColor = Palette.ink
        hostLabel.font = .preferredFont(forTextStyle: .caption1)
        hostLabel.adjustsFontForContentSizeCategory = true
        hostLabel.maximumContentSizeCategory = .accessibilityMedium
        hostLabel.textColor = Palette.inkSecondary
        hostLabel.lineBreakMode = .byTruncatingHead

        hairline.backgroundColor = Palette.paperHairline
        progressBar.isUserInteractionEnabled = false
        coverSpinner.hidesWhenStopped = true
        coverSpinner.color = Palette.inkSecondary

        header.accessibilityIdentifier = "postViewer.header"
        for view in [closeButton, backButton, titleLabel, hostLabel, tabButton, moreButton, hairline, progressBar] { header.addSubview(view) }
        pageContainer.backgroundColor = Palette.background
        pageContainer.clipsToBounds = true
        addSubview(pageContainer)
        addSubview(header)

        dismissPan.delegate = self
        header.addGestureRecognizer(dismissPan)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// The header's words: the page's title over its host. A framed post's own header names who
    /// posted it, so the viewer's says only where it is from.
    func setTitle(_ title: String?, url: URL?) {
        var host = url?.host() ?? ""
        if host.hasPrefix("www.") { host.removeFirst(4) }
        let title = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        titleLabel.text = title.isEmpty ? host : title
        hostLabel.text = title.isEmpty ? nil : host
        hostLabel.isHidden = hostLabel.text == nil
        header.accessibilityLabel = [titleLabel.text, hostLabel.text].compactMap { $0 }.joined(separator: ", ")
        setNeedsLayout()
    }

    /// Back shows only with a page to go back to (the viewer's page went on from the post).
    func setCanGoBack(_ canGoBack: Bool) {
        guard backButton.isHidden == canGoBack else { return }
        backButton.isHidden = !canGoBack
        setNeedsLayout()
    }

    /// The load's progress along the header's lower edge (the pill's own bar); gone once the
    /// page is in.
    func setProgress(_ value: Double, isLoading: Bool) {
        if isLoading {
            if !self.isLoading { progressBar.begin() }
            progressBar.setProgress(value)
        } else if self.isLoading {
            progressBar.finish()
        }
        self.isLoading = isLoading
    }

    /// Puts `view` over the page's place until the page shows (`dropCover`).
    func setCover(_ view: UIView?) {
        cover?.removeFromSuperview()
        cover = view
        guard let view else { return coverSpinner.stopAnimating() }
        view.isUserInteractionEnabled = false
        view.accessibilityElementsHidden = true
        view.frame = pageContainer.bounds
        view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        pageContainer.addSubview(view)
        // The picture is not the post yet: a spinner over it says so until the post shows.
        coverSpinner.center = CGPoint(x: view.bounds.midX, y: view.bounds.midY)
        coverSpinner.autoresizingMask = [.flexibleLeftMargin, .flexibleRightMargin, .flexibleTopMargin, .flexibleBottomMargin]
        view.addSubview(coverSpinner)
        coverSpinner.startAnimating()
    }

    /// The pool put the page in: the cover stays over it.
    func keepCoverOnTop() {
        if let cover { pageContainer.bringSubviewToFront(cover) }
    }

    /// The page has something to show: the cover fades off it.
    func dropCover() {
        guard let cover else { return }
        self.cover = nil
        coverSpinner.stopAnimating()
        Motion.animate(Motion.quick, changes: { cover.alpha = 0 }, completion: Motion.ensured(Motion.quickSpring) { cover.removeFromSuperview() })
    }

    /// The card's picture on the page's ground, at the page's top: what a page's cover shows.
    static func pictureCover(_ image: UIImage?, size: CGSize) -> UIView {
        let view = UIView(frame: CGRect(origin: .zero, size: size))
        view.backgroundColor = Palette.background
        view.clipsToBounds = true
        if let image, image.size.width > 0 {
            let imageView = UIImageView(image: image)
            imageView.contentMode = .scaleAspectFill
            imageView.clipsToBounds = true
            imageView.frame = CGRect(x: 0, y: 0, width: size.width, height: size.width * image.size.height / image.size.width)
            imageView.autoresizingMask = [.flexibleWidth]
            view.addSubview(imageView)
        }
        return view
    }

    /// A picture of the viewer as it opens, for the zoom from the card: the header and the
    /// cover, never live.
    static func standIn(title: String?, url: URL?, cover: UIView, size: CGSize, safeTop: CGFloat) -> UIView {
        let view = PostViewerView(frame: CGRect(origin: .zero, size: size))
        view.standInSafeTop = safeTop
        view.isUserInteractionEnabled = false
        view.accessibilityElementsHidden = true
        view.setTitle(title, url: url)
        view.layoutIfNeeded()
        view.setCover(cover)
        return view
    }

    /// A stand-in is not in a window when it is laid out: it is told the safe area's top.
    private var standInSafeTop: CGFloat?

    override func layoutSubviews() {
        super.layoutSubviews()
        let top = standInSafeTop ?? headerTop
        let height = Self.headerHeight
        header.frame = CGRect(x: 0, y: 0, width: bounds.width, height: top + height)
        pageContainer.frame = CGRect(x: 0, y: top + height, width: bounds.width, height: max(0, bounds.height - top - height))
        let rtl = effectiveUserInterfaceLayoutDirection == .rightToLeft
        func placed(_ rect: CGRect) -> CGRect {
            rtl ? CGRect(x: bounds.width - rect.maxX, y: rect.minY, width: rect.width, height: rect.height) : rect
        }
        let left = safeAreaInsets.left + Spacing.xs
        let right = bounds.width - safeAreaInsets.right - Spacing.xs
        let target = Metrics.tapTarget
        let buttonY = top + (height - target) / 2
        closeButton.frame = placed(CGRect(x: left, y: buttonY, width: target, height: target))
        moreButton.frame = placed(CGRect(x: right - target, y: buttonY, width: target, height: target))
        // The words keep a third of the row at least. Where "Open as Tab" would leave them less
        // (a narrow phone with Back showing, large text), it shows as its symbol alone; its
        // spoken label stays. Measured before mirroring, so it is the same right to left.
        backButton.frame = placed(CGRect(x: left + target, y: buttonY, width: target, height: target))
        let textLeft = left + target * (backButton.isHidden ? 1 : 2) + Spacing.xs
        let room = right - target - textLeft
        var full = tabConfiguration
        let fullWidth = ceil(UIButton(configuration: full).sizeThatFits(CGSize(width: room, height: target)).width)
        let compact = room - fullWidth - Spacing.s < room / 3
        if compact { full.title = nil }
        if (tabButton.configuration?.title == nil) != compact { tabButton.configuration = full }
        let tabWidth = compact ? target : fullWidth
        tabButton.frame = placed(CGRect(x: right - target - tabWidth, y: buttonY, width: tabWidth, height: target))
        let textWidth = max(0, right - target - tabWidth - Spacing.s - textLeft)
        let titleHeight = ceil(titleLabel.font.lineHeight)
        let hostHeight = hostLabel.isHidden ? 0 : ceil(hostLabel.font.lineHeight)
        let textTop = top + (height - titleHeight - hostHeight) / 2
        titleLabel.frame = placed(CGRect(x: textLeft, y: textTop, width: textWidth, height: titleHeight))
        hostLabel.frame = placed(CGRect(x: textLeft, y: textTop + titleHeight, width: textWidth, height: hostHeight))
        titleLabel.textAlignment = rtl ? .right : .left
        hostLabel.textAlignment = rtl ? .right : .left
        let line = 1 / max(1, traitCollection.displayScale)
        hairline.frame = CGRect(x: 0, y: header.bounds.height - line, width: bounds.width, height: line)
        progressBar.frame = CGRect(x: 0, y: header.bounds.height - 2.5, width: bounds.width, height: 2.5)
    }

    // MARK: UIGestureRecognizerDelegate

    /// Only a downward drag closes: a sideways one is not the viewer's.
    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard gestureRecognizer === dismissPan else { return true }
        let velocity = dismissPan.velocity(in: self)
        return velocity.y > 0 && abs(velocity.y) > abs(velocity.x)
    }
}

private extension UIFont {
    func withWeight(_ weight: UIFont.Weight) -> UIFont {
        let descriptor = fontDescriptor.addingAttributes([.traits: [UIFontDescriptor.TraitKey.weight: weight]])
        return UIFont(descriptor: descriptor, size: 0)
    }
}
#endif
