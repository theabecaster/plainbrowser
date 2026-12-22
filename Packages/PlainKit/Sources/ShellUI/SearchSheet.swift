#if canImport(UIKit)
import BrowserCore
import DesignSystem
import FeatureUI
import PerfSignposts
import UIKit
import UniformTypeIdentifiers
import WebEngine

/// What a row or tile in the search sheet opens.
enum SearchPick: Equatable {
    case page(URL)
    case search(String)
    /// "Open Copied Link": the address, when Plain knows it without reading the pasteboard.
    case copiedLink(URL?)
    /// A recently closed batch, reopened where it was.
    case reopen(UUID)
    /// An open tab ("Switch to Tab"): shown, here or in its window, instead of loading its page
    /// again.
    case openTab(UUID)
    /// A later default-browser ask: iOS Settings, with the sheet kept for the way back.
    case defaultBrowser
}

/// One row of the search sheet: a suggestion while typing, or what the focused field offers
/// before typing (docs/decisions.md, "Address focus"). Rows are matched across updates by
/// `SuggestionRow.identity(of:)`, so a recent page that is also a suggestion keeps its row when
/// typing starts.
enum SheetItem: Hashable {
    case suggestion(AddressBarSuggestion)
    /// A web address on the pasteboard; the address itself only when Plain copied it.
    case copiedLink(URL?)
    /// A recently closed batch: its first tab's title and address, and how many tabs it holds.
    case closed(batch: UUID, url: URL?, title: String?, count: Int)
    /// One sentence when there is nothing else to show (first run).
    case hint(String)
    /// An open tab that matches what is typed: "Switch to Tab" (docs/state-rules.md, "Search
    /// field"). `isInOtherWindow`: the tab is in another window, which a pick brings forward.
    case openTab(id: UUID, url: URL, title: String?, isInOtherWindow: Bool)
    /// A later default-browser ask, with its close button; `done`: the trip it sent the person on
    /// made Plain the default (`+DefaultAsk`).
    case defaultBrowser(done: Bool)

    /// A visited page offered before typing: the same row a page suggestion uses.
    static func recent(url: URL, title: String?) -> SheetItem {
        .suggestion(.page(url: url, title: title, isFavorite: false))
    }

    /// The address key of the page a page or tab row opens (`AddressBarSuggestions.addressKey`).
    var pageKey: String? { pageURL.map(AddressBarSuggestions.addressKey) }

    /// The page a page or tab row opens.
    var pageURL: URL? {
        switch self {
        case .suggestion(.page(let url, _, _, _)), .openTab(_, let url, _, _): url
        default: nil
        }
    }
}

/// Where the open search sheet sits, in the sheet's own coordinates (the root view's). The shell
/// works it out from the bounds, the safe area and the pill's two frames before a layout pass;
/// the sheet only places what it is told (docs/research/arc-address-expand.md).
struct SheetPlacement: Equatable {
    enum Style: Equatable {
        /// The bottom bar grows up into a sheet: the card and the field ride up together, and
        /// the card runs to the bottom edge behind the keyboard (Arc Search).
        case sheet
        /// The top bar's field stays where it is and the card grows down from it (a wide
        /// screen's top bar).
        case dropdown
    }

    var style: Style
    /// The open card.
    var card: CGRect
    /// The open field (the pill), which the rows start under.
    var field: CGRect
    /// `.sheet`: how far below its open place the card rests while closed (the field's travel).
    var travel: CGFloat
    /// `.dropdown`: the card's height while closed (around the resting field).
    var closedHeight: CGFloat
    /// `.dropdown`: Cancel beside the field, inside the card.
    var showsCancel: Bool
    /// Empty tab while focused: Messages beside the field, inside the card (between the field
    /// and Cancel in `.dropdown`).
    var showsMessages: Bool = false
}

/// The search sheet the URL pill grows into: a paper card over the dimmed page, the field at its
/// top (the pill itself, which the shell moves there) and the rows top-down right under it, best
/// first; favorites sit between the field and the rows while the field is empty.
///
/// Opening and closing are one progress value (0 closed, 1 open) the shell drives frame by frame
/// (`setProgress`): the card and everything on it are laid out once at their open place, and the
/// progress only translates, fades and (for a dropdown) resizes the card's clip, so no frame of
/// the motion lays anything out.
///
/// Typing changes the list on every keystroke, so it changes calmly (docs/plan.md, motion table,
/// "Suggestions change"):
/// - Each row belongs to one suggestion (a page's address or a search's text). A suggestion that
///   stays in its place keeps its row untouched, so its text and icon never blink.
/// - Nothing slides while typing: a new suggestion fades in where it lands, one that goes fades
///   out where it stood, and one that changes place crossfades there. Every place on screen only
///   ever crossfades from one text to the next.
/// - Lists that arrive in the same run loop turn are applied once, the latest, just before Core
///   Animation commits, so the first list for a keystroke still shows on the next frame.
/// - Every change starts from what is on screen, so a keystroke mid-animation retargets it.
/// - Reduce Motion: the whole list crossfades at once.
final class SearchSheet: UIView, UIGestureRecognizerDelegate, UIScrollViewDelegate {
    /// How the sheet was asked to close, for the signpost.
    enum Dismissal: String { case outside, grabber, cancel, swipe, escape, messages }

    /// The rows' container, under the field.
    let content = UIView()
    var onPick: (SearchPick) -> Void = { _ in }
    /// A tap on the dimmed page outside the card, the grabber or Cancel: close the sheet.
    var onDismiss: (Dismissal) -> Void = { _ in }
    /// A drag on the card (`.sheet`): the shell moves the progress with the finger.
    var onPan: (UIPanGestureRecognizer) -> Void = { _ in }
    /// Browse for Me for what is typed (the row under the field).
    var onBrowse: (String) -> Void = { _ in }
    /// The default-browser row's close button.
    var onCloseDefaultBrowser: () -> Void = {}
    /// A scroll of the rows came to rest.
    var onRowsRested: () -> Void = {}
    /// Messages beside the field on an empty tab (owner, 2026-12-13).
    var onMessages: () -> Void = {}
    /// A point (in the sheet's own coordinates) the sheet lets through to what is under it: the
    /// side pane beside the card on a wide screen.
    var passesTouch: (CGPoint) -> Bool = { _ in false }
    /// "Edit Favorites" from a long press on the favorites strip.
    var onEditFavorites: () -> Void = {} {
        didSet { favoritesStrip.onEdit = onEditFavorites }
    }
    /// The favorites' site icons (the shell's `FaviconService`): a favorite shows its site's icon
    /// once the site has one, its letter until then.
    var favoriteIcons: FavoriteIcons? {
        didSet { favoritesStrip.icons = favoriteIcons }
    }

    /// Bumped each time the field opens or closes (the shell), so an answer that arrives late
    /// (the Paste button's) is only taken by the field it was for.
    var session = 0
    /// The card: the one surface the field and the rows sit on. It clips its content to its
    /// rounded top, and a dropdown's growth is its height.
    let card = UIView()
    private let material = UIVisualEffectView(effect: UIBlurEffect(style: .systemMaterial))
    private let tint = UIView()
    /// The sheet's handle: it says "pull me down", and a tap on it closes too.
    private let grabber = UIButton(type: .custom)
    private let grabberBar = UIView()
    let messagesButton = BarButton.makeMessagesButton(identifier: "search.messages")
    private let cancelButton = UIButton(type: .system)
    let pan: UIPanGestureRecognizer
    /// Follows the keyboard's top, so the sheet lays out again when the keyboard moves.
    private let keyboardProbe = UIView()
    /// The on-screen keyboard is up. Not a hardware keyboard's shortcuts bar, which is far lower.
    var keyboardIsUp: Bool {
        bounds.maxY - safeAreaInsets.bottom - keyboardLayoutGuide.layoutFrame.minY > Metrics.tapTarget * 3
    }
    private(set) var placement: SheetPlacement?
    private(set) var progress: CGFloat = 0
    let rowsScroll = SearchRowsScrollView()
    /// Top of the scroll content, above `rowsStack`: holds the favorites strip and Browse for Me
    /// so they scroll with the suggestions.
    let header = UIView()
    private let rowsStack = UIStackView()
    /// The rows on screen, best first.
    private(set) var shownRows: [SuggestionRow] = []
    /// Rows fading out where they stood, outside the stack.
    private var leavingRows: [SuggestionRow] = []
    /// Rows ready for reuse.
    private var spareRows: [SuggestionRow] = []
    /// The list waiting for the end of this run loop turn, and the observer that applies it.
    private var pending: [SheetItem]?
    private var flushObserver: CFRunLoopObserver?
    /// The next list closes the gap of a row that leaves (`closesGap`).
    private var closesGapOnNextList = false
    private var current: [SheetItem] = []
    let favoritesStrip = FavoritesStrip()
    let browseRow = BrowseForMeRow()
    /// Header height and placement inside `rowsScroll`: empty, favorites, or Browse for Me.
    private var headerEmpty: NSLayoutConstraint!
    private var headerFavorites: NSLayoutConstraint!
    private var headerBrowse: NSLayoutConstraint!
    private var browseAtHeaderTop: NSLayoutConstraint!
    private var browseUnderFavorites: NSLayoutConstraint!
    private(set) var showsFavorites = false
    private var hasFavorites = false
    private var favoritesShown = false
    private var favoritesToken = 0
    private var isFavoritesLeaving = false
    private var wantsBrowseQuery: String?
    private var browseQuery: String?
    private var browseToken = 0
    private var isBrowseLeaving = false
    /// True while `update` lays out, so `layoutSubviews` leaves the rows to it.
    private var isApplying = false
    private var isToppingUp = false
    private var didWarmRows = false

    /// The card's corner radius as a sheet (Arc Search's, about 33 pt) and around a top bar's
    /// field (the field's capsule plus the card's margin, so the two curves are concentric).
    static let sheetRadius: CGFloat = 32
    /// The card's margin around a top bar's field.
    static let dropdownMargin: CGFloat = Spacing.s
    /// Between the open field and the Messages button beside it: the same gap Cancel uses.
    static let messagesGap: CGFloat = Spacing.s
    /// The width the open field gives up when Messages sits beside it: the gap and its 44 pt tap target.
    static let messagesRoom: CGFloat = Metrics.tapTarget + messagesGap
    /// The field's distance under the sheet's top edge (Arc Search: 16 pt); the grabber sits in it.
    static let fieldInset: CGFloat = Spacing.l
    /// Between the field and the first row.
    private static let fieldGap: CGFloat = Spacing.s
    /// The rows' inset from the card's sides.
    private static let rowsInset: CGFloat = Spacing.s
    private static let grabberSize = CGSize(width: 36, height: 5)
    /// Over and under a row's text.
    static let rowTextInset: CGFloat = 5

    /// The card's look: Paper over the blur, or Night drawn dark while private, as the field on
    /// it and the keyboard under it, so typing in a private tab looks private from edge to edge
    /// (docs/decisions.md, "Private as a clear mode on wide screens"). Set inside the chrome's
    /// mode change.
    private(set) var isPrivate = false

    func setPrivate(_ isPrivate: Bool) {
        guard isPrivate != self.isPrivate else { return }
        self.isPrivate = isPrivate
        overrideUserInterfaceStyle = isPrivate ? .dark : .unspecified
        tint.backgroundColor = isPrivate ? Palette.privateSheetTint : Palette.sheetTint
        messagesButton.isPrivate = isPrivate
        messagesButton.setNeedsUpdateConfiguration()
        messagesButton.applyConfigurationHandler()
    }

    /// Draws the Messages button's selected face, unread dot and VoiceOver value from state (`applyMessagesEntry`).
    func setMessages(selected: Bool, unread: MessagesUnread) {
        messagesButton.applyMessagesFace(selected: selected, unread: unread)
    }

    override convenience init(frame: CGRect) {
        self.init(frame: frame, pan: UIPanGestureRecognizer())
    }

    init(frame: CGRect, pan: UIPanGestureRecognizer) {
        self.pan = pan
        super.init(frame: frame)
        accessibilityIdentifier = "searchSheet"

        card.clipsToBounds = true
        card.layer.cornerCurve = .continuous
        card.accessibilityIdentifier = "searchCard"
        addSubview(card)
        material.isUserInteractionEnabled = false
        card.addSubview(material)
        // Paper over the blur: the card reads as Plain's paper with the page's colors faintly
        // through it, by day and by night.
        tint.isUserInteractionEnabled = false
        tint.backgroundColor = Palette.sheetTint
        card.addSubview(tint)

        grabberBar.backgroundColor = Palette.sheetGrabber
        grabberBar.layer.cornerRadius = Self.grabberSize.height / 2
        grabberBar.isUserInteractionEnabled = false
        grabber.addSubview(grabberBar)
        grabber.accessibilityIdentifier = "search.close"
        grabber.accessibilityLabel = String(localized: "Close Search")
        grabber.accessibilityHint = String(localized: "Swipe down on the sheet, or tap the page above it")
        grabber.addAction(UIAction { [weak self] _ in self?.onDismiss(.grabber) }, for: .touchUpInside)
        card.addSubview(grabber)

        messagesButton.configurationUpdateHandler = { button in
            guard var configuration = button.configuration else { return }
            let barButton = button as? BarButton
            let isPrivate = barButton?.isPrivate == true
            if barButton?.isActive == true {
                configuration.baseForegroundColor = isPrivate ? Palette.privateAccent : Palette.accentOnPaper
            } else {
                configuration.baseForegroundColor = isPrivate ? Palette.privateGlyph : Palette.ink
            }
            configuration.imageColorTransformer = nil
            button.configuration = configuration
        }
        messagesButton.applyConfigurationHandler()
        messagesButton.addAction(UIAction { [weak self] _ in self?.onMessages() }, for: .primaryActionTriggered)
        messagesButton.isHidden = true
        messagesButton.alpha = 0
        card.addSubview(messagesButton)

        var cancel = UIButton.Configuration.plain()
        cancel.title = String(localized: "Cancel")
        cancel.baseForegroundColor = Palette.accentOnPaper
        cancel.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: Spacing.s, bottom: 0, trailing: Spacing.s)
        cancelButton.configuration = cancel
        cancelButton.maximumContentSizeCategory = .extraExtraExtraLarge
        cancelButton.accessibilityIdentifier = "search.cancel"
        cancelButton.addAction(UIAction { [weak self] _ in self?.onDismiss(.cancel) }, for: .touchUpInside)
        cancelButton.isHidden = true
        card.addSubview(cancelButton)

        card.addSubview(content)

        rowsScroll.delegate = self
        rowsScroll.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(rowsScroll)

        // First in the scroll content, above the suggestions: favorites while the field is empty,
        // Browse for Me while typing a search.
        header.translatesAutoresizingMaskIntoConstraints = false
        rowsScroll.addSubview(header)

        favoritesStrip.onPick = { [weak self] url in self?.onPick(.page(url)) }
        favoritesStrip.translatesAutoresizingMaskIntoConstraints = false
        favoritesStrip.isHidden = true
        favoritesStrip.alpha = 0
        favoritesStrip.isUserInteractionEnabled = false
        favoritesStrip.accessibilityElementsHidden = true
        header.addSubview(favoritesStrip)

        browseRow.translatesAutoresizingMaskIntoConstraints = false
        browseRow.isHidden = true
        browseRow.addAction(UIAction { [weak self] _ in
            guard let self, let query = browseRow.query else { return }
            onBrowse(query)
        }, for: .touchUpInside)
        header.addSubview(browseRow)

        rowsStack.axis = .vertical
        rowsStack.spacing = 0
        rowsStack.translatesAutoresizingMaskIntoConstraints = false
        rowsScroll.addSubview(rowsStack)

        keyboardProbe.isHidden = true
        keyboardProbe.translatesAutoresizingMaskIntoConstraints = false
        addSubview(keyboardProbe)

        headerEmpty = header.heightAnchor.constraint(equalToConstant: 0)
        headerFavorites = header.bottomAnchor.constraint(equalTo: favoritesStrip.bottomAnchor)
        headerBrowse = header.bottomAnchor.constraint(equalTo: browseRow.bottomAnchor)
        browseAtHeaderTop = browseRow.topAnchor.constraint(equalTo: header.topAnchor)
        browseUnderFavorites = browseRow.topAnchor.constraint(equalTo: favoritesStrip.bottomAnchor)
        NSLayoutConstraint.activate([
            rowsScroll.topAnchor.constraint(equalTo: content.topAnchor),
            rowsScroll.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            rowsScroll.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            rowsScroll.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            header.topAnchor.constraint(equalTo: rowsScroll.contentLayoutGuide.topAnchor),
            header.leadingAnchor.constraint(equalTo: rowsScroll.contentLayoutGuide.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: rowsScroll.contentLayoutGuide.trailingAnchor),
            header.widthAnchor.constraint(equalTo: rowsScroll.frameLayoutGuide.widthAnchor),
            headerEmpty,
            favoritesStrip.leadingAnchor.constraint(equalTo: header.leadingAnchor),
            favoritesStrip.trailingAnchor.constraint(equalTo: header.trailingAnchor),
            favoritesStrip.topAnchor.constraint(equalTo: header.topAnchor),
            favoritesStrip.heightAnchor.constraint(equalToConstant: FavoritesStrip.height),
            browseRow.leadingAnchor.constraint(equalTo: header.leadingAnchor),
            browseRow.trailingAnchor.constraint(equalTo: header.trailingAnchor),
            browseAtHeaderTop,
            rowsStack.topAnchor.constraint(equalTo: header.bottomAnchor),
            rowsStack.bottomAnchor.constraint(equalTo: rowsScroll.contentLayoutGuide.bottomAnchor),
            rowsStack.leadingAnchor.constraint(equalTo: rowsScroll.contentLayoutGuide.leadingAnchor),
            rowsStack.trailingAnchor.constraint(equalTo: rowsScroll.contentLayoutGuide.trailingAnchor),
            rowsStack.widthAnchor.constraint(equalTo: rowsScroll.frameLayoutGuide.widthAnchor),
            keyboardProbe.topAnchor.constraint(equalTo: keyboardLayoutGuide.topAnchor),
            keyboardProbe.leadingAnchor.constraint(equalTo: leadingAnchor),
            keyboardProbe.widthAnchor.constraint(equalToConstant: 1),
            keyboardProbe.heightAnchor.constraint(equalToConstant: 1),
        ])

        let tap = UITapGestureRecognizer(target: self, action: #selector(backgroundTapped))
        tap.delegate = self
        addGestureRecognizer(tap)
        pan.addTarget(self, action: #selector(panned))
        pan.delegate = self
        card.addGestureRecognizer(pan)
        // Pull-to-close runs first at the top of the rows on a downward drag; everywhere else `pan`
        // fails at once and the rows (or the favorites strip sideways) scroll without delay.
        rowsScroll.panGestureRecognizer.require(toFail: pan)
        favoritesStrip.panGestureRecognizer.require(toFail: pan)

        // A full list's rows are made now, not on the first keystroke's frame.
        spareRows = (0..<FixedChoices.maxAddressBarSuggestions).map { _ in makeRow() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    // MARK: Placement and progress

    /// Where the open sheet sits. The card and its content take their open frames in the next
    /// layout pass (the caller's, before the frame that shows them).
    func place(_ placement: SheetPlacement) {
        guard placement != self.placement else { return }
        self.placement = placement
        setNeedsLayout()
    }

    /// How open the sheet is: 0 closed (nothing of it shows), 1 open. Transform and alpha only,
    /// plus the card's own height for a dropdown, whose content is pinned to its top and does not
    /// lay out with it.
    func setProgress(_ progress: CGFloat) {
        self.progress = progress
        guard let placement else { return }
        let p = min(max(progress, 0), 1)
        // The surface is there almost at once (Arc: the bar turns to material in ~4 frames).
        card.alpha = min(1, p / 0.15)
        let inner = min(1, max(0, (p - 0.05) / 0.3))
        content.alpha = inner
        grabber.alpha = inner
        messagesButton.alpha = inner
        cancelButton.alpha = inner
        switch placement.style {
        case .sheet:
            card.transform = CGAffineTransform(translationX: 0, y: placement.travel * (1 - p))
        case .dropdown:
            card.transform = .identity
            let frame = cardFrame(placement, progress: p)
            guard card.bounds.height != frame.height else { return }
            card.bounds.size.height = frame.height
            card.center.y = frame.midY
        }
    }

    /// The card's frame at `progress`, its transform aside: the open frame for a sheet (which
    /// only translates), the grown part of it for a dropdown.
    private func cardFrame(_ placement: SheetPlacement, progress: CGFloat) -> CGRect {
        guard placement.style == .dropdown else { return placement.card }
        var frame = placement.card
        frame.size.height = placement.closedHeight + (frame.height - placement.closedHeight) * progress
        return frame
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard let placement else { return }
        let frame = placement.card
        // The card as it stands at this progress, so a layout pass mid-motion changes nothing.
        let shown = cardFrame(placement, progress: min(max(progress, 0), 1))
        let transform = card.transform
        card.transform = .identity
        if card.frame != shown { card.frame = shown }
        card.transform = transform
        let isSheet = placement.style == .sheet
        card.layer.cornerRadius = isSheet ? Self.sheetRadius : placement.field.height / 2 + Self.dropdownMargin
        card.layer.maskedCorners = isSheet
            ? [.layerMinXMinYCorner, .layerMaxXMinYCorner]
            : [.layerMinXMinYCorner, .layerMaxXMinYCorner, .layerMinXMaxYCorner, .layerMaxXMaxYCorner]
        pan.isEnabled = isSheet
        let surface = CGRect(origin: .zero, size: frame.size)
        if material.frame != surface {
            material.frame = surface
            tint.frame = surface
        }
        // The handle, centered in the band over the field; its tap target is the whole band.
        grabber.isHidden = !isSheet
        grabber.frame = CGRect(x: frame.width / 2 - 44, y: 0, width: 88, height: Self.fieldInset)
        grabberBar.frame = CGRect(
            x: (grabber.bounds.width - Self.grabberSize.width) / 2, y: 6,
            width: Self.grabberSize.width, height: Self.grabberSize.height
        )
        let field = placement.field.offsetBy(dx: -frame.minX, dy: -frame.minY)
        let isRTL = effectiveUserInterfaceLayoutDirection == .rightToLeft
        messagesButton.isHidden = !placement.showsMessages
        if placement.showsMessages {
            let side = Metrics.tapTarget
            let x = isRTL ? field.minX - Self.messagesGap - side : field.maxX + Self.messagesGap
            let target = CGRect(x: x, y: field.midY - side / 2, width: side, height: side)
            if messagesButton.frame != target { messagesButton.frame = target }
        }
        cancelButton.isHidden = !placement.showsCancel
        if placement.showsCancel {
            let target: CGRect
            if isRTL {
                let right = placement.showsMessages ? messagesButton.frame.minX : field.minX
                target = CGRect(x: 0, y: field.minY, width: max(0, right), height: field.height)
            } else {
                let left = placement.showsMessages ? messagesButton.frame.maxX : field.maxX
                target = CGRect(x: left, y: field.minY, width: max(0, frame.width - left), height: field.height)
            }
            if cancelButton.frame != target { cancelButton.frame = target }
        }
        // The rows: under the field, down to the keyboard (or the bottom edge without one).
        let top = field.maxY + Self.fieldGap
        let keyboardTop = keyboardProbe.frame.minY - frame.minY
        let bottom = min(frame.height, keyboardTop) - Spacing.xxs
        let area = CGRect(
            x: Self.rowsInset, y: top, width: frame.width - 2 * Self.rowsInset, height: max(0, bottom - top)
        )
        if content.frame != area { content.frame = area }
        if !isApplying {
            content.layoutIfNeeded()
            clampRowsOffset()
        }
        setProgress(progress)
    }

    /// The width Cancel needs beside a top bar's field.
    var cancelWidth: CGFloat {
        ceil(cancelButton.sizeThatFits(CGSize(width: 400, height: Metrics.tapTarget)).width)
    }

    /// True while the rows are scrolled to their top (or bouncing above it).
    var isRowsAtTop: Bool {
        rowsScroll.contentOffset.y <= -rowsScroll.adjustedContentInset.top + 0.5
    }

    /// Keeps `rowsScroll.contentOffset.y` within its scrollable range, shifting leaving rows so
    /// they stay put on screen. Not while a finger holds the rows or they glide or bounce: the
    /// scroll view settles itself.
    private func clampRowsOffset() {
        guard !rowsScroll.isTracking, !rowsScroll.isDragging, !rowsScroll.isDecelerating else { return }
        let topOffset = -rowsScroll.adjustedContentInset.top
        let clamped = max(
            topOffset,
            min(
                rowsScroll.contentOffset.y,
                rowsScroll.contentSize.height - rowsScroll.bounds.height + rowsScroll.adjustedContentInset.bottom
            )
        )
        setRowsOffset(clamped)
    }

    /// Sets `rowsScroll.contentOffset.y` programmatically and shifts `leavingRows` (and any header
    /// view still fading out) by the same delta so leaving items stay where they were on screen.
    private func setRowsOffset(_ newOffset: CGFloat) {
        let oldOffset = rowsScroll.contentOffset.y
        guard newOffset != oldOffset else { return }
        rowsScroll.contentOffset = CGPoint(x: 0, y: newOffset)
        let delta = newOffset - oldOffset
        for row in leavingRows {
            row.frame.origin.y += delta
        }
        if isFavoritesLeaving { favoritesStrip.transform.ty += delta }
        if isBrowseLeaving { browseRow.transform.ty += delta }
    }

    @objc private func panned() {
        onPan(pan)
    }

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard gestureRecognizer === pan else { return true }
        guard placement?.style == .sheet else { return false }
        // Pull-to-close from inside the rows only starts at the top; while scrolled down, dragging
        // down scrolls the rows back up instead.
        let inRows = rowsScroll.bounds.contains(pan.location(in: rowsScroll))
        guard !inRows || isRowsAtTop else { return false }
        // A drag down, more down than sideways (the favorites scroll sideways).
        let velocity = pan.velocity(in: self)
        return velocity.y > 0 && velocity.y > abs(velocity.x)
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate { onRowsRested() }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) { onRowsRested() }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        guard scrollView === rowsScroll else { return }
        Signposts.signposter.emitEvent(Signposts.suggestionsScroll)
    }

    /// Shows `suggestions`, best first, the first one nearest the field. Applied once per run
    /// loop turn, just before the frame is committed.
    func show(_ suggestions: [AddressBarSuggestion]) {
        show(items: suggestions.map(SheetItem.suggestion))
    }

    /// Shows `items` (suggestions, or the focused field's content before typing), best first,
    /// the first one nearest the field. Applied once per run loop turn, like `show(_:)`.
    func show(items: [SheetItem]) {
        pending = items
        scheduleFlush()
    }

    /// The next list takes away a row the person closed (or whose job is over) from an untouched
    /// field: its ink goes first, then the rows under it move up (docs/ui-motion.md, "A row
    /// leaving"). Any other list crossfades in place.
    func closesGap() { closesGapOnNextList = true }

    /// The default-browser ask's row is in sight: most of it above the keyboard.
    var showsDefaultBrowserAsk: Bool {
        guard progress == 1, let row = shownRows.first(where: { $0.pick == .defaultBrowser }) else { return false }
        let frame = contentFrame(of: row)
        return frame.intersection(content.bounds).height > frame.height / 2
    }

    /// Applies a waiting list now rather than at the end of the run loop turn: the sheet is
    /// opening, and its rows belong on the motion's first frame (the run loop may not come to
    /// rest for several frames while the keyboard starts).
    func applyPendingNow() {
        guard pending != nil || flushObserver != nil else { return }
        flush()
    }

    /// Ends every fade still running in the sheet, before it is hidden: a list's crossfade
    /// (0.2 s under Reduce Motion) or a row's fade cut off by `isHidden` never reports its stop
    /// to UIKit, and XCUITest then waits 60 s before every step (docs/decisions.md, "UI test
    /// idle stalls"). Once per close, never per frame. The glass's own matching animations
    /// (endless, Core Animation's) stay.
    func endFades() {
        var layers = [layer]
        while let next = layers.popLast() {
            for key in next.animationKeys() ?? [] where next.animation(forKey: key)?.duration.isFinite == true {
                next.removeAnimation(forKey: key)
            }
            layers.append(contentsOf: next.sublayers ?? [])
        }
    }

    /// Applies a header change now, without waiting for a new list: for changes no list follows
    /// (the on-device model coming or going).
    func applyHeaderNow() {
        if let flushObserver { CFRunLoopObserverInvalidate(flushObserver); self.flushObserver = nil }
        let next = pending
        pending = nil
        apply(next ?? current)
    }

    /// Empties the list at once (the sheet has closed and is out of sight).
    func clear() {
        if let flushObserver {
            CFRunLoopObserverInvalidate(flushObserver)
            self.flushObserver = nil
        }
        pending = nil
        showsFavorites = false
        wantsBrowseQuery = nil
        setRowsOffset(-rowsScroll.adjustedContentInset.top)
        guard !current.isEmpty || favoritesShown || browseQuery != nil
            || isFavoritesLeaving || isBrowseLeaving else { return }
        current = []
        UIView.performWithoutAnimation {
            update([], showFavorites: false, browseQuery: nil, animated: false)
        }
    }

    /// The most rows the sheet keeps: a full suggestion list, or the focused field's content
    /// (copied link, the default-browser ask, recent pages, closed tabs). Every row is laid out in the scroll
    /// view, so this bounds the work.
    static let maxRows = max(
        FixedChoices.maxAddressBarSuggestions,
        2 + FixedChoices.focusReadingList + FixedChoices.focusRecentPages + FixedChoices.focusClosedTabs
    )

    /// Browse for Me at the top of the list: the query it would browse for while the text would
    /// search, or nil when it does not show (no row, no place; docs/state-rules.md). Returns true
    /// when the wanted state changed.
    @discardableResult
    func setBrowseForMe(query: String?) -> Bool {
        guard query != wantsBrowseQuery else { return false }
        wantsBrowseQuery = query
        scheduleFlush()
        return true
    }

    /// Whether the favorites strip may show: only while the field is empty.
    func setFavoritesAllowed(_ allowed: Bool) {
        guard allowed != showsFavorites else { return }
        showsFavorites = allowed
        scheduleFlush()
    }

    func setFavorites(_ favorites: [FavoritePage]) {
        favoritesStrip.show(favorites)
        hasFavorites = !favorites.isEmpty
        scheduleFlush()
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let hit = super.hitTest(point, with: event)
        if hit === self, passesTouch(point) { return nil }
        return hit
    }

    @objc private func backgroundTapped() {
        onDismiss(.outside)
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard gestureRecognizer !== pan else { return true }
        // Only taps on the dimmed page around the card, never on the card.
        return touch.view === self
    }

    // MARK: Applying a list

    /// Applies the newest list (and the favorites' visibility) at the end of this run loop turn,
    /// before Core Animation commits the frame: lists that land in the same turn make one change.
    private func scheduleFlush() {
        guard flushObserver == nil else { return }
        let observer = CFRunLoopObserverCreateWithHandler(
            kCFAllocatorDefault, CFRunLoopActivity.beforeWaiting.rawValue, false, 0
        ) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.flush() }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        flushObserver = observer
    }

    private func flush() {
        if let flushObserver {
            CFRunLoopObserverInvalidate(flushObserver)
            self.flushObserver = nil
        }
        let next = pending
        pending = nil
        // A favorites or Browse for Me header layout change without a new list waits for the next
        // `show(items:)` so the header and suggestions swap in one crossfade; a Browse for Me
        // query-only change while it stays shown applies at once.
        let showFavorites = showsFavorites && hasFavorites
        let headerLayoutChanged = showFavorites != favoritesShown || (wantsBrowseQuery != nil) != (browseQuery != nil)
        if next == nil, headerLayoutChanged { return }
        apply(next ?? current)
    }

    private func apply(_ suggestions: [SheetItem]) {
        let signposter = Signposts.signposter
        let signpost = signposter.beginInterval(Signposts.suggestionsApply)
        defer { signposter.endInterval(Signposts.suggestionsApply, signpost) }
        let items = Array(suggestions.prefix(Self.maxRows))
        let closesGap = closesGapOnNextList
        closesGapOnNextList = false
        let showFavorites = showsFavorites && hasFavorites
        let nextBrowseQuery = wantsBrowseQuery
        let showBrowse = nextBrowseQuery != nil
        let wasBrowseShown = browseQuery != nil
        let visualChange = items != current
            || showFavorites != favoritesShown
            || showBrowse != wasBrowseShown
        guard visualChange else {
            if nextBrowseQuery != browseQuery {
                browseQuery = nextBrowseQuery
                browseRow.setQuery(nextBrowseQuery)
            }
            return
        }
        current = items

        // Only a sheet on screen fades: a list that lands after the close (the sheet hidden in
        // its window) has nothing to show, and UIKit's animation on a hidden layer never
        // reports its stop (docs/decisions.md, "UI test idle stalls").
        let shown = isShownOnScreen
        if Motion.prefersCrossfade, shown {
            Motion.crossfade(content) {
                self.update(items, showFavorites: showFavorites, browseQuery: nextBrowseQuery, animated: false)
            }
        } else {
            update(items, showFavorites: showFavorites, browseQuery: nextBrowseQuery, animated: shown, closesGap: closesGap)
        }
        topUpSpareRows()
    }

    private func applyHeaderLayout(showFavorites: Bool, showBrowse: Bool) {
        let wantBrowseUnderFavorites = showFavorites && showBrowse
        if browseUnderFavorites.isActive != wantBrowseUnderFavorites {
            browseAtHeaderTop.isActive = false
            browseUnderFavorites.isActive = false
            browseUnderFavorites.isActive = wantBrowseUnderFavorites
            browseAtHeaderTop.isActive = !wantBrowseUnderFavorites
        }
        let wantEmpty = !showFavorites && !showBrowse
        let wantFavorites = showFavorites && !showBrowse
        let wantBrowse = showBrowse
        if headerEmpty.isActive != wantEmpty
            || headerFavorites.isActive != wantFavorites
            || headerBrowse.isActive != wantBrowse {
            headerEmpty.isActive = false
            headerFavorites.isActive = false
            headerBrowse.isActive = false
            headerEmpty.isActive = wantEmpty
            headerFavorites.isActive = wantFavorites
            headerBrowse.isActive = wantBrowse
        }
    }

    private func update(
        _ items: [SheetItem], showFavorites: Bool, browseQuery: String?, animated: Bool, closesGap: Bool = false
    ) {
        let showBrowse = browseQuery != nil
        let wasFavoritesShown = favoritesShown
        let wasBrowseShown = self.browseQuery != nil
        // The first content after an empty list shows at once, readable on the keystroke's frame:
        // there is no text there to crossfade from.
        let fillsEmpty = shownRows.isEmpty && leavingRows.isEmpty && !wasFavoritesShown && !wasBrowseShown
            && !isFavoritesLeaving && !isBrowseLeaving
        let headerLayoutChanged = showFavorites != wasFavoritesShown || showBrowse != wasBrowseShown
        let previousFirstID = shownRows.first?.identity
        // Where every row and header view is on screen now, mid-animation included, in `content`'s space.
        var before: [ObjectIdentifier: (frame: CGRect, alpha: CGFloat)] = [:]
        for row in shownRows + leavingRows {
            before[ObjectIdentifier(row)] = presented(row)
        }
        let favoritesBefore = presented(favoritesStrip)
        let favoritesWasHidden = favoritesStrip.isHidden
        let browseBefore = presented(browseRow)
        let browseWasHidden = browseRow.isHidden

        // Match suggestions to rows by identity and place: a suggestion that stays in its place
        // keeps its row. One that changes place (including when the header above it changes
        // height) crossfades there: its row fades out where it was (it leaves) while another row
        // with the same suggestion fades in at the new place. Nothing slides while typing, so
        // every place on screen only ever crossfades from one text to the next, and rows never
        // drift past each other.
        let keepsRowPlace = !headerLayoutChanged || !animated
        // But a row closed in an untouched field: the ones under it keep their rows and move up.
        let slides = closesGap && animated && !headerLayoutChanged
        var shownByID: [String: SuggestionRow] = [:]
        for row in shownRows { if let id = row.identity { shownByID[id] = row } }
        var next: [SuggestionRow] = []
        var entering: Set<ObjectIdentifier> = []
        for (index, item) in items.enumerated() {
            let id = SuggestionRow.identity(of: item)
            let row: SuggestionRow
            if keepsRowPlace, let kept = shownByID[id], slides || kept.place == index {
                shownByID[id] = nil
                row = kept
            } else if keepsRowPlace, let back = leavingRows.firstIndex(where: { $0.identity == id && $0.place == index }) {
                // Still fading out at this place: it comes back from where it is.
                row = leavingRows.remove(at: back)
                row.leaveToken += 1
                row.removeFromSuperview()
                row.prepareForList()
            } else {
                row = spareRows.popLast() ?? makeRow()
                row.prepareForList()
                entering.insert(ObjectIdentifier(row))
            }
            row.configure(item, index: index)
            row.place = index
            next.append(row)
        }
        let leaving = shownRows.filter { row in row.identity.map { shownByID[$0] === row } ?? false }
        let nextFirstID = next.first?.identity

        // The stack runs top to bottom, best first.
        for row in leaving { rowsStack.removeArrangedSubview(row); row.removeFromSuperview() }
        for (position, row) in next.enumerated() where
            position >= rowsStack.arrangedSubviews.count || rowsStack.arrangedSubviews[position] !== row {
            rowsStack.insertArrangedSubview(row, at: position)
        }
        shownRows = next
        applyHeaderLayout(showFavorites: showFavorites, showBrowse: showBrowse)
        isApplying = true
        UIView.performWithoutAnimation {
            layoutIfNeeded()
            // Resets to the top only when the first suggestion's identity changes; never animate on
            // keystrokes.
            let topOffset = -rowsScroll.adjustedContentInset.top
            if previousFirstID != nextFirstID {
                setRowsOffset(topOffset)
            } else {
                clampRowsOffset()
            }
        }
        isApplying = false

        // Leaving rows fade out where they stand, in the scroll view's content coordinates so
        // nothing drifts while scrolling.
        for row in leaving {
            let seen = before[ObjectIdentifier(row)] ?? (contentFrame(of: row), row.alpha)
            row.layer.removeAllAnimations()
            row.leaveToken += 1
            row.translatesAutoresizingMaskIntoConstraints = true
            row.transform = .identity
            row.frame = content.convert(seen.frame, to: rowsScroll)
            row.alpha = seen.alpha
            row.isUserInteractionEnabled = false
            row.accessibilityElementsHidden = true
            row.accessibilityIdentifier = nil
            if animated {
                rowsScroll.addSubview(row)
                leavingRows.append(row)
            } else {
                spareRows.append(row)
            }
        }

        // Each staying row starts from where it is on screen; a new one from nothing, in place.
        var moves: [(SuggestionRow, CGFloat)] = []
        for row in next {
            row.isUserInteractionEnabled = true
            row.accessibilityElementsHidden = false
            if entering.contains(ObjectIdentifier(row)) || !animated {
                let fades = animated && !fillsEmpty
                row.layer.removeAllAnimations()
                row.transform = .identity
                row.alpha = fades ? 0 : 1
                if fades { moves.append((row, 1)) }
                continue
            }
            guard let seen = before[ObjectIdentifier(row)] else {
                row.alpha = 1
                continue
            }
            let now = contentFrame(of: row)
            let offset = seen.frame.midY - now.midY
            let moved = abs(offset) > 0.5
            if !moved, abs(seen.alpha - 1) < 0.01, row.layer.animationKeys()?.isEmpty ?? true {
                continue
            }
            // Its place moved on screen though its index did not: it fades in at the new place
            // rather than sliding there.
            row.layer.removeAllAnimations()
            row.transform = slides ? CGAffineTransform(translationX: 0, y: offset) : .identity
            row.alpha = moved && !slides ? 0 : seen.alpha
            moves.append((row, 1))
        }
        // VoiceOver reads best first.
        rowsStack.accessibilityElements = next

        // Favorites strip and Browse for Me fade in and out in place like suggestion rows.
        var headerFades: [(UIView, CGFloat)] = []
        var favoritesCompletionToken: Int?
        var browseCompletionToken: Int?

        if showFavorites != wasFavoritesShown || !animated {
            favoritesShown = showFavorites
            favoritesToken += 1
            let token = favoritesToken
            favoritesStrip.accessibilityElementsHidden = !showFavorites
            favoritesStrip.isUserInteractionEnabled = showFavorites
            if !animated || fillsEmpty {
                isFavoritesLeaving = false
                favoritesStrip.layer.removeAllAnimations()
                favoritesStrip.transform = .identity
                favoritesStrip.alpha = showFavorites ? 1 : 0
                favoritesStrip.isHidden = !showFavorites
            } else if showFavorites {
                isFavoritesLeaving = false
                let now = contentFrame(of: favoritesStrip)
                let moved = abs(favoritesBefore.frame.midY - now.midY) > 0.5
                favoritesStrip.layer.removeAllAnimations()
                favoritesStrip.transform = .identity
                favoritesStrip.isHidden = false
                favoritesStrip.alpha = (favoritesWasHidden || moved) ? 0 : favoritesBefore.alpha
                headerFades.append((favoritesStrip, 1))
                favoritesCompletionToken = token
            } else {
                let now = contentFrame(of: favoritesStrip)
                if favoritesWasHidden || favoritesBefore.alpha <= 0.01 || !favoritesBefore.frame.intersects(content.bounds) {
                    isFavoritesLeaving = false
                    favoritesStrip.layer.removeAllAnimations()
                    favoritesStrip.transform = .identity
                    favoritesStrip.alpha = 0
                    favoritesStrip.isHidden = true
                } else {
                    let shift = favoritesBefore.frame.minY - now.minY
                    isFavoritesLeaving = true
                    favoritesStrip.layer.removeAllAnimations()
                    favoritesStrip.transform = abs(shift) > 0.5 ? CGAffineTransform(translationX: 0, y: shift) : .identity
                    favoritesStrip.isHidden = false
                    favoritesStrip.alpha = favoritesBefore.alpha
                    headerFades.append((favoritesStrip, 0))
                    favoritesCompletionToken = token
                }
            }
        }

        self.browseQuery = browseQuery
        if showBrowse != wasBrowseShown || (showBrowse && headerLayoutChanged) || !animated {
            browseToken += 1
            let token = browseToken
            browseRow.setQuery(browseQuery)
            if !animated || fillsEmpty {
                isBrowseLeaving = false
                browseRow.layer.removeAllAnimations()
                browseRow.transform = .identity
                browseRow.alpha = showBrowse ? 1 : 0
                browseRow.isHidden = !showBrowse
            } else if showBrowse {
                isBrowseLeaving = false
                let now = contentFrame(of: browseRow)
                let moved = abs(browseBefore.frame.midY - now.midY) > 0.5
                browseRow.layer.removeAllAnimations()
                browseRow.transform = .identity
                browseRow.isHidden = false
                browseRow.alpha = (browseWasHidden || moved) ? 0 : browseBefore.alpha
                headerFades.append((browseRow, 1))
                browseCompletionToken = token
            } else {
                let now = contentFrame(of: browseRow)
                if browseWasHidden || browseBefore.alpha <= 0.01 || !browseBefore.frame.intersects(content.bounds) {
                    isBrowseLeaving = false
                    browseRow.layer.removeAllAnimations()
                    browseRow.transform = .identity
                    browseRow.alpha = 0
                    browseRow.isHidden = true
                } else {
                    let shift = browseBefore.frame.minY - now.minY
                    isBrowseLeaving = true
                    browseRow.layer.removeAllAnimations()
                    browseRow.transform = abs(shift) > 0.5 ? CGAffineTransform(translationX: 0, y: shift) : .identity
                    browseRow.isHidden = false
                    browseRow.alpha = browseBefore.alpha
                    headerFades.append((browseRow, 0))
                    browseCompletionToken = token
                }
            }
        } else if browseRow.query != browseQuery {
            browseRow.setQuery(browseQuery)
        }

        guard animated else { return }
        let leavingNow = leaving.filter { leavingRows.contains($0) }.map { ($0, $0.leaveToken) }
        guard !moves.isEmpty || !leavingNow.isEmpty || !headerFades.isEmpty else { return }
        // Linear: where one text replaces another, their opacities add up to one throughout.
        let options: UIView.AnimationOptions = [.curveLinear, .allowUserInteraction, .beginFromCurrentState]
        if slides {
            UIView.animate(withDuration: Motion.stepFadeOut, delay: 0, options: options) {
                for (row, _) in leavingNow { row.alpha = 0 }
            } completion: { [weak self] _ in
                for (row, token) in leavingNow { self?.finishLeaving(row, token: token) }
            }
            UIView.animate(
                springDuration: Motion.contentSpring.duration, bounce: Motion.contentSpring.bounce, initialSpringVelocity: 0,
                delay: Motion.stepFadeOut, options: [.allowUserInteraction, .beginFromCurrentState]
            ) {
                for (row, alpha) in moves {
                    row.transform = .identity
                    row.alpha = alpha
                }
            }
            return
        }
        UIView.animate(withDuration: Motion.suggestionFade, delay: 0, options: options) {
            for (row, alpha) in moves {
                row.transform = .identity
                row.alpha = alpha
            }
            for (row, _) in leavingNow { row.alpha = 0 }
            for (view, alpha) in headerFades { view.alpha = alpha }
        } completion: { [weak self] _ in
            guard let self else { return }
            for (row, token) in leavingNow { self.finishLeaving(row, token: token) }
            if let token = favoritesCompletionToken, self.favoritesToken == token {
                self.isFavoritesLeaving = false
                self.favoritesStrip.transform = .identity
                self.favoritesStrip.isHidden = !self.favoritesShown
            }
            if let token = browseCompletionToken, self.browseToken == token {
                self.isBrowseLeaving = false
                self.browseRow.transform = .identity
                self.browseRow.isHidden = self.browseQuery == nil
            }
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard window != nil, !didWarmRows else { return }
        didWarmRows = true
        // Well after the frame that showed the sheet: never on the launch path.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.warmRows() }
    }

    /// Lays the spare rows out once, out of sight, with a page and a search: the first keystroke
    /// then doesn't pay for their fonts, symbols and constraints in its frame.
    private func warmRows() {
        guard shownRows.isEmpty, leavingRows.isEmpty, pending == nil else { return }
        let samples: [SheetItem] = [
            .recent(url: URL(string: "https://example.com/a")!, title: "Example"), .suggestion(.search("example")),
        ]
        let rows = spareRows
        UIView.performWithoutAnimation {
            for (index, row) in rows.enumerated() {
                row.prepareForList()
                row.alpha = 0
                row.configure(samples[index % samples.count], index: index)
                rowsStack.addArrangedSubview(row)
            }
            layoutIfNeeded()
            for row in rows {
                rowsStack.removeArrangedSubview(row)
                row.removeFromSuperview()
                row.alpha = 1
            }
            layoutIfNeeded()
        }
    }

    /// Keeps a full list's worth of rows ready, made after the frame that used them up rather
    /// than during the next keystroke's frame.
    private func topUpSpareRows() {
        guard spareRows.count < FixedChoices.maxAddressBarSuggestions, !isToppingUp else { return }
        isToppingUp = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.isToppingUp = false
            let signposter = Signposts.signposter
            let signpost = signposter.beginInterval(Signposts.suggestionsApply, "spare rows")
            while self.spareRows.count < FixedChoices.maxAddressBarSuggestions {
                self.spareRows.append(self.makeRow())
            }
            signposter.endInterval(Signposts.suggestionsApply, signpost)
        }
    }

    private func finishLeaving(_ row: SuggestionRow, token: Int) {
        guard row.leaveToken == token, let index = leavingRows.firstIndex(of: row) else { return }
        leavingRows.remove(at: index)
        row.removeFromSuperview()
        spareRows.append(row)
    }

    private func makeRow() -> SuggestionRow {
        let row = SuggestionRow()
        row.addAction(UIAction { [weak self, weak row] _ in
            guard let self, let pick = row?.pick else { return }
            self.onPick(pick)
        }, for: .touchUpInside)
        row.onPaste = { [weak self] url, session in
            guard let self, session == self.session else { return }
            self.onPick(.copiedLink(url))
        }
        row.sessionProvider = { [weak self] in self?.session ?? 0 }
        row.onClose = { [weak self] in self?.onCloseDefaultBrowser() }
        return row
    }

    // MARK: Geometry

    /// A view's frame and opacity as on screen now (mid-animation included), in `content`'s space.
    private func presented(_ view: UIView) -> (frame: CGRect, alpha: CGFloat) {
        guard !view.isHidden, let superview = view.superview else { return (.zero, 0) }
        let layer = view.layer.presentation() ?? view.layer
        return (superview.convert(layer.frame, to: content), CGFloat(layer.opacity))
    }

    /// A view's resting frame (its transform left out), in `content`'s space.
    private func contentFrame(of view: UIView) -> CGRect {
        let size = view.bounds.size
        let center = (view.superview ?? rowsStack).convert(view.center, to: content)
        return CGRect(x: center.x - size.width / 2, y: center.y - size.height / 2, width: size.width, height: size.height)
    }
}

/// A view that says when it has laid out its subviews.
extension UIView {
    /// In a window, with nothing above it hidden or clear: a fade here has something to show.
    fileprivate var isShownOnScreen: Bool {
        guard window != nil else { return false }
        var view: UIView? = self
        while let current = view {
            if current.isHidden || current.alpha == 0 { return false }
            view = current.superview
        }
        return true
    }
}

/// The rows' vertical scroll view: scrolls natively with bounce and system indicators, cancels
/// touches on `SuggestionRow` controls so dragging on any row scrolls smoothly, and lets touches
/// on empty space below the last row pass through.
final class SearchRowsScrollView: UIScrollView {
    override init(frame: CGRect) {
        super.init(frame: frame)
        alwaysBounceVertical = true
        showsHorizontalScrollIndicator = false
        showsVerticalScrollIndicator = true
        contentInsetAdjustmentBehavior = .never
        keyboardDismissMode = .none
        delaysContentTouches = false
        canCancelContentTouches = true
        accessibilityIdentifier = "search.rows"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func touchesShouldCancel(in view: UIView) -> Bool {
        true
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let hit = super.hitTest(point, with: event)
        return hit === self ? nil : hit
    }
}

/// One row: a page (from history or favorites) or a search from the engine while typing, or
/// before typing a copied link, a closed tab or the first-run sentence.
final class SuggestionRow: UIControl {
    private let icon = UIImageView()
    private let title = UILabel()
    private let detail = UILabel()
    /// The ask's other state's words, unseen (`reserveAskHeight`).
    private var unseenWords: UIStackView?
    /// The trailing slot: the system Paste button on the copied link's row (it hands Plain the
    /// link with no paste alert), a close button on the default-browser ask, empty elsewhere. The slot takes the button's own size through
    /// Auto Layout, read again whenever the button's size changes: `UIPasteControl` reports no
    /// size until the system has drawn its label, so a width taken when it was made is 0 and
    /// left the button cut to a sliver of its capsule at the row's end (owner, 2026-12-09).
    private let slot = UIView()
    private var pasteControl: UIPasteControl?
    /// The slot's width while it holds nothing.
    private var slotEmpty: NSLayoutConstraint!
    /// The Paste button's place in the slot, active while it shows.
    private var pasteConstraints: [NSLayoutConstraint] = []
    private var closeButton: UIButton?
    private var closeConstraints: [NSLayoutConstraint] = []
    /// The default-browser ask's close button was tapped.
    var onClose: () -> Void = {}
    private var textTrailing: NSLayoutConstraint!
    /// `room`: nothing, in the close button's width, so words keep their lines when it goes.
    private enum Accessory { case none, paste, close, room }
    private var accessoryKind = Accessory.paste
    /// The row's identifier while a button sits beside it (the row itself then is a container).
    private(set) var mainIdentifier: String?
    /// A link the Paste button handed over.
    var onPaste: (URL, Int) -> Void = { _, _ in }
    /// The open field's session (`SearchSheet.session`), read when Paste begins.
    var sessionProvider: () -> Int = { 0 }
    /// The row's main part for VoiceOver and UI tests while the accessory shows: the row itself
    /// then can't be one element, or Paste would be out of reach.
    private lazy var mainElement = RowElement(row: self)
    var pick: SearchPick?
    /// The suggestion this row shows, as `identity(of:)` names it.
    private(set) var identity: String?
    private var shown: SheetItem?
    private var shownIndex = -1
    /// The row's index in the list (0 is the best, nearest the field); a leaving row keeps the
    /// one it had.
    var place = -1
    /// Bumped whenever the row starts or stops fading out, so a stale fade's end is ignored.
    var leaveToken = 0

    /// What makes two rows the same across updates: a page's address (as `AddressBarSuggestions`
    /// dedupes it) or a search's text, ignoring case; the focused field's own rows by kind.
    static func identity(of item: SheetItem) -> String {
        switch item {
        case .suggestion(.page(let url, _, _, _)): "page " + AddressBarSuggestions.addressKey(url)
        case .suggestion(.search(let query)): "search " + query.lowercased()
        case .copiedLink: "copied"
        case .closed(let batch, _, _, _): "closed " + batch.uuidString
        case .hint: "hint"
        case .openTab(let id, _, _, _): "tab " + id.uuidString
        // Two rows: the words crossfade in place.
        case .defaultBrowser(let done): done ? "default done" : "default"
        }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        layer.cornerRadius = Radius.large
        layer.cornerCurve = .continuous
        Pointer.highlight(self, .rounded(Radius.large))

        icon.tintColor = Palette.textSecondary
        icon.contentMode = .center
        // The symbol stops growing where the column still holds it; past that it was cut at
        // the sheet's edge and ran into the words, which keep growing.
        icon.maximumContentSizeCategory = .extraExtraExtraLarge
        icon.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .body)
        title.font = .preferredFont(forTextStyle: .body)
        title.adjustsFontForContentSizeCategory = true
        title.textColor = Palette.textPrimary
        detail.font = .preferredFont(forTextStyle: .footnote)
        detail.adjustsFontForContentSizeCategory = true
        detail.textColor = Palette.textSecondary
        detail.lineBreakMode = .byTruncatingMiddle

        let text = UIStackView(arrangedSubviews: [title, detail])
        text.axis = .vertical
        text.spacing = Spacing.xxs
        text.isUserInteractionEnabled = false
        for view in [icon, text] as [UIView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            view.isUserInteractionEnabled = false
            addSubview(view)
        }
        slot.translatesAutoresizingMaskIntoConstraints = false
        // Not clipped: the system refuses a Paste button that is cut or covered, and a cut one
        // reads as a broken shape.
        addSubview(slot)
        slotEmpty = slot.widthAnchor.constraint(equalToConstant: 0)
        textTrailing = text.trailingAnchor.constraint(equalTo: slot.leadingAnchor)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(greaterThanOrEqualToConstant: Metrics.rowHeight),
            {
                // Rows keep their natural height (taller only for larger text).
                let natural = heightAnchor.constraint(equalToConstant: Metrics.rowHeight)
                natural.priority = .defaultLow + 1
                return natural
            }(),
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Spacing.m),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 24),
            text.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: Spacing.m),
            textTrailing,
            // Two lines at the default text size fit the 52 pt row (Arc Search's pitch), so four
            // rows show over the keyboard on the Duo's outer screen; larger text grows the row.
            text.topAnchor.constraint(greaterThanOrEqualTo: topAnchor, constant: SearchSheet.rowTextInset),
            text.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor, constant: -SearchSheet.rowTextInset),
            text.centerYAnchor.constraint(equalTo: centerYAnchor),
            slot.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Spacing.xs),
            slot.topAnchor.constraint(equalTo: topAnchor),
            slot.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        pasteConfiguration = UIPasteConfiguration(acceptableTypeIdentifiers: [UTType.url.identifier, UTType.plainText.identifier])
        setAccessory(.none)
        isAccessibilityElement = true
        accessibilityTraits = .button
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isHighlighted: Bool {
        didSet { backgroundColor = isHighlighted ? Palette.pressed : nil }
    }

    /// Resets a row taken from the spares or called back from fading out, before it joins the list.
    func prepareForList() {
        translatesAutoresizingMaskIntoConstraints = false
        transform = .identity
        alpha = 1
        isUserInteractionEnabled = true
        accessibilityElementsHidden = false
        isHighlighted = false
    }

    func configure(_ item: SheetItem, index: Int) {
        // A row that keeps its item and place is left alone: nothing to redraw.
        guard item != shown || index != shownIndex || accessibilityIdentifier == nil else { return }
        shown = item
        shownIndex = index
        identity = Self.identity(of: item)
        var kind = Accessory.none
        var tint = Palette.textSecondary
        isEnabled = true
        switch item {
        case .suggestion(.page(let url, let pageTitle, let isFavorite, let isSaved)):
            setPage(url: url, title: pageTitle)
            setSymbol(isFavorite ? "star" : isSaved ? "eyeglasses" : "clock")
            pick = .page(url)
            accessibilityIdentifier = "suggestion.page.\(index)"
        case .suggestion(.search(let query)):
            setLines(query, nil)
            setSymbol("magnifyingglass")
            pick = .search(query)
            accessibilityIdentifier = "suggestion.search.\(index)"
        case .copiedLink(let url):
            setLines(String(localized: "Open Copied Link"), url.map(Self.displayAddress))
            setSymbol("doc.on.clipboard")
            tint = Palette.accentOnPaper
            pick = .copiedLink(url)
            accessibilityIdentifier = "focus.copiedLink"
            // Another app's link: the system Paste button opens it with no alert. A tap on the
            // row reads it too, after the system asks. Isolated runs copy to a private
            // pasteboard, which the Paste button can't read.
            if url == nil, !TestIsolation.isActive || CopiedLinkWatcher.fixtureForeignLink { kind = .paste }
        case .closed(let batch, let url, let closedTitle, let count):
            let name = closedTitle.flatMap { $0.isEmpty ? nil : $0 } ?? url.map(Self.displayAddress) ?? String(localized: "Closed Tab")
            var secondLine = url.map(Self.displayAddress)
            if count > 1 { secondLine = String(localized: "and \(count - 1) more tabs") }
            setLines(name, secondLine)
            setSymbol("arrow.uturn.backward")
            pick = .reopen(batch)
            accessibilityIdentifier = "focus.closed.\(index)"
            accessibilityHint = String(localized: "Reopens the closed tab")
        case .openTab(let id, let url, let tabTitle, let isInOtherWindow):
            let address = Self.displayAddress(url)
            let name = tabTitle.flatMap { $0.isEmpty ? nil : $0 } ?? address
            // What a tap does, then where: the row reads as a tab, not a page to load again.
            let action = isInOtherWindow ? String(localized: "Switch to Window") : String(localized: "Switch to Tab")
            setLines(name, "\(action) · \(address)")
            setSymbol("square.on.square")
            tint = Palette.accentOnPaper
            pick = .openTab(id)
            accessibilityIdentifier = "suggestion.tab.\(index)"
            accessibilityHint = isInOtherWindow
                ? String(localized: "Shows this tab in its window") : String(localized: "Shows this open tab")
        case .hint(let sentence):
            setLines(sentence, nil)
            setSymbol("binoculars")
            pick = nil
            isEnabled = false
            accessibilityIdentifier = "focus.hint"
        case .defaultBrowser(let done):
            let lines = Self.askLines(done: done)
            setLines(lines.title, showsAskDetail ? lines.detail : nil)
            setSymbol((done ? Glyph.checked : Glyph.open).rawValue)
            tint = Palette.accentOnPaper
            pick = done ? nil : .defaultBrowser
            isEnabled = !done
            accessibilityIdentifier = done ? "focus.defaultBrowser.done" : "focus.defaultBrowser"
            kind = done ? .room : .close
        }
        reserveAskHeight(for: item)
        // The ask's sentence is read whole; an address keeps its ends.
        detail.numberOfLines = item.isDefaultAsk ? 0 : 1
        detail.lineBreakMode = item.isDefaultAsk ? .byWordWrapping : .byTruncatingMiddle
        if case .hint = item {
            title.numberOfLines = 0
            title.textColor = Palette.textSecondary
            title.font = .preferredFont(forTextStyle: .subheadline)
        } else {
            title.numberOfLines = item.isDefaultAsk ? 0 : 1
            title.textColor = Palette.textPrimary
            title.font = .preferredFont(forTextStyle: .body)
        }
        switch item {
        case .closed, .openTab: break
        default: accessibilityHint = nil
        }
        icon.tintColor = tint
        accessibilityLabel = title.text
        accessibilityValue = detail.text
        if case .defaultBrowser(let done) = item { accessibilityValue = Self.askLines(done: done).detail }
        accessibilityTraits = item.isHint || !isEnabled ? .staticText : .button
        setAccessory(kind)
        // With a button beside it, the row's main part carries its identifier (UI tests, VoiceOver).
        mainIdentifier = accessibilityIdentifier
        if kind == .paste || kind == .close { accessibilityIdentifier = (mainIdentifier ?? "") + ".row" }
    }

    /// A page: its title over its address, or the address alone.
    private func setPage(url: URL, title pageTitle: String?) {
        let address = Self.displayAddress(url)
        let name = pageTitle.flatMap { $0.isEmpty ? nil : $0 }
        setLines(name ?? address, name == nil ? nil : address)
    }

    private static func askLines(done: Bool) -> (title: String, detail: String) {
        done ? (DefaultBrowserPrompts.doneTitle, String(localized: "Links from every app open here, with blocking on."))
            : (DefaultBrowserPrompts.cardButtonTitle, DefaultBrowserPrompts.cardMessage)
    }

    /// At the accessibility text sizes the ask is its name alone: with the sentence it would fill
    /// the sheet and put its close button under the keyboard. VoiceOver still reads both.
    private var showsAskDetail: Bool { !traitCollection.preferredContentSizeCategory.isAccessibilityCategory }

    /// The ask's row is as tall as the taller of its two states at every width and text size, so
    /// nothing under it moves on the way back from Settings: the other state's words lie unseen
    /// under the ones shown.
    private func reserveAskHeight(for item: SheetItem) {
        guard case .defaultBrowser(let done) = item else {
            unseenWords?.removeFromSuperview()
            unseenWords = nil
            return
        }
        let lines = Self.askLines(done: !done)
        if let labels = unseenWords?.arrangedSubviews as? [UILabel] {
            setText(labels[0], lines.title)
            setText(labels[1], lines.detail)
            labels[1].isHidden = !showsAskDetail
            return
        }
        guard let shown = title.superview else { return }
        let words = UIStackView(arrangedSubviews: [(lines.title, UIFont.TextStyle.body), (lines.detail, .footnote)].map { text, style in
            let label = UILabel()
            label.text = text
            label.font = .preferredFont(forTextStyle: style)
            label.adjustsFontForContentSizeCategory = true
            label.numberOfLines = 0
            label.isAccessibilityElement = false
            return label
        })
        words.arrangedSubviews[1].isHidden = !showsAskDetail
        words.axis = .vertical
        words.spacing = Spacing.xxs
        words.alpha = 0
        words.isUserInteractionEnabled = false
        words.translatesAutoresizingMaskIntoConstraints = false
        insertSubview(words, at: 0)
        NSLayoutConstraint.activate([
            words.leadingAnchor.constraint(equalTo: shown.leadingAnchor),
            words.trailingAnchor.constraint(equalTo: shown.trailingAnchor),
            words.centerYAnchor.constraint(equalTo: centerYAnchor),
            words.topAnchor.constraint(greaterThanOrEqualTo: topAnchor, constant: SearchSheet.rowTextInset),
        ])
        unseenWords = words
    }

    private func setLines(_ text: String, _ second: String?) {
        setText(title, text)
        setText(detail, second)
        if detail.isHidden != (second == nil) { detail.isHidden = second == nil }
    }

    private func setAccessory(_ kind: Accessory) {
        guard kind != accessoryKind else { return }
        accessoryKind = kind
        if kind == .paste, pasteControl == nil {
            let configuration = UIPasteControl.Configuration()
            configuration.displayMode = .labelOnly
            configuration.cornerStyle = .capsule
            configuration.baseForegroundColor = .white
            configuration.baseBackgroundColor = Palette.accent
            let control = UIPasteControl(configuration: configuration)
            control.target = self
            control.translatesAutoresizingMaskIntoConstraints = false
            // The button keeps its whole size; the title truncates beside it.
            control.setContentCompressionResistancePriority(.required, for: .horizontal)
            control.setContentHuggingPriority(.required - 1, for: .horizontal)
            // An isolated run (the captures' fixture) draws it but never lets it read the
            // general pasteboard.
            control.isUserInteractionEnabled = !TestIsolation.isActive
            // At the accessibility sizes the button stops growing (130 pt wide at AX3 left the
            // title "Open Co…"); the title keeps the room, and a tap on it opens the link too.
            control.maximumContentSizeCategory = .extraExtraExtraLarge
            slot.addSubview(control)
            // The slot wraps the button, so the button's size, whenever the system reports it,
            // is the slot's; the row grows if the button is taller than it.
            pasteConstraints = [
                control.leadingAnchor.constraint(equalTo: slot.leadingAnchor, constant: Spacing.xs),
                control.trailingAnchor.constraint(equalTo: slot.trailingAnchor, constant: -Spacing.xs),
                control.centerYAnchor.constraint(equalTo: slot.centerYAnchor),
                control.topAnchor.constraint(greaterThanOrEqualTo: slot.topAnchor, constant: Spacing.xs),
            ]
            pasteControl = control
        }
        if kind == .close, closeButton == nil {
            // As the start screen's card closes: the same mark, 44 pt to tap.
            var plain = UIButton.Configuration.plain()
            plain.image = UIImage(systemName: Glyph.close.rawValue, withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .bold))
            plain.baseForegroundColor = Palette.textSecondary
            let button = UIButton(configuration: plain, primaryAction: UIAction { [weak self] _ in self?.onClose() })
            button.accessibilityLabel = String(localized: "Close")
            button.accessibilityIdentifier = "focus.defaultBrowser.close"
            button.translatesAutoresizingMaskIntoConstraints = false
            slot.addSubview(button)
            closeConstraints = [
                button.leadingAnchor.constraint(equalTo: slot.leadingAnchor),
                button.trailingAnchor.constraint(equalTo: slot.trailingAnchor),
                button.topAnchor.constraint(equalTo: slot.topAnchor),
                button.bottomAnchor.constraint(equalTo: slot.bottomAnchor),
                button.widthAnchor.constraint(equalToConstant: Metrics.tapTarget),
            ]
            closeButton = button
        }
        pasteControl?.isHidden = kind != .paste
        closeButton?.isHidden = kind != .close
        slotEmpty.isActive = false
        NSLayoutConstraint.deactivate(pasteConstraints + closeConstraints)
        switch kind {
        case .paste: NSLayoutConstraint.activate(pasteConstraints)
        case .close: NSLayoutConstraint.activate(closeConstraints)
        case .none, .room:
            slotEmpty.constant = kind == .room ? Metrics.tapTarget : 0
            slotEmpty.isActive = true
        }
        textTrailing.constant = kind == .none ? -Spacing.m + Spacing.xs : -Spacing.xs
        // With a button beside it, the row's main part and the button are two elements.
        let button: UIView? = kind == .paste ? pasteControl : kind == .close ? closeButton : nil
        isAccessibilityElement = button == nil
        accessibilityElements = button.map { [mainElement, $0] }
    }

    /// The Paste button's link: a URL, or text that is one web address.
    override func paste(itemProviders: [NSItemProvider]) {
        // An isolated run never takes what is on the general pasteboard.
        guard !TestIsolation.isActive else { return }
        // The field this Paste was for: a result that comes back after it closed is dropped.
        let session = sessionProvider()
        let deliver: @Sendable (URL?) -> Void = { [weak self] url in
            guard let url, let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return }
            Task { @MainActor in self?.onPaste(url, session) }
        }
        if let provider = itemProviders.first(where: { $0.canLoadObject(ofClass: URL.self) }) {
            _ = provider.loadObject(ofClass: URL.self) { url, _ in deliver(url) }
        } else if let provider = itemProviders.first(where: { $0.canLoadObject(ofClass: String.self) }) {
            _ = provider.loadObject(ofClass: String.self) { text, _ in
                // Text that is one web address ("www.example.com"), as the address bar reads it.
                guard let text, case .url(let url)? = AddressBarInput(text) else { return deliver(nil) }
                deliver(url)
            }
        }
    }

    private func setText(_ label: UILabel, _ text: String?) {
        if label.text != text { label.text = text }
    }

    private var symbol: String?
    private func setSymbol(_ name: String) {
        guard name != symbol else { return }
        symbol = name
        icon.image = UIImage(systemName: name)
    }

    /// An address as people read it: host without `www.`, then the path, no scheme.
    static func displayAddress(_ url: URL) -> String {
        guard var host = url.host() else { return url.absoluteString }
        if host.hasPrefix("www.") { host.removeFirst(4) }
        if let port = url.port { host += ":\(port)" }
        let path = url.path()
        return path.isEmpty || path == "/" ? host : host + path
    }

    /// The Paste button while it shows, and the text column, for the geometry tests.
    var shownPasteControl: UIView? { pasteControl.flatMap { $0.isHidden ? nil : $0 } }
    var pasteSlot: UIView { slot }
    var textColumn: UIView? { title.superview }

    /// The row's main part as one VoiceOver element while Paste sits beside it.
    private final class RowElement: UIAccessibilityElement {
        weak var row: SuggestionRow?

        init(row: SuggestionRow) {
            self.row = row
            super.init(accessibilityContainer: row)
            accessibilityTraits = .button
        }

        override var accessibilityLabel: String? {
            get { row?.title.text }
            set {}
        }

        override var accessibilityValue: String? {
            get { row?.detail.text }
            set {}
        }

        override var accessibilityHint: String? {
            get { row?.accessibilityHint }
            set {}
        }

        override var accessibilityIdentifier: String? {
            get { row?.mainIdentifier }
            set {}
        }

        override var accessibilityFrameInContainerSpace: CGRect {
            get {
                guard let row else { return .zero }
                return CGRect(x: 0, y: 0, width: row.slot.frame.minX, height: row.bounds.height)
            }
            set {}
        }

        override func accessibilityActivate() -> Bool {
            row?.sendActions(for: .touchUpInside)
            return true
        }
    }
}

private extension SheetItem {
    var isHint: Bool { if case .hint = self { true } else { false } }
    var isDefaultAsk: Bool { if case .defaultBrowser = self { true } else { false } }
}


/// Favorites under the field: a row of tiles that scrolls sideways when there are many. A long
/// press anywhere on it offers "Edit Favorites".
final class FavoritesStrip: UIView, UIContextMenuInteractionDelegate, UIScrollViewDelegate {
    static let height: CGFloat = 88
    var onPick: (URL) -> Void = { _ in }
    var onEdit: () -> Void = {}
    private let scroll = UIScrollView()
    var panGestureRecognizer: UIPanGestureRecognizer { scroll.panGestureRecognizer }
    private let stack = UIStackView()
    /// Fades the edge where more favorites wait, so a cut tile reads as "scrolls".
    private let edgeFade = CAGradientLayer()
    private static let fadeWidth = CGFloat(FixedChoices.favoritesEdgeFade)

    override init(frame: CGRect) {
        super.init(frame: frame)
        clipsToBounds = true
        scroll.showsHorizontalScrollIndicator = false
        scroll.alwaysBounceHorizontal = true
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.delegate = self
        addSubview(scroll)
        edgeFade.startPoint = CGPoint(x: 0, y: 0.5)
        edgeFade.endPoint = CGPoint(x: 1, y: 0.5)
        stack.axis = .horizontal
        stack.spacing = Spacing.s
        stack.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(stack)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: topAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: Spacing.s),
            stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor),
            stack.heightAnchor.constraint(equalTo: scroll.frameLayoutGuide.heightAnchor, constant: -Spacing.s),
        ])
        accessibilityIdentifier = "favorites"
        addInteraction(UIContextMenuInteraction(delegate: self))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction, configurationForMenuAtLocation location: CGPoint
    ) -> UIContextMenuConfiguration? {
        UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
            Signposts.signposter.emitEvent(Signposts.favoritesMenu)
            let edit = UIAction(title: String(localized: "Edit Favorites"), image: UIImage(systemName: "pencil")) { _ in
                self?.onEdit()
            }
            edit.accessibilityIdentifier = "menu.editFavorites"
            return UIMenu(children: [edit])
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        // The content size comes from the stack's layout inside the scroll view.
        scroll.layoutIfNeeded()
        updateEdgeFade()
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        updateEdgeFade()
    }

    /// Each edge fades only while there is more beyond it. Scrolling changes only the mask's
    /// colors; nothing lays out.
    private func updateEdgeFade() {
        let width = bounds.width
        let overflow = scroll.contentSize.width - width
        guard width > 0, overflow > 1 else {
            if layer.mask != nil { layer.mask = nil }
            return
        }
        let offset = scroll.contentOffset.x
        let leading = min(1, max(0, offset / Self.fadeWidth))
        let trailing = min(1, max(0, (overflow - offset) / Self.fadeWidth))
        let fade = Double(Self.fadeWidth / width)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if edgeFade.frame != bounds { edgeFade.frame = bounds }
        let opaque = UIColor.black.cgColor
        edgeFade.colors = [
            UIColor.black.withAlphaComponent(1 - leading).cgColor, opaque, opaque,
            UIColor.black.withAlphaComponent(1 - trailing).cgColor,
        ]
        edgeFade.locations = [0, NSNumber(value: fade), NSNumber(value: 1 - fade), 1]
        if layer.mask !== edgeFade { layer.mask = edgeFade }
        CATransaction.commit()
    }

    var icons: FavoriteIcons?

    func show(_ favorites: [FavoritePage]) {
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for (index, favorite) in favorites.enumerated() {
            let tile = FavoriteTile(favorite)
            if let icons { tile.showIcon(from: icons) }
            tile.accessibilityIdentifier = "favorite.\(index)"
            tile.addAction(UIAction { [weak self] _ in self?.onPick(favorite.url) }, for: .touchUpInside)
            stack.addArrangedSubview(tile)
        }
        setNeedsLayout()
    }
}

/// Where a favorite's site icon comes from: decoded in memory now, or read off the main thread.
struct FavoriteIcons {
    var cached: (URL, _ pixelSize: Int) -> SiteIcon?
    var load: (URL, _ pixelSize: Int) async -> SiteIcon?
}

/// A favorite: its site's icon on a disc (its first letter until the site has one) and its name.
final class FavoriteTile: UIControl {
    private let disc = UIView()
    private let icon = UIImageView()
    private let letter = UILabel()
    private let url: URL
    private var style: SiteIconStyle?
    /// The icon's side on the 52 pt disc.
    private static let iconSide: CGFloat = 28

    init(_ favorite: FavoritePage) {
        url = favorite.url
        super.init(frame: .zero)
        let name = FavoriteTile.name(for: favorite)
        disc.backgroundColor = Palette.surface
        disc.layer.cornerRadius = Metrics.favoriteTile / 2
        disc.layer.cornerCurve = .continuous
        icon.contentMode = .scaleAspectFit
        icon.clipsToBounds = true
        icon.layer.cornerRadius = Radius.small
        icon.layer.cornerCurve = .continuous
        icon.alpha = 0
        icon.translatesAutoresizingMaskIntoConstraints = false
        disc.addSubview(icon)
        Pointer.lift(disc, .circle)
        letter.text = name.first.map { String($0).uppercased() }
        letter.font = .systemFont(ofSize: 22, weight: .semibold)
        letter.textColor = Palette.accent
        letter.translatesAutoresizingMaskIntoConstraints = false
        disc.addSubview(letter)
        let caption = UILabel()
        caption.text = name
        caption.font = .preferredFont(forTextStyle: .caption1)
        caption.adjustsFontForContentSizeCategory = true
        // The strip keeps its height: at accessibility sizes the caption stops growing where it
        // still fits under the disc (it was cut in half there).
        caption.maximumContentSizeCategory = .extraExtraExtraLarge
        caption.textColor = Palette.textPrimary
        caption.textAlignment = .center
        caption.lineBreakMode = .byTruncatingTail
        for view in [disc, caption] {
            view.translatesAutoresizingMaskIntoConstraints = false
            view.isUserInteractionEnabled = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 68),
            disc.topAnchor.constraint(equalTo: topAnchor),
            disc.centerXAnchor.constraint(equalTo: centerXAnchor),
            disc.widthAnchor.constraint(equalToConstant: Metrics.favoriteTile),
            disc.heightAnchor.constraint(equalToConstant: Metrics.favoriteTile),
            letter.centerXAnchor.constraint(equalTo: disc.centerXAnchor),
            letter.centerYAnchor.constraint(equalTo: disc.centerYAnchor),
            icon.centerXAnchor.constraint(equalTo: disc.centerXAnchor),
            icon.centerYAnchor.constraint(equalTo: disc.centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: Self.iconSide),
            icon.heightAnchor.constraint(equalToConstant: Self.iconSide),
            caption.topAnchor.constraint(equalTo: disc.bottomAnchor, constant: Spacing.xs),
            caption.leadingAnchor.constraint(equalTo: leadingAnchor),
            caption.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
        isAccessibilityElement = true
        accessibilityTraits = .button
        accessibilityLabel = name
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isHighlighted: Bool {
        didSet { disc.backgroundColor = isHighlighted ? Palette.pressed : restingDisc }
    }

    /// The disc under the icon: a one-tone mark keeps a disc that contrasts with it.
    private var restingDisc: UIColor {
        switch style {
        case .darkGlyph: Palette.iconTileForDarkMark
        case .lightGlyph: Palette.iconTileForLightMark
        default: Palette.surface
        }
    }

    /// Shows the site's icon when it has one: at once if it is in memory, else faded in over the
    /// letter once it is read (off the main thread).
    func showIcon(from icons: FavoriteIcons) {
        let pixelSize = Int((Self.iconSide * max(1, traitCollection.displayScale)).rounded())
        if let cached = icons.cached(url, pixelSize) {
            set(cached, animated: false)
            return
        }
        let url = self.url
        Task { [weak self] in
            guard let found = await icons.load(url, pixelSize), let self else { return }
            self.set(found, animated: self.isShownOnScreen)
        }
    }

    private func set(_ siteIcon: SiteIcon, animated: Bool) {
        style = siteIcon.style
        icon.image = siteIcon.image
        let changes = {
            self.icon.alpha = 1
            self.letter.alpha = 0
            if !self.isHighlighted { self.disc.backgroundColor = self.restingDisc }
        }
        if animated {
            UIView.animate(
                withDuration: Motion.crossfadeDuration, delay: 0, options: [.allowUserInteraction, .beginFromCurrentState],
                animations: changes
            )
        } else {
            UIView.performWithoutAnimation(changes)
        }
    }

    static func name(for favorite: FavoritePage) -> String {
        if let title = favorite.title, !title.isEmpty { return title }
        guard var host = favorite.url.host() else { return favorite.url.absoluteString }
        if host.hasPrefix("www.") { host.removeFirst(4) }
        return host
    }
}
#endif
