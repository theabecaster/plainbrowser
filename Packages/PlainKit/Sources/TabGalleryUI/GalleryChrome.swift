#if canImport(UIKit)
import BrowserCore
import DesignSystem
import PerfSignposts
import UIKit

/// The gallery's floating bar, in three pieces of glass: the gallery menu at the leading end, the
/// Private | Tabs switch on the bar's middle, New Tab and Done at the trailing end. Every control
/// has one place in every state (docs/decisions.md, "The switcher's bar stands still"): one the
/// state rules leave out goes with its glass, and nothing else moves. Text is capped at the pill's
/// size; a long press shows the Large Content Viewer.
final class GalleryBottomBar: UIView {
    let menuButton = MenuReportingButton(type: .system)
    let modeSwitch = GalleryModeSwitch()
    let newTabButton = UIButton(type: .system)
    let doneButton = UIButton(type: .system)
    /// Whether the Private | Tabs switch shows (the data source supports private tabs).
    var showsPrivateButton = false {
        didSet {
            modeSwitch.isHidden = !showsPrivateButton
            middle.isHidden = !showsPrivateButton
            setNeedsLayout()
        }
    }

    /// One piece of the bar: its glass, and the paper ground under it, as the shell's bar has: over
    /// the dense grid (the Duo's inner landscape) the cards' titles and close buttons showed
    /// through the clear glass.
    private struct Piece {
        let glass = Glass.makeView(shape: .capsule, tint: Palette.glassTintOnPaper)
        let scrim = ChromeScrim(
            feather: FixedChoices.chromeGlowFeather, inset: FixedChoices.chromeGlowInset, opacity: FixedChoices.chromeGlowOpacity
        )

        var isHidden: Bool {
            get { glass.isHidden }
            nonmutating set {
                glass.isHidden = newValue
                scrim.isHidden = newValue
            }
        }

        /// What stands round the glass comes and goes with it: the ground under it, and private's edge.
        func setSurround(alpha: CGFloat) {
            scrim.alpha = alpha
            Glass.setPrivateEdge(alpha: alpha, on: glass)
        }

        func place(_ frame: CGRect) {
            glass.frame = frame
            scrim.frame = frame
            scrim.shapes = [CGRect(origin: .zero, size: frame.size)]
        }
    }

    private let leading = Piece()
    private let middle = Piece()
    private let trailing = Piece()
    /// The trailing glass's place, for the tests.
    var trailingFrame: CGRect { trailing.glass.frame }
    /// The three pieces' glass is drawn as one surface; they stand too far apart to merge.
    private let container = Glass.makeContainer(spacing: 0)
    /// Holds all the bar draws.
    private let stage = UIView()
    /// Not drawn yet: an opening switcher's page moves first (`TabGalleryTransition`). Bringing the
    /// glass on screen costs the main thread some milliseconds, and in the frame that starts the
    /// zoom the page waited for a bar that is still clear then.
    var isHeld: Bool {
        get { stage.isHidden }
        set { if stage.isHidden != newValue { stage.isHidden = newValue } }
    }
    /// Which of the optional controls show (the private toggle follows `showsPrivateButton`).
    private(set) var showsMenu = true
    private(set) var showsNewTab = true
    private(set) var showsDone = true
    /// What the trailing glass is as wide as: what it holds, or held last while it fades out.
    private var trailingHolds = (newTab: true, done: true)

    private static let height: CGFloat = 52
    private static let padding: CGFloat = 4
    /// The leading piece: one target.
    private static let leadingWidth = Metrics.tapTarget + padding * 2
    /// The trailing piece with both of its targets.
    private static let trailingWidth = Metrics.tapTarget * 2 + padding * 2

    override init(frame: CGRect) {
        super.init(frame: frame)
        for piece in [leading, middle, trailing] {
            stage.addSubview(piece.scrim)
            container.contentView.addSubview(piece.glass)
        }
        stage.addSubview(container)
        addSubview(stage)
        // The pill's cap (AddressPill): past it the bar would outgrow its room.
        maximumContentSizeCategory = .extraExtraExtraLarge
        addInteraction(UILargeContentViewerInteraction())

        menuButton.setImage(UIImage(systemName: "ellipsis"), for: .normal)
        menuButton.accessibilityLabel = String(localized: "More")
        menuButton.accessibilityIdentifier = "galleryMenu"

        newTabButton.setImage(UIImage(systemName: "plus"), for: .normal)
        newTabButton.accessibilityLabel = String(localized: "New Tab")
        newTabButton.accessibilityIdentifier = "galleryNewTab"

        // The system's own Done: a check mark, still "Done" to VoiceOver and on a long press.
        doneButton.setImage(UIImage(systemName: "checkmark"), for: .normal)
        doneButton.accessibilityLabel = String(localized: "Done")
        doneButton.accessibilityIdentifier = "galleryDone"

        // The glyphs are the label color (white on the always-dark gallery), so they read as
        // active on the dark glass; Done keeps the accent as the bar's one main action.
        for button in [menuButton, newTabButton] { button.tintColor = Palette.textPrimary }
        doneButton.tintColor = Palette.accentOnGlass
        for button in [menuButton, newTabButton, doneButton] {
            Pointer.highlight(button)
            button.showsLargeContentViewer = true
            button.largeContentTitle = button.accessibilityLabel
        }
        leading.glass.contentView.addSubview(menuButton)
        middle.glass.contentView.addSubview(modeSwitch)
        trailing.glass.contentView.addSubview(newTabButton)
        trailing.glass.contentView.addSubview(doneButton)
        modeSwitch.isHidden = true
        middle.isHidden = true
        applyGlyphSize()
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (bar: GalleryBottomBar, _) in bar.applyGlyphSize() }
    }

    private var glyphSize: CGFloat = 0

    /// The glyphs grow with the text as far as the page's bar's do (`ButtonBar`): past it "+" and
    /// the check mark meet; a long press shows them large. A size, not a text style: the style's
    /// symbols grew past the bar's cap.
    private func applyGlyphSize() {
        let scaled = UIFontMetrics(forTextStyle: .body).scaledValue(for: 17, compatibleWith: traitCollection)
        let size = min(max(scaled.rounded(), 17), 21)
        guard size != glyphSize else { return }
        glyphSize = size
        let weights: [(UIButton, UIImage.SymbolWeight)] = [(menuButton, .regular), (newTabButton, .semibold), (doneButton, .semibold)]
        for (button, weight) in weights {
            button.setPreferredSymbolConfiguration(UIImage.SymbolConfiguration(pointSize: size, weight: weight, scale: .large), forImageIn: .normal)
        }
    }

    /// Puts the optional controls in or out of the bar. Returns whether anything changed; the
    /// caller then shows it (animated or not, `animateRowChange`).
    @discardableResult
    func setShown(menu: Bool, newTab: Bool, done: Bool) -> Bool {
        guard menu != showsMenu || newTab != showsNewTab || done != showsDone else { return false }
        showsMenu = menu
        showsNewTab = newTab
        showsDone = done
        if newTab || done { trailingHolds = (newTab, done) }
        return true
    }

    /// After `setShown`: a control leaving fades where it stands, its glass with it; then one
    /// arriving fades in at its place, as the trailing glass takes the width of what it holds
    /// (`layout` lays the bar out in its parent). Without `animated`, or when `canAnimate` says a
    /// finger is on the gallery by then, everything lands at once. A newer change takes over from
    /// wherever the last one was.
    func animateRowChange(animated: Bool, canAnimate: @escaping () -> Bool, layout: @escaping () -> Void) {
        rowGeneration += 1
        let generation = rowGeneration
        let buttons: [(UIButton, Bool)] = [(menuButton, showsMenu), (newTabButton, showsNewTab), (doneButton, showsDone)]
        let pieces: [(Piece, Bool)] = [(leading, showsMenu), (trailing, showsNewTab || showsDone)]
        let land = { [weak self] in
            guard let self else { return }
            for (button, shown) in buttons {
                button.layer.removeAllAnimations()
                button.isHidden = !shown
                button.alpha = 1
            }
            for (piece, shown) in pieces {
                piece.isHidden = !shown
                piece.glass.effect = glassEffect
                piece.setSurround(alpha: 1)
            }
            setNeedsLayout()
            layout()
        }
        guard animated, window != nil, !Motion.prefersCrossfade else { return land() }
        let leaving = buttons.filter { !$0.1 && !$0.0.isHidden }.map(\.0)
        // Arriving: hidden ones, and any caught fading out by the change before this one.
        let arriving = buttons.filter { $0.1 && ($0.0.isHidden || $0.0.alpha < 1) }.map(\.0)
        let leavingPieces = pieces.filter { !$0.1 && !$0.0.isHidden }.map(\.0)
        let arrivingPieces = pieces.filter { $0.1 && ($0.0.isHidden || $0.0.glass.effect == nil) }.map(\.0)
        for button in arriving where button.isHidden {
            button.alpha = 0
            button.isHidden = false
        }
        // At its place before it shows: it never slides in.
        if trailing.isHidden { UIView.performWithoutAnimation { placePieces() } }
        for piece in arrivingPieces where piece.isHidden {
            piece.glass.effect = nil
            piece.setSurround(alpha: 0)
            piece.isHidden = false
        }
        Motion.animate(Motion.quick, changes: {
            for button in leaving { button.alpha = 0 }
            for piece in leavingPieces {
                piece.glass.effect = nil
                piece.setSurround(alpha: 0)
            }
        }, completion: Motion.ensured(Motion.quickSpring) { [weak self] in
            guard let self, generation == rowGeneration else { return }
            for button in leaving {
                button.isHidden = true
                button.alpha = 1
            }
            for piece in leavingPieces { piece.isHidden = true }
        })
        // Starts as the fade is mostly done, so the glass never closes on a glyph still showing.
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.glideDelay) { [weak self] in
            guard let self, generation == rowGeneration else { return }
            guard canAnimate() else { return land() }
            Motion.animate(Motion.barGlide) {
                self.setNeedsLayout()
                layout()
            }
            Motion.animate(Motion.quick) {
                for button in arriving { button.alpha = 1 }
                for piece in arrivingPieces {
                    piece.glass.effect = self.glassEffect
                    piece.setSurround(alpha: 1)
                }
            }
        }
    }

    private var rowGeneration = 0

    /// Only the controls that show. A control left out is hidden, yet stayed in the accessibility
    /// tree inside the glass (a Done that VoiceOver and UI tests could still reach in a list
    /// without the tab on screen, 2026-11-28), so the bar names its elements itself.
    override var accessibilityElements: [Any]? {
        get { [menuButton, modeSwitch, newTabButton, doneButton].filter { !$0.isHidden } }
        set {}
    }

    private static let glideDelay: TimeInterval = 0.1

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// Over the private list the bar is the private chrome's Coal, as the address bar is (design
    /// review: the blue-grey glass read as borrowed from the regular list).
    private var glassEffect: UIGlassEffect {
        let effect = UIGlassEffect(style: .regular)
        effect.tintColor = modeSwitch.isPrivate ? Palette.privateGlassTintOnPaper : Palette.glassTintOnPaper
        return effect
    }

    /// The switch's side and counts. Returns whether its width may have changed.
    @discardableResult
    func setMode(isPrivate: Bool, regularCount: Int, privateCount: Int) -> Bool {
        let changesMode = isPrivate != modeSwitch.isPrivate
        let changed = modeSwitch.set(isPrivate: isPrivate, regularCount: regularCount, privateCount: privateCount)
        if changesMode {
            for piece in [leading, middle, trailing] {
                // One fading away keeps fading; it takes the color when it comes back.
                if piece.glass.effect != nil { piece.glass.effect = glassEffect }
                piece.scrim.isPrivate = isPrivate
                Glass.setPrivateEdge(isPrivate, on: piece.glass, framed: true)
            }
        }
        if changed { setNeedsLayout() }
        return changed
    }

    /// What gives way, in order, when the bar is wider than its room (large text, a narrow phone):
    /// the counts, then the switch's text size. Where the switch still has no room on the bar's
    /// middle beside New Tab and Done, it stands as near to it as they let it, in every state.
    enum Form: Int, CaseIterable {
        case counts, plain, small, plainAside, smallAside, smallestAside, tightestAside
        var showsCounts: Bool { self == .counts }
        /// The switch is on the bar's middle.
        var isCentered: Bool { rawValue <= Form.small.rawValue }
        /// The switch's own text; nil follows the person's.
        var switchText: GalleryModeSwitch.SmallText? {
            switch self {
            case .counts, .plain, .plainAside: nil
            case .small, .smallAside: GalleryModeSwitch.SmallText(size: .medium, inset: Spacing.s)
            case .smallestAside: GalleryModeSwitch.SmallText(size: .extraSmall, inset: Spacing.s)
            case .tightestAside: GalleryModeSwitch.SmallText(size: .extraSmall, inset: Spacing.xs)
            }
        }
    }

    private(set) var form = Form.counts {
        didSet { if form != oldValue { setNeedsLayout() } }
    }
    /// The space between two pieces: at least so much that they stay apart, at most what reads as
    /// one bar on a wide screen.
    private static let gaps: ClosedRange<CGFloat> = Spacing.s...Spacing.m

    /// The switch's piece in `form`; the width counts a two-digit number on each side, so no count
    /// moves anything.
    private func middleWidth(_ form: Form) -> CGFloat {
        guard showsPrivateButton else { return 0 }
        return modeSwitch.fittingWidth(showingCounts: form.showsCounts, text: form.switchText) + Self.padding * 2
    }

    /// The bar's width in `form`, every control counted whether or not it shows.
    private func width(_ form: Form, gap: CGFloat) -> CGFloat {
        let middle = middleWidth(form)
        guard showsPrivateButton else { return Self.leadingWidth + gap + Self.trailingWidth }
        return form.isCentered
            ? middle + (gap + Self.trailingWidth) * 2
            : Self.leadingWidth + gap + middle + gap + Self.trailingWidth
    }

    /// Fits the bar into `width` and returns its size, the same in every state. Measured first; the
    /// switch changes only when the answer does.
    func fit(width available: CGFloat) -> CGSize {
        let next = Form.allCases.first { width($0, gap: Self.gaps.lowerBound) <= available } ?? .tightestAside
        form = next
        if modeSwitch.showsCounts != next.showsCounts { modeSwitch.showsCounts = next.showsCounts }
        if modeSwitch.smallText != next.switchText { modeSwitch.smallText = next.switchText }
        return CGSize(width: min(available, width(next, gap: Self.gaps.upperBound)), height: Self.height)
    }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        CGSize(width: width(form, gap: Self.gaps.upperBound), height: Self.height)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        stage.frame = bounds
        container.frame = bounds
        placePieces()
    }

    /// Every control at its one place; the trailing glass is as wide as what it holds.
    private func placePieces() {
        let side = Metrics.tapTarget, padding = Self.padding
        let trailingX = bounds.width - Self.trailingWidth
        leading.place(CGRect(x: 0, y: 0, width: Self.leadingWidth, height: bounds.height))
        let y = ((bounds.height - side) / 2).rounded()
        menuButton.frame = CGRect(x: padding, y: y, width: side, height: side)

        let width = middleWidth(form)
        let centered = (bounds.width - width) / 2
        // Aside: the room that is left goes to both of its gaps alike.
        let aside = (Self.leadingWidth + trailingX - width) / 2
        middle.place(CGRect(x: form.isCentered ? centered : aside, y: 0, width: width, height: bounds.height))
        modeSwitch.frame = CGRect(x: padding, y: y, width: max(0, width - padding * 2), height: side)

        let start = trailingHolds.newTab ? 0 : side
        let end = trailingHolds.done ? Self.trailingWidth : Self.trailingWidth - side
        trailing.place(CGRect(x: trailingX + start, y: 0, width: end - start, height: bounds.height))
        newTabButton.frame = CGRect(x: padding - start, y: y, width: side, height: side)
        doneButton.frame = CGRect(x: padding + side - start, y: y, width: side, height: side)
    }
}

/// The switcher's two lists as one two-state control, Safari's "Private | N Tabs": Private on the
/// leading side (Safari's order), each side named, with its count. The side shown sits on a
/// filled capsule: Coal's ink for Private, light for Tabs, so the mode reads from across the room and
/// the way back is the other word, one tap away (owner, 2026-11-27: "confusing how to turn off
/// private mode"; NN/g: name the modes, show the active one, keep the exit labelled).
///
/// It is the one visible mode control on every screen: the wide screens' strip and sidebar have
/// none (owner, 2026-11-28: keep the main interface plain; docs/research/private-mode-edges.md).
final class GalleryModeSwitch: UIView {
    /// The private side's word: the list of private tabs, which Spanish says in the plural
    /// ("Privadas"), not the one tab's "Private" of the pill.
    nonisolated static let privateTitle = String(
        localized: "gallery.private", defaultValue: "Private", comment: "The tab switcher's side that lists the private tabs (plural in Spanish)"
    )

    let privateSide = UIButton(type: .custom)
    let tabsSide = UIButton(type: .custom)
    private let thumb = UIView()
    private(set) var isPrivate = false
    private var counts = (regular: 0, private: 0)
    /// The counts show while the bar fits them (`GalleryBottomBar`); the words always do.
    var showsCounts = true {
        didSet { if showsCounts != oldValue { applyTitles() } }
    }
    struct SmallText: Equatable {
        let size: UIContentSizeCategory
        /// The space beside each word.
        let inset: CGFloat
    }

    /// A text size of the bar's choosing, with closer sides: its last way to stay on a narrow
    /// screen. Nil follows the person's.
    var smallText: SmallText? {
        didSet {
            guard smallText != oldValue else { return }
            applyTitles()
            setNeedsLayout()
        }
    }
    /// A side was tapped: true for Private.
    var onSelect: (Bool) -> Void = { _ in }

    /// The two sides' words.
    var words = (private: GalleryModeSwitch.privateTitle, tabs: String(localized: "Tabs")) {
        didSet { applyTitles() }
    }

    /// Leaves the switch 8 pt of space to "+" on an iPhone 17, with its counts.
    private let sideInset: CGFloat = 7
    private let minSide: CGFloat = 64
    private let textStyle: UIFont.TextStyle = .subheadline

    init() {
        super.init(frame: .zero)
        // The bar's cap (AddressPill) would push the capsule off the Duo's outer screen; the Large
        // Content Viewer shows the words big.
        maximumContentSizeCategory = .extraLarge
        thumb.layer.cornerCurve = .continuous
        thumb.isUserInteractionEnabled = false
        addSubview(thumb)
        for (button, isPrivateSide) in [(privateSide, true), (tabsSide, false)] {
            button.showsLargeContentViewer = true
            button.addAction(UIAction { [weak self] _ in self?.onSelect(isPrivateSide) }, for: .primaryActionTriggered)
            addSubview(button)
        }
        privateSide.accessibilityIdentifier = "galleryPrivate"
        privateSide.accessibilityLabel = Self.privateTitle
        privateSide.largeContentTitle = Self.privateTitle
        tabsSide.accessibilityIdentifier = "galleryRegular"
        tabsSide.accessibilityLabel = String(localized: "Tabs")
        tabsSide.largeContentTitle = String(localized: "Tabs")
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self, UITraitUserInterfaceStyle.self, PrivateLook.self]) {
            (view: GalleryModeSwitch, _) in view.applyTitles()
        }
        applyTitles()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// Which side shows, and how many cards each list has. Changes nothing when nothing changed;
    /// returns whether the switch's width changed (a count gained a digit, or came or went).
    @discardableResult
    func set(isPrivate: Bool, regularCount: Int, privateCount: Int) -> Bool {
        guard isPrivate != self.isPrivate || regularCount != counts.regular || privateCount != counts.private else { return false }
        // The counted width too: while the counts are hidden, a shorter count may let them back.
        let before = (fittingWidth(showingCounts: showsCounts), fittingWidth(showingCounts: true))
        self.isPrivate = isPrivate
        counts = (regularCount, privateCount)
        applyTitles()
        setNeedsLayout()
        return (fittingWidth(showingCounts: showsCounts), fittingWidth(showingCounts: true)) != before
    }

    /// The text of a side: ink on the filled capsule (Coal's ink, or the light Tabs one), light on
    /// the gallery's dark glass.
    private func textColor(selected: Bool, privateSide isPrivateSide: Bool) -> UIColor {
        if selected { return isPrivateSide ? Palette.privateSelectionInk : Palette.galleryModeInk }
        return .white
    }

    private func title(privateSide isPrivateSide: Bool, showingCounts: Bool, count: Int, text: UIContentSizeCategory?) -> NSAttributedString {
        let font = UIFont.preferredFont(
            forTextStyle: textStyle, compatibleWith: text.map { UITraitCollection(preferredContentSizeCategory: $0) } ?? traitCollection
        )
        let selected = isPrivateSide == isPrivate
        let color = textColor(selected: selected, privateSide: isPrivateSide).resolvedColor(with: traitCollection)
        let title = NSMutableAttributedString(
            string: isPrivateSide ? words.private : words.tabs,
            attributes: [.font: font.withWeight(.semibold), .foregroundColor: color]
        )
        if showingCounts, count > 0 {
            let digits = UIFont.monospacedDigitSystemFont(ofSize: font.pointSize, weight: .regular)
            title.append(NSAttributedString(
                string: " \(count)", attributes: [.font: digits, .foregroundColor: color.withAlphaComponent(0.72)]
            ))
        }
        return title
    }

    private func applyTitles() {
        for (button, isPrivateSide) in [(privateSide, true), (tabsSide, false)] {
            let count = isPrivateSide ? counts.private : counts.regular
            button.setAttributedTitle(title(privateSide: isPrivateSide, showingCounts: showsCounts, count: count, text: smallText?.size), for: .normal)
            button.accessibilityValue = String(localized: "\(count) tabs")
            button.accessibilityTraits = isPrivateSide == isPrivate ? [.button, .selected] : .button
        }
        thumb.backgroundColor = isPrivate ? Palette.privateSelection : Palette.galleryModeLight
    }

    /// A side's width, with room for a two-digit count whatever it is now, so a tab opened or
    /// closed moves nothing: only the label inside grows.
    private func sideWidth(privateSide isPrivateSide: Bool, showingCounts: Bool, text: SmallText?) -> CGFloat {
        let count = max(88, isPrivateSide ? counts.private : counts.regular)
        let title = title(privateSide: isPrivateSide, showingCounts: showingCounts, count: count, text: text?.size)
        let width = ceil(title.size().width) + (text?.inset ?? sideInset) * 2
        return max(text == nil ? minSide : Metrics.tapTarget, width)
    }

    /// The switch's width with or without the counts, measured without changing what it shows.
    func fittingWidth(showingCounts: Bool, text: SmallText? = nil) -> CGFloat {
        sideWidth(privateSide: true, showingCounts: showingCounts, text: text)
            + sideWidth(privateSide: false, showingCounts: showingCounts, text: text)
    }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        CGSize(width: fittingWidth(showingCounts: showsCounts, text: smallText), height: Metrics.tapTarget)
    }

    /// The filled capsule's height: the gallery's bar less a hair.
    private var thumbHeight: CGFloat { Metrics.tapTarget - 2 * Spacing.xxs }

    override func layoutSubviews() {
        super.layoutSubviews()
        let privateWidth = sideWidth(privateSide: true, showingCounts: showsCounts, text: smallText)
        // Private leads: on the right in a right-to-left language.
        let rightToLeft = effectiveUserInterfaceLayoutDirection == .rightToLeft
        let tabsWidth = max(0, bounds.width - privateWidth)
        privateSide.frame = CGRect(x: rightToLeft ? tabsWidth : 0, y: 0, width: privateWidth, height: bounds.height)
        tabsSide.frame = CGRect(x: rightToLeft ? 0 : privateWidth, y: 0, width: tabsWidth, height: bounds.height)
        let selected = isPrivate ? privateSide.frame : tabsSide.frame
        let thumbFrame = selected.insetBy(dx: 0, dy: max(0, (bounds.height - thumbHeight) / 2))
        if thumb.frame != thumbFrame { thumb.frame = thumbFrame }
        thumb.layer.cornerRadius = thumbFrame.height / 2
    }
}

/// The grid's pages as dots over the bar (the Duo's inner screen, iPad): with more tabs than a
/// page holds, nothing else says there is a next page, since a page ends at the screen's edge.
/// Quiet marks, not a control: a swipe turns the page, and VoiceOver hears the page change from
/// the scroll itself. Hidden with one page, and in the cascade (its cards peek from both sides).
final class GalleryPageDots: UIView {
    static let dot: CGFloat = 6
    private static let gap: CGFloat = 8
    /// More pages than this show as this many dots, the last one standing for the rest.
    private static let most = 12
    private var dots: [CALayer] = []
    private(set) var pageCount = 0
    private(set) var currentPage = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        isAccessibilityElement = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// - Returns: whether the number of dots changed (the row needs its place again).
    @discardableResult
    func set(pageCount count: Int, currentPage page: Int) -> Bool {
        let shown = count > 1 ? min(count, Self.most) : 0
        let current = min(max(page, 0), max(0, shown - 1))
        guard shown != pageCount || current != currentPage else { return false }
        let countChanged = shown != pageCount
        pageCount = shown
        currentPage = current
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        while dots.count > shown { dots.removeLast().removeFromSuperlayer() }
        while dots.count < shown {
            let dot = CALayer()
            dot.cornerRadius = Self.dot / 2
            dot.frame = CGRect(x: CGFloat(dots.count) * (Self.dot + Self.gap), y: 0, width: Self.dot, height: Self.dot)
            layer.addSublayer(dot)
            dots.append(dot)
        }
        // On the always-dark gallery: the page shown is white, the others a third of it.
        for (index, dot) in dots.enumerated() {
            dot.backgroundColor = UIColor(white: 1, alpha: index == current ? 0.9 : 0.3).cgColor
        }
        CATransaction.commit()
        isHidden = shown == 0
        return countChanged
    }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        guard pageCount > 0 else { return .zero }
        return CGSize(width: CGFloat(pageCount) * Self.dot + CGFloat(pageCount - 1) * Self.gap, height: Self.dot)
    }
}

/// Shown only when the gallery opens with no tabs. After the last tab closes, the shell goes
/// straight to the search field instead (docs/ui-reference.md).
final class GalleryEmptyView: UIView {
    let label = UILabel()
    let button = UIButton(type: .system)
    /// The mark, as on the start screen: a finger can spin it, so the screen is never dead.
    let mark = MarkView()
    private static let markSide: CGFloat = 88

    override init(frame: CGRect) {
        super.init(frame: frame)
        mark.isSpinnable = true
        addSubview(mark)
        label.text = String(localized: "Your open tabs show up here.")
        label.font = UIFont.preferredFont(forTextStyle: .body)
        label.adjustsFontForContentSizeCategory = true
        label.textColor = Palette.textSecondary
        label.textAlignment = .center
        label.numberOfLines = 0
        addSubview(label)

        var configuration = UIButton.Configuration.filled()
        configuration.title = String(localized: "New Tab")
        configuration.baseBackgroundColor = Palette.accent
        configuration.baseForegroundColor = Palette.onAccent
        configuration.cornerStyle = .capsule
        configuration.contentInsets = .init(top: Spacing.m, leading: Spacing.xl, bottom: Spacing.m, trailing: Spacing.xl)
        button.configuration = configuration
        button.accessibilityIdentifier = "emptyNewTab"
        addSubview(button)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// The sentence and button for regular or private tabs.
    func setPrivate(_ isPrivate: Bool) {
        mark.isPrivate = isPrivate
        label.text = isPrivate
            ? String(localized: "Private tabs show up here, and Plain keeps no history of them.")
            : String(localized: "Your open tabs show up here.")
        button.configuration?.title = isPrivate ? String(localized: "New Private Tab") : String(localized: "New Tab")
        setNeedsLayout()
    }

    /// The regular list's sentence: the data source's (a profile with no tabs yet), else the
    /// default.
    @discardableResult
    func setText(_ text: String?) -> Bool {
        let text = text ?? String(localized: "Your open tabs show up here.")
        guard label.text != text else { return false }
        label.text = text
        setNeedsLayout()
        return true
    }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        let text = label.sizeThatFits(CGSize(width: size.width, height: .greatestFiniteMagnitude))
        let buttonSize = button.sizeThatFits(size)
        return CGSize(
            width: size.width,
            height: Self.markSide + Spacing.xl + ceil(text.height) + Spacing.l + max(Metrics.tapTarget, buttonSize.height)
        )
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let text = label.sizeThatFits(CGSize(width: bounds.width, height: .greatestFiniteMagnitude))
        mark.frame = CGRect(x: ((bounds.width - Self.markSide) / 2).rounded(), y: 0, width: Self.markSide, height: Self.markSide)
        label.frame = CGRect(x: 0, y: mark.frame.maxY + Spacing.xl, width: bounds.width, height: ceil(text.height))
        let size = button.sizeThatFits(bounds.size)
        let height = max(Metrics.tapTarget, size.height)
        button.frame = CGRect(x: ((bounds.width - size.width) / 2).rounded(), y: label.frame.maxY + Spacing.l, width: size.width, height: height)
    }
}

extension UIFont {
    func withWeight(_ weight: UIFont.Weight) -> UIFont {
        let descriptor = fontDescriptor.addingAttributes([.traits: [UIFontDescriptor.TraitKey.weight: weight]])
        return UIFont(descriptor: descriptor, size: pointSize)
    }
}

/// A button whose menu reports its opening and its end to `MenuPresence`, so what pops up on its
/// own (the Page Appearance offer) waits while the menu is open: the switcher's More and profile
/// menus.
final class MenuReportingButton: UIButton {
    /// The menu is gone, its choice made.
    var onMenuGone: (() -> Void)?
    private(set) var isMenuOpen = false

    override func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction, willDisplayMenuFor configuration: UIContextMenuConfiguration,
        animator: (any UIContextMenuInteractionAnimating)?
    ) {
        super.contextMenuInteraction(interaction, willDisplayMenuFor: configuration, animator: animator)
        MenuPresence.opened(configuration)
        isMenuOpen = true
    }

    override func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction, willEndFor configuration: UIContextMenuConfiguration,
        animator: (any UIContextMenuInteractionAnimating)?
    ) {
        super.contextMenuInteraction(interaction, willEndFor: configuration, animator: animator)
        MenuPresence.ended(configuration, after: animator)
        isMenuOpen = false
        guard let animator else { onMenuGone?(); return }
        animator.addCompletion { MainActor.assumeIsolated { self.onMenuGone?() } }
    }
}
#endif
