#if canImport(UIKit)
import BrowserCore
import DesignSystem
import PerfSignposts
import UIKit

/// The gallery's floating bar: the gallery menu, the Private | Tabs switch, New Tab and Done, on
/// one glass capsule. A control the state rules leave out is taken out of the row and the capsule
/// fits the rest, centered (UX audit, 2026-11-27: a hidden-in-place More left the row
/// off-centre). Text is capped at the pill's size; a long press shows the Large Content Viewer.
final class GalleryBottomBar: UIView {
    let menuButton = MenuReportingButton(type: .system)
    let modeSwitch = GalleryModeSwitch()
    let newTabButton = UIButton(type: .system)
    let doneButton = UIButton(type: .system)
    /// Whether the Private | Tabs switch shows (the data source supports private tabs).
    var showsPrivateButton = false {
        didSet {
            modeSwitch.isHidden = !showsPrivateButton
            setNeedsLayout()
        }
    }
    private let glass = Glass.makeView(shape: .capsule, tint: Palette.glassTintOnPaper)
    /// A paper ground under the glass, as the shell's bar has: over the dense grid (the Duo's
    /// inner landscape) the cards' titles and close buttons showed through the clear glass.
    private let scrim = ChromeScrim(
        feather: FixedChoices.chromeGlowFeather, inset: FixedChoices.chromeGlowInset, opacity: FixedChoices.chromeGlowOpacity
    )
    /// Which of the optional controls are in the row (the private toggle follows
    /// `showsPrivateButton`).
    private(set) var showsMenu = true
    private(set) var showsNewTab = true
    private(set) var showsDone = true

    private static let height: CGFloat = 52
    private static let padding: CGFloat = 4

    override init(frame: CGRect) {
        super.init(frame: frame)
        addSubview(scrim)
        addSubview(glass)
        // The pill's cap (AddressPill): past it the capsule would outgrow its row.
        maximumContentSizeCategory = .extraExtraExtraLarge
        addInteraction(UILargeContentViewerInteraction())

        let symbols = UIImage.SymbolConfiguration(textStyle: .body, scale: .large)
        menuButton.setImage(UIImage(systemName: "ellipsis", withConfiguration: symbols), for: .normal)
        menuButton.accessibilityLabel = String(localized: "More")
        menuButton.accessibilityIdentifier = "galleryMenu"

        newTabButton.setImage(UIImage(systemName: "plus", withConfiguration: symbols.applying(UIImage.SymbolConfiguration(weight: .semibold))), for: .normal)
        newTabButton.accessibilityLabel = String(localized: "New Tab")
        newTabButton.accessibilityIdentifier = "galleryNewTab"

        var done = UIButton.Configuration.plain()
        done.title = String(localized: "Done")
        // Glass content draws text in the label color unless the button names its own.
        done.baseForegroundColor = Palette.accentOnGlass
        done.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { [weak doneButton] attributes in
            var attributes = attributes
            // The bar's capped size, not the app's: at the accessibility sizes "Done" read "D…".
            // A long press shows it large.
            attributes.font = UIFont.preferredFont(forTextStyle: .headline, compatibleWith: doneButton?.traitCollection)
            return attributes
        }
        done.contentInsets = .init(top: 0, leading: Spacing.m, bottom: 0, trailing: Spacing.m)
        done.titleLineBreakMode = .byTruncatingTail
        doneButton.configuration = done
        doneButton.accessibilityIdentifier = "galleryDone"
        doneButton.accessibilityLabel = String(localized: "Done")
        for button in [menuButton, newTabButton, doneButton] { Pointer.highlight(button) }

        modeSwitch.isHidden = true

        // The glyphs are the label color (white on the always-dark gallery), so they read as
        // active on the dark glass; Done keeps the accent as the bar's one main action.
        for button in [menuButton, newTabButton] {
            button.tintColor = Palette.textPrimary
        }
        doneButton.tintColor = Palette.accentOnGlass
        for button in [menuButton, newTabButton, doneButton] {
            button.showsLargeContentViewer = true
            button.largeContentTitle = button.accessibilityLabel
            glass.contentView.addSubview(button)
        }
        glass.contentView.addSubview(modeSwitch)
        doneButton.largeContentTitle = String(localized: "Done")
    }

    /// Puts the optional controls in or out of the row. Returns whether anything changed; the
    /// caller lays the bar out again (animated or not, `animateRowChange`).
    @discardableResult
    func setShown(menu: Bool, newTab: Bool, done: Bool) -> Bool {
        guard menu != showsMenu || newTab != showsNewTab || done != showsDone else { return false }
        showsMenu = menu
        showsNewTab = newTab
        showsDone = done
        return true
    }

    /// After `setShown`: a control leaving fades where it stands, then the others glide to the
    /// new centered row with a short spring as the capsule takes its new width (`layout` lays the
    /// bar out in its parent); one arriving fades in at its place. Without `animated`, or when
    /// `canAnimate` says a finger is on the gallery by the time the glide would start, everything
    /// lands at once. A newer change takes over from wherever the last one was.
    func animateRowChange(animated: Bool, canAnimate: @escaping () -> Bool, layout: @escaping () -> Void) {
        rowGeneration += 1
        let generation = rowGeneration
        let buttons: [(UIButton, Bool)] = [(menuButton, showsMenu), (newTabButton, showsNewTab), (doneButton, showsDone)]
        let land = {
            for (button, shown) in buttons {
                button.layer.removeAllAnimations()
                button.isHidden = !shown
                button.alpha = 1
            }
            layout()
        }
        guard animated, window != nil, !Motion.prefersCrossfade else { return land() }
        let leaving = buttons.filter { !$0.1 && !$0.0.isHidden }.map(\.0)
        // Arriving: hidden ones, and any caught fading out by the change before this one.
        let arriving = buttons.filter { $0.1 && ($0.0.isHidden || $0.0.alpha < 1) }.map(\.0)
        for button in arriving where button.isHidden {
            button.alpha = 0
            button.isHidden = false
        }
        Motion.animate(Motion.quick, changes: { for button in leaving { button.alpha = 0 } }, completion: Motion.ensured(Motion.quickSpring) { [weak self] in
            guard let self, generation == rowGeneration else { return }
            for button in leaving {
                button.isHidden = true
                button.alpha = 1
            }
        })
        // The glide starts as the fade is mostly done, so nothing slides under a fading glyph.
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.glideDelay) { [weak self] in
            guard let self, generation == rowGeneration else { return }
            guard canAnimate() else { return land() }
            Motion.animate(Motion.barGlide, changes: layout)
            Motion.animate(Motion.quick) { for button in arriving { button.alpha = 1 } }
        }
    }

    private var rowGeneration = 0

    /// Only the controls in the row. A control taken out of it is hidden, yet stayed in the
    /// accessibility tree inside the glass (a Done that VoiceOver and UI tests could still reach
    /// in a list without the tab on screen, 2026-11-28), so the bar names its elements itself.
    override var accessibilityElements: [Any]? {
        get { [menuButton, modeSwitch, newTabButton, doneButton].filter { !$0.isHidden } }
        set {}
    }

    private func isShown(_ button: UIButton) -> Bool {
        switch button {
        case menuButton: showsMenu
        case newTabButton: showsNewTab
        case doneButton: showsDone
        default: true
        }
    }

    private static let glideDelay: TimeInterval = 0.1

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// The switch's side and counts. Returns whether its width may have changed.
    @discardableResult
    func setMode(isPrivate: Bool, regularCount: Int, privateCount: Int) -> Bool {
        if isPrivate != modeSwitch.isPrivate {
            // Over the private list the bar is the private chrome's Night, as the address bar is
            // (design review: the blue-grey glass read as borrowed from the regular list).
            let effect = UIGlassEffect(style: .regular)
            effect.tintColor = isPrivate ? Palette.privateGlassTint : Palette.glassTintOnPaper
            glass.effect = effect
            scrim.isPrivate = isPrivate
        }
        let changed = modeSwitch.set(isPrivate: isPrivate, regularCount: regularCount, privateCount: privateCount)
        if changed { setNeedsLayout() }
        return changed
    }

    /// The controls in the row, in order, with their widths.
    private func row(switchWidth: CGFloat, squeeze: Squeeze) -> [(UIView, CGFloat)] {
        var row: [(UIView, CGFloat)] = []
        let side = Metrics.tapTarget
        if showsMenu { row.append((menuButton, side)) }
        if showsPrivateButton { row.append((modeSwitch, switchWidth)) }
        if showsNewTab { row.append((newTabButton, side)) }
        if showsDone { row.append((doneButton, squeeze.doneIsMark ? side : doneWordWidth())) }
        return row
    }

    private var currentRow: [(UIView, CGFloat)] {
        row(switchWidth: modeSwitch.sizeThatFits(.zero).width, squeeze: squeeze)
    }

    /// The space between two controls: the glyphs' usual gap, closer beside the switch, whose
    /// capsule is its own edge.
    private func gap(_ a: UIView, _ b: UIView, squeeze: Squeeze) -> CGFloat {
        a === modeSwitch || b === modeSwitch ? min(Spacing.s, squeeze.gap) : squeeze.gap
    }

    /// What gives way, in order, when the bar is wider than its room (large text on a narrow
    /// phone, where More and Done were cut by the screen's edges): Done becomes a check mark, the
    /// glyphs close up, then the switch's words take a smaller size, and the smallest one on a
    /// phone zoomed to 320 pt (Spanish).
    enum Squeeze: Int, CaseIterable {
        case none, mark, close, words, smallest
        var doneIsMark: Bool { rawValue >= Squeeze.mark.rawValue }
        var gap: CGFloat { self == .smallest ? Spacing.xs : rawValue >= Squeeze.close.rawValue ? Spacing.s : Spacing.xl }
        /// The switch's own text size; nil follows the person's.
        var switchText: UIContentSizeCategory? {
            switch self {
            case .none, .mark, .close: nil
            case .words: .medium
            case .smallest: .extraSmall
            }
        }
    }

    private(set) var squeeze = Squeeze.none {
        didSet {
            guard squeeze != oldValue else { return }
            if squeeze.doneIsMark != oldValue.doneIsMark {
                doneButton.configuration?.title = squeeze.doneIsMark ? nil : String(localized: "Done")
                doneButton.configuration?.image = squeeze.doneIsMark ? UIImage(systemName: "checkmark") : nil
            }
            modeSwitch.smallText = squeeze.switchText
            setNeedsLayout()
        }
    }

    /// "Done" in the bar's size with the button's insets, measured whether or not it shows.
    private func doneWordWidth() -> CGFloat {
        let font = UIFont.preferredFont(forTextStyle: .headline, compatibleWith: doneButton.traitCollection)
        let word = ceil((String(localized: "Done") as NSString).size(withAttributes: [.font: font]).width)
        return max(Metrics.tapTarget, word + Spacing.m * 2)
    }

    private func width(of row: [(UIView, CGFloat)], squeeze: Squeeze) -> CGFloat {
        var width = Self.padding * 2 + row.reduce(0) { $0 + $1.1 }
        for index in row.indices.dropFirst() { width += gap(row[index - 1].0, row[index].0, squeeze: squeeze) }
        return width
    }

    /// The bar's width in a form it does not have yet.
    private func width(counts: Bool, squeeze: Squeeze) -> CGFloat {
        width(of: row(switchWidth: modeSwitch.fittingWidth(showingCounts: counts, text: squeeze.switchText), squeeze: squeeze), squeeze: squeeze)
    }

    /// Fits the bar into `width`: the switch drops its counts before the bar outgrows the screen
    /// (the Duo's outer screen, the largest text). Measured first; the switch changes only when
    /// the answer does. Returns the bar's size.
    func fit(width available: CGFloat) -> CGSize {
        let size = CGSize(width: available, height: Self.height)
        // Every width is measured before anything changes: a pass with the same answer changes nothing.
        let forms: [(counts: Bool, squeeze: Squeeze)] = [(true, .none)] + Squeeze.allCases.map { (false, $0) }
        let form = forms.first { width(counts: $0.counts, squeeze: $0.squeeze) <= available } ?? (false, .smallest)
        if modeSwitch.showsCounts != form.counts { modeSwitch.showsCounts = form.counts }
        squeeze = form.squeeze
        return sizeThatFits(size)
    }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        CGSize(width: max(width(of: currentRow, squeeze: squeeze), Self.height), height: Self.height)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        glass.frame = bounds
        scrim.frame = bounds
        scrim.shapes = [bounds]
        let side = Metrics.tapTarget
        let y = ((bounds.height - side) / 2).rounded()
        var x = Self.padding
        var previous: UIView?
        for (view, width) in currentRow {
            if let previous { x += gap(previous, view, squeeze: squeeze) }
            view.frame = CGRect(x: x, y: y, width: width, height: side)
            x += width
            previous = view
        }
    }

}

/// The switcher's two lists as one two-state control, Safari's "Private | N Tabs": Private on the
/// leading side (Safari's order), each side named, with its count. The side shown sits on a
/// filled capsule: Horizon for Private, light for Tabs, so the mode reads from across the room and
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
    /// A text size of the bar's choosing, with closer sides: its last way to stay on a narrow
    /// screen. Nil follows the person's.
    var smallText: UIContentSizeCategory? {
        didSet {
            guard smallText != oldValue else { return }
            applyTitles()
            setNeedsLayout()
        }
    }
    /// A side was tapped: true for Private.
    var onSelect: (Bool) -> Void = { _ in }

    private let sideInset: CGFloat = 12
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
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self, UITraitUserInterfaceStyle.self]) {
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

    /// The text of a side: ink on the filled capsule (Horizon, or the light Tabs one), light on
    /// the gallery's dark glass.
    private func textColor(selected: Bool, privateSide isPrivateSide: Bool) -> UIColor {
        if selected { return isPrivateSide ? Palette.privateSelectionInk : Palette.galleryModeInk }
        return .white
    }

    private func title(privateSide isPrivateSide: Bool, showingCounts: Bool, text: UIContentSizeCategory?) -> NSAttributedString {
        let font = UIFont.preferredFont(
            forTextStyle: textStyle, compatibleWith: text.map { UITraitCollection(preferredContentSizeCategory: $0) } ?? traitCollection
        )
        let selected = isPrivateSide == isPrivate
        let count = isPrivateSide ? counts.private : counts.regular
        let color = textColor(selected: selected, privateSide: isPrivateSide).resolvedColor(with: traitCollection)
        let title = NSMutableAttributedString(
            string: isPrivateSide ? Self.privateTitle : String(localized: "Tabs"),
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
            button.setAttributedTitle(title(privateSide: isPrivateSide, showingCounts: showsCounts, text: smallText), for: .normal)
            button.accessibilityValue = String(localized: "\(count) tabs")
            button.accessibilityTraits = isPrivateSide == isPrivate ? [.button, .selected] : .button
        }
        thumb.backgroundColor = isPrivate ? Palette.privateSelection : Palette.galleryModeLight
    }

    private func sideWidth(_ title: NSAttributedString, close: Bool) -> CGFloat {
        close ? max(Metrics.tapTarget, ceil(title.size().width) + Spacing.s * 2) : max(minSide, ceil(title.size().width) + sideInset * 2)
    }

    private func sideWidth(_ button: UIButton) -> CGFloat {
        sideWidth(button.attributedTitle(for: .normal) ?? NSAttributedString(), close: smallText != nil)
    }

    /// The switch's width with or without the counts, measured without changing what it shows.
    func fittingWidth(showingCounts: Bool, text: UIContentSizeCategory? = nil) -> CGFloat {
        sideWidth(title(privateSide: true, showingCounts: showingCounts, text: text), close: text != nil)
            + sideWidth(title(privateSide: false, showingCounts: showingCounts, text: text), close: text != nil)
    }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        CGSize(width: sideWidth(privateSide) + sideWidth(tabsSide), height: Metrics.tapTarget)
    }

    /// The filled capsule's height: the gallery's bar less a hair.
    private var thumbHeight: CGFloat { Metrics.tapTarget - 2 * Spacing.xxs }

    override func layoutSubviews() {
        super.layoutSubviews()
        let privateWidth = sideWidth(privateSide)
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

/// "Reopen Tab", shown only after a close and gone a few seconds later (docs/ui-reference.md).
final class ReopenToast: UIView {
    let button = UIButton(type: .system)
    private let glass = Glass.makeView(shape: .capsule, interactive: true, tint: Palette.glassTintOnPaper)
    private var hideTask: Task<Void, Never>?
    private(set) var isShowing = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        addSubview(glass)
        var configuration = UIButton.Configuration.plain()
        configuration.title = String(localized: "Reopen Tab")
        configuration.image = UIImage(systemName: "arrow.uturn.backward")
        configuration.imagePadding = Spacing.s
        configuration.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(textStyle: .subheadline, scale: .medium)
        configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
            var attributes = attributes
            attributes.font = UIFont.preferredFont(forTextStyle: .subheadline).withWeight(.semibold)
            return attributes
        }
        configuration.contentInsets = .init(top: 0, leading: Spacing.l, bottom: 0, trailing: Spacing.l)
        configuration.baseForegroundColor = Palette.accentOnGlass
        button.configuration = configuration
        button.tintColor = Palette.accentOnGlass
        button.accessibilityIdentifier = "reopenTab"
        glass.contentView.addSubview(button)
        alpha = 0
        isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        let fit = button.sizeThatFits(size)
        return CGSize(width: ceil(fit.width), height: Metrics.tapTarget)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        glass.frame = bounds
        button.frame = bounds
    }

    /// Shows the toast, or keeps it up a little longer after another close. `count`, the tabs its
    /// close took, names what comes back: "Reopen Tab", "Reopen 7 Tabs" (Close Other Tabs).
    func show(animated: Bool, count: Int = 1) {
        let title = CloseOthersWording.reopen(count: count)
        if button.configuration?.title != title {
            button.configuration?.title = title
            superview?.setNeedsLayout()
        }
        hideTask?.cancel()
        hideTask = Task { [weak self] in
            try? await Task.sleep(for: FixedChoices.toastDuration)
            guard !Task.isCancelled else { return }
            self?.hide(animated: true)
        }
        guard !isShowing else { return }
        isShowing = true
        isHidden = false
        UIAccessibility.post(notification: .announcement, argument: count == 1 ? String(localized: "Tab closed") : String(localized: "Tabs closed"))
        if animated, !Motion.prefersCrossfade { transform = CGAffineTransform(translationX: 0, y: 12) }
        let changes = {
            self.alpha = 1
            self.transform = .identity
        }
        if animated {
            Motion.animate(Motion.reflow, changes: changes)
        } else {
            changes()
        }
    }

    func hide(animated: Bool) {
        hideTask?.cancel()
        hideTask = nil
        guard isShowing else { return }
        isShowing = false
        let finish = { [weak self] in
            guard let self, !isShowing else { return }
            isHidden = true
        }
        guard animated else {
            alpha = 0
            finish()
            return
        }
        Motion.animate(Motion.quick, changes: {
            self.alpha = 0
            if !Motion.prefersCrossfade { self.transform = CGAffineTransform(translationX: 0, y: 8) }
        }, completion: Motion.ensured(Motion.quickSpring, finish))
    }
}

/// "3 tabs archived · Show", once after an archive pass moved tabs of the shown list (D5 of
/// docs/research/tab-model-2026-11-30.md; docs/state-rules.md, "Toasts"). The Reopen toast's
/// capsule and place; it goes by itself after `FixedChoices.archiveNoticeDuration`, with Show,
/// a swipe down on it, or any action in the switcher but a scroll.
final class ArchiveNotice: UIView {
    let button = UIButton(type: .system)
    private let label = UILabel()
    private let glass = Glass.makeView(shape: .capsule, interactive: true, tint: Palette.glassTintOnPaper)
    private var hideTask: Task<Void, Never>?
    private(set) var isShowing = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        addSubview(glass)
        label.font = UIFont.preferredFont(forTextStyle: .subheadline)
        label.adjustsFontForContentSizeCategory = true
        label.textColor = Palette.textPrimary
        label.lineBreakMode = .byTruncatingTail
        glass.contentView.addSubview(label)
        var configuration = UIButton.Configuration.plain()
        configuration.title = String(localized: "Show")
        configuration.baseForegroundColor = Palette.accentOnGlass
        configuration.contentInsets = .init(top: 0, leading: Spacing.s, bottom: 0, trailing: Spacing.s)
        configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
            var attributes = attributes
            attributes.font = UIFont.preferredFont(forTextStyle: .subheadline).withWeight(.semibold)
            return attributes
        }
        button.configuration = configuration
        button.accessibilityIdentifier = "archiveNotice.show"
        button.accessibilityLabel = String(localized: "Show Archived Tabs")
        glass.contentView.addSubview(button)
        let swipe = UISwipeGestureRecognizer(target: self, action: #selector(swipedDown))
        swipe.direction = .down
        addGestureRecognizer(swipe)
        accessibilityIdentifier = "archiveNotice"
        label.accessibilityIdentifier = "archiveNotice.text"
        alpha = 0
        isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// The message for `count` archived tabs.
    static func message(count: Int) -> String {
        String(localized: "\(count) tabs archived")
    }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        let text = label.sizeThatFits(CGSize(width: CGFloat.greatestFiniteMagnitude, height: Metrics.tapTarget))
        let width = Spacing.l + ceil(text.width) + Spacing.xs + ceil(button.sizeThatFits(size).width) + Spacing.xs
        return CGSize(width: min(width, size.width), height: Metrics.tapTarget)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        glass.frame = bounds
        let buttonWidth = ceil(button.sizeThatFits(bounds.size).width)
        let rtl = effectiveUserInterfaceLayoutDirection == .rightToLeft
        let buttonX = rtl ? Spacing.xs : bounds.width - Spacing.xs - buttonWidth
        button.frame = CGRect(x: buttonX, y: 0, width: buttonWidth, height: bounds.height)
        let labelWidth = max(0, bounds.width - Spacing.l - Spacing.xs * 2 - buttonWidth)
        label.frame = CGRect(x: rtl ? bounds.width - Spacing.l - labelWidth : Spacing.l, y: 0, width: labelWidth, height: bounds.height)
    }

    /// Shows "`count` tabs archived". Not animated as the switcher opens: it arrives with the bar.
    func show(count: Int, animated: Bool) {
        label.text = Self.message(count: count)
        setNeedsLayout()
        hideTask?.cancel()
        hideTask = Task { [weak self] in
            try? await Task.sleep(for: FixedChoices.archiveNoticeDuration)
            guard !Task.isCancelled else { return }
            self?.hide(animated: true)
        }
        guard !isShowing else { return }
        isShowing = true
        isHidden = false
        UIAccessibility.post(notification: .announcement, argument: label.text)
        guard animated else {
            alpha = 1
            transform = .identity
            return
        }
        if !Motion.prefersCrossfade { transform = CGAffineTransform(translationX: 0, y: 12) }
        Motion.animate(Motion.reflow) {
            self.alpha = 1
            self.transform = .identity
        }
    }

    func hide(animated: Bool) {
        hideTask?.cancel()
        hideTask = nil
        let wasShowing = isShowing
        isShowing = false
        let finish = { [weak self] in
            guard let self, !isShowing else { return }
            isHidden = true
        }
        // Not animated: gone now, even mid-way through an animated hide (the switcher opening
        // again must never find one half gone).
        guard animated else {
            layer.removeAllAnimations()
            alpha = 0
            finish()
            return
        }
        guard wasShowing else { return }
        Motion.animate(Motion.quick, changes: {
            self.alpha = 0
            if !Motion.prefersCrossfade { self.transform = CGAffineTransform(translationX: 0, y: 8) }
        }, completion: Motion.ensured(Motion.quickSpring, finish))
    }

    @objc private func swipedDown() {
        Signposts.signposter.emitEvent(Signposts.archiveNotice, "dismissed")
        hide(animated: true)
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
    override func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction, willDisplayMenuFor configuration: UIContextMenuConfiguration,
        animator: (any UIContextMenuInteractionAnimating)?
    ) {
        super.contextMenuInteraction(interaction, willDisplayMenuFor: configuration, animator: animator)
        MenuPresence.opened(configuration)
    }

    override func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction, willEndFor configuration: UIContextMenuConfiguration,
        animator: (any UIContextMenuInteractionAnimating)?
    ) {
        super.contextMenuInteraction(interaction, willEndFor: configuration, animator: animator)
        MenuPresence.ended(configuration, after: animator)
    }
}
#endif
