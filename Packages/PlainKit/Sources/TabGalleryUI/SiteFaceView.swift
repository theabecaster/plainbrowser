#if canImport(UIKit)
import DesignSystem
import UIKit
import WebEngine

/// The face of a tab with a page and no picture yet: the site's icon, then the page's title and
/// the host under it, from the top leading corner with a margin that grows with the card, as a
/// page's top in miniature. The switcher's card shows it, and so does the page zooming out of
/// that card (`TabGalleryViewController.siteFace(for:width:)`), so the card never turns into an
/// empty sheet on its way.
///
/// Text sizes follow the card's width, not Dynamic Type: the face is a picture of a page (the
/// title row above the card carries the title at the reader's size). It draws no ground of its
/// own: `applyPaper(to:)` puts it on the mode's paper.
final class SiteFaceView: UIView {
    private let icon = SiteIconView(side: TabGalleryMetrics.siteIconSide, iconSide: TabGalleryMetrics.siteIconGlyphSide)
    private let title = UILabel()
    private let host = UILabel()
    /// The share of the face, from its leading edge, the words keep to
    /// (`TabGalleryMetrics.siteColumnShare`): what shows of a cascade card next to the focus.
    private var column: CGFloat = 1
    /// How much larger than laid out it is shown: its text is drawn for that size.
    private var magnification: CGFloat = 1

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        // The site's icon in its own shape, as in the tab lists (`SiteIconView`): its plate, if
        // any, follows the paper's appearance.
        addSubview(icon)
        title.textColor = Palette.ink
        title.numberOfLines = TabGalleryMetrics.siteTitleLines
        title.lineBreakMode = .byTruncatingTail
        addSubview(title)
        host.textColor = Palette.inkSecondary
        host.lineBreakMode = .byTruncatingMiddle
        addSubview(host)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    /// The page's title over its host; the host alone when the page has no title yet.
    func setWords(of item: TabGalleryItem) {
        let name = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let site = item.host ?? item.url?.absoluteString ?? ""
        let shownTitle = name.isEmpty ? site : name
        let shownHost = name.isEmpty ? "" : site
        guard title.text != shownTitle || host.text != shownHost else { return }
        title.text = shownTitle
        host.text = shownHost
        host.isHidden = shownHost.isEmpty
        layoutFace()
    }

    /// The site's icon, or the letter its tile shows until the icon arrives.
    func setIcon(_ image: UIImage?, style: SiteIconStyle?, host: String?, isPrivate: Bool, isBlank: Bool) {
        icon.show(icon: image, style: style, host: host, isPrivate: isPrivate, isBlank: isBlank)
    }

    func setSize(_ size: CGSize, column: CGFloat) {
        self.column = column
        bounds.size = size
        layoutFace()
    }

    private func layoutFace() {
        let width = bounds.width
        let height = bounds.height
        guard width > 0, height > 0 else { return }
        let titleSize = (width * TabGalleryMetrics.siteTitleWidthShare).rounded().clamped(to: TabGalleryMetrics.siteTitleSize)
        let serif = UIFont.systemFont(ofSize: titleSize, weight: .semibold)
        let titleFont = serif.fontDescriptor.withDesign(.serif).map { UIFont(descriptor: $0, size: titleSize) } ?? serif
        if title.font != titleFont { title.font = titleFont }
        let hostFont = UIFont.systemFont(ofSize: (titleSize * TabGalleryMetrics.siteHostScale).rounded(), weight: .regular)
        if host.font != hostFont { host.font = hostFont }
        let side = TabGalleryMetrics.siteIconSide
        let inset = (width * TabGalleryMetrics.siteInsetWidthShare).rounded().clamped(to: TabGalleryMetrics.siteInset)
        let top = (height * TabGalleryMetrics.siteTopHeightShare).rounded().clamped(to: inset...(inset * 2))
        let rtl = effectiveUserInterfaceLayoutDirection == .rightToLeft
        // The words keep to the part that shows (`column`, from the leading edge in both
        // directions: the cascade doesn't mirror), so a title wraps there instead of under the edge.
        let textWidth = max(0, min(width - inset * 2, width * column - inset - Spacing.s))
        let iconX = rtl ? inset + textWidth - side : inset
        icon.frame = CGRect(x: iconX, y: top, width: side, height: side)
        let titleHeight = ceil(title.sizeThatFits(CGSize(width: textWidth, height: .greatestFiniteMagnitude)).height)
        title.textAlignment = rtl ? .right : .left
        host.textAlignment = rtl ? .right : .left
        title.frame = CGRect(x: inset, y: top + side + Spacing.m, width: textWidth, height: min(titleHeight, height))
        let hostHeight = ceil(hostFont.lineHeight)
        host.frame = CGRect(x: inset, y: title.frame.maxY + Spacing.xs, width: textWidth, height: hostHeight)
    }

    /// Shows the face `scale` times as large, from its top left corner at `origin`, with its text
    /// drawn for that size.
    func magnify(_ scale: CGFloat, from origin: CGPoint) {
        magnification = scale
        layer.anchorPoint = .zero
        center = origin
        transform = CGAffineTransform(scaleX: scale, y: scale)
        sharpen()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        // Coming to a window sets every view's scale to the screen's.
        sharpen()
    }

    private func sharpen() {
        guard magnification != 1 else { return }
        let scale = max(1, traitCollection.displayScale) * magnification
        func apply(_ view: UIView) {
            view.contentScaleFactor = scale
            view.subviews.forEach(apply)
        }
        subviews.forEach(apply)
    }

    /// The appearance pages have in `view`'s window: the Appearance setting's (the window's own
    /// style), else the system's; never the switcher's, which is always dark. The card and the
    /// page leaving it both ask here, so the face keeps its colours on the way.
    static func pageStyle(around view: UIView) -> UIUserInterfaceStyle {
        let chosen = view.window?.overrideUserInterfaceStyle ?? .unspecified
        guard chosen == .unspecified else { return chosen }
        return (view.window?.windowScene?.traitCollection ?? view.traitCollection).userInterfaceStyle
    }

    /// The ground under a face: the mode's paper, a private tab's own (F10 of
    /// docs/research/tab-model-2026-11-30.md), never a dark slab. `style`: the page's appearance.
    static func applyPaper(to ground: UIView, isPrivate: Bool, style: UIUserInterfaceStyle) {
        if isPrivate {
            ground.overrideUserInterfaceStyle = .dark
            Paper.apply(to: ground, private: true)
        } else {
            // Paper follows the page's appearance through the override, and stays current
            // (the tile arriving, Increase Contrast) like every other Paper surface.
            ground.overrideUserInterfaceStyle = style
            Paper.apply(to: ground)
        }
    }
}
#endif
