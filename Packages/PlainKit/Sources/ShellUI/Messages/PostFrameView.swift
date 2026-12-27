#if canImport(UIKit)
import BrowserCore
import DesignSystem
import PerfSignposts
import UIKit
import WebEngine
import WebKit

/// Post View, what a post frame shows in its tab (docs/research/post-viewing.md, "Post View";
/// docs/research/messages.md §4): Plain's header (the platform, who posted, Show Website) over
/// the platform's embed, on black for a video and on Plain's ground for a post. The stage runs to
/// the bottom edge behind the bar, as a page does: a post scrolls under the bar and ends above it,
/// a player stands clear of it. The embed is the platform's, untouched: this view sits around it,
/// never on it. When the platform will not show
/// the post, its real page takes this view's place (`PostFrame`); "Tap to reload" when the
/// embed's web view went.
///
/// Trust (§4): the platform's name and symbol come from Plain's recognizer; the author's name
/// and handle come from the card and show as plain text only.
final class PostFrameView: UIView, PostFrameSurface {
    /// Weak: the frame owns this view (`PostFrame.surface`).
    private weak var postFrame: PostFrame?
    private let post: FramedPost
    private var obscured = UIEdgeInsets.zero
    private weak var placedWebView: WKWebView?
    /// A stand-in's picture of the post, where the post will be.
    private var picture: UIImageView?

    private let header = UIView()
    private let mark = UIImageView()
    private let nameLabel = UILabel()
    private let detailLabel = UILabel()
    private let openButton = RowTallButton(configuration: .plain())
    private let stage = UIView()
    private let spinner = UIActivityIndicatorView(style: .medium)
    private let reloadButton = UIButton(configuration: .plain())
    private let fallback = UIStackView()
    private let fallbackLabel = UILabel()
    private let fallbackOpen = UIButton(configuration: .borderedProminent())
    private let fallbackRetry = UIButton(configuration: .plain())

    private var platform: String { post.link.platform.displayName }
    /// The embed plays on black; a post, the fallback and the wait sit on Plain's ground.
    /// A player that fills the frame stands on black; an embed that keeps its own size (Facebook's
    /// landscape video) on Plain's ground, as a post does, and so does Spotify's, which is no video.
    private var showsBlackStage: Bool {
        (post.isVideo || post.link.platform == .youtube) && (postFrame?.page.fillsFrame ?? EmbedHostPage(post.link).fillsFrame) && postFrame?.phase != .unavailable
    }

    convenience init(_ postFrame: PostFrame) {
        self.init(post: postFrame.post, postFrame: postFrame)
    }

    /// `postFrame` nil: a stand-in (`standIn(for:picture:size:top:bottom:waits:)`), never live.
    private init(post: FramedPost, postFrame: PostFrame?) {
        self.postFrame = postFrame
        self.post = post
        super.init(frame: .zero)
        backgroundColor = Palette.background
        accessibilityIdentifier = "postFrame"

        mark.image = UIImage(systemName: post.link.platform.symbolName)
        mark.tintColor = Palette.inkSecondary
        mark.contentMode = .scaleAspectFit
        mark.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .body)

        nameLabel.font = .preferredFont(forTextStyle: .headline)
        nameLabel.adjustsFontForContentSizeCategory = true
        nameLabel.textColor = Palette.ink
        // The card's words, as text: who posted, else the platform's name.
        nameLabel.text = post.authorName ?? post.handle.map { "@\($0)" } ?? platform
        detailLabel.font = .preferredFont(forTextStyle: .footnote)
        detailLabel.adjustsFontForContentSizeCategory = true
        detailLabel.textColor = Palette.inkSecondary
        let hasName = post.authorName != nil || post.handle != nil
        detailLabel.text = post.authorName != nil && post.handle != nil
            ? "@\(post.handle ?? "") · \(platform)" : hasName ? platform : nil
        detailLabel.isHidden = detailLabel.text == nil

        // Show Website: the way out of Plain's view to the post's real page, always on screen
        // and plainly a button (owner, 2026-12-08: "an obvious way to close it and go to the
        // actual page"). The words of Show Reader's kind (ui-reference: "Show Reader").
        let openTitle = String(localized: "Show Website")
        var website = UIButton.Configuration.tinted()
        website.title = openTitle
        website.cornerStyle = .capsule
        website.contentInsets = NSDirectionalEdgeInsets(top: Spacing.xs, leading: Spacing.m, bottom: Spacing.xs, trailing: Spacing.m)
        website.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
            var attributes = attributes
            attributes.font = .preferredFont(forTextStyle: .subheadline).withSemibold()
            return attributes
        }
        website.titleLineBreakMode = .byTruncatingTail
        openButton.configuration = website
        openButton.tintColor = Palette.accentTextOnGlass
        openButton.maximumContentSizeCategory = .accessibilityMedium
        openButton.accessibilityIdentifier = "postFrame.open"
        openButton.accessibilityHint = String(localized: "Leaves Post View and loads the post's page.")
        openButton.addAction(UIAction { [weak self] _ in self?.showWebsite() }, for: .primaryActionTriggered)

        header.accessibilityIdentifier = "postFrame.header"
        for view in [mark, nameLabel, detailLabel, openButton] { header.addSubview(view) }

        stage.clipsToBounds = true
        spinner.hidesWhenStopped = true
        stage.addSubview(spinner)

        reloadButton.configuration?.title = String(localized: "Tap to reload")
        reloadButton.configuration?.image = UIImage(systemName: "arrow.clockwise")
        reloadButton.configuration?.imagePlacement = .top
        reloadButton.configuration?.imagePadding = Spacing.s
        reloadButton.accessibilityIdentifier = "postFrame.reload"
        reloadButton.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            Haptic.tap.play(in: self)
            self.postFrame?.reload("tap")
        }, for: .primaryActionTriggered)
        stage.addSubview(reloadButton)

        fallbackLabel.font = .preferredFont(forTextStyle: .body)
        fallbackLabel.adjustsFontForContentSizeCategory = true
        fallbackLabel.textColor = Palette.textPrimary
        fallbackLabel.textAlignment = .center
        fallbackLabel.numberOfLines = 0
        fallbackLabel.text = String(localized: "\(platform) can't show this post here.")
        fallbackOpen.configuration?.title = openTitle
        fallbackOpen.configuration?.cornerStyle = .capsule
        // The main button of Messages' screens (the Passport's, the empty list's): headline
        // type and room around it, so it reads as the way out, not a tag.
        fallbackOpen.configuration?.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
            var attributes = attributes
            attributes.font = UIFont.preferredFont(forTextStyle: .headline)
            return attributes
        }
        fallbackOpen.configuration?.contentInsets = NSDirectionalEdgeInsets(top: 14, leading: 28, bottom: 14, trailing: 28)
        // White words on a filled button: the deeper step of Lagoon keeps them 4.5:1 or more.
        fallbackOpen.tintColor = Palette.accentFill
        fallbackOpen.accessibilityIdentifier = "postFrame.fallback.open"
        fallbackOpen.addAction(UIAction { [weak self] _ in self?.showWebsite() }, for: .primaryActionTriggered)
        fallbackRetry.configuration?.title = String(localized: "Try Again")
        // The header's action color: readable on paper, as strong as Open in <platform>.
        fallbackRetry.tintColor = Palette.accentTextOnGlass
        fallbackRetry.accessibilityIdentifier = "postFrame.fallback.retry"
        fallbackRetry.addAction(UIAction { [weak self] _ in self?.postFrame?.reload("retry") }, for: .primaryActionTriggered)
        for view in [fallbackLabel, fallbackOpen, fallbackRetry] { fallback.addArrangedSubview(view) }
        fallback.axis = .vertical
        fallback.alignment = .center
        fallback.spacing = Spacing.l
        fallback.setCustomSpacing(Spacing.xs, after: fallbackOpen)
        fallback.accessibilityIdentifier = "postFrame.fallback"
        stage.addSubview(fallback)

        addSubview(stage)
        addSubview(header)
        update(animated: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    // MARK: PostFrameSurface

    func postFrameDidChange() {
        update(animated: window != nil)
    }

    func drawAttentionToWebsite() {
        Haptic.tap.play(in: self)
        // The pulse of a thing the screen points at (ui-motion §3): out on `quick`, back on
        // `zoomReturn`, once. Under Reduce Motion the haptic alone.
        guard !Motion.prefersCrossfade, !openButton.isHidden else { return }
        let button = openButton
        Motion.animate(Motion.quick, changes: {
            button.transform = CGAffineTransform(scaleX: Motion.pulseScale, y: Motion.pulseScale)
        }, completion: Motion.ensured(Motion.quickSpring) {
            Motion.animate(Motion.zoomReturn) { button.transform = .identity }
        })
    }

    var embedSize: CGSize {
        layoutIfNeeded()
        return embedFrame.size
    }

    func setObscured(_ insets: UIEdgeInsets) {
        guard insets != obscured else { return }
        obscured = insets
        setNeedsLayout()
    }

    // MARK: State

    private func update(animated: Bool) {
        // A stand-in is the frame before its embed: it waits, with no way to reload.
        let phase = postFrame?.phase ?? .loading
        let webView = postFrame?.webView
        if placedWebView !== webView {
            placedWebView?.removeFromSuperview()
            placedWebView = webView
            if let webView {
                // Unseen until the post is in: no half-drawn embed, no flash of its white page.
                webView.alpha = phase == .shown ? 1 : 0
                // The post runs under the bar's glass with no band over it, as a page.
                webView.scrollView.hideChromeEdgeEffects()
                stage.insertSubview(webView, at: 0)
                setNeedsLayout()
            }
        }
        if let webView, phase == .shown, webView.alpha < 1 {
            if animated {
                UIView.animate(withDuration: Motion.crossfadeDuration, delay: 0, options: [.allowUserInteraction, .beginFromCurrentState]) {
                    webView.alpha = 1
                }
            } else {
                webView.alpha = 1
            }
        }
        stage.backgroundColor = showsBlackStage ? .black : .clear
        let onBlack: UIColor = showsBlackStage ? .white : Palette.ink
        spinner.color = showsBlackStage ? .white : Palette.inkSecondary
        if phase == .loading { spinner.startAnimating() } else { spinner.stopAnimating() }
        reloadButton.tintColor = onBlack
        reloadButton.isHidden = phase != .stopped
        fallback.isHidden = phase != .unavailable
        // The fallback has the button itself: one way out on screen, not two.
        openButton.isHidden = phase == .unavailable
        setNeedsLayout()
    }

    // MARK: Stand-in

    /// The frame as it will show, for the card-to-tab zoom to land on and to hold until the embed
    /// is in: the same header and ground, and the card's picture where the post will be (at the
    /// top of a post's stage; centered on a video's black). The zoom then lands on the frame's own
    /// layout and colors, not on a page that changes as the frame replaces it. `bottom`: what the
    /// live frame will keep clear there (a stand-in is laid out before it is in a window).
    /// `waits`: the post is still to come, so the spinner turns.
    static func standIn(
        for post: FramedPost, picture: UIImage?, size: CGSize, top: CGFloat, bottom: CGFloat, waits: Bool = true
    ) -> PostFrameView {
        let view = PostFrameView(post: post, postFrame: nil)
        if !waits { view.spinner.stopAnimating() }
        view.frame = CGRect(origin: .zero, size: size)
        view.isUserInteractionEnabled = false
        view.accessibilityElementsHidden = true
        view.obscured = UIEdgeInsets(top: top, left: 0, bottom: bottom, right: 0)
        if let picture, picture.size.width > 0, picture.size.height > 0 {
            let imageView = UIImageView(image: picture)
            imageView.contentMode = .scaleAspectFill
            imageView.clipsToBounds = true
            // Under the spinner: the picture is not the post yet.
            view.stage.insertSubview(imageView, at: 0)
            view.picture = imageView
        }
        view.layoutIfNeeded()
        return view
    }

    /// Placed at every layout: the screen can turn or fold while the post loads.
    private func placePicture() {
        guard let picture, let size = picture.image?.size else { return }
        let stage = clearStage
        let height = stage.width * size.height / size.width
        let y = showsBlackStage ? max(0, (stage.height - height) / 2) : 0
        picture.frame = CGRect(x: 0, y: y, width: stage.width, height: min(height, stage.height))
    }

    // MARK: Layout

    /// What rests over the bottom of the frame: the bar, else the home indicator (in the post
    /// viewer no bar tells of itself).
    private var coveredBottom: CGFloat { max(obscured.bottom, safeAreaInsets.bottom) }

    /// The part of the stage clear of the bar, in the stage's coordinates.
    private var clearStage: CGRect {
        CGRect(x: 0, y: 0, width: stage.bounds.width, height: max(0, stage.bounds.height - coveredBottom))
    }

    /// A post that scrolls takes the whole stage and runs behind the bar; a player, which does not
    /// scroll, keeps its picture and its controls clear of it.
    private var embedScrolls: Bool { postFrame?.page.measuresItself ?? false }
    private var embedFrame: CGRect { embedScrolls ? stage.bounds : clearStage }

    /// Places the embed. A post's scroll range ends above the bar the way a page's does
    /// (`WebViewPool.setInsets`, `followObscuredBottom`).
    private func placeEmbed() {
        guard let webView = placedWebView else { return }
        webView.frame = embedFrame
        guard embedScrolls else { return }
        let insets = UIEdgeInsets(top: 0, left: 0, bottom: coveredBottom, right: 0)
        guard webView.obscuredContentInsets != insets else { return }
        webView.obscuredContentInsets = insets
        webView.scrollView.followObscuredBottom(coveredBottom)
    }

    override func safeAreaInsetsDidChange() {
        super.safeAreaInsetsDidChange()
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let left = obscured.left + Spacing.l
        let right = bounds.width - obscured.right - Spacing.l
        let nameHeight = ceil(nameLabel.font.lineHeight)
        let detailHeight = detailLabel.isHidden ? 0 : ceil(detailLabel.font.lineHeight)
        let headerHeight = max(Metrics.rowHeight, nameHeight + detailHeight + Spacing.s * 2)
        header.frame = CGRect(x: 0, y: obscured.top, width: bounds.width, height: headerHeight)

        let rtl = effectiveUserInterfaceLayoutDirection == .rightToLeft
        func placed(_ rect: CGRect) -> CGRect {
            rtl ? CGRect(x: bounds.width - rect.maxX, y: rect.minY, width: rect.width, height: rect.height) : rect
        }
        let markSide: CGFloat = 24
        mark.frame = placed(CGRect(x: left, y: (headerHeight - markSide) / 2, width: markSide, height: markSide))
        var textRight = right
        if !openButton.isHidden {
            let textLeft = left + markSide + Spacing.m
            // The name keeps at least a third of the row; the button's title shrinks past that.
            let most = max(Metrics.tapTarget, (right - textLeft) * 2 / 3)
            let size = openButton.sizeThatFits(CGSize(width: most, height: headerHeight))
            let width = min(most, ceil(size.width))
            // The capsule at its own height, centered in the row; its touch area is 44 pt tall
            // (`RowTallButton`).
            let height = min(headerHeight - Spacing.s, max(Metrics.tapTarget - Spacing.s * 2, ceil(size.height)))
            openButton.bounds = CGRect(x: 0, y: 0, width: width, height: height)
            let frame = placed(CGRect(x: right - width, y: (headerHeight - height) / 2, width: width, height: height))
            openButton.center = CGPoint(x: frame.midX, y: frame.midY)
            textRight = right - width - Spacing.s
        }
        let textLeft = left + markSide + Spacing.m
        let textWidth = max(0, textRight - textLeft)
        let textTop = (headerHeight - nameHeight - detailHeight) / 2
        nameLabel.frame = placed(CGRect(x: textLeft, y: textTop, width: textWidth, height: nameHeight))
        detailLabel.frame = placed(CGRect(x: textLeft, y: textTop + nameHeight, width: textWidth, height: detailHeight))
        nameLabel.textAlignment = rtl ? .right : .left
        detailLabel.textAlignment = rtl ? .right : .left

        let stageTop = header.frame.maxY
        stage.frame = CGRect(
            x: obscured.left, y: stageTop, width: max(0, bounds.width - obscured.left - obscured.right),
            height: max(0, bounds.height - stageTop)
        )
        placeEmbed()
        placePicture()
        // What Plain shows in the embed's place centers in the part clear of the bar.
        let clear = clearStage
        spinner.center = CGPoint(x: clear.midX, y: clear.midY)
        reloadButton.frame = clear
        let fallbackWidth = max(0, min(clear.width - Spacing.xl * 2, 420))
        let fallbackSize = fallback.systemLayoutSizeFitting(
            CGSize(width: fallbackWidth, height: UIView.layoutFittingCompressedSize.height),
            withHorizontalFittingPriority: .required, verticalFittingPriority: .fittingSizeLevel
        )
        fallback.frame = CGRect(
            x: (clear.width - fallbackWidth) / 2, y: max(Spacing.l, (clear.height - fallbackSize.height) / 2 - Spacing.xl),
            width: fallbackWidth, height: fallbackSize.height
        )
    }

    // MARK: Show Website

    /// The post's real page, in this tab (or the viewer), through Plain's normal navigation,
    /// with this view's picture over it until the page has drawn (`WebViewPool.showWebsite`).
    /// No app is tried here: the link already had its chance at the app before Post View showed.
    private func showWebsite() {
        guard let tab = postFrame?.tab, tab.showsPostFrame else { return }
        Haptic.tap.play(in: self)
        // In the post viewer over a chat, the page becomes a tab first (`postFrameWillShowWebsite`).
        var responder: UIResponder? = next
        while let current = responder, !(current is BrowserViewController) { responder = current.next }
        let browser = responder as? BrowserViewController
        guard browser?.postFrameWillShowWebsite(tab, cause: .user) ?? true else { return }
        tab.showWebsite()
    }
}

/// A capsule drawn at its own height whose touch area is a full tap target (44 pt) tall: the
/// header's row around it answers too.
private final class RowTallButton: UIButton {
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        let grow = max(0, (Metrics.tapTarget - bounds.height) / 2)
        return bounds.insetBy(dx: 0, dy: -grow).contains(point)
    }
}

private extension UIFont {
    func withSemibold() -> UIFont {
        let descriptor = fontDescriptor.addingAttributes([.traits: [UIFontDescriptor.TraitKey.weight: UIFont.Weight.semibold]])
        return UIFont(descriptor: descriptor, size: 0)
    }
}
#endif
