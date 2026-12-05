#if canImport(UIKit)
import BrowserCore
import DesignSystem
import PerfSignposts
import UIKit
import WebEngine

/// What a post frame shows in its tab (docs/research/messages.md §4, "The post frame"): Plain's
/// header (the platform, who posted, "Open in <platform>") over the platform's embed, on black
/// for a video and on Plain's ground for a post. The embed is the platform's, untouched: this
/// view sits around it, never on it. In its place when it cannot show: one sentence and the way
/// to the full site (the platform will not show the post here), or "Tap to reload" (its web
/// view went).
///
/// Trust (§4): the platform's name and symbol come from Plain's recognizer; the author's name
/// and handle come from the card and show as plain text only.
final class PostFrameView: UIView, PostFrameSurface {
    /// Weak: the frame owns this view (`PostFrame.surface`).
    private weak var postFrame: PostFrame?
    private let post: FramedPost
    private var obscured = UIEdgeInsets.zero
    private weak var placedWebView: UIView?
    private var isOpening = false

    private let header = UIView()
    private let mark = UIImageView()
    private let nameLabel = UILabel()
    private let detailLabel = UILabel()
    private let openButton = UIButton(configuration: .plain())
    private let stage = UIView()
    private let spinner = UIActivityIndicatorView(style: .medium)
    private let reloadButton = UIButton(configuration: .plain())
    private let fallback = UIStackView()
    private let fallbackLabel = UILabel()
    private let fallbackOpen = UIButton(configuration: .borderedProminent())
    private let fallbackRetry = UIButton(configuration: .plain())

    private var platform: String { post.link.platform.displayName }
    /// The embed plays on black; a post, the fallback and the wait sit on Plain's ground.
    private var showsBlackStage: Bool { post.isVideo && postFrame?.phase != .unavailable }

    init(_ postFrame: PostFrame) {
        self.postFrame = postFrame
        post = postFrame.post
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

        let openTitle = String(localized: "Open in \(platform)")
        openButton.configuration?.title = openTitle
        openButton.configuration?.contentInsets = NSDirectionalEdgeInsets(top: Spacing.s, leading: Spacing.s, bottom: Spacing.s, trailing: 0)
        openButton.configuration?.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
            var attributes = attributes
            attributes.font = .preferredFont(forTextStyle: .subheadline)
            return attributes
        }
        openButton.tintColor = Palette.accentTextOnGlass
        openButton.accessibilityIdentifier = "postFrame.open"
        openButton.addAction(UIAction { [weak self] _ in self?.openOnPlatform() }, for: .primaryActionTriggered)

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
        fallbackOpen.tintColor = Palette.accent
        fallbackOpen.accessibilityIdentifier = "postFrame.fallback.open"
        fallbackOpen.addAction(UIAction { [weak self] _ in self?.openOnPlatform() }, for: .primaryActionTriggered)
        fallbackRetry.configuration?.title = String(localized: "Try Again")
        fallbackRetry.tintColor = Palette.accent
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

    func setObscured(_ insets: UIEdgeInsets) {
        guard insets != obscured else { return }
        obscured = insets
        setNeedsLayout()
    }

    // MARK: State

    private func update(animated: Bool) {
        guard let postFrame else { return }
        let phase = postFrame.phase
        let webView = postFrame.webView
        if placedWebView !== webView {
            placedWebView?.removeFromSuperview()
            placedWebView = webView
            if let webView {
                // Unseen until the post is in: no half-drawn embed, no flash of its white page.
                webView.alpha = phase == .shown ? 1 : 0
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

    // MARK: Layout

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
            openButton.frame = placed(CGRect(x: right - width, y: 0, width: width, height: headerHeight))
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
            height: max(0, bounds.height - obscured.bottom - stageTop)
        )
        placedWebView?.frame = stage.bounds
        spinner.center = CGPoint(x: stage.bounds.midX, y: stage.bounds.midY)
        reloadButton.frame = stage.bounds
        let fallbackWidth = max(0, min(stage.bounds.width - Spacing.xl * 2, 420))
        let fallbackSize = fallback.systemLayoutSizeFitting(
            CGSize(width: fallbackWidth, height: UIView.layoutFittingCompressedSize.height),
            withHorizontalFittingPriority: .required, verticalFittingPriority: .fittingSizeLevel
        )
        fallback.frame = CGRect(
            x: (stage.bounds.width - fallbackWidth) / 2, y: max(Spacing.l, (stage.bounds.height - fallbackSize.height) / 2 - Spacing.xl),
            width: fallbackWidth, height: fallbackSize.height
        )
    }

    // MARK: Open in <platform>

    /// The post in the platform's own app when it is installed and claims the address (the
    /// app-links rule, docs/research/app-links.md: iOS is asked, and only a universal link
    /// opens), else the full site in this tab, through Plain's normal navigation: Back returns
    /// to the frame.
    private func openOnPlatform() {
        guard !isOpening, let tab = postFrame?.tab else { return }
        isOpening = true
        Haptic.tap.play(in: self)
        let url = post.url
        let scene = window?.windowScene
        Task { [weak self, weak tab] in
            let opened = await AppLinkCenter.shared.check(url, source: "postFrame", in: scene)
            self?.isOpening = false
            if opened {
                Signposts.signposter.emitEvent(Signposts.postFrameOpenInApp)
            } else if let tab, tab.showsPostFrame {
                Signposts.signposter.emitEvent(Signposts.postFrameLeave, "open")
                tab.load(url)
            }
        }
    }
}
#endif
