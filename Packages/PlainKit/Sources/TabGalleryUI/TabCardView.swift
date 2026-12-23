#if canImport(UIKit)
import BrowserCore
import DesignSystem
import UIKit
import WebEngine

/// One tab's card: the site icon and title on top, the page preview under them. Swipe it up to
/// close the tab, tap it to open it.
///
/// The gallery places the card with `center` and `transform` only, every frame of a scroll. Its
/// subviews are laid out once per size (`setSize`), so moving a card never runs a layout pass, and
/// images arrive already decoded.
final class TabCardView: UIView {
    /// The tab this card shows; image loads check it before assigning.
    private(set) var tabID: UUID?
    /// The image requests this card shows; a load that finishes for an older key is dropped.
    var thumbnailKey: ThumbnailPipeline.Key?
    var faviconKey: ThumbnailPipeline.Key?

    /// The user tapped the card.
    var onOpen: (() -> Void)?
    /// The card was swiped up far or fast enough.
    var onSwipeAway: (() -> Void)?
    /// Close from VoiceOver.
    var onClose: (() -> Void)?

    /// The part that moves when swiped. The gallery owns the card's own center and transform.
    let body = UIView()
    /// The page preview, also the open/close transition's target.
    let thumbnailContainer = UIView()
    private let header = UIView()
    private let headerContent = UIView()
    private let shadowView = UIView()
    private let imageView = UIImageView()
    /// A tab with a page but no picture yet (never shown since launch): its site drawn on the
    /// mode's paper, the icon over the title and the host (`siteCard`).
    private let siteCard = UIView()
    private let siteIcon = SiteIconView(side: TabGalleryMetrics.siteIconSide, iconSide: TabGalleryMetrics.siteIconGlyphSide)
    private let siteTitle = UILabel()
    private let siteHost = UILabel()
    private let faviconView = SiteIconView(side: MetricsValues.favicon, iconSide: TabGalleryMetrics.faviconGlyphSide)
    /// The site the card shows (its host), for the icon's letter until the icon arrives
    /// (`setFavicon`).
    private var siteHostName: String?
    private let privateIcon = UIImageView(image: UIImage(glyph: .privateMark))
    private let titleLabel = UILabel()
    /// The title row's text when the title doesn't fit (`ShortTitleBinding`).
    private lazy var titleBinding = ShortTitleBinding(label: titleLabel)
    /// The × in the title row's trailing corner: a 44 pt target around a small plate. It is not
    /// inside the title row (that row is masked and only as tall as the text); the gallery lists
    /// it for VoiceOver next to the card.
    let closeButton = UIButton(type: .custom)
    private let closePlate = UIView()
    private let closeGlyph = UIImageView()
    /// The lift: swipe up to close (`CardDrag`).
    private lazy var drag = CardDrag(body: body) { [unowned self] in size.height - headerHeight }
    private let tap = UITapGestureRecognizer()

    private(set) var size: CGSize = .zero
    private var headerHeight: CGFloat = 0
    /// The share of the card, from its leading edge, the site card's words keep to
    /// (`TabGalleryMetrics.siteColumnShare`): what shows of a cascade card next to the focus.
    private var siteColumn: CGFloat = 1
    private var isSelectedTab = false
    /// Half of a split card: true left, false right, nil a card of its own (`setSplitHalf`).
    private var splitSide: Bool?
    private var splitSeamWidth: CGFloat = 0
    /// The one outline of a split card (`updateSplitShape`).
    private let splitRing = CAShapeLayer()
    private var marksSelection = true
    /// A zoom's moving page is over this card and draws its edge (`setEdgeHidden`).
    private(set) var isEdgeHidden = false
    /// The tab has no page yet (a new tab).
    private var isBlankTab = false
    private var isPrivateTab = false
    private let blankMark = MarkView()
    private var titleAlpha: CGFloat = 1
    /// Watches the window's appearance for a new tab's paper (`didMoveToWindow`). The window is
    /// held weakly: it owns the card.
    private weak var watchedWindow: UIWindow?
    private var windowStyleWatch: (any UITraitChangeRegistration)?
    private var visibleWidth: CGFloat = 0
    /// Whether a finger is moving this card, or it is still springing back from one.
    var isSwiping: Bool { drag.isActive }
    /// Set while the card flies off; it no longer belongs to a tab.
    private(set) var isLeaving = false

    static let selectionWidth: CGFloat = 2
    private static let iconGap: CGFloat = 8

    override init(frame: CGRect) {
        super.init(frame: frame)
        addSubview(body)

        // Hardware scissor-rect clip instead of `CALayer.mask` (avoids an offscreen pass per card
        // during 120 Hz gallery scrolling). `header` carries the exact bleed margins `headerMask`
        // used, while `headerContent` holds the row at `(0, 0)` in `body` coordinates.
        header.clipsToBounds = true
        header.isUserInteractionEnabled = false
        header.addSubview(headerContent)
        body.addSubview(header)

        shadowView.layer.shadowOpacity = 0.16
        shadowView.layer.shadowRadius = 14
        shadowView.layer.shadowOffset = CGSize(width: 0, height: 4)
        body.addSubview(shadowView)

        thumbnailContainer.backgroundColor = Palette.surface
        thumbnailContainer.layer.cornerRadius = Radius.large
        thumbnailContainer.layer.cornerCurve = .continuous
        thumbnailContainer.clipsToBounds = true
        body.addSubview(thumbnailContainer)
        splitRing.fillColor = nil
        splitRing.isHidden = true
        body.layer.addSublayer(splitRing)
        Pointer.lift(thumbnailContainer, .rounded(Radius.large))

        imageView.contentMode = .scaleToFill
        thumbnailContainer.addSubview(imageView)

        siteCard.isHidden = true
        siteCard.isUserInteractionEnabled = false
        thumbnailContainer.addSubview(siteCard)
        // The site's icon in its own shape, as in the tab lists (`SiteIconView`): its plate, if
        // any, follows the paper's appearance, which the card sets.
        siteCard.addSubview(siteIcon)
        siteTitle.textColor = Palette.ink
        siteTitle.numberOfLines = TabGalleryMetrics.siteTitleLines
        siteTitle.lineBreakMode = .byTruncatingTail
        siteCard.addSubview(siteTitle)
        siteHost.textColor = Palette.inkSecondary
        siteHost.lineBreakMode = .byTruncatingMiddle
        siteCard.addSubview(siteHost)
        blankMark.isHidden = true
        thumbnailContainer.addSubview(blankMark)

        headerContent.addSubview(faviconView)

        privateIcon.contentMode = .scaleAspectFit
        privateIcon.tintColor = Palette.privateAccent
        privateIcon.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .footnote)
        headerContent.addSubview(privateIcon)

        titleLabel.textColor = Palette.textPrimary
        titleLabel.lineBreakMode = .byTruncatingTail
        headerContent.addSubview(titleLabel)

        closeButton.addSubview(closePlate)
        closePlate.isUserInteractionEnabled = false
        closePlate.layer.cornerRadius = TabGalleryMetrics.closePlateSide / 2
        closePlate.addSubview(closeGlyph)
        closeGlyph.isUserInteractionEnabled = false
        closeGlyph.contentMode = .center
        closeGlyph.image = UIImage(
            systemName: "xmark", withConfiguration: UIImage.SymbolConfiguration(pointSize: TabGalleryMetrics.closeGlyphSize, weight: .bold)
        )
        closeButton.accessibilityIdentifier = "closeTab"
        closeButton.addAction(UIAction { [weak self] _ in self?.onClose?() }, for: .touchUpInside)
        body.addSubview(closeButton)

        drag.onClose = { [weak self] in self?.onSwipeAway?() }
        tap.addTarget(self, action: #selector(handleTap))
        body.addGestureRecognizer(tap)

        isAccessibilityElement = true
        accessibilityIdentifier = "tabCard"
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (card: TabCardView, _) in
            card.applyColors()
        }
        applyColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// The title's text style: a step down in the grid, where cards are small.
    static func titleFont(for traits: UITraitCollection) -> UIFont {
        let style: UIFont.TextStyle = traits.horizontalSizeClass == .regular ? .footnote : .subheadline
        let descriptor = UIFontDescriptor.preferredFontDescriptor(withTextStyle: style, compatibleWith: traits)
            .addingAttributes([.traits: [UIFontDescriptor.TraitKey.weight: UIFont.Weight.semibold]])
        return UIFont(descriptor: descriptor, size: 0)
    }

    // MARK: Content

    /// - Parameter showsPrivateBadge: the private mark before a private card's title (the gallery
    ///   shows it on every private card, so a card says what it is wherever it is seen).
    /// - Parameter marksSelection: whether the active tab gets its ring (the grid only).
    /// - Parameter shortTitles: short forms for a title the row cuts (nil: the full title, cut).
    func configure(
        item: TabGalleryItem, isSelected: Bool, hidesThumbnail: Bool, showsPrivateBadge: Bool = true, marksSelection: Bool = true,
        shortTitles: ShortTitles? = nil
    ) {
        self.marksSelection = marksSelection
        if tabID != item.id {
            imageView.image = nil
            thumbnailKey = nil
            faviconKey = nil
        }
        tabID = item.id
        isSelectedTab = isSelected
        isBlankTab = item.url == nil
        setSite(of: item)
        let font = Self.titleFont(for: traitCollection)
        let fontChanged = titleLabel.font != font
        if fontChanged { titleLabel.font = font }
        titleBinding.show(
            full: item.displayTitle, title: item.title, url: item.url, isPrivate: item.isPrivate, shortTitles: shortTitles
        )
        isPrivateTab = item.isPrivate
        closeButton.accessibilityLabel = String(localized: "Close \(item.displayTitle)")
        let badge = item.isPrivate && showsPrivateBadge
        let privateChanged = privateIcon.isHidden == badge
        privateIcon.isHidden = !badge
        if privateChanged || fontChanged { layoutHeader() }
        setThumbnailHidden(hidesThumbnail)
        updatePlaceholder()
        applyColors()

        var label = item.displayTitle
        if let host = item.host, host != label { label += ", " + host }
        if item.isPrivate { label += ", " + String(localized: "Private") }
        accessibilityLabel = label
        accessibilityTraits = isSelected ? [.button, .selected] : [.button]
        accessibilityHint = String(localized: "Opens the tab.")
        accessibilityCustomActions = [
            UIAccessibilityCustomAction(name: String(localized: "Close Tab")) { [weak self] _ in
                self?.onClose?()
                return true
            },
        ]
    }

    /// A short title changed somewhere: the row refits, crossfading when its text changes.
    func refitTitle() {
        titleBinding.fit(animated: true)
    }

    /// Half of a split card (the wide switcher, docs/research/tab-model-2026-11-30.md, section
    /// 6.1): `isLeft` true or false, nil for a card of its own. The left half has no ×; the
    /// right half's × closes the split. Call after `configure`.
    func setSplitHalf(isLeft: Bool?, partnerTitle: String, seam: CGFloat = 0) {
        let changed = splitSide != isLeft
        splitSide = isLeft
        splitSeamWidth = seam
        if changed {
            applyColors()
            // A card of its own again (a split separated): its four round corners, no outline.
            updateSplitShape()
        }
        guard let isLeft else {
            closeButton.accessibilityIdentifier = "closeTab"
            accessibilityValue = nil
            return
        }
        closeButton.accessibilityIdentifier = isLeft ? "closeTab" : "closeSplit"
        closeButton.accessibilityLabel = String(localized: "Close Split")
        accessibilityValue = String(localized: "Split with \(partnerTitle)")
        accessibilityCustomActions = [
            UIAccessibilityCustomAction(name: String(localized: "Close Split")) { [weak self] _ in
                self?.onClose?()
                return true
            },
        ]
        if isLeft, !closeButton.isHidden { closeButton.isHidden = true }
    }

    func setThumbnail(_ image: UIImage?) {
        imageView.image = image
        updatePlaceholder()
        layoutImage()
    }

    /// The site's icon (`style`: how it sits on its ground), or nil for the site's letter; a New
    /// Tab has no site and shows the magnifier, as its row in the strip and the sidebar.
    func setFavicon(_ image: UIImage?, style: SiteIconStyle?, animated: Bool = false) {
        faviconView.show(icon: image, style: style, host: siteHostName, isPrivate: isPrivateTab, isBlank: isBlankTab, animated: animated)
        // The site card's icon is the same image, larger.
        siteIcon.show(icon: image, style: style, host: siteHostName, isPrivate: isPrivateTab, isBlank: isBlankTab)
        updatePlaceholder()
    }

    /// The site card's words: the page's title over its host (the host alone when the page has no
    /// title yet), and the letter its tile shows until the icon arrives.
    private func setSite(of item: TabGalleryItem) {
        let title = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let host = item.host ?? item.url?.absoluteString ?? ""
        let shownTitle = title.isEmpty ? host : title
        let shownHost = title.isEmpty ? "" : host
        // For the letter: the gallery sets the icon (or none) whenever the site changes, as its
        // icon's key holds the host, so nothing is drawn here on a scroll frame.
        siteHostName = item.host
        guard siteTitle.text != shownTitle || siteHost.text != shownHost else { return }
        siteTitle.text = shownTitle
        siteHost.text = shownHost
        siteHost.isHidden = shownHost.isEmpty
        layoutSiteCard()
    }

    /// Hides the preview while the open/close transition stands in for it.
    func setThumbnailHidden(_ hidden: Bool) {
        let alpha: CGFloat = hidden ? 0 : 1
        if thumbnailContainer.alpha != alpha {
            thumbnailContainer.alpha = alpha
            shadowView.alpha = alpha
        }
    }

    /// The preview's shadow, for transitions: the page zooming onto this card takes it on as it
    /// lands, so it never appears in one frame.
    func setShadowFade(_ fade: CGFloat) {
        let alpha = thumbnailContainer.alpha == 0 ? 0 : fade
        if shadowView.alpha != alpha { shadowView.alpha = alpha }
    }

    /// A transition ended: its fades on this card (title row, close button, shadow) stop where they
    /// show; the values set after are final.
    func stopTransitionFades() {
        header.stopSpringsWhereShown()
        closeButton.stopSpringsWhereShown()
        shadowView.stopSpringsWhereShown()
    }

    /// A transition ended: the shadow at rest, its fade stopped.
    func endShadowFade() {
        shadowView.layer.removeAllAnimations()
        shadowView.alpha = thumbnailContainer.alpha
    }

    /// The whole title row's visibility, for transitions (see `TabGalleryViewController.headerFade`).
    func setHeaderFade(_ fade: CGFloat) {
        if header.alpha != fade { header.alpha = fade }
        if closeButton.alpha != fade { closeButton.alpha = fade }
    }

    /// How much of the title shows (0 under a covering card) and how wide the uncovered part is.
    /// Called every frame of a scroll: it only touches alpha and the clip frame's width when they change.
    func setHeader(titleAlpha alpha: CGFloat, visibleWidth width: CGFloat) {
        if abs(alpha - titleAlpha) > 0.01 || (alpha != titleAlpha && (alpha == 0 || alpha == 1)) {
            titleAlpha = alpha
            titleLabel.alpha = alpha
            privateIcon.alpha = alpha
        }
        // Deep in the stack the uncovered strip is narrower than the icon: icons there would pile
        // on top of each other, so they fade out.
        let iconAlpha = ((width - MetricsValues.favicon - Self.iconGap) / Self.iconGap).clamped(to: 0...1)
        if abs(iconAlpha - faviconView.alpha) > 0.01 || (iconAlpha != faviconView.alpha && (iconAlpha == 0 || iconAlpha == 1)) {
            faviconView.alpha = iconAlpha
        }
        // The × sits at the edge of the part of the card that shows (the next card covers the rest
        // of a cascade card), and goes when less than half of the card shows: a covered corner
        // offers no target. The title row stops before it.
        let shownEdge = min(width, size.width)
        // A split card's one × is at its trailing end, on its right half.
        let showsClose = shownEdge >= size.width * TabGalleryMetrics.closeMinimumShownFraction && splitSide != true
        if closeButton.isHidden == showsClose { closeButton.isHidden = !showsClose }
        if showsClose {
            let x = shownEdge - closeButton.bounds.width
            if abs(closeButton.frame.minX - x) > 0.25 { closeButton.frame.origin.x = x }
        }
        var maskWidth = max(Self.iconGap + MetricsValues.favicon, width - Self.iconGap)
        if showsClose {
            let titleEnd = shownEdge - TabGalleryMetrics.closeInset - TabGalleryMetrics.closePlateSide - Spacing.xs
            maskWidth = max(Self.iconGap + MetricsValues.favicon, min(maskWidth, titleEnd))
        }
        if abs(maskWidth - visibleWidth) > 0.5 {
            visibleWidth = maskWidth
            header.frame = CGRect(
                x: -Self.iconGap, y: -Self.iconGap,
                width: maskWidth + Self.iconGap, height: headerHeight + Self.iconGap * 2
            )
        }
    }

    private func updatePlaceholder() {
        // A new tab has no page: its card is its start screen, the resting picture of its look the
        // shell draws (`startPicture(for:)`), else the mark on paper (before the start screen was
        // ever laid out), never a blank white card.
        let drawsPaper = imageView.image == nil
        let drawsStart = isBlankTab && drawsPaper
        blankMark.isHidden = !drawsStart
        blankMark.isPrivate = isPrivateTab
        siteCard.isHidden = isBlankTab || !drawsPaper
        imageView.isHidden = drawsPaper
        // A new tab's card shows its start screen as the tab shows it: in the window's own
        // appearance (the Appearance setting's override, else the system's), not the gallery's
        // always-dark one; a private one on Pine, drawn dark, as the private start screen.
        let windowStyle = window?.overrideUserInterfaceStyle ?? .unspecified
        let pageStyle = windowStyle != .unspecified
            ? windowStyle : (window?.windowScene?.traitCollection ?? traitCollection).userInterfaceStyle
        // A tab with a page and no picture yet draws its site on the same paper (F10 of
        // docs/research/tab-model-2026-11-30.md): the mode's look, never a dark slab.
        if drawsPaper, isPrivateTab {
            thumbnailContainer.overrideUserInterfaceStyle = .dark
            Paper.apply(to: thumbnailContainer, private: true)
        } else if drawsPaper {
            // Paper follows the page's appearance through the override, and stays current
            // (the tile arriving, Increase Contrast) like every other Paper surface.
            thumbnailContainer.overrideUserInterfaceStyle = pageStyle
            Paper.apply(to: thumbnailContainer)
        } else {
            thumbnailContainer.overrideUserInterfaceStyle = .unspecified
            thumbnailContainer.backgroundColor = Palette.surface
        }
    }

    private func applyColors() {
        let dark = traitCollection.userInterfaceStyle == .dark
        // Light mode lifts the card off the paper with a shadow; dark mode deepens it and adds an
        // edge, so stacked dark pages stay apart.
        shadowView.layer.shadowColor = Palette.floatingShadow.resolvedColor(with: traitCollection).cgColor
        shadowView.layer.shadowOpacity = dark ? 0.5 : 0.16
        // A quiet plate: a veil of ink on paper; private cards take the private chrome's Pine.
        closePlate.backgroundColor = isPrivateTab
            ? Palette.privateGlassTint
            : UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 1, alpha: 0.16) : UIColor(white: 0, alpha: 0.07) }
        closeGlyph.tintColor = Palette.textPrimary.withAlphaComponent(0.7)
        let layer = thumbnailContainer.layer
        let edge = restingEdge
        if splitSide != nil {
            // One outline around both halves (`updateSplitShape`), not a ring per half.
            layer.borderWidth = 0
            splitRing.lineWidth = edge.width
            splitRing.strokeColor = edge.color
            updateSplitShape()
        } else {
            layer.borderWidth = isEdgeHidden ? 0 : edge.width
            layer.borderColor = edge.color
        }
    }

    /// The edge the preview draws at rest, whether or not a zoom hides it now: Lagoon (the
    /// accent) marks the active tab, and only in the grid (in the cascade the tab on screen is
    /// the one in the middle, as in the app switcher); otherwise dark mode's hairline, none in
    /// light. A split card draws it once around both halves.
    var restingEdge: (width: CGFloat, color: CGColor?) {
        if isSelectedTab, marksSelection { return (Self.selectionWidth, (isPrivateTab ? Palette.privateAccent : Palette.lagoon).cgColor) }
        guard traitCollection.userInterfaceStyle == .dark else { return (0, nil) }
        return (1, Palette.cardEdge.resolvedColor(with: traitCollection).cgColor)
    }

    /// A zoom's moving page covers this card and draws the edge itself (`TabGalleryTransition`),
    /// so the edge has one owner for the run. Left on, the card's own edge lay exactly under the
    /// page's edge and showed through it by a changing sliver as the finger moved it: a border
    /// flickering in and out. Set at the run's ends only, never in an animation.
    func setEdgeHidden(_ hidden: Bool) {
        guard hidden != isEdgeHidden else { return }
        isEdgeHidden = hidden
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        UIView.performWithoutAnimation { applyColors() }
        CATransaction.commit()
    }

    // MARK: Layout

    /// Sets the card's size and lays out its parts once. The gallery anchors the card at its
    /// preview's center, so scaling a card in the stack keeps the preview centered.
    func setSize(_ size: CGSize, headerHeight: CGFloat, siteColumn: CGFloat = 1) {
        if siteColumn != self.siteColumn, size == self.size, headerHeight == self.headerHeight {
            self.siteColumn = siteColumn
            layoutSiteCard()
            return
        }
        self.siteColumn = siteColumn
        guard size != self.size || headerHeight != self.headerHeight else { return }
        self.size = size
        self.headerHeight = headerHeight
        let thumbHeight = size.height - headerHeight
        layer.anchorPoint = CGPoint(x: 0.5, y: size.height > 0 ? (headerHeight + thumbHeight / 2) / size.height : 0.5)
        bounds = CGRect(origin: .zero, size: size)
        body.bounds = bounds
        body.center = CGPoint(x: size.width / 2, y: size.height / 2)

        let thumbFrame = CGRect(x: 0, y: headerHeight, width: size.width, height: thumbHeight)
        thumbnailContainer.frame = thumbFrame
        shadowView.frame = thumbFrame
        shadowView.layer.shadowPath = UIBezierPath(roundedRect: CGRect(origin: .zero, size: thumbFrame.size), cornerRadius: Radius.large).cgPath
        layoutImage()
        layoutSiteCard()
        // A new tab's card shows the start screen in small: the mark a little above the middle.
        let markSide = (size.width * 0.42).rounded()
        blankMark.frame = CGRect(x: ((size.width - markSide) / 2).rounded(), y: (thumbHeight * 0.4 - markSide / 2).rounded(), width: markSide, height: markSide)
        layoutHeader()
        visibleWidth = -1
        setHeader(titleAlpha: titleAlpha, visibleWidth: size.width)
        updateSplitShape()
    }

    /// A split card's halves are one shape: square corners at the seam and one outline around
    /// both (each half draws its outer three sides and half the seam's width of the top and
    /// bottom edges), never a ring per half.
    private func updateSplitShape() {
        let all: CACornerMask = [.layerMinXMinYCorner, .layerMinXMaxYCorner, .layerMaxXMinYCorner, .layerMaxXMaxYCorner]
        guard let isLeft = splitSide else {
            if thumbnailContainer.layer.maskedCorners != all { thumbnailContainer.layer.maskedCorners = all }
            splitRing.isHidden = true
            return
        }
        thumbnailContainer.layer.maskedCorners = isLeft
            ? [.layerMinXMinYCorner, .layerMinXMaxYCorner] : [.layerMaxXMinYCorner, .layerMaxXMaxYCorner]
        let width = splitRing.lineWidth
        let rect = thumbnailContainer.frame.insetBy(dx: width / 2, dy: width / 2)
        let reach = splitSeamWidth / 2 + width / 2
        let r = min(Radius.large, rect.height / 2)
        let path = UIBezierPath()
        if isLeft {
            path.move(to: CGPoint(x: rect.maxX + reach, y: rect.minY))
            path.addLine(to: CGPoint(x: rect.minX + r, y: rect.minY))
            path.addArc(withCenter: CGPoint(x: rect.minX + r, y: rect.minY + r), radius: r, startAngle: -.pi / 2, endAngle: .pi, clockwise: false)
            path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY - r))
            path.addArc(withCenter: CGPoint(x: rect.minX + r, y: rect.maxY - r), radius: r, startAngle: .pi, endAngle: .pi / 2, clockwise: false)
            path.addLine(to: CGPoint(x: rect.maxX + reach, y: rect.maxY))
        } else {
            path.move(to: CGPoint(x: rect.minX - reach, y: rect.minY))
            path.addLine(to: CGPoint(x: rect.maxX - r, y: rect.minY))
            path.addArc(withCenter: CGPoint(x: rect.maxX - r, y: rect.minY + r), radius: r, startAngle: -.pi / 2, endAngle: 0, clockwise: true)
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - r))
            path.addArc(withCenter: CGPoint(x: rect.maxX - r, y: rect.maxY - r), radius: r, startAngle: 0, endAngle: .pi / 2, clockwise: true)
            path.addLine(to: CGPoint(x: rect.minX - reach, y: rect.maxY))
        }
        splitRing.path = path.cgPath
        splitRing.isHidden = splitRing.strokeColor == nil || splitRing.lineWidth == 0 || isEdgeHidden
    }

    /// The site card: the icon, then the title and the host under it, from the top leading
    /// corner with a margin that grows with the card, as a page's top in miniature. Text sizes
    /// follow the card's width, not Dynamic Type: the card is a picture of a page (the title row
    /// above it carries the title at the reader's size).
    private func layoutSiteCard() {
        let width = size.width
        let height = size.height - headerHeight
        guard width > 0, height > 0 else { return }
        siteCard.frame = CGRect(x: 0, y: 0, width: width, height: height)
        let titleSize = (width * TabGalleryMetrics.siteTitleWidthShare).rounded().clamped(to: TabGalleryMetrics.siteTitleSize)
        let serif = UIFont.systemFont(ofSize: titleSize, weight: .semibold)
        let titleFont = serif.fontDescriptor.withDesign(.serif).map { UIFont(descriptor: $0, size: titleSize) } ?? serif
        if siteTitle.font != titleFont { siteTitle.font = titleFont }
        let hostFont = UIFont.systemFont(ofSize: (titleSize * TabGalleryMetrics.siteHostScale).rounded(), weight: .regular)
        if siteHost.font != hostFont { siteHost.font = hostFont }
        let side = TabGalleryMetrics.siteIconSide
        let inset = (width * TabGalleryMetrics.siteInsetWidthShare).rounded().clamped(to: TabGalleryMetrics.siteInset)
        let top = (height * TabGalleryMetrics.siteTopHeightShare).rounded().clamped(to: inset...(inset * 2))
        let rtl = effectiveUserInterfaceLayoutDirection == .rightToLeft
        // The words keep to the part that shows (`siteColumn`, from the leading edge in both
        // directions: the cascade doesn't mirror), so a title wraps there instead of under the edge.
        let textWidth = max(0, min(width - inset * 2, width * siteColumn - inset - Spacing.s))
        let iconX = rtl ? inset + textWidth - side : inset
        siteIcon.frame = CGRect(x: iconX, y: top, width: side, height: side)
        let titleHeight = ceil(siteTitle.sizeThatFits(CGSize(width: textWidth, height: .greatestFiniteMagnitude)).height)
        siteTitle.textAlignment = rtl ? .right : .left
        siteHost.textAlignment = rtl ? .right : .left
        siteTitle.frame = CGRect(x: inset, y: top + side + Spacing.m, width: textWidth, height: min(titleHeight, height))
        let hostHeight = ceil(hostFont.lineHeight)
        siteHost.frame = CGRect(x: inset, y: siteTitle.frame.maxY + Spacing.xs, width: textWidth, height: hostHeight)
    }

    private func layoutHeader() {
        let width = size.width
        let rowHeight = headerHeight - TabGalleryMetrics.headerGap
        let clipWidth = visibleWidth > 0 ? visibleWidth : width
        header.frame = CGRect(
            x: -Self.iconGap, y: -Self.iconGap,
            width: clipWidth + Self.iconGap, height: headerHeight + Self.iconGap * 2
        )
        headerContent.frame = CGRect(x: Self.iconGap, y: Self.iconGap, width: width, height: rowHeight)
        let midY = rowHeight / 2
        let side = MetricsValues.favicon
        faviconView.frame = CGRect(x: 2, y: (midY - side / 2).rounded(), width: side, height: side)
        var titleX = faviconView.frame.maxX + Self.iconGap
        if !privateIcon.isHidden {
            let iconSize = privateIcon.intrinsicContentSize
            privateIcon.frame = CGRect(x: titleX, y: (midY - iconSize.height / 2).rounded(), width: iconSize.width, height: iconSize.height)
            titleX = privateIcon.frame.maxX + Spacing.xs
        }
        let titleHeight = ceil(titleLabel.font?.lineHeight ?? 18)
        let plate = TabGalleryMetrics.closePlateSide
        let titleEnd = width - TabGalleryMetrics.closeInset - plate - Spacing.xs
        titleLabel.frame = CGRect(x: titleX, y: (midY - titleHeight / 2).rounded(), width: max(0, titleEnd - titleX), height: titleHeight)
        titleBinding.fit(animated: false)
        // The target sits inside the card's bounds (touches outside them never reach it); the
        // plate sits at the target's trailing edge, centered on the title row.
        let target = min(Metrics.tapTarget, width)
        closeButton.frame = CGRect(x: width - target, y: 0, width: target, height: Metrics.tapTarget)
        closePlate.frame = CGRect(
            x: target - TabGalleryMetrics.closeInset - plate, y: max(0, (midY - plate / 2).rounded()), width: plate, height: plate
        )
        closeGlyph.frame = closePlate.bounds
    }

    /// The preview is the top of the page at the card's width: pages are anchored at the top. A
    /// picture shorter than the card (a page wider than the card's shape, in the grid) grows to
    /// the card's height and centers sideways, so the card's own surface never shows as a band.
    private func layoutImage() {
        let width = size.width
        let cardHeight = size.height - headerHeight
        if let image = imageView.image, image.size.width > 0, image.size.height > 0 {
            let height = (width * image.size.height / image.size.width).rounded()
            if height >= cardHeight {
                imageView.frame = CGRect(x: 0, y: 0, width: width, height: height)
            } else {
                let filled = (cardHeight * image.size.width / image.size.height).rounded()
                imageView.frame = CGRect(x: ((width - filled) / 2).rounded(), y: 0, width: filled, height: cardHeight)
            }
        } else {
            imageView.frame = .zero
        }
    }

    /// A new tab's card shows paper in the window's appearance (the Appearance setting, else the
    /// system's), which the card's own traits never see: the gallery is always dark. So the card
    /// watches its window's style and draws the paper again when it changes; before, the paper
    /// stayed as it was until the card was configured again.
    override func didMoveToWindow() {
        super.didMoveToWindow()
        if let registration = windowStyleWatch, watchedWindow !== window {
            watchedWindow?.unregisterForTraitChanges(registration)
            windowStyleWatch = nil
            watchedWindow = nil
        }
        if let window, windowStyleWatch == nil {
            watchedWindow = window
            windowStyleWatch = window.registerForTraitChanges([UITraitUserInterfaceStyle.self]) { [weak self] (_: UIWindow, _) in
                guard let self, imageView.image == nil else { return }
                updatePlaceholder()
            }
        }
        if window != nil, imageView.image == nil { updatePlaceholder() }
    }

    /// Ready for another tab: no motion, no handlers.
    func prepareForReuse() {
        splitSide = nil
        updateSplitShape()
        body.layer.removeAllAnimations()
        body.transform = .identity
        body.alpha = 1
        alpha = 1
        shadowView.layer.removeAllAnimations()
        shadowView.alpha = thumbnailContainer.alpha
        isLeaving = false
        isUserInteractionEnabled = true
        onOpen = nil
        onSwipeAway = nil
        onClose = nil
        drag.reset()
    }

    // MARK: Swipe up to close

    @objc private func handleTap() {
        onOpen?()
    }

    /// Sends the card up and off the screen, shrinking slightly and fading as it rises, then calls
    /// `completion`. After a swipe it flies on with the release velocity, frame by frame
    /// (`CardDrag.fly`), so there is no hand-off. From a button or menu the card is at rest and
    /// simply rises away.
    func throwAway(completion: @escaping () -> Void) {
        isLeaving = true
        isUserInteractionEnabled = false
        if Motion.prefersCrossfade {
            UIView.animate(withDuration: Motion.crossfadeDuration, animations: { self.alpha = 0 }, completion: { _ in completion() })
            return
        }
        // Far enough that the card's bottom edge clears the top of the screen.
        let bottomOnScreen = superview.map { convert(CGPoint(x: 0, y: bounds.maxY), to: $0).y - $0.bounds.minY } ?? frame.maxY
        // In the card's own units (it may be scaled), so the body clears the top on screen.
        let scale = max(transform.a, 0.01)
        drag.fly(to: -(bottomOnScreen + Spacing.xl) / scale, spring: Motion.cardThrowSpring, completion: completion)
    }

    /// Finishes an active close flight at once when the card leaves the window and its update link
    /// stops firing.
    func finishFlight() {
        drag.finishFlight()
    }

    /// Progress of an active close flight in 0...1, or nil when not flying off (tests).
    var closeProgressForTesting: CGFloat? { drag.closeProgress }

    /// Advances an active close flight by `delta` seconds without a display (tests).
    func stepFlightForTesting(by delta: TimeInterval = 1.0 / 120) {
        drag.stepForTesting(by: delta)
    }

    /// Runs an active close flight to completion in 120 Hz steps, without a display (tests).
    func settleFlightForTesting() {
        var frames = 0
        while drag.isFlying, frames < 600 {
            drag.stepForTesting(by: 1.0 / 120)
            frames += 1
        }
    }

    // MARK: Accessibility

    /// Where the card's content is on screen, lifted or not, so VoiceOver's outline (and UI
    /// tests) follow the body a finger moves.
    override var accessibilityFrame: CGRect {
        get { UIAccessibility.convertToScreenCoordinates(body.frame, in: self) }
        set { super.accessibilityFrame = newValue }
    }

    override func accessibilityActivate() -> Bool {
        onOpen?()
        return true
    }
}

/// Sizes the card uses that come from the gallery's metrics.
private enum MetricsValues {
    static let favicon = TabGalleryMetrics.faviconSize
}
#endif
