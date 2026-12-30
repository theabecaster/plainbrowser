#if canImport(UIKit)
import BrowserCore
import DesignSystem
import UIKit
import WebEngine

/// One tab's card. The gallery places it with `center` and `transform` only, every frame of a
/// scroll.
/// Its subviews are laid out once per size (`setSize`), so moving a card never runs a layout pass,
/// and images arrive already decoded.
final class TabCardView: UIView {
    /// Image loads check it before assigning.
    private(set) var tabID: UUID?
    /// A load that finishes for an older key is dropped.
    var thumbnailKey: ThumbnailPipeline.Key?
    var faviconKey: ThumbnailPipeline.Key?

    var onOpen: (() -> Void)?
    var onSwipeAway: (() -> Void)?
    var onClose: (() -> Void)?

    /// The part that moves when swiped. The gallery owns the card's own center and transform.
    let body = UIView()
    /// The page preview, also the open/close transition's target.
    let thumbnailContainer = UIView()
    private let header = UIView()
    private let headerContent = UIView()
    private let shadowView = UIView()
    private let imageView = UIImageView()
    /// For a tab with a page but no picture yet.
    private let siteFace = SiteFaceView()
    private let faviconView = SiteIconView(side: MetricsValues.favicon, iconSide: TabGalleryMetrics.faviconGlyphSide)
    /// For the icon's letter until the icon arrives.
    private var siteHostName: String?
    /// Drawn in its own colour, not as a tint: under Increase Contrast a tint comes out blue.
    private let privateIcon = UIImageView(
        image: UIImage(glyph: .privateMark)?.withTintColor(Palette.privateAccent, renderingMode: .alwaysOriginal)
    )
    private let titleLabel = UILabel()
    private lazy var titleBinding = ShortTitleBinding(label: titleLabel)
    /// Not inside the title row (that row is masked and only as tall as the text); the gallery
    /// lists it for VoiceOver next to the card.
    let closeButton = UIButton(type: .custom)
    private let closePlate = UIView()
    private let closeGlyph = UIImageView()
    private lazy var drag = CardDrag(body: body) { [unowned self] in size.height - headerHeight }
    private let tap = UITapGestureRecognizer()

    private(set) var size: CGSize = .zero
    private var headerHeight: CGFloat = 0
    /// The share of the card, from its leading edge, the site face's words keep to: what shows of a
    /// cascade card next to the focus.
    private var siteColumn: CGFloat = 1
    private var isSelectedTab = false
    /// Half of a split card: true left, false right, nil a card of its own (`setSplitHalf`).
    private var splitSide: Bool?
    private var splitSeamWidth: CGFloat = 0
    private let splitRing = CAShapeLayer()
    private var marksSelection = true
    /// A zoom's moving page is over this card and draws its edge (`setEdgeHidden`).
    private(set) var isEdgeHidden = false
    /// The tab has no page yet (a new tab).
    private var isBlankTab = false
    private var isPrivateTab = false
    private let blankMark = MarkView()
    private var titleAlpha: CGFloat = 1
    /// Weak: the window owns the card.
    private weak var watchedWindow: UIWindow?
    private var windowStyleWatch: (any UITraitChangeRegistration)?
    private var visibleWidth: CGFloat = 0
    var isSwiping: Bool { drag.isActive }
    /// Set while the card flies off; it no longer belongs to a tab.
    private(set) var isLeaving = false

    static let selectionWidth: CGFloat = 2
    private static let iconGap: CGFloat = 8

    override init(frame: CGRect) {
        super.init(frame: frame)
        addSubview(body)

        // A clip, not `CALayer.mask`, which costs an offscreen pass per card during a scroll.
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

        siteFace.isHidden = true
        thumbnailContainer.addSubview(siteFace)
        blankMark.isHidden = true
        thumbnailContainer.addSubview(blankMark)

        headerContent.addSubview(faviconView)

        privateIcon.contentMode = .scaleAspectFit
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
        registerForTraitChanges([UITraitUserInterfaceStyle.self, PrivateLook.self]) { (card: TabCardView, _) in
            card.applyColors()
        }
        applyColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    static func titleFont(for traits: UITraitCollection) -> UIFont {
        let style: UIFont.TextStyle = traits.horizontalSizeClass == .regular ? .footnote : .subheadline
        let descriptor = UIFontDescriptor.preferredFontDescriptor(withTextStyle: style, compatibleWith: traits)
            .addingAttributes([.traits: [UIFontDescriptor.TraitKey.weight: UIFont.Weight.semibold]])
        return UIFont(descriptor: descriptor, size: 0)
    }

    // MARK: Content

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

    func refitTitle() {
        titleBinding.fit(animated: true)
    }

    /// Half of a split card, nil for a card of its own. The left half has no ×; the right half's ×
    /// closes the split. Call after `configure`.
    func setSplitHalf(isLeft: Bool?, partnerTitle: String, seam: CGFloat = 0) {
        let changed = splitSide != isLeft
        splitSide = isLeft
        splitSeamWidth = seam
        if changed {
            applyColors()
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

    /// `style`: how the icon sits on its ground. Nil: the site's letter; a New Tab shows the
    /// magnifier.
    func setFavicon(_ image: UIImage?, style: SiteIconStyle?, animated: Bool = false) {
        faviconView.show(icon: image, style: style, host: siteHostName, isPrivate: isPrivateTab, isBlank: isBlankTab, animated: animated)
        siteFace.setIcon(image, style: style, host: siteHostName, isPrivate: isPrivateTab, isBlank: isBlankTab)
        updatePlaceholder()
    }

    private func setSite(of item: TabGalleryItem) {
        // The gallery sets the icon whenever the site changes, so nothing is drawn here on a scroll
        // frame.
        siteHostName = item.host
        siteFace.setWords(of: item)
    }

    var picture: UIImage? { imageView.image }

    func setThumbnailHidden(_ hidden: Bool) {
        let alpha: CGFloat = hidden ? 0 : 1
        if thumbnailContainer.alpha != alpha {
            thumbnailContainer.alpha = alpha
            shadowView.alpha = alpha
        }
    }

    /// The page zooming onto this card takes the shadow on as it lands, so it never appears in one
    /// frame.
    func setShadowFade(_ fade: CGFloat) {
        let alpha = thumbnailContainer.alpha == 0 ? 0 : fade
        if shadowView.alpha != alpha { shadowView.alpha = alpha }
    }

    /// The title row's, the close button's and the shadow's fades stop where they show; the values
    /// set after are final.
    func stopTransitionFades() {
        header.stopSpringsWhereShown()
        closeButton.stopSpringsWhereShown()
        shadowView.stopSpringsWhereShown()
    }

    func endShadowFade() {
        shadowView.layer.removeAllAnimations()
        shadowView.alpha = thumbnailContainer.alpha
    }

    func setHeaderFade(_ fade: CGFloat) {
        if header.alpha != fade { header.alpha = fade }
        if closeButton.alpha != fade { closeButton.alpha = fade }
    }

    /// Called every frame of a scroll: it only touches alpha and the clip frame's width when they change.
    func setHeader(titleAlpha alpha: CGFloat, visibleWidth width: CGFloat) {
        if abs(alpha - titleAlpha) > 0.01 || (alpha != titleAlpha && (alpha == 0 || alpha == 1)) {
            titleAlpha = alpha
            titleLabel.alpha = alpha
            privateIcon.alpha = alpha
        }
        // Icons deep in the stack would pile on top of each other, so they fade out.
        let iconAlpha = ((width - MetricsValues.favicon - Self.iconGap) / Self.iconGap).clamped(to: 0...1)
        if abs(iconAlpha - faviconView.alpha) > 0.01 || (iconAlpha != faviconView.alpha && (iconAlpha == 0 || iconAlpha == 1)) {
            faviconView.alpha = iconAlpha
        }
        // The × sits at the edge of the part of the card that shows, and goes when less than half
        // of the card shows: a covered corner offers no target.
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
        // A new tab's card is the picture of its start screen (`startPicture(for:)`), else the mark
        // on paper.
        let drawsPaper = imageView.image == nil
        let drawsStart = isBlankTab && drawsPaper
        blankMark.isHidden = !drawsStart
        blankMark.isPrivate = isPrivateTab
        siteFace.isHidden = isBlankTab || !drawsPaper
        imageView.isHidden = drawsPaper
        // In the window's own appearance, not the gallery's always-dark one; a private one on Coal,
        // drawn dark.
        let pageStyle = SiteFaceView.pageStyle(around: self)
        if drawsPaper {
            SiteFaceView.applyPaper(to: thumbnailContainer, isPrivate: isPrivateTab, style: pageStyle)
        } else {
            thumbnailContainer.overrideUserInterfaceStyle = .unspecified
            thumbnailContainer.backgroundColor = Palette.surface
        }
    }

    private func applyColors() {
        let dark = traitCollection.userInterfaceStyle == .dark
        // Dark mode deepens the shadow and adds an edge, so stacked dark pages stay apart.
        shadowView.layer.shadowColor = Palette.floatingShadow.resolvedColor(with: traitCollection).cgColor
        shadowView.layer.shadowOpacity = dark ? 0.5 : 0.16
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

    /// The edge the preview draws at rest, whether or not a zoom hides it now: the accent marks the
    /// active tab, only in the grid (in the cascade the tab on screen is the one in the middle);
    /// otherwise dark mode's hairline.
    var restingEdge: (width: CGFloat, color: CGColor?) {
        if isSelectedTab, marksSelection { return (Self.selectionWidth, (isPrivateTab ? Palette.privateAccent : Palette.lagoon).cgColor) }
        guard traitCollection.userInterfaceStyle == .dark else { return (0, nil) }
        return (1, Palette.cardEdge.resolvedColor(with: traitCollection).cgColor)
    }

    /// A zoom's moving page covers this card and draws the edge itself, so the edge has one owner
    /// for the run: the card's own would show through as a flickering border. Set at the run's ends
    /// only, never in an animation.
    func setEdgeHidden(_ hidden: Bool) {
        guard hidden != isEdgeHidden else { return }
        isEdgeHidden = hidden
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        UIView.performWithoutAnimation { applyColors() }
        CATransaction.commit()
    }

    // MARK: Layout

    /// Lays out the card's parts once. The gallery anchors the card at its preview's center, so
    /// scaling a card in the stack keeps the preview centered.
    func setSize(_ size: CGSize, headerHeight: CGFloat, siteColumn: CGFloat = 1) {
        if siteColumn != self.siteColumn, size == self.size, headerHeight == self.headerHeight {
            self.siteColumn = siteColumn
            layoutSiteFace()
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
        layoutSiteFace()
        let markSide = (size.width * 0.42).rounded()
        blankMark.frame = CGRect(x: ((size.width - markSide) / 2).rounded(), y: (thumbHeight * 0.4 - markSide / 2).rounded(), width: markSide, height: markSide)
        layoutHeader()
        visibleWidth = -1
        setHeader(titleAlpha: titleAlpha, visibleWidth: size.width)
        updateSplitShape()
    }

    /// Square corners at the seam and one outline around both halves: each half draws its outer
    /// three sides and half the seam's width of the top and bottom edges.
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

    private func layoutSiteFace() {
        siteFace.setSize(CGSize(width: size.width, height: max(0, size.height - headerHeight)), column: siteColumn)
        siteFace.frame.origin = .zero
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
        // The target sits inside the card's bounds: touches outside them never reach it.
        let target = min(Metrics.tapTarget, width)
        closeButton.frame = CGRect(x: width - target, y: 0, width: target, height: Metrics.tapTarget)
        closePlate.frame = CGRect(
            x: target - TabGalleryMetrics.closeInset - plate, y: max(0, (midY - plate / 2).rounded()), width: plate, height: plate
        )
        closeGlyph.frame = closePlate.bounds
    }

    /// Pages are anchored at the top. A picture shorter than the card grows to the card's height
    /// and centers sideways, so the card's own surface never shows as a band.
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

    /// The card's own traits never see the window's appearance (the gallery is always dark), so the
    /// card watches its window's style and draws the paper again when it changes.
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

    /// Sends the card up and off the screen, then calls `completion`. After a swipe it flies on
    /// with the release velocity (`CardDrag.fly`).
    func throwAway(completion: @escaping () -> Void) {
        isLeaving = true
        isUserInteractionEnabled = false
        if Motion.prefersCrossfade {
            UIView.animate(withDuration: Motion.crossfadeDuration, animations: { self.alpha = 0 }, completion: { _ in completion() })
            return
        }
        let bottomOnScreen = superview.map { convert(CGPoint(x: 0, y: bounds.maxY), to: $0).y - $0.bounds.minY } ?? frame.maxY
        // In the card's own units (it may be scaled), so the body clears the top on screen.
        let scale = max(transform.a, 0.01)
        drag.fly(to: -(bottomOnScreen + Spacing.xl) / scale, spring: Motion.cardThrowSpring, completion: completion)
    }

    /// For a card that leaves the window: its update link stops firing.
    func finishFlight() {
        // Reduce Motion's fade: gone now, and its own end retires the card.
        if isLeaving { layer.removeAnimation(forKey: "opacity") }
        drag.finishFlight()
    }

    var closeProgressForTesting: CGFloat? { drag.closeProgress }

    func stepFlightForTesting(by delta: TimeInterval = 1.0 / 120) {
        drag.stepForTesting(by: delta)
    }

    func settleFlightForTesting() {
        var frames = 0
        while drag.isFlying, frames < 600 {
            drag.stepForTesting(by: 1.0 / 120)
            frames += 1
        }
    }

    // MARK: Accessibility

    /// Where the card's content is on screen, lifted or not.
    override var accessibilityFrame: CGRect {
        get { UIAccessibility.convertToScreenCoordinates(body.frame, in: self) }
        set { super.accessibilityFrame = newValue }
    }

    override func accessibilityActivate() -> Bool {
        onOpen?()
        return true
    }
}

private enum MetricsValues {
    static let favicon = TabGalleryMetrics.faviconSize
}
#endif
